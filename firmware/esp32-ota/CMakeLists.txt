cmake_minimum_required(VERSION 3.16)

# Which OTA platform adapter to build in: none (default), memfault, ...
# Set by the Makefile with -D OTA_PLATFORM=<name>. Each adapter lives in
# platforms/<name>/ota_platform and implements components/ota_core/include/ota_platform.h.
if(NOT DEFINED OTA_PLATFORM OR OTA_PLATFORM STREQUAL "")
    set(OTA_PLATFORM "none")
endif()
if(NOT EXISTS "${CMAKE_CURRENT_LIST_DIR}/platforms/${OTA_PLATFORM}/ota_platform")
    message(FATAL_ERROR "Unknown OTA_PLATFORM '${OTA_PLATFORM}' (no platforms/${OTA_PLATFORM}/ota_platform)")
endif()

# Network helper from ESP-IDF's examples. It connects over Wi-Fi on the real
# board or over the emulated Ethernet port in QEMU, chosen by sdkconfig.
# It is a stand-in until the product has its own Wi-Fi provisioning.
set(EXTRA_COMPONENT_DIRS
    $ENV{IDF_PATH}/examples/common_components/protocol_examples_common
    ${CMAKE_CURRENT_LIST_DIR}/platforms/${OTA_PLATFORM}
)

# The firmware version comes from version.txt in this folder.
# A release build can override it with -D PROJECT_VER=1.2.3.
include($ENV{IDF_PATH}/tools/cmake/project.cmake)

# Platform-specific config headers (e.g. Memfault's trace reasons).
if(EXISTS "${CMAKE_CURRENT_LIST_DIR}/platforms/${OTA_PLATFORM}/config")
    idf_build_set_property(INCLUDE_DIRECTORIES "${CMAKE_CURRENT_LIST_DIR}/platforms/${OTA_PLATFORM}/config" APPEND)
endif()

message(STATUS "OTA platform: ${OTA_PLATFORM}")
project(esp32-ota)
