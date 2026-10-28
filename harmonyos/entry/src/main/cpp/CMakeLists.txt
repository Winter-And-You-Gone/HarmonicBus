# Builds libhb.so: the NAPI shim plus the prebuilt Rust core.
#
# The Rust core (libhb_bridge.so) is produced by the repo build script into
# entry/libs/arm64-v8a/. It is linked as a shared library, not rebuilt here:
# the OHOS Rust target and its audio backend are built by cargo with the same
# SDK toolchain (scripts/build-ohos.ps1), keeping one toolchain of record.

cmake_minimum_required(VERSION 3.5.0)
project(hb_napi)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

set(HB_PREBUILT_DIR ${CMAKE_CURRENT_SOURCE_DIR}/../../../libs/arm64-v8a)
set(HB_CORE_LIB ${HB_PREBUILT_DIR}/libhb_bridge.so)

if (NOT EXISTS ${HB_CORE_LIB})
    message(FATAL_ERROR
        "libhb_bridge.so not found at ${HB_CORE_LIB}. "
        "Run scripts/build-ohos.ps1 (or copy the cargo output for "
        "aarch64-unknown-linux-ohos into entry/libs/arm64-v8a/).")
endif()

add_library(hb SHARED napi_init.cpp capture.cpp)

# N-API headers ship with the OHOS SDK sysroot.
target_include_directories(hb PRIVATE
    ${OHOS_SDK_NATIVE}/sysroot/usr/include)

# Link the Rust core and its own dependency (OHAudio).
target_link_libraries(hb PRIVATE
    ${HB_CORE_LIB}
    ohaudio
    ace_napi.z
    native_avscreen_capture
    native_media_core
    native_media_codecbase)

# The Rust .so must be packaged next to libhb.so and found at load time.
set_target_properties(hb PROPERTIES
    BUILD_RPATH "\$ORIGIN"
    INSTALL_RPATH "\$ORIGIN")
