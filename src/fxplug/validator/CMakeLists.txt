# Steinberg's VST3 validator (vst3sdk public.sdk/samples/vst-hosting/validator, MIT), built
# without Xcode: the SDK's own CMake requires Xcode, this Mac has the Command Line Tools only.
# Used by src/fxplug/validate.sh on every 3DAW .vst3 bundle.
cmake_minimum_required(VERSION 3.25)
set(CMAKE_OSX_ARCHITECTURES "arm64" CACHE STRING "")
project(tdaw-vst3-validator LANGUAGES C CXX OBJC OBJCXX)
set(CMAKE_CXX_STANDARD 17)
set(SDK ${CMAKE_CURRENT_SOURCE_DIR}/../deps/vst3sdk)
set(V ${SDK}/public.sdk/samples/vst-hosting/validator)
file(STRINGS ${V}/CMakeLists.txt lines REGEX "\\.cpp$")
set(srcs "")
foreach(l ${lines})
    string(STRIP "${l}" l)
    string(REPLACE "\${SDK_ROOT}" "${SDK}" l "${l}")
    if(NOT IS_ABSOLUTE "${l}")
        set(l "${V}/${l}")
    endif()
    list(APPEND srcs "${l}")
endforeach()
file(GLOB base ${SDK}/base/source/*.cpp ${SDK}/base/thread/source/*.cpp ${SDK}/pluginterfaces/base/*.cpp)
set(hosting
    ${SDK}/public.sdk/source/common/commoniids.cpp
    ${SDK}/public.sdk/source/common/commonstringconvert.cpp
    ${SDK}/public.sdk/source/common/readfile.cpp
    ${SDK}/public.sdk/source/vst/hosting/connectionproxy.cpp
    ${SDK}/public.sdk/source/vst/hosting/eventlist.cpp
    ${SDK}/public.sdk/source/vst/hosting/hostclasses.cpp
    ${SDK}/public.sdk/source/vst/hosting/module.cpp
    ${SDK}/public.sdk/source/vst/hosting/parameterchanges.cpp
    ${SDK}/public.sdk/source/vst/hosting/pluginterfacesupport.cpp
    ${SDK}/public.sdk/source/vst/hosting/processdata.cpp
    ${SDK}/public.sdk/source/vst/vstinitiids.cpp
    ${SDK}/public.sdk/source/vst/utility/stringconvert.cpp
    ${SDK}/public.sdk/source/vst/vstpresetfile.cpp
    ${SDK}/public.sdk/source/common/threadchecker_mac.mm
    ${SDK}/public.sdk/source/vst/hosting/module_mac.mm)
list(FILTER srcs EXCLUDE REGEX "_(win32|linux)\\.cpp$")
list(REMOVE_DUPLICATES srcs)
add_executable(validator ${srcs} ${base} ${hosting})
set_source_files_properties(${SDK}/public.sdk/source/vst/hosting/module_mac.mm PROPERTIES COMPILE_FLAGS "-fobjc-arc")
target_include_directories(validator PRIVATE ${SDK})
target_compile_definitions(validator PRIVATE RELEASE=1)
target_compile_options(validator PRIVATE -Wno-deprecated-declarations)
target_link_libraries(validator PRIVATE "-framework Cocoa" "-framework CoreFoundation")
