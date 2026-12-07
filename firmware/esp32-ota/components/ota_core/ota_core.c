/*
 * ota_core: shared update, trial-boot and rollback logic. See ota_core.h.
 */
#include "ota_core.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "esp_app_desc.h"
#include "esp_crt_bundle.h"
#include "esp_https_ota.h"
#include "esp_log.h"
#include "esp_ota_ops.h"
#include "esp_secure_boot.h"
#include "nvs.h"

static const char *TAG = "ota_core";

/* NVS namespace for update bookkeeping. Survives reboots and rollbacks. */
#define NS "ota_core"
#define KEY_PEND_FROM "pend_from"   /* version before an install that is not yet confirmed */
#define KEY_PEND_TO "pend_to"       /* version that install put in the spare slot */
#define KEY_FAIL_RSN "fail_rsn"     /* reason the new firmware gave before rolling back */
#define KEY_EVENT "evt"             /* ota_event_t not yet reported */
#define KEY_EVT_FROM "evt_from"
#define KEY_EVT_TO "evt_to"
#define KEY_EVT_RSN "evt_rsn"

#define HTTP_TIMEOUT_MS 30000
#define HTTP_REQUEST_SIZE (16 * 1024)

static ota_core_status_t s_status;
static bool s_trial_boot;

/* ---- small NVS helpers ------------------------------------------------- */

static void nvs_get_string(nvs_handle_t h, const char *key, char *out, size_t len)
{
    size_t n = len;
    if (nvs_get_str(h, key, out, &n) != ESP_OK) {
        out[0] = '\0';
    }
}

static void save_event(ota_event_t event, const char *from, const char *to, const char *reason)
{
    s_status.event = event;
    snprintf(s_status.event_from, sizeof(s_status.event_from), "%s", from ? from : "");
    snprintf(s_status.event_to, sizeof(s_status.event_to), "%s", to ? to : "");
    snprintf(s_status.event_reason, sizeof(s_status.event_reason), "%s", reason ? reason : "");

    nvs_handle_t h;
    if (nvs_open(NS, NVS_READWRITE, &h) != ESP_OK) {
        ESP_LOGE(TAG, "cannot open NVS to record the update event");
        return;
    }
    nvs_set_u8(h, KEY_EVENT, (uint8_t)event);
    nvs_set_str(h, KEY_EVT_FROM, s_status.event_from);
    nvs_set_str(h, KEY_EVT_TO, s_status.event_to);
    nvs_set_str(h, KEY_EVT_RSN, s_status.event_reason);
    nvs_commit(h);
    nvs_close(h);
}

static void clear_pending(void)
{
    nvs_handle_t h;
    if (nvs_open(NS, NVS_READWRITE, &h) == ESP_OK) {
        nvs_erase_key(h, KEY_PEND_FROM);
        nvs_erase_key(h, KEY_PEND_TO);
        nvs_erase_key(h, KEY_FAIL_RSN);
        nvs_commit(h);
        nvs_close(h);
    }
}

/* ---- public API ------------------------------------------------------- */

const char *ota_core_event_name(ota_event_t event)
{
    switch (event) {
    case OTA_EVENT_UPDATED:        return "updated";
    case OTA_EVENT_ROLLED_BACK:    return "rolled_back";
    case OTA_EVENT_INSTALL_FAILED: return "install_failed";
    default:                       return "none";
    }
}

static bool rolled_back_before(const char *version);

static const char *state_name(esp_ota_img_states_t state)
{
    switch (state) {
    case ESP_OTA_IMG_NEW:            return "new";
    case ESP_OTA_IMG_PENDING_VERIFY: return "pending_verify";
    case ESP_OTA_IMG_VALID:          return "valid";
    case ESP_OTA_IMG_INVALID:        return "invalid";
    case ESP_OTA_IMG_ABORTED:        return "aborted";
    case ESP_OTA_IMG_UNDEFINED:      return "undefined";
    default:                         return "unknown";
    }
}

