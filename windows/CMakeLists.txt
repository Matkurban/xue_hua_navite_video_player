# The Flutter tooling requires that developers have a version of Visual Studio
# installed that includes CMake 3.14 or later. You should not increase this
# version, as doing so will cause the plugin to fail to compile for some
# customers of the plugin.
cmake_minimum_required(VERSION 3.14)

# Project-level configuration.
set(PROJECT_NAME "xue_hua_navite_video_player")
project(${PROJECT_NAME} LANGUAGES CXX)

# Explicitly opt in to modern CMake behaviors to avoid warnings with recent
# versions of CMake.
cmake_policy(VERSION 3.14...3.31)

# This value is used when generating builds using this plugin, so it must
# not be changed
set(PLUGIN_NAME "xue_hua_navite_video_player_plugin")

# Any new source files that you add to the plugin should be added here.
list(APPEND PLUGIN_SOURCES
  "player_api.g.cpp"
  "player_api.g.h"
  "xue_hua_navite_video_player_plugin.cpp"
  "xue_hua_navite_video_player_plugin.h"
  "player/mpv_player.cc"
  "player/mpv_player.h"
  "player/pixel_buffer_texture.cc"
  "player/pixel_buffer_texture.h"
  "cast/winrt_cast_controller.cc"
  "cast/winrt_cast_controller.h"
  "platform/brightness_controller.cc"
  "platform/brightness_controller.h"
  "platform/window_fullscreen_controller.cc"
  "platform/window_fullscreen_controller.h"
  "platform/utf8_utils.cc"
  "platform/utf8_utils.h"
  "probe/media_probe_worker.cc"
  "probe/media_probe_worker.h"
)

# Define the plugin library target. Its name must not be changed (see comment
# on PLUGIN_NAME above).
add_library(${PLUGIN_NAME} SHARED
  "include/xue_hua_navite_video_player/xue_hua_navite_video_player_plugin_c_api.h"
  "xue_hua_navite_video_player_plugin_c_api.cpp"
  ${PLUGIN_SOURCES}
)

# Apply a standard set of build settings that are configured in the
# application-level CMakeLists.txt. This can be removed for plugins that want
# full control over build settings.
apply_standard_settings(${PLUGIN_NAME})

# Treat source files as UTF-8 to avoid C4819 warnings with Chinese comments.
target_compile_options(${PLUGIN_NAME} PRIVATE /utf-8)

# Symbols are hidden by default to reduce the chance of accidental conflicts
# between plugins. This should not be removed; any symbols that should be
# exported should be explicitly exported with the FLUTTER_PLUGIN_EXPORT macro.
# Symbols are hidden by default to reduce the chance of accidental conflicts
# between plugins. This should not be removed; any symbols that should be
# exported should be explicitly exported with the FLUTTER_PLUGIN_EXPORT macro.
set_target_properties(${PLUGIN_NAME} PROPERTIES
  CXX_VISIBILITY_PRESET hidden)
target_compile_definitions(${PLUGIN_NAME} PRIVATE
  FLUTTER_PLUGIN_IMPL
  NOMINMAX
  WIN32_LEAN_AND_MEAN
  # MSVC 14.5x / VS 18 hard-errors on <experimental/coroutine> (STL1011).
  # C++/WinRT (Windows.Media.Casting) still pulls that header unless silenced.
  _SILENCE_EXPERIMENTAL_COROUTINE_DEPRECATION_WARNINGS
)

# libmpv SDK location. Expected layout:
#   ${MPV_DIR}/include/mpv/*.h
#   ${MPV_DIR}/libmpv.dll.a      (or mpv.lib)
#   ${MPV_DIR}/libmpv-2.dll      (runtime, bundled with plugin)
#
# If MPV_DIR is not provided (via -DMPV_DIR=... or the MPV_DIR environment
# variable), the plugin will automatically download and extract a pinned
# prebuilt libmpv SDK from https://github.com/shinchiro/mpv-winbuild-cmake
# into `windows/mpv-dev-<arch>` (x86_64 or aarch64) inside the plugin source
# tree (cached across builds).
#
# Upstream keeps only about the latest 30 GitHub releases, so this pin will
# 404 once that tag is pruned — bump the URL/SHA below, or download the
# archive manually and set -DMPV_DIR=<path>.
#
# You can override the source by setting:
#   -DMPV_DOWNLOAD_URL=<url to 7z archive>
#   -DMPV_DOWNLOAD_SHA256=<hex sha256>   (empty string disables the check)
#
# Flutter path-deps this plugin through `.plugin_symlinks`, so
# CMAKE_CURRENT_SOURCE_DIR is often a symlink. Resolve to the physical path
# before download/extract — libarchive refuses to extract through symlinks
# on Windows ("Cannot extract through symlink").
get_filename_component(_FCVP_PLUGIN_WINDOWS_DIR
  "${CMAKE_CURRENT_SOURCE_DIR}" REALPATH)

