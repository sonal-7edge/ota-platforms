# The test server's certificate is made by 'make local-cert' into keys/
# (git-ignored), two folders above the firmware project.
idf_build_get_property(project_dir PROJECT_DIR)
set(server_cert "${project_dir}/../../keys/local_ota_server.crt")
if(NOT EXISTS "${server_cert}")
    message(FATAL_ERROR "No ${server_cert}. Run: make local-cert")
endif()

idf_component_register(
    SRCS "ota_platform_local.c"
    REQUIRES ota_core
    PRIV_REQUIRES esp_app_format esp_http_client
    EMBED_TXTFILES "${server_cert}"
)
