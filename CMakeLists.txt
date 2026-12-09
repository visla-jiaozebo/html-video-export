cmake_minimum_required(VERSION 3.21)
project(HTMLVideo LANGUAGES C CXX OBJCXX)

set(CEF_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/.deps/cef")
list(APPEND CMAKE_MODULE_PATH "${CEF_ROOT}/cmake")
find_package(CEF REQUIRED)
add_subdirectory("${CEF_LIBCEF_DLL_WRAPPER_PATH}" libcef_dll_wrapper)

add_executable(HTMLVideo MACOSX_BUNDLE export.mm rgb_to_nv12.metal)
set_source_files_properties(rgb_to_nv12.metal PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
SET_EXECUTABLE_TARGET_PROPERTIES(HTMLVideo)
set_target_properties(HTMLVideo PROPERTIES OBJCXX_STANDARD 20 OBJCXX_STANDARD_REQUIRED YES
  MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/Info.plist"
  MACOSX_BUNDLE_GUI_IDENTIFIER "local.html-video.export")
target_compile_options(HTMLVideo PRIVATE -fobjc-arc -Wno-deprecated-declarations)
target_link_libraries(HTMLVideo PRIVATE libcef_dll_wrapper
  "-framework Cocoa" "-framework Metal" "-framework IOSurface"
  "-framework AVFoundation" "-framework CoreMedia" "-framework CoreVideo" "-framework VideoToolbox")
COPY_MAC_FRAMEWORK(HTMLVideo "${CEF_BINARY_DIR_RELEASE}" "$<TARGET_BUNDLE_DIR:HTMLVideo>")

foreach(suffix IN LISTS CEF_HELPER_APP_SUFFIXES)
  string(REPLACE ":" ";" parts "${suffix}")
  list(GET parts 0 name_suffix)
  list(GET parts 1 target_suffix)
  list(GET parts 2 id_suffix)
  set(helper "helper${target_suffix}")
  add_executable(${helper} MACOSX_BUNDLE helper.cc)
  SET_EXECUTABLE_TARGET_PROPERTIES(${helper})
  set_target_properties(${helper} PROPERTIES OUTPUT_NAME "HTMLVideo Helper${name_suffix}"
    MACOSX_BUNDLE_GUI_IDENTIFIER "local.html-video.export.helper${id_suffix}")
  target_link_libraries(${helper} PRIVATE libcef_dll_wrapper)
  add_dependencies(HTMLVideo ${helper})
  add_custom_command(TARGET HTMLVideo POST_BUILD COMMAND ${CMAKE_COMMAND} -E copy_directory
    "$<TARGET_BUNDLE_DIR:${helper}>"
    "$<TARGET_BUNDLE_DIR:HTMLVideo>/Contents/Frameworks/$<TARGET_BUNDLE_DIR_NAME:${helper}>"
    VERBATIM)
endforeach()
