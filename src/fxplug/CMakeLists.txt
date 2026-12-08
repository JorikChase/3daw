# D71: 3DAW devices as CLAP + VST3 + AUv2 bundles. The DSP is the Zig static library
# libtdaw_fx_<kind>.a (`zig build fxplug`); clap-wrapper (free-audio, MIT) turns each one into
# "3DAW <Device>.clap / .vst3 / .component". Run src/fxplug/build-plugins.sh.
#
# SDKs (fetched by fetch-deps.sh into deps/, git-ignored): CLAP (MIT), clap-wrapper (MIT),
# VST3 SDK 3.8 (MIT), AudioUnitSDK (Apache-2.0). All AGPL-3 compatible (D4/D42).
cmake_minimum_required(VERSION 3.25)
# before project(): the bundles run on macOS 13+ (arm64; x86_64 is a later, separate build)
set(CMAKE_OSX_DEPLOYMENT_TARGET "13.0" CACHE STRING "")
set(CMAKE_OSX_ARCHITECTURES "arm64" CACHE STRING "")
project(tdaw-fxplug VERSION 0.1.0 LANGUAGES C CXX OBJC OBJCXX)

set(CMAKE_CXX_STANDARD 17)

set(DEPS ${CMAKE_CURRENT_SOURCE_DIR}/deps)
set(CLAP_SDK_ROOT ${DEPS}/clap)
set(VST3_SDK_ROOT ${DEPS}/vst3sdk)
set(AUDIOUNIT_SDK_ROOT ${DEPS}/AudioUnitSDK)
set(CLAP_WRAPPER_DOWNLOAD_DEPENDENCIES OFF)
set(TDAW_ZIG_OUT "${CMAKE_CURRENT_SOURCE_DIR}/../../zig-out/fxplug" CACHE PATH "where zig build fxplug put the static libs")

add_subdirectory(${DEPS}/clap ${CMAKE_BINARY_DIR}/clap EXCLUDE_FROM_ALL)
add_subdirectory(${DEPS}/clap-wrapper ${CMAKE_BINARY_DIR}/clap-wrapper EXCLUDE_FROM_ALL)

# kind | output name | AU subtype (manufacturer is "TDaw" = 3DAW)
set(TDAW_DEVICES
    "eq|3DAW EQ|tEQ2"
    "shaper|3DAW Shaper|tShp"
    "compressor|3DAW Compressor|tCmp"
    "delay|3DAW Delay|tDly"
    "saturator|3DAW Saturator|tSat"
    "limiter|3DAW Limiter|tLim"
    "multiband|3DAW Multiband|tMbc"
    "tune|3DAW Tune|tTun"
    "reverb|3DAW Reverb|tRvb"
    "scope|3DAW Scope|tScp"
    "correlation|3DAW Correlation|tCor"
    "spectrum|3DAW Spectrum|tSpc"
    "loudness|3DAW Loudness|tLuf"
    "width|3DAW Width|tWid")

add_custom_target(tdaw-fx-all)
foreach(dev ${TDAW_DEVICES})
    string(REPLACE "|" ";" f "${dev}")
    list(GET f 0 kind)
    list(GET f 1 out)
    list(GET f 2 sub)
    set(lib ${TDAW_ZIG_OUT}/libtdaw_fx_${kind}.a)
    if(NOT EXISTS ${lib})
        message(WARNING "missing ${lib}: run `zig build fxplug` first")
        continue()
    endif()
    # Zig's archive writer leaves members unaligned, which Apple ld refuses ("not 8-byte
    # aligned"): repack with Apple's libtool. Done at configure time; build-plugins.sh
    # reconfigures after every `zig build fxplug`.
    set(tmp ${CMAKE_BINARY_DIR}/zig/${kind})
    file(REMOVE_RECURSE ${tmp})
    file(MAKE_DIRECTORY ${tmp})
    execute_process(COMMAND ar x ${lib} WORKING_DIRECTORY ${tmp} COMMAND_ERROR_IS_FATAL ANY)
    file(GLOB objs ${tmp}/*.o)
    execute_process(COMMAND chmod u+r ${objs} COMMAND_ERROR_IS_FATAL ANY)
    execute_process(COMMAND libtool -static -o ${CMAKE_BINARY_DIR}/zig/libtdaw_fx_${kind}.a ${objs} COMMAND_ERROR_IS_FATAL ANY)
    add_library(tdaw-fx-${kind}-zig STATIC IMPORTED)
    set_target_properties(tdaw-fx-${kind}-zig PROPERTIES IMPORTED_LOCATION ${CMAKE_BINARY_DIR}/zig/libtdaw_fx_${kind}.a)
    add_library(tdaw-fx-${kind}-impl INTERFACE)
    target_link_libraries(tdaw-fx-${kind}-impl INTERFACE tdaw-fx-${kind}-zig clap
        "-framework CoreAudio" "-framework CoreMIDI" "-framework CoreFoundation"
        "-framework AppKit" "-framework Foundation" "-framework Accelerate" objc)
    make_clapfirst_plugins(
        TARGET_NAME tdaw-fx-${kind}
        IMPL_TARGET tdaw-fx-${kind}-impl
        OUTPUT_NAME "${out}"
        ENTRY_SOURCE "${CMAKE_CURRENT_SOURCE_DIR}/entry.cpp"
        BUNDLE_IDENTIFIER "org.3daw.fx.${kind}"
        BUNDLE_VERSION ${PROJECT_VERSION}
        COPY_AFTER_BUILD FALSE
        PLUGIN_FORMATS CLAP VST3 AUV2
        ASSET_OUTPUT_DIRECTORY ${CMAKE_BINARY_DIR}/bundles
        AUV2_MANUFACTURER_NAME "3DAW"
        AUV2_MANUFACTURER_CODE "TDaw"
        AUV2_SUBTYPE_CODE "${sub}"
        AUV2_INSTRUMENT_TYPE "aufx")
    add_dependencies(tdaw-fx-all tdaw-fx-${kind}_all)
endforeach()
