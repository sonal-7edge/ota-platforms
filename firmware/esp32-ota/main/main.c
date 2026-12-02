/*
 * ESP32 OTA reference firmware.
 *
 * Boot sequence, the same for every OTA platform:
 *   1. ota_core works out the running slot, its OTA state and the outcome
 *      of any update that was in progress before this boot
 *   2. read the identity written at the factory (NVS namespace "factory")
 *   3. start the platform adapter (Memfault, ...), then connect to the network
 *   4. self-test: identity present, network up, platform reachable
 *   5. on a trial boot after an update: confirm if the self-test passed,
 *      otherwise roll back to the previous firmware
 *   6. print one OTA_STATUS line that scripts and the fleet view can read
 *   7. every OTA_APP_CHECK_INTERVAL_S: report status, ask the platform for a
 *      release, and install it through ota_core
 */
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

#include "esp_event.h"
#include "esp_log.h"
#include "esp_netif.h"
#include "esp_system.h"
#include "esp_timer.h"
#include "nvs.h"
#include "nvs_flash.h"
#include "ota_core.h"
#include "ota_platform.h"
#include "protocol_examples_common.h"
#include "sdkconfig.h"

static const char *TAG = "ota_app";

#define IDENTITY_NAMESPACE "factory"
#define RESTART_DELAY_MS 2000

static device_identity_t s_id = { .serial = "unknown", .hw_rev = "unknown" };

/* Open NVS without erasing it: erasing would also delete the factory identity. */
static bool init_storage(void)
{
    esp_err_t err = nvs_flash_init();
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "NVS init failed: %s (not erasing, identity would be lost)", esp_err_to_name(err));
        return false;
    }
    return true;
}

static bool load_identity(device_identity_t *id)
{
    nvs_handle_t handle;
    esp_err_t err = nvs_open(IDENTITY_NAMESPACE, NVS_READONLY, &handle);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "No factory identity: %s", esp_err_to_name(err));
        return false;
    }

    size_t len = sizeof(id->serial);
    esp_err_t err_serial = nvs_get_str(handle, "serial", id->serial, &len);
    len = sizeof(id->hw_rev);
    esp_err_t err_hw = nvs_get_str(handle, "hw_rev", id->hw_rev, &len);
    nvs_close(handle);

    if (err_serial != ESP_OK || err_hw != ESP_OK) {
        ESP_LOGE(TAG, "Factory identity incomplete (serial: %s, hw_rev: %s)",
                 esp_err_to_name(err_serial), esp_err_to_name(err_hw));
        return false;
    }
    return true;
}

static bool connect_network(void)
{
    ESP_ERROR_CHECK(esp_netif_init());
    ESP_ERROR_CHECK(esp_event_loop_create_default());
    esp_err_t err = example_connect();
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "Network connection failed: %s", esp_err_to_name(err));
        return false;
    }
    return true;
}

/* One line per boot (and per change) that scripts parse; keep the field names stable. */
static void print_status(bool self_test_ok, const char *action)
{
    const ota_core_status_t *st = ota_core_status();
    printf("OTA_STATUS {\"serial\":\"%s\",\"version\":\"%s\",\"partition\":\"%s\",\"state\":\"%s\","
           "\"secure_boot\":\"%s\",\"platform\":\"%s\",\"self_test\":\"%s\",\"action\":\"%s\","
           "\"last_event\":\"%s\",\"event_from\":\"%s\",\"event_to\":\"%s\",\"event_reason\":\"%s\"}\n",
           s_id.serial, st->version, st->partition, st->state, st->secure_boot ? "on" : "off",
           ota_platform_name(), self_test_ok ? "pass" : "fail", action, ota_core_event_name(st->event),
           st->event_from, st->event_to, st->event_reason);
}

static void report_status(void)
{
    const ota_core_status_t *st = ota_core_status();
    ota_event_t reported = st->event;
    if (ota_platform_report(st) && reported != OTA_EVENT_NONE) {
        ota_core_clear_event();
    }
}

static void update_task(void *arg)
{
    (void)arg;
    while (true) {
        report_status();

        ota_platform_update_t update = { 0 };
        esp_err_t err = ota_platform_check_update(&update);
        if (err == ESP_OK) {
            char reason[64];
            ota_core_install_t req = {
                .url = update.url,
                .cert_pem = update.cert_pem,
                .source = ota_platform_name(),
            };
            err = ota_core_install(&req, reason, sizeof(reason));
            ota_platform_free_update(&update);
            if (err == ESP_OK) {
                ESP_LOGI(TAG, "restarting into the new firmware for its trial boot");
                vTaskDelay(pdMS_TO_TICKS(RESTART_DELAY_MS));
                esp_restart();
            }
            if (err != ESP_ERR_NOT_SUPPORTED) { /* NOT_SUPPORTED: same refusal as before, already reported */
                print_status(true, "install_failed");
                report_status();
            }
        }

        ESP_LOGI(TAG, "heartbeat serial=%s version=%s uptime_s=%lld free_heap=%lu", s_id.serial,
                 ota_core_status()->version, esp_timer_get_time() / 1000000LL,
                 (unsigned long)esp_get_free_heap_size());
        vTaskDelay(pdMS_TO_TICKS(CONFIG_OTA_APP_CHECK_INTERVAL_S * 1000));
    }
}

void app_main(void)
{
    bool storage_ok = init_storage();
    if (storage_ok) {
        ota_core_init();
    }

    bool identity_ok = storage_ok && load_identity(&s_id);
    esp_err_t platform_err = ota_platform_boot(&s_id);
    bool network_ok = connect_network();

    /* Self-test: what this firmware needs to be useful. A trial boot after an
     * update is confirmed only if all of it passes. */
    char platform_reason[64] = "";
    bool platform_ok = network_ok && platform_err == ESP_OK &&
                       ota_platform_self_test(platform_reason, sizeof(platform_reason));
    if (!network_ok) {
        snprintf(platform_reason, sizeof(platform_reason), "no network");
    } else if (platform_err != ESP_OK && platform_reason[0] == '\0') {
        snprintf(platform_reason, sizeof(platform_reason), "platform settings missing");
    }
    bool self_test_ok = identity_ok && network_ok && platform_ok;
#if CONFIG_OTA_APP_FORCE_SELF_TEST_FAIL
    self_test_ok = false;
    snprintf(platform_reason, sizeof(platform_reason), "forced failure (test build)");
#endif

    const char *fail_reason = !identity_ok ? "factory identity missing" : platform_reason;
    ESP_LOGI(TAG, "self-test %s (identity %s, network %s, platform %s %s%s%s)",
             self_test_ok ? "passed" : "failed", identity_ok ? "ok" : "missing", network_ok ? "ok" : "down",
             ota_platform_name(), platform_ok ? "ok" : "failed",
             platform_ok ? "" : ": ", platform_ok ? "" : platform_reason);

    const char *action = "none";
    bool trial = strcmp(ota_core_status()->state, "pending_verify") == 0;
    if (trial) {
        action = self_test_ok ? "marked_valid" : "rollback";
        if (!self_test_ok) {
            print_status(false, action); /* last words before the rollback reboot */
        }
    }
    ota_core_finish_boot(self_test_ok, fail_reason); /* does not return on rollback */

    print_status(self_test_ok, action);

    xTaskCreate(update_task, "ota_update", 8192, NULL, 5, NULL);
}
