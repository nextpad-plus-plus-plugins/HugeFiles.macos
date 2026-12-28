cmake_minimum_required(VERSION 3.20)
project(HugeFiles VERSION 1.0.0 LANGUAGES CXX OBJCXX)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD 17)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0")
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64")

set(NPP_MACOS_DIR "${CMAKE_SOURCE_DIR}/../../notepad-plus-plus-macos")
set(SCINTILLA_INCLUDE "${NPP_MACOS_DIR}/scintilla/include")
set(NPP_PLUGIN_INCLUDE "${NPP_MACOS_DIR}/src")

add_library(HugeFiles SHARED
    src/PluginEntry.mm
    src/HfPanel.mm
    src/HfDialogs.mm
    src/HfChunker.cpp
    src/HfFindReplace.cpp
    src/HfSettings.cpp
)
target_include_directories(HugeFiles PRIVATE
    ${NPP_PLUGIN_INCLUDE}
    ${SCINTILLA_INCLUDE}
    src)
target_link_libraries(HugeFiles PRIVATE "-framework Cocoa")
target_compile_options(HugeFiles PRIVATE $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>)
set_target_properties(HugeFiles PROPERTIES PREFIX "" SUFFIX ".dylib")
# Stamp version into the dylib Mach-O current_version (Plugins Admin reads it).
target_link_options(HugeFiles PRIVATE "-Wl,-current_version,${PROJECT_VERSION}")
set(PLUGIN_INSTALL_DIR "$ENV{HOME}/Library/Application Support/Nextpad++/plugins/HugeFiles")
install(TARGETS HugeFiles DESTINATION "${PLUGIN_INSTALL_DIR}")

# Engine unit tests (host-arch only, not part of the plugin)
add_executable(hf_test EXCLUDE_FROM_ALL
    test/hf_test.cpp
    src/HfChunker.cpp
    src/HfFindReplace.cpp
    src/HfSettings.cpp)
target_include_directories(hf_test PRIVATE src)

# In-app probe (built on demand, installed only by the orchestrator)
add_library(HfProbe SHARED EXCLUDE_FROM_ALL probe/HfProbe.mm)
target_include_directories(HfProbe PRIVATE ${NPP_PLUGIN_INCLUDE} ${SCINTILLA_INCLUDE} src)
target_link_libraries(HfProbe PRIVATE "-framework Cocoa")
target_compile_options(HfProbe PRIVATE $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>)
set_target_properties(HfProbe PROPERTIES PREFIX "" SUFFIX ".dylib")
