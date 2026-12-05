# 3DAW plugin-host shim: libtdaw_pluginhost.dylib (C ABI) over JUCE headless hosting.
# SPDX-License-Identifier: AGPL-3.0-or-later
cmake_minimum_required(VERSION 3.22)
project(tdaw_pluginhost LANGUAGES C CXX OBJC OBJCXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_OSX_DEPLOYMENT_TARGET "12.0" CACHE STRING "")
set(CMAKE_OSX_ARCHITECTURES "arm64" CACHE STRING "")
option(TDAW_WITH_EDITOR "Link JUCE GUI modules for plugin editor embedding" OFF)

add_subdirectory(${CMAKE_CURRENT_SOURCE_DIR}/../vendor/JUCE ${CMAKE_BINARY_DIR}/JUCE EXCLUDE_FROM_ALL)

add_library(tdaw_pluginhost SHARED tdaw_pluginhost.cpp)
# export only the tdaw_* C ABI (VST3 SDK helpers would otherwise leak into the symbol table)
target_link_options(tdaw_pluginhost PRIVATE "LINKER:-exported_symbol,_tdaw_*")
set_target_properties(tdaw_pluginhost PROPERTIES
    CXX_VISIBILITY_PRESET hidden
    VISIBILITY_INLINES_HIDDEN ON)

target_compile_definitions(tdaw_pluginhost PRIVATE
    JUCE_PLUGINHOST_VST3=1
    JUCE_PLUGINHOST_AU=1
    JUCE_PLUGINHOST_VST=0
    JUCE_PLUGINHOST_LV2=0
    JUCE_PLUGINHOST_LADSPA=0
    JUCE_PLUGINHOST_ARA=0
    JUCE_USE_CURL=0
    JUCE_WEB_BROWSER=0
    JUCE_DISPLAY_SPLASH_SCREEN=0
    JUCE_MODAL_LOOPS_PERMITTED=1
    JUCE_STANDALONE_APPLICATION=0
    TDAW_WITH_EDITOR=$<BOOL:${TDAW_WITH_EDITOR}>)

if(TDAW_WITH_EDITOR)
    target_link_libraries(tdaw_pluginhost PRIVATE juce::juce_audio_processors juce::juce_recommended_config_flags
                                                  "-framework CoreAudioKit")   # AUGenericView for UI-less AUs
else()
    target_link_libraries(tdaw_pluginhost PRIVATE juce::juce_audio_processors_headless juce::juce_recommended_config_flags)
endif()