int ota_core_version_compare(const char *a, const char *b)
{
    while (*a || *b) {
        long x = strtol(a, (char **)&a, 10);
        long y = strtol(b, (char **)&b, 10);
        if (x != y) {
            return x < y ? -1 : 1;
        }
        if (*a == '.') a++;
        if (*b == '.') b++;
        if ((*a && (*a < '0' || *a > '9')) || (*b && (*b < '0' || *b > '9'))) {
            break; /* stop at anything that is not a dotted number, e.g. "-rc1" */
        }
    }
    return 0;
}

esp_err_t ota_core_init(void)
{
    memset(&s_status, 0, sizeof(s_status));

    const esp_app_desc_t *app = esp_app_get_description();
    const esp_partition_t *running = esp_ota_get_running_partition();
    snprintf(s_status.version, sizeof(s_status.version), "%s", app->version);
    snprintf(s_status.partition, sizeof(s_status.partition), "%s", running->label);
    s_status.secure_boot = esp_secure_boot_enabled();

    esp_ota_img_states_t state = ESP_OTA_IMG_UNDEFINED;
    if (esp_ota_get_state_partition(running, &state) == ESP_OK) {
        s_status.state = state_name(state);
        s_trial_boot = (state == ESP_OTA_IMG_PENDING_VERIFY);
    } else {
        s_status.state = "none";
    }

    nvs_handle_t h;
    esp_err_t err = nvs_open(NS, NVS_READWRITE, &h);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "cannot open NVS namespace %s: %s", NS, esp_err_to_name(err));
        return err;
    }

    /* An event from an earlier boot that was not reported yet. */
    uint8_t event = OTA_EVENT_NONE;
    nvs_get_u8(h, KEY_EVENT, &event);
    s_status.event = (ota_event_t)event;
    nvs_get_string(h, KEY_EVT_FROM, s_status.event_from, sizeof(s_status.event_from));
    nvs_get_string(h, KEY_EVT_TO, s_status.event_to, sizeof(s_status.event_to));
    nvs_get_string(h, KEY_EVT_RSN, s_status.event_reason, sizeof(s_status.event_reason));

    /* An install that has not been confirmed yet. */
    char pend_from[32], pend_to[32], fail_rsn[64];
    nvs_get_string(h, KEY_PEND_FROM, pend_from, sizeof(pend_from));
    nvs_get_string(h, KEY_PEND_TO, pend_to, sizeof(pend_to));
    nvs_get_string(h, KEY_FAIL_RSN, fail_rsn, sizeof(fail_rsn));
    nvs_close(h);

    if (pend_to[0] != '\0' && strcmp(pend_to, s_status.version) != 0) {
        if (fail_rsn[0] != '\0' || rolled_back_before(pend_to)) {
            /* The new firmware ran on trial and the bootloader went back to
             * this one: it failed its self-test (and said why), or it crashed
             * or reset before confirming. Its slot is now marked invalid. */
            const char *reason = fail_rsn[0] ? fail_rsn : "new firmware did not confirm itself (crash or reset)";
            ESP_LOGW(TAG, "update to %s was rolled back: %s", pend_to, reason);
            save_event(OTA_EVENT_ROLLED_BACK, pend_from, pend_to, reason);
        } else {
            /* Power was lost (or the device reset) between recording the
             * install and switching the boot slot: the new firmware never
             * ran. Nothing is wrong with it, so it will be installed again. */
            ESP_LOGW(TAG, "install of %s was interrupted before the switch; it will be retried", pend_to);
            save_event(OTA_EVENT_INSTALL_FAILED, pend_from, pend_to, "install interrupted before the switch (power loss or reset)");
        }
        clear_pending();
    } else if (pend_to[0] != '\0' && !s_trial_boot) {
        /* Running the new image, already confirmed (e.g. a reboot right after confirming). */
        save_event(OTA_EVENT_UPDATED, pend_from, pend_to, "");
        clear_pending();
    }

    ESP_LOGI(TAG, "firmware %s in %s, state %s, secure boot %s, last update event %s",
             s_status.version, s_status.partition, s_status.state,
             s_status.secure_boot ? "on" : "off", ota_core_event_name(s_status.event));
    return ESP_OK;
}

