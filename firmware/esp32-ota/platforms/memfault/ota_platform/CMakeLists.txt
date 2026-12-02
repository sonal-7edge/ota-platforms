idf_component_register(
    SRCS "ota_platform_memfault.c"
    REQUIRES ota_core
    PRIV_REQUIRES esp_app_format nvs_flash
)
# The Memfault SDK comes from idf_component.yml, which also makes it a
# requirement of this component.
