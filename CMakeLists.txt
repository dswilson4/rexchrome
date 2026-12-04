cmake_minimum_required(VERSION 3.21)

# Pick active Xcode MacOSX.sdk before FindCEF runs (needed on macOS 26/27 SDKs).
if(APPLE AND NOT CMAKE_OSX_SYSROOT)
  execute_process(
    COMMAND xcrun --show-sdk-path
    OUTPUT_VARIABLE _XCRUN_SDK_PATH
    OUTPUT_STRIP_TRAILING_WHITESPACE
  )
  if(_XCRUN_SDK_PATH)
    set(CMAKE_OSX_SYSROOT "${_XCRUN_SDK_PATH}" CACHE PATH "macOS SDK" FORCE)
  endif()
endif()

project(rexchrome LANGUAGES C CXX OBJC OBJCXX)

set(PROJECT_ARCH "arm64" CACHE STRING "Target architecture")
set(CEF_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/third_party/cef/current" CACHE PATH "Path to extracted CEF binary distribution")
list(APPEND CMAKE_MODULE_PATH "${CEF_ROOT}/cmake")

find_package(CEF REQUIRED)

# Build official CEF C++ wrapper library.
add_subdirectory(${CEF_LIBCEF_DLL_WRAPPER_PATH} libcef_dll_wrapper)

# Static Objective-C++ CEF bridge library shared by CefPoC and RexChrome (Swift).
add_library(cef_bridge STATIC
  Sources/Chromium/CEFBridge.h
  Sources/Chromium/CEFBridge.mm
)
SET_LIBRARY_TARGET_PROPERTIES(cef_bridge)
target_include_directories(cef_bridge PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}" "${CEF_INCLUDE_PATH}")
target_compile_options(cef_bridge PRIVATE -std=c++20 -fobjc-arc -fno-exceptions -fno-rtti -Wall -Wextra -Wno-missing-field-initializers -Wno-unused-parameter)
add_dependencies(cef_bridge libcef_dll_wrapper)

# Helper macro to generate the 5 macOS CEF helper .app bundles for any host app.
function(add_cef_helper_bundles HOST_TARGET APP_NAME BUNDLE_ID_PREFIX APP_BUNDLE_PATH)
  foreach(_suffix_list ${CEF_HELPER_APP_SUFFIXES})
    string(REPLACE ":" ";" _suffix_list ${_suffix_list})
    list(GET _suffix_list 0 _name_suffix)
    list(GET _suffix_list 1 _target_suffix)
    list(GET _suffix_list 2 _plist_suffix)

    set(_helper_target "${HOST_TARGET}_helper${_target_suffix}")
    set(_helper_output_name "${APP_NAME} Helper${_name_suffix}")
    set(_helper_bundle_id "${BUNDLE_ID_PREFIX}.helper${_plist_suffix}")

    add_executable(${_helper_target} MACOSX_BUNDLE
      Sources/Chromium/CEFHelper/helper_main.cc
    )
    SET_EXECUTABLE_TARGET_PROPERTIES(${_helper_target})
    target_link_libraries(${_helper_target} libcef_dll_wrapper ${CEF_STANDARD_LIBS})
    add_dependencies(${_helper_target} libcef_dll_wrapper)

    set(_plist_out "${CMAKE_CURRENT_BINARY_DIR}/plists/${_helper_target}_Info.plist")
    set(EXECUTABLE_NAME "${_helper_output_name}")
    set(PRODUCT_NAME "${_helper_output_name}")
    set(PRODUCT_BUNDLE_IDENTIFIER "${_helper_bundle_id}")
    configure_file(
      Sources/Chromium/CEFHelper/Info.plist.in
      "${_plist_out}"
      @ONLY
    )

    set_target_properties(${_helper_target} PROPERTIES
      MACOSX_BUNDLE_INFO_PLIST "${_plist_out}"
      OUTPUT_NAME "${_helper_output_name}"
      RUNTIME_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/helpers/${HOST_TARGET}"
    )

    if(NOT "${HOST_TARGET}" STREQUAL "rexchrome_helpers_only")
      add_dependencies(${HOST_TARGET} ${_helper_target})
      add_custom_command(
        TARGET ${HOST_TARGET}
        POST_BUILD
        COMMAND ${CMAKE_COMMAND} -E copy_directory
          "${CMAKE_CURRENT_BINARY_DIR}/helpers/${HOST_TARGET}/${_helper_output_name}.app"
          "${APP_BUNDLE_PATH}/Contents/Frameworks/${_helper_output_name}.app"
        VERBATIM
      )
    endif()
  endforeach()
endfunction()

# ---------------------------------------------------------------------------
# Phase 1 Target: Standalone native AppKit + CEF Proof of Concept (CefPoC.app)
# ---------------------------------------------------------------------------
set(POC_APP_PATH "${CMAKE_CURRENT_BINARY_DIR}/CefPoC.app")

add_executable(CefPoC MACOSX_BUNDLE
  Sources/Chromium/PoC/poc_main.mm
)
SET_EXECUTABLE_TARGET_PROPERTIES(CefPoC)
target_include_directories(CefPoC PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
target_compile_options(CefPoC PRIVATE -std=c++20 -fobjc-arc -fno-exceptions -fno-rtti -Wall -Wextra -Wno-missing-field-initializers -Wno-unused-parameter)
target_link_libraries(CefPoC cef_bridge libcef_dll_wrapper ${CEF_STANDARD_LIBS})
add_dependencies(CefPoC cef_bridge libcef_dll_wrapper)

set_target_properties(CefPoC PROPERTIES
  MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/Sources/Chromium/PoC/Info.plist.in"
  OUTPUT_NAME "CefPoC"
  RUNTIME_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}"
)

COPY_MAC_FRAMEWORK(CefPoC "${CEF_BINARY_DIR_RELEASE}" "${POC_APP_PATH}")
add_cef_helper_bundles(CefPoC "CefPoC" "dev.dalewilson.rexchrome.poc" "${POC_APP_PATH}")

# Ad-hoc sign inside-out so macOS allows loading the framework + sandboxed helpers.
add_custom_command(
  TARGET CefPoC
  POST_BUILD
  COMMAND codesign --force --sign - --deep "${POC_APP_PATH}"
  VERBATIM
)

# ---------------------------------------------------------------------------
# Phase 2 Helper Bundles for RexChrome.app (Swift host links cef_bridge + libcef_dll_wrapper)
# ---------------------------------------------------------------------------
add_custom_target(rexchrome_helpers)
foreach(_suffix_list ${CEF_HELPER_APP_SUFFIXES})
  string(REPLACE ":" ";" _suffix_list ${_suffix_list})
  list(GET _suffix_list 0 _name_suffix)
  list(GET _suffix_list 1 _target_suffix)
  list(GET _suffix_list 2 _plist_suffix)

  set(_helper_target "rexchrome_helper${_target_suffix}")
  set(_helper_output_name "RexChrome Helper${_name_suffix}")
  set(_helper_bundle_id "dev.dalewilson.rexchrome.helper${_plist_suffix}")

  add_executable(${_helper_target} MACOSX_BUNDLE
    Sources/Chromium/CEFHelper/helper_main.cc
  )
  SET_EXECUTABLE_TARGET_PROPERTIES(${_helper_target})
  target_link_libraries(${_helper_target} libcef_dll_wrapper ${CEF_STANDARD_LIBS})
  add_dependencies(${_helper_target} libcef_dll_wrapper)

  set(_plist_out "${CMAKE_CURRENT_BINARY_DIR}/plists/${_helper_target}_Info.plist")
  set(EXECUTABLE_NAME "${_helper_output_name}")
  set(PRODUCT_NAME "${_helper_output_name}")
  set(PRODUCT_BUNDLE_IDENTIFIER "${_helper_bundle_id}")
  configure_file(
    Sources/Chromium/CEFHelper/Info.plist.in
    "${_plist_out}"
    @ONLY
  )

  set_target_properties(${_helper_target} PROPERTIES
    MACOSX_BUNDLE_INFO_PLIST "${_plist_out}"
    OUTPUT_NAME "${_helper_output_name}"
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/rexchrome_helpers"
  )
  add_dependencies(rexchrome_helpers ${_helper_target})
endforeach()

PRINT_CEF_CONFIG()
