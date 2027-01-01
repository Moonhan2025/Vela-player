cmake_minimum_required(VERSION 3.14)
project(runner LANGUAGES CXX)

add_executable(${BINARY_NAME} WIN32
  "drop_target.cpp"
  "flutter_window.cpp"
  "main.cpp"
  "playback_transport.cpp"
  "playback_worker.cpp"
  "utils.cpp"
  "video_host_window.cpp"
  "vulkan_probe.cpp"
  "webview_sniffer_host.cpp"
  "webview_sniffer_session.cpp"
  "win32_window.cpp"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
  "Runner.rc"
  "runner.exe.manifest"
)

apply_standard_settings(${BINARY_NAME})

target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION=\"${FLUTTER_VERSION}\"")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MAJOR=${FLUTTER_VERSION_MAJOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MINOR=${FLUTTER_VERSION_MINOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_PATCH=${FLUTTER_VERSION_PATCH}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_BUILD=${FLUTTER_VERSION_BUILD}")

target_compile_definitions(${BINARY_NAME} PRIVATE "NOMINMAX")

target_link_libraries(${BINARY_NAME} PRIVATE flutter flutter_wrapper_app)
target_link_libraries(${BINARY_NAME} PRIVATE "advapi32.lib" "dwmapi.lib" "ole32.lib" "shell32.lib")
target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")

# Microsoft.Web.WebView2 static SDK from the user's NuGet cache. No SDK
# binaries are copied into the repository or shipped as extra runtime DLLs.
set(VELA_WEBVIEW2_VERSION "1.0.4402.50")
if(DEFINED ENV{VELA_WEBVIEW2_SDK_DIR} AND NOT "$ENV{VELA_WEBVIEW2_SDK_DIR}" STREQUAL "")
  file(TO_CMAKE_PATH "$ENV{VELA_WEBVIEW2_SDK_DIR}" _vela_webview2_root)
  list(APPEND _vela_webview2_candidates "${_vela_webview2_root}")
endif()
if(DEFINED ENV{NUGET_PACKAGES} AND NOT "$ENV{NUGET_PACKAGES}" STREQUAL "")
  file(TO_CMAKE_PATH "$ENV{NUGET_PACKAGES}" _vela_nuget_packages)
  list(APPEND _vela_webview2_candidates
    "${_vela_nuget_packages}/microsoft.web.webview2/${VELA_WEBVIEW2_VERSION}")
endif()
if(DEFINED ENV{USERPROFILE} AND NOT "$ENV{USERPROFILE}" STREQUAL "")
  file(TO_CMAKE_PATH "$ENV{USERPROFILE}" _vela_userprofile)
  list(APPEND _vela_webview2_candidates
    "${_vela_userprofile}/.nuget/packages/microsoft.web.webview2/${VELA_WEBVIEW2_VERSION}")
  file(GLOB _vela_webview2_glob
    "${_vela_userprofile}/.nuget/packages/microsoft.web.webview2/*")
  list(SORT _vela_webview2_glob)
  list(REVERSE _vela_webview2_glob)
  list(APPEND _vela_webview2_candidates ${_vela_webview2_glob})
endif()
set(VELA_WEBVIEW2_ROOT "")
foreach(_vela_candidate ${_vela_webview2_candidates})
  if(EXISTS "${_vela_candidate}/build/native/include/WebView2.h"
     AND EXISTS "${_vela_candidate}/build/native/x64/WebView2LoaderStatic.lib")
    set(VELA_WEBVIEW2_ROOT "${_vela_candidate}")
    break()
  endif()
endforeach()
if(NOT VELA_WEBVIEW2_ROOT)
  message(FATAL_ERROR
    "Microsoft.Web.WebView2 SDK ${VELA_WEBVIEW2_VERSION} not found. "
    "Install it into the local NuGet cache or set VELA_WEBVIEW2_SDK_DIR.")
endif()
message(STATUS "Using WebView2 SDK: ${VELA_WEBVIEW2_ROOT}")
target_include_directories(${BINARY_NAME} PRIVATE
  "${VELA_WEBVIEW2_ROOT}/build/native/include")
target_link_libraries(${BINARY_NAME} PRIVATE
  "${VELA_WEBVIEW2_ROOT}/build/native/x64/WebView2LoaderStatic.lib"
  "shlwapi.lib" "version.lib")

add_dependencies(${BINARY_NAME} flutter_assemble)