void ota_core_finish_boot(bool self_test_ok, const char *fail_reason)
{
    if (!s_trial_boot) {
        return;
    }

    char pend_from[32] = "";
    nvs_handle_t h;
    if (nvs_open(NS, NVS_READWRITE, &h) == ESP_OK) {
        nvs_get_string(h, KEY_PEND_FROM, pend_from, sizeof(pend_from));
        if (!self_test_ok) {
            /* Leave the reason for the previous firmware to report after the rollback. */
            char reason[64];
            snprintf(reason, sizeof(reason), "self-test failed: %s", fail_reason ? fail_reason : "unknown");
            nvs_set_str(h, KEY_FAIL_RSN, reason);
            nvs_commit(h);
        }
        nvs_close(h);
    }

    if (self_test_ok) {
        esp_err_t err = esp_ota_mark_app_valid_cancel_rollback();
        if (err != ESP_OK) {
            ESP_LOGE(TAG, "could not confirm the new firmware: %s", esp_err_to_name(err));
            return;
        }
        s_trial_boot = false;
        s_status.state = "valid";
        ESP_LOGI(TAG, "trial boot passed, firmware %s confirmed", s_status.version);
        save_event(OTA_EVENT_UPDATED, pend_from, s_status.version, "");
        clear_pending();
        return;
    }

    ESP_LOGE(TAG, "trial boot failed (%s), rolling back", fail_reason ? fail_reason : "unknown");
    esp_ota_mark_app_invalid_rollback_and_reboot();
    /* Only returns if there is no previous firmware to go back to. */
    ESP_LOGE(TAG, "rollback not possible, staying on this firmware");
}

const ota_core_status_t *ota_core_status(void)
{
    return &s_status;
}

void ota_core_clear_event(void)
{
    s_status.event = OTA_EVENT_NONE;
    s_status.event_from[0] = s_status.event_to[0] = s_status.event_reason[0] = '\0';
    nvs_handle_t h;
    if (nvs_open(NS, NVS_READWRITE, &h) == ESP_OK) {
        nvs_set_u8(h, KEY_EVENT, OTA_EVENT_NONE);
        nvs_erase_key(h, KEY_EVT_FROM);
        nvs_erase_key(h, KEY_EVT_TO);
        nvs_erase_key(h, KEY_EVT_RSN);
        nvs_commit(h);
        nvs_close(h);
    }
}

/* Version last refused in this boot, so a platform that keeps offering the
 * same release does not create a new failure event every check. */
static char s_last_refused[32];

static esp_err_t install_failed(char *reason, size_t len, const char *to, const char *fmt, const char *detail)
{
    snprintf(reason, len, fmt, detail);
    ESP_LOGE(TAG, "install failed: %s", reason);
    save_event(OTA_EVENT_INSTALL_FAILED, s_status.version, to, reason);
    return ESP_FAIL;
}

/* True if this version already failed its trial boot on this device. The
 * bootloader marks a firmware that rolled back as invalid, and its image stays
 * in the spare slot until a newer install overwrites it. Without this check a
 * platform still offering that release would make the device install it and
 * roll back again, forever. */
static bool rolled_back_before(const char *version)
{
    const esp_partition_t *invalid = esp_ota_get_last_invalid_partition();
    esp_app_desc_t desc;
    return invalid != NULL && esp_ota_get_partition_description(invalid, &desc) == ESP_OK &&
           strcmp(desc.version, version) == 0;
}

