/*
 * Memfault platform adapter.
 *
 * Memfault decides which release a device should run (Releases and Cohorts in
 * its web app). This adapter asks Memfault for the download URL and hands it
 * to ota_core, which does the install, verification and rollback. It also
 * sends Memfault the device's diagnostics (heartbeats, reboots, crashes) and
 * an event when an update rolls back or fails.
 *
 * The project key is written into NVS at the factory, not compiled in, so
 * one firmware build serves every device and the key stays out of git.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "esp_app_desc.h"
#include "esp_log.h"
#include "memfault/components.h"
#include "memfault/esp_port/core.h"
#include "memfault/esp_port/http_client.h"
#include "memfault/http/root_certs.h"
#include "nvs.h"
#include "ota_platform.h"

static const char *TAG = "platform_memfault";

#define SOFTWARE_TYPE "esp32-ota"   /* must match --software-type when uploading releases */
#define KEY_NAMESPACE "factory"
#define KEY_NAME "mflt_key"

static char s_project_key[64];
static device_identity_t s_id;

/* Memfault identifies each device by serial, and each release by software
 * type, software version and hardware version. */
void memfault_platform_get_device_info(sMemfaultDeviceInfo *info)
{
    *info = (sMemfaultDeviceInfo){
        .device_serial = s_id.serial,
        .software_type = SOFTWARE_TYPE,
        .software_version = esp_app_get_description()->version,
        .hardware_version = s_id.hw_rev,
    };
}

const char *ota_platform_name(void)
{
    return "memfault";
}

esp_err_t ota_platform_boot(const device_identity_t *id)
{
    s_id = *id;

    nvs_handle_t h;
    size_t len = sizeof(s_project_key);
    esp_err_t err = nvs_open(KEY_NAMESPACE, NVS_READONLY, &h);
    if (err == ESP_OK) {
        err = nvs_get_str(h, KEY_NAME, s_project_key, &len);
        nvs_close(h);
    }
    if (err != ESP_OK || s_project_key[0] == '\0') {
        ESP_LOGE(TAG, "no Memfault project key in NVS (%s); was the device provisioned with PLATFORM=memfault?",
                 esp_err_to_name(err));
        s_project_key[0] = '\0';
    }
    g_mflt_http_client_config.api_key = s_project_key;

    /* Starts reboot tracking and crash capture; uses the device info above. */
    memfault_boot();
    return s_project_key[0] ? ESP_OK : ESP_ERR_NOT_FOUND;
}

bool ota_platform_self_test(char *reason, size_t reason_len)
{
    if (s_project_key[0] == '\0') {
        snprintf(reason, reason_len, "no Memfault project key");
        return false;
    }
    /* Asking for the latest release proves the device can reach Memfault
     * and that Memfault accepts its project key. */
    char *url = NULL;
    int rv = memfault_esp_port_ota_get_release_url(&url);
    free(url);
    if (rv != 0) {
        snprintf(reason, reason_len, "Memfault not reachable (error %d)", rv);
        return false;
    }
    return true;
}

bool ota_platform_report(const ota_core_status_t *st)
{
    switch (st->event) {
    case OTA_EVENT_ROLLED_BACK:
        MEMFAULT_TRACE_EVENT_WITH_LOG(ota_rollback, "%s to %s: %s", st->event_from, st->event_to, st->event_reason);
        break;
    case OTA_EVENT_INSTALL_FAILED:
        MEMFAULT_TRACE_EVENT_WITH_LOG(ota_install_failure, "%s to %s: %s", st->event_from, st->event_to,
                                      st->event_reason);
        break;
    case OTA_EVENT_UPDATED:
        ESP_LOGI(TAG, "reporting update %s -> %s", st->event_from, st->event_to);
        break;
    default:
        break;
    }

    /* Memfault learns the running version from the device info sent with every upload. */
    int rv = memfault_esp_port_http_client_post_data();
    if (rv != 0) {
        ESP_LOGW(TAG, "upload to Memfault failed (%d), will retry", rv);
        return false;
    }
    return true;
}

esp_err_t ota_platform_check_update(ota_platform_update_t *out)
{
    char *url = NULL;
    int rv = memfault_esp_port_ota_get_release_url(&url);
    if (rv != 0) {
        free(url);
        ESP_LOGW(TAG, "release check failed (%d)", rv);
        return ESP_FAIL;
    }
    if (url == NULL) {
        return ESP_ERR_NOT_FOUND; /* already on the latest release for this device's cohort */
    }
    out->url = url;
    out->cert_pem = MEMFAULT_ROOT_CERTS_PEM; /* same roots Memfault's own OTA helper uses */
    return ESP_OK;
}

void ota_platform_free_update(ota_platform_update_t *update)
{
    free(update->url);
    update->url = NULL;
}
