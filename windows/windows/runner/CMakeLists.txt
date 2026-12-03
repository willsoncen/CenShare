cmake_minimum_required(VERSION 3.14)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or the new name will be
# preceded by "runner_".
add_executable(${BINARY_NAME} WIN32
  "flutter_window.cpp"
  "island_bridge.cpp"
  "main.cpp"
  "utils.cpp"
  "win32_window.cpp"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
  "Runner.rc"
  "runner.exe.manifest"
)

# Apply the standard set of build settings. This can be removed for applications
# that want full control over build settings.
apply_standard_settings(${BINARY_NAME})

# The runner code is all wchar_t (WNDCLASS / CreateWindow need the
# wide-char variants). UNICODE must be defined explicitly, otherwise
# the Win32 APIs resolve to the *A (ANSI) versions and the build fails
# with C2440/C2664 (const wchar_t* cannot convert to LPCSTR).
# Newer Flutter templates define this in windows/flutter/CMakeLists.txt,
# but it may be missing in projects generated from older templates,
# so define it here on the runner target to be sure it takes effect.
target_compile_definitions(${BINARY_NAME} PRIVATE "UNICODE" "_UNICODE")

# Add preprocessor definitions for the build version.
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION=\"${FLUTTER_VERSION}\"")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MAJOR=${FLUTTER_VERSION_MAJOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MINOR=${FLUTTER_VERSION_MINOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_PATCH=${FLUTTER_VERSION_PATCH}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_BUILD=${FLUTTER_VERSION_BUILD}")

# Disable Windows macros that collide with C++ standard library functions.
target_compile_definitions(${BINARY_NAME} PRIVATE "NOMINMAX")

# Add dependency libraries and include directories. All library names must be
# prefixed with the "flutter_" prefix, so the Flutter tool can find them.
target_link_libraries(${BINARY_NAME} PRIVATE flutter flutter_wrapper_app)
target_link_libraries(${BINARY_NAME} PRIVATE "dwmapi.lib")
# ole32: RegisterDragDrop / CoInitializeEx (island drag-and-drop).
# shell32: DragQueryFile (island drop file list).
target_link_libraries(${BINARY_NAME} PRIVATE "ole32.lib")
target_link_libraries(${BINARY_NAME} PRIVATE "shell32.lib")
target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")

# Run the Flutter tool portions of the build. This must be done after
# the executable is defined.
add_dependencies(${BINARY_NAME} flutter_assemble)
