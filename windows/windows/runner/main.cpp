#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <ole2.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t* command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create one
  // when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Single-instance guard: if CenShare is already running (e.g. hidden in the
  // system tray), restore its window instead of starting a second instance that
  // would collide on port 53317.
  HANDLE single_mutex =
      ::CreateMutexW(nullptr, TRUE, L"Local\\CenShareSingleInstance");
  if (single_mutex != nullptr && ::GetLastError() == ERROR_ALREADY_EXISTS) {
    HWND existing = ::FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", L"CenShare");
    if (existing != nullptr) {
      ::PostMessageW(existing, kAppMsgRestore, 0, 0);
    }
    ::CloseHandle(single_mutex);
    return EXIT_SUCCESS;
  }

  // Initialize OLE (includes STA COM + OLE drag-and-drop / clipboard).
  // RegisterDragDrop fails without OleInitialize.
  ::OleInitialize(nullptr);
  LogNative(L"wWinMain enter, OLE init ok");

  int exit_code = EXIT_SUCCESS;
  {
    flutter::DartProject project(L"data");
    LogNative(L"DartProject created");

    std::vector<std::string> command_line_arguments =
        GetCommandLineArguments();

    project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

    FlutterWindow window(project);
    // Start as a small pill at the top-center edge: Dart switches to the
    // saved island position (or the full window) on the first frame, so
    // the user never sees a big empty window flash.
    RECT work_area{};
    SystemParametersInfo(SPI_GETWORKAREA, 0, &work_area, 0);
    constexpr unsigned int island_width = 260;
    constexpr unsigned int island_height = 52;
    const int raw_x = work_area.left +
                      (work_area.right - work_area.left -
                       static_cast<int>(island_width)) /
                          2;
    const int origin_x = raw_x < work_area.left ? work_area.left : raw_x;
    const int origin_y = work_area.top < 0 ? 0 : work_area.top;
    Win32Window::Point origin(static_cast<unsigned int>(origin_x),
                              static_cast<unsigned int>(origin_y));
    Win32Window::Size size(island_width, island_height);
    if (!window.Create(L"CenShare", origin, size)) {
      LogNative(L"window.Create FAILED");
      exit_code = EXIT_FAILURE;
    } else {
      LogNative(L"window.Create ok, entering message loop");
      window.SetQuitOnClose(true);

      ::MSG msg;
      while (::GetMessage(&msg, nullptr, 0, 0)) {
        ::TranslateMessage(&msg);
        ::DispatchMessage(&msg);
      }
    }
  }

  ::OleUninitialize();
  if (single_mutex != nullptr) {
    ::CloseHandle(single_mutex);
  }
  return exit_code;
}