# Flutter passes -DFLUTTER_TARGET_PLATFORM=windows-x64|windows-arm64 and
# -A x64|ARM64. Pick the matching shinchiro mpv-dev archive.
if(FLUTTER_TARGET_PLATFORM STREQUAL "windows-arm64" OR
   CMAKE_GENERATOR_PLATFORM STREQUAL "ARM64")
  set(_FCVP_MPV_ARCH "aarch64")
elseif(FLUTTER_TARGET_PLATFORM STREQUAL "windows-x64" OR
       CMAKE_GENERATOR_PLATFORM STREQUAL "x64" OR
       CMAKE_GENERATOR_PLATFORM STREQUAL "")
  set(_FCVP_MPV_ARCH "x86_64")
else()
  message(FATAL_ERROR
    "No prebuilt libmpv SDK for FLUTTER_TARGET_PLATFORM="
    "'${FLUTTER_TARGET_PLATFORM}' / CMAKE_GENERATOR_PLATFORM="
    "'${CMAKE_GENERATOR_PLATFORM}'. Download a matching mpv-dev archive "
    "and set -DMPV_DIR=<path>.")
endif()

if(NOT DEFINED MPV_DIR)
  if(DEFINED ENV{MPV_DIR})
    set(MPV_DIR "$ENV{MPV_DIR}")
  else()
    set(MPV_DIR "${_FCVP_PLUGIN_WINDOWS_DIR}/mpv-dev-${_FCVP_MPV_ARCH}")
  endif()
endif()
set(MPV_DIR "${MPV_DIR}" CACHE PATH "Path to the libmpv SDK")

# Pinned shinchiro/mpv-winbuild-cmake latest (20261021). Asset names include
# the date and git hash, so there is no stable latest/download/ URL.
# Upstream keeps ~30 releases; bump URL/SHA when this tag 404s.
if(_FCVP_MPV_ARCH STREQUAL "aarch64")
  set(_FCVP_MPV_DEFAULT_URL
    "https://github.com/shinchiro/mpv-winbuild-cmake/releases/download/20261021/mpv-dev-aarch64-20261021-git-e471496c56.7z")
  set(_FCVP_MPV_DEFAULT_SHA256
    "015f133399b3525021b6d937cf54ace2761d4f70224d5e62f5df24191b28f398")
else()
  set(_FCVP_MPV_DEFAULT_URL
    "https://github.com/shinchiro/mpv-winbuild-cmake/releases/download/20261021/mpv-dev-x86_64-20261021-git-e471496c56.7z")
  set(_FCVP_MPV_DEFAULT_SHA256
    "efc719eff3dc5954b4a5efc800632808bcec01cc9034940dd14e5eb7fe9ea633")
endif()
# Do not persist defaults in CACHE — a failed first configure would otherwise
# lock the old URL after the pin is bumped. Honor -D / cache only when set.
if(NOT MPV_DOWNLOAD_URL)
  set(MPV_DOWNLOAD_URL "${_FCVP_MPV_DEFAULT_URL}")
endif()
if(NOT DEFINED MPV_DOWNLOAD_SHA256 AND
   MPV_DOWNLOAD_URL STREQUAL _FCVP_MPV_DEFAULT_URL)
  set(MPV_DOWNLOAD_SHA256 "${_FCVP_MPV_DEFAULT_SHA256}")
endif()

