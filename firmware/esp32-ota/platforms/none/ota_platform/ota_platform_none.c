/*
 * "none" platform: no cloud service. The device boots, runs its self-test and
 * reports its status on the serial line only. Used by the plain factory
 * profiles and as the baseline the platform adapters build on.
 */
#include "ota_platform.h"

const char *ota_platform_name(void)
{
    return "none";
}

esp_err_t ota_platform_boot(const device_identity_t *id)
{
    (void)id;
    return ESP_OK;
}

bool ota_platform_self_test(char *reason, size_t reason_len)
{
    (void)reason;
    (void)reason_len;
    return true;
}

bool ota_platform_report(const ota_core_status_t *status)
{
    (void)status;
    return true;
}

esp_err_t ota_platform_check_update(ota_platform_update_t *out)
{
    (void)out;
    return ESP_ERR_NOT_FOUND;
}

void ota_platform_free_update(ota_platform_update_t *update)
{
    (void)update;
}
