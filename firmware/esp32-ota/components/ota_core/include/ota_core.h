/*
 * ota_core: the update logic every OTA platform shares.
 *
 * A platform adapter (Memfault, Mender, AWS IoT) only finds out whether a
 * release is waiting and where to download it. Everything that keeps the
 * device safe is here, written once:
 *   - download into the spare slot, refusing anything not newer than what runs
 *   - let ESP-IDF verify the image (and its Secure Boot signature) before switching
 *   - trial boot: confirm the new firmware if its self-test passes, roll back if not
 *   - remember what happened across reboots so the platform can report it
 */
#pragma once

#include <stdbool.h>
#include <stddef.h>

#include "esp_err.h"

#ifdef __cplusplus
extern "C" {
#endif

/* What happened in the last update attempt, kept in NVS until it is reported. */
typedef enum {
    OTA_EVENT_NONE = 0,       /* nothing to report */
    OTA_EVENT_UPDATED,        /* new firmware passed its trial boot and is confirmed */
    OTA_EVENT_ROLLED_BACK,    /* new firmware failed its trial boot; previous firmware runs */
    OTA_EVENT_INSTALL_FAILED, /* download or verification failed; nothing changed */
} ota_event_t;

typedef struct {
    char version[32];       /* running firmware version */
    char partition[17];     /* running slot, e.g. ota_0 (partition labels are up to 16 characters) */
    const char *state;      /* OTA state of the running slot, e.g. valid, pending_verify */
    bool secure_boot;       /* Secure Boot enabled in eFuse */
    ota_event_t event;      /* last update event, OTA_EVENT_NONE if already reported */
    char event_from[32];    /* version before the attempt */
    char event_to[32];      /* version the attempt tried to install */
    char event_reason[64];  /* why it rolled back or failed, empty otherwise */
} ota_core_status_t;

typedef struct {
    const char *url;         /* HTTPS URL of the signed firmware image */
    const char *cert_pem;    /* server root certificate, or NULL to use ESP-IDF's certificate bundle */
    const char *source;      /* platform name, for logs */
} ota_core_install_t;

/* Call once at boot, after nvs_flash_init(). Reads the running slot's state
 * and works out the outcome of any update that was in progress. */
esp_err_t ota_core_init(void);

/* Call once the self-test has run. If this boot is a trial boot after an
 * update, a passing self-test confirms the firmware; a failing one records
 * the reason and reboots into the previous firmware (does not return). */
void ota_core_finish_boot(bool self_test_ok, const char *fail_reason);

/* Current status, including the last update event. */
const ota_core_status_t *ota_core_status(void);

/* Call after the platform has reported the last event successfully. */
void ota_core_clear_event(void);

/* Download, verify and stage a new firmware image. Refuses an image whose
 * version is not newer than the running one. On ESP_OK the image is set as
 * the next boot image; the caller reboots when ready. On failure the reason
 * is written to `reason` and recorded as OTA_EVENT_INSTALL_FAILED. */
esp_err_t ota_core_install(const ota_core_install_t *req, char *reason, size_t reason_len);

/* Name of an event, for logs and status lines. */
const char *ota_core_event_name(ota_event_t event);

/* Compare dotted numeric versions ("1.2.3"). Returns <0, 0 or >0. */
int ota_core_version_compare(const char *a, const char *b);

#ifdef __cplusplus
}
#endif