esp_err_t ota_core_install(const ota_core_install_t *req, char *reason, size_t reason_len)
{
    if (s_trial_boot) {
        snprintf(reason, reason_len, "current firmware is still on trial");
        return ESP_ERR_INVALID_STATE;
    }

    esp_http_client_config_t http = {
        .url = req->url,
        .timeout_ms = HTTP_TIMEOUT_MS,
        .keep_alive_enable = true,
    };
    if (req->cert_pem) {
        http.cert_pem = req->cert_pem;
    } else {
        http.crt_bundle_attach = esp_crt_bundle_attach;
    }
    esp_https_ota_config_t cfg = {
        .http_config = &http,
        .partial_http_download = true,
        .max_http_request_size = HTTP_REQUEST_SIZE,
    };

    ESP_LOGI(TAG, "downloading update from %s", req->source ? req->source : "platform");
    esp_https_ota_handle_t ota = NULL;
    esp_err_t err = esp_https_ota_begin(&cfg, &ota);
    if (err != ESP_OK) {
        return install_failed(reason, reason_len, "", "could not start download: %s", esp_err_to_name(err));
    }

    esp_app_desc_t incoming;
    err = esp_https_ota_get_img_desc(ota, &incoming);
    if (err != ESP_OK) {
        esp_https_ota_abort(ota);
        return install_failed(reason, reason_len, "", "could not read image header: %s", esp_err_to_name(err));
    }
    bool known_bad = rolled_back_before(incoming.version);
    bool not_newer = ota_core_version_compare(incoming.version, s_status.version) <= 0;
    if (known_bad || not_newer) {
        esp_https_ota_abort(ota);
        char detail[64];
        if (known_bad) {
            snprintf(detail, sizeof(detail), "%.16s rolled back on this device before", incoming.version);
        } else {
            snprintf(detail, sizeof(detail), "%.16s is not newer than %.16s", incoming.version, s_status.version);
        }
        if (strcmp(s_last_refused, incoming.version) == 0) {
            snprintf(reason, reason_len, "refused: %s", detail); /* already reported in this boot */
            ESP_LOGW(TAG, "%s", reason);
            return ESP_ERR_NOT_SUPPORTED;
        }
        snprintf(s_last_refused, sizeof(s_last_refused), "%s", incoming.version);
        return install_failed(reason, reason_len, incoming.version, "refused: %s", detail);
    }

    int total = esp_https_ota_get_image_size(ota);
    ESP_LOGI(TAG, "installing %s (%d bytes) over %s", incoming.version, total, s_status.version);

    int last_pct = -10;
    while ((err = esp_https_ota_perform(ota)) == ESP_ERR_HTTPS_OTA_IN_PROGRESS) {
        int read = esp_https_ota_get_image_len_read(ota);
        int pct = (total > 0) ? (int)((long long)read * 100 / total) : 0;
        if (pct >= last_pct + 10) {
            ESP_LOGI(TAG, "download %d%% (%d of %d bytes)", pct, read, total);
            last_pct = pct;
        }
    }
    if (err != ESP_OK || !esp_https_ota_is_complete_data_received(ota)) {
        esp_https_ota_abort(ota);
        return install_failed(reason, reason_len, incoming.version, "download interrupted: %s",
                              esp_err_to_name(err != ESP_OK ? err : ESP_ERR_INVALID_SIZE));
    }

    ESP_LOGI(TAG, "download complete, verifying %s and switching the boot slot", incoming.version);

    /* Record the attempt before switching, so a rollback after the reboot is
     * recognised even if power is lost right after the switch. */
    nvs_handle_t h;
    if (nvs_open(NS, NVS_READWRITE, &h) == ESP_OK) {
        nvs_set_str(h, KEY_PEND_FROM, s_status.version);
        nvs_set_str(h, KEY_PEND_TO, incoming.version);
        nvs_erase_key(h, KEY_FAIL_RSN);
        nvs_commit(h);
        nvs_close(h);
    }

    /* esp_https_ota_finish() checks the whole image, including its Secure Boot
     * signature when Secure Boot is on, and only then switches the boot slot. */
    err = esp_https_ota_finish(ota);
    if (err != ESP_OK) {
        clear_pending();
        return install_failed(reason, reason_len, incoming.version,
                              err == ESP_ERR_OTA_VALIDATE_FAILED
                                  ? "image failed verification (%s)"
                                  : "could not finish install: %s",
                              err == ESP_ERR_OTA_VALIDATE_FAILED ? "signature or checksum" : esp_err_to_name(err));
    }

    reason[0] = '\0';
    ESP_LOGI(TAG, "update %s staged in the spare slot; it boots on trial after a restart", incoming.version);
    return ESP_OK;
}
