/*
 * Local platform adapter: a test update server on the developer's machine.
 *
 * Not a fleet platform. It exists so the shared update path (download,
 * verification, trial boot, confirm or roll back) can be tested end to end
 * without a cloud account. The server (release/local_server.py) serves two
 * files over HTTPS:
 *   latest.txt    the version on offer, e.g. "1.0.1"
 *   firmware.bin  that firmware
 * From inside QEMU the machine running QEMU is 10.0.2.2.
 *
 * The device sends its serial, version and hardware revision with every
 * check, so the server can apply a staged rollout (cohort and percentage),
 * and POSTs its status to /status after every check for the fleet view.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "esp_app_desc.h"
#include "esp_http_client.h"
#include "esp_log.h"
#include "ota_core.h"
#include "ota_platform.h"
#include "sdkconfig.h"

static const char *TAG = "platform_local";

static device_identity_t s_id;

/* The server's self-signed certificate, made by 'make local-cert' and
 * embedded at build time (see CMakeLists.txt). */
extern const char server_cert_pem_start[] asm("_binary_local_ota_server_crt_start");

const char *ota_platform_name(void)
{
    return "local";
}

esp_err_t ota_platform_boot(const device_identity_t *id)
{
    s_id = *id;
    ESP_LOGI(TAG, "update server %s", CONFIG_OTA_LOCAL_SERVER_URL);
    return ESP_OK;
}

/* The test server may not be running when a device is provisioned, so
 * reaching it is not part of the self-test. */
bool ota_platform_self_test(char *reason, size_t reason_len)
{
    (void)reason;
    (void)reason_len;
    return true;
}

/* Sends the status to the server's fleet view. Returns true if it was accepted,
 * so an update event is kept on the device until the server has it. */
bool ota_platform_report(const ota_core_status_t *st)
{
    if (st->event != OTA_EVENT_NONE) {
        ESP_LOGI(TAG, "event %s: %s -> %s %s", ota_core_event_name(st->event), st->event_from, st->event_to,
                 st->event_reason);
    }
    char body[512];
    int n = snprintf(body, sizeof(body),
                     "{\"serial\":\"%s\",\"hw_rev\":\"%s\",\"version\":\"%s\",\"partition\":\"%s\","
                     "\"state\":\"%s\",\"secure_boot\":\"%s\",\"platform\":\"local\",\"last_event\":\"%s\","
                     "\"event_from\":\"%s\",\"event_to\":\"%s\",\"event_reason\":\"%s\"}",
                     s_id.serial, s_id.hw_rev, st->version, st->partition, st->state,
                     st->secure_boot ? "on" : "off", ota_core_event_name(st->event), st->event_from, st->event_to,
                     st->event_reason);
    if (n < 0 || n >= (int)sizeof(body)) {
        return false;
    }
    esp_http_client_config_t cfg = {
        .url = CONFIG_OTA_LOCAL_SERVER_URL "/status",
        .cert_pem = server_cert_pem_start,
        .method = HTTP_METHOD_POST,
        .timeout_ms = 10000,
    };
    esp_http_client_handle_t client = esp_http_client_init(&cfg);
    if (client == NULL) {
        return false;
    }
    esp_http_client_set_header(client, "Content-Type", "application/json");
    esp_http_client_set_post_field(client, body, n);
    esp_err_t err = esp_http_client_perform(client);
    int status = esp_http_client_get_status_code(client);
    esp_http_client_cleanup(client);
    if (err != ESP_OK || status != 200) {
        ESP_LOGW(TAG, "status report not accepted (%s, HTTP %d)", esp_err_to_name(err), status);
        return false;
    }
    return true;
}

/* "<base><path>?serial=...&version=...&hw=...". Serials and versions are
 * letters, digits, dots and dashes, so they need no URL escaping. */
static bool query_url(char *buf, size_t len, const char *path, const char *version)
{
    int n = snprintf(buf, len, "%s%s?serial=%s&version=%s&hw=%s", CONFIG_OTA_LOCAL_SERVER_URL, path, s_id.serial,
                     version, s_id.hw_rev);
    return n > 0 && n < (int)len;
}

/* Reads latest.txt into buf. Returns ESP_OK with a NUL-terminated version. */
static esp_err_t fetch_latest(char *buf, size_t len)
{
    char url[256];
    if (!query_url(url, sizeof(url), "/latest.txt", esp_app_get_description()->version)) {
        return ESP_ERR_INVALID_SIZE;
    }
    esp_http_client_config_t cfg = {
        .url = url,
        .cert_pem = server_cert_pem_start,
        .timeout_ms = 10000,
    };
    esp_http_client_handle_t client = esp_http_client_init(&cfg);
    if (client == NULL) {
        return ESP_ERR_NO_MEM;
    }
    esp_err_t err = esp_http_client_open(client, 0);
    if (err == ESP_OK) {
        esp_http_client_fetch_headers(client);
        int status = esp_http_client_get_status_code(client);
        int n = esp_http_client_read_response(client, buf, (int)len - 1);
        if (status == 404) {
            err = ESP_ERR_NOT_FOUND; /* nothing released, or not offered to this device yet */
        } else if (status != 200 || n <= 0) {
            ESP_LOGW(TAG, "latest.txt: HTTP %d", status);
            err = ESP_FAIL;
        } else {
            buf[n] = '\0';
            buf[strcspn(buf, " \r\n")] = '\0';
        }
    }
    esp_http_client_cleanup(client);
    return err;
}

esp_err_t ota_platform_check_update(ota_platform_update_t *out)
{
    char latest[32];
    esp_err_t err = fetch_latest(latest, sizeof(latest));
    if (err != ESP_OK) {
        if (err != ESP_ERR_NOT_FOUND) {
            ESP_LOGW(TAG, "update server not reachable (%s)", esp_err_to_name(err));
        }
        return err == ESP_ERR_NOT_FOUND ? ESP_ERR_NOT_FOUND : ESP_FAIL;
    }

    const char *running = esp_app_get_description()->version;
    if (ota_core_version_compare(latest, running) <= 0) {
        return ESP_ERR_NOT_FOUND; /* already up to date */
    }
    ESP_LOGI(TAG, "server offers %s (running %s)", latest, running);

    char url[256];
    if (!query_url(url, sizeof(url), "/firmware.bin", running)) {
        return ESP_ERR_INVALID_SIZE;
    }
    out->url = strdup(url);
    out->cert_pem = server_cert_pem_start;
    return out->url ? ESP_OK : ESP_ERR_NO_MEM;
}

void ota_platform_free_update(ota_platform_update_t *update)
{
    free(update->url);
    update->url = NULL;
}