if(NOT EXISTS "${MPV_DIR}/include/mpv/client.h")
  if(NOT MPV_DOWNLOAD_URL)
    message(FATAL_ERROR
      "libmpv SDK not found at ${MPV_DIR} and MPV_DOWNLOAD_URL is empty. "
      "Set -DMPV_DIR=<path to mpv-dev SDK> or -DMPV_DOWNLOAD_URL=<archive url>.")
  endif()

  get_filename_component(_FCVP_ARCHIVE_NAME "${MPV_DOWNLOAD_URL}" NAME)
  set(_FCVP_ARCHIVE_PATH "${_FCVP_PLUGIN_WINDOWS_DIR}/${_FCVP_ARCHIVE_NAME}")

  if(NOT EXISTS "${_FCVP_ARCHIVE_PATH}")
    message(STATUS "libmpv SDK not found at ${MPV_DIR}")
    message(STATUS "Downloading libmpv SDK from ${MPV_DOWNLOAD_URL}")
    set(_FCVP_DL_ARGS
      "${MPV_DOWNLOAD_URL}"
      "${_FCVP_ARCHIVE_PATH}"
      SHOW_PROGRESS
      TLS_VERIFY ON
      STATUS _FCVP_DL_STATUS)
    if(MPV_DOWNLOAD_SHA256)
      list(APPEND _FCVP_DL_ARGS EXPECTED_HASH "SHA256=${MPV_DOWNLOAD_SHA256}")
    endif()
    file(DOWNLOAD ${_FCVP_DL_ARGS})
    list(GET _FCVP_DL_STATUS 0 _FCVP_DL_CODE)
    if(NOT _FCVP_DL_CODE EQUAL 0)
      list(GET _FCVP_DL_STATUS 1 _FCVP_DL_MSG)
      file(REMOVE "${_FCVP_ARCHIVE_PATH}")
      message(FATAL_ERROR
        "Failed to download libmpv SDK from ${MPV_DOWNLOAD_URL}: ${_FCVP_DL_MSG}. "
        "Download it manually and set -DMPV_DIR=<path>.")
    endif()
  endif()

  file(MAKE_DIRECTORY "${MPV_DIR}")
  message(STATUS "Extracting libmpv SDK into ${MPV_DIR}")
  execute_process(
    COMMAND "${CMAKE_COMMAND}" -E tar xf "${_FCVP_ARCHIVE_PATH}"
    WORKING_DIRECTORY "${MPV_DIR}"
    RESULT_VARIABLE _FCVP_TAR_RC
  )
  if(NOT _FCVP_TAR_RC EQUAL 0)
    message(FATAL_ERROR
      "Failed to extract libmpv archive '${_FCVP_ARCHIVE_PATH}' (rc=${_FCVP_TAR_RC}). "
      "CMake's built-in tar supports 7z via libarchive; if this fails on your "
      "system, extract the archive manually into ${MPV_DIR}.")
  endif()
  # Keep the archive around so re-configuring doesn't re-download.
endif()

if(NOT EXISTS "${MPV_DIR}/include/mpv/client.h")
  message(FATAL_ERROR
    "libmpv headers still not found under ${MPV_DIR}/include/mpv. "
    "Either the archive layout is unexpected or the extraction failed. "
    "Point -DMPV_DIR=<path> at a directory containing include/mpv/*.h.")
endif()

find_library(MPV_LIBRARY
  NAMES mpv libmpv libmpv.dll
  PATHS "${MPV_DIR}" "${MPV_DIR}/lib"
  NO_DEFAULT_PATH
)
if(NOT MPV_LIBRARY)
  message(FATAL_ERROR
    "libmpv import library (libmpv.dll.a / mpv.lib) not found under ${MPV_DIR}. "
    "If you manually extracted the archive, make sure libmpv.dll.a or mpv.lib "
    "lives at the root of MPV_DIR.")
endif()

find_file(MPV_RUNTIME_DLL
  NAMES libmpv-2.dll mpv-2.dll libmpv-1.dll mpv-1.dll
  PATHS "${MPV_DIR}" "${MPV_DIR}/bin"
  NO_DEFAULT_PATH
)

# Source include directories and library dependencies. Add any plugin-specific
# dependencies here.
target_include_directories(${PLUGIN_NAME} INTERFACE
  "${CMAKE_CURRENT_SOURCE_DIR}/include")
target_include_directories(${PLUGIN_NAME} PRIVATE
  "${CMAKE_CURRENT_SOURCE_DIR}"
  "${MPV_DIR}/include")
