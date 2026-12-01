idf_component_register(
    SRCS "ota_core.c"
    INCLUDE_DIRS "include"
    REQUIRES esp_common
    PRIV_REQUIRES app_update bootloader_support esp_app_format esp_https_ota esp_http_client mbedtls nvs_flash
)
