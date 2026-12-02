/*
 * ota_platform: the small interface each OTA platform adapter implements.
 *
 * Exactly one adapter is built into the firmware, chosen with PLATFORM=...
 * in the Makefile (platforms/<name>/ota_platform). The adapter talks to its
 * cloud service; ota_core does the actual install and rollback.
 */
#pragma once

#include <stdbool.h>
#include <stddef.h>

#include "esp_err.h"
#include "ota_core.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Identity written at the factory (NVS namespace "factory"). */
typedef struct {
    char serial[32];
    char hw_rev[32];
} device_identity_t;

/* A release the platform wants the device to install. */
typedef struct {
    char *url;              /* allocated by the adapter; release with ota_platform_free_update() */
    const char *cert_pem;   /* root certificate for the download host, or NULL for the certificate bundle */
} ota_platform_update_t;

/* Short name, e.g. "memfault". */
const char *ota_platform_name(void);

/* Called early in boot, before the network is up. Reads the platform's
 * settings from NVS (written at the factory). */
esp_err_t ota_platform_boot(const device_identity_t *id);

/* Part of the self-test: can the device reach its platform?
 * Returns true if it can; otherwise writes a short reason. */
bool ota_platform_self_test(char *reason, size_t reason_len);

/* Report the device's status, including the last update event.
 * Returns true if the platform accepted it. */
bool ota_platform_report(const ota_core_status_t *status);

/* Ask the platform whether a release is waiting.
 * ESP_OK: `out` holds the download; ESP_ERR_NOT_FOUND: nothing to install. */
esp_err_t ota_platform_check_update(ota_platform_update_t *out);

void ota_platform_free_update(ota_platform_update_t *update);

#ifdef __cplusplus
}
#endif
