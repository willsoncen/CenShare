#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <shellapi.h>

#include <memory>

#include "island_bridge.h"
#include "win32_window.h"

// A window that does nothing but host a Flutter view, with native system tray
// support so closing the window hides to the taskbar notification area.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  static constexpr UINT kTrayCallbackMsg = WM_APP + 1;
  static constexpr UINT kTrayIconId = 1;
  static constexpr UINT kTrayCmdShow = 1001;
  static constexpr UINT kTrayCmdOpenFull = 1002;
  static constexpr UINT kTrayCmdToggleIsland = 1003;
  static constexpr UINT kTrayCmdExit = 1004;

  void AddTrayIcon();
  void RemoveTrayIcon();
  void ShowTrayMenu();
  void RestoreFromTray();

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Native island bridge: drag-and-drop + pill window control.
  // Created in OnCreate (engine exists there), torn down on WM_DESTROY
  // (RevokeDragDrop must run while the window still exists).
  std::unique_ptr<IslandBridge> island_;

  NOTIFYICONDATAW tray_icon_{};
  bool tray_added_ = false;
  bool force_quit_ = false;
  UINT taskbar_created_msg_ = 0;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