target_link_libraries(${PLUGIN_NAME} PRIVATE flutter flutter_wrapper_plugin
  "${MPV_LIBRARY}" dxva2 windowsapp)

# List of absolute paths to libraries that should be bundled with the plugin.
# This list could contain prebuilt libraries, or libraries created by an
# external build triggered from this build file.
if(MPV_RUNTIME_DLL)
  set(xue_hua_navite_video_player_bundled_libraries
    "${MPV_RUNTIME_DLL}"
    PARENT_SCOPE
  )
else()
  set(xue_hua_navite_video_player_bundled_libraries
    ""
    PARENT_SCOPE
  )
endif()

# === Tests ===
# These unit tests can be run from a terminal after building the example, or
# from Visual Studio after opening the generated solution file.

# Only enable test builds when building the example (which sets this variable)
# so that plugin clients aren't building the tests.
if (${include_${PROJECT_NAME}_tests})
set(TEST_RUNNER "${PROJECT_NAME}_test")
enable_testing()

# Add the Google Test dependency.
include(FetchContent)
if(CMAKE_VERSION VERSION_GREATER_EQUAL "3.24")
  cmake_policy(SET CMP0135 NEW)
endif()
FetchContent_Declare(
  googletest
  URL https://github.com/google/googletest/archive/refs/tags/v1.15.2.zip
  DOWNLOAD_EXTRACT_TIMESTAMP TRUE
)
# Prevent overriding the parent project's compiler/linker settings
set(gtest_force_shared_crt ON CACHE BOOL "" FORCE)
# Disable install commands for gtest so it doesn't end up in the bundle.
set(INSTALL_GTEST OFF CACHE BOOL "Disable installation of googletest" FORCE)
set(CMAKE_POLICY_VERSION_MINIMUM 3.5 CACHE STRING "" FORCE)
FetchContent_MakeAvailable(googletest)
unset(CMAKE_POLICY_VERSION_MINIMUM CACHE)

# The plugin's C API is not very useful for unit testing, so build the sources
# directly into the test binary rather than using the DLL.
add_executable(${TEST_RUNNER}
  test/xue_hua_navite_video_player_plugin_test.cpp
  ${PLUGIN_SOURCES}
)
apply_standard_settings(${TEST_RUNNER})
target_compile_options(${TEST_RUNNER} PRIVATE /utf-8)
target_compile_definitions(${TEST_RUNNER} PRIVATE
  NOMINMAX
  WIN32_LEAN_AND_MEAN
  # MSVC 14.5x / VS 18 hard-errors on <experimental/coroutine> (STL1011).
  # C++/WinRT (Windows.Media.Casting) still pulls that header unless silenced.
  _SILENCE_EXPERIMENTAL_COROUTINE_DEPRECATION_WARNINGS
)
target_include_directories(${TEST_RUNNER} PRIVATE
  "${CMAKE_CURRENT_SOURCE_DIR}"
  "${MPV_DIR}/include")
target_link_libraries(${TEST_RUNNER} PRIVATE flutter_wrapper_plugin
  "${MPV_LIBRARY}" dxva2 windowsapp)
target_link_libraries(${TEST_RUNNER} PRIVATE gtest_main gmock)
# flutter_wrapper_plugin has link dependencies on the Flutter DLL.
add_custom_command(TARGET ${TEST_RUNNER} POST_BUILD
  COMMAND ${CMAKE_COMMAND} -E copy_if_different
  "${FLUTTER_LIBRARY}" $<TARGET_FILE_DIR:${TEST_RUNNER}>
)
# The test binary links libmpv; ensure the runtime DLL sits next to the exe so
# that gtest_discover_tests can launch it during the build.
if(MPV_RUNTIME_DLL)
  add_custom_command(TARGET ${TEST_RUNNER} POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
    "${MPV_RUNTIME_DLL}" $<TARGET_FILE_DIR:${TEST_RUNNER}>
  )
endif()

# Enable automatic test discovery. Use PRE_TEST so the test executable is only
# launched at `ctest` time, not during the build; this avoids build failures
# when the DLL search path is not yet fully populated.
include(GoogleTest)
gtest_discover_tests(${TEST_RUNNER} DISCOVERY_MODE PRE_TEST)
endif()
