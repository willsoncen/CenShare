#include "flutter_window.h"

#include <optional>

#include "flutter/generated_plugin_registrant.h"
#include "utils.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  LogNative(L"FlutterWindow::OnCreate enter");
  if (!Win32Window::OnCreate()) {
    LogNative(L"Win32Window::OnCreate FAILED");
    return false;
  }
  LogNative(L"Win32Window::OnCreate ok");

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary
  // surface creation / destruction in the startup path.
  LogNative(L"Creating FlutterViewController");
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() ||
      !flutter_controller_->view()) {
    LogNative(L"FlutterViewController engine/view NULL -> fail");
    return false;
  }
  LogNative(L"FlutterViewController ok");
  RegisterPlugins(flutter_controller_->engine());
  // Native island bridge (drag-and-drop + pill window). Register the drop
  // target on Flutter's child HWND because it covers the entire client area.
  HWND flutter_hwnd = flutter_controller_->view()->GetNativeWindow();
  island_ = std::make_unique<IslandBridge>(
      GetHandle(), flutter_hwnd, flutter_controller_->engine()->messenger());
  SetChildContent(flutter_hwnd);

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  island_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      if (flutter_controller_ && flutter_controller_->engine()) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
    case WM_TIMER:
      if (island_) {
        island_->OnTimer(wparam);
      }
      break;
  }

  if (message == WM_DESTROY) {
    // Revoke the OLE drop target while the window still exists.
    island_.reset();
  }
  LRESULT result =
      Win32Window::MessageHandler(hwnd, message, wparam, lparam);
  if (message == WM_DPICHANGED && island_) {
    // The system suggested a new rect; re-apply the island geometry
    // (edge position + pill shape) on top of it.
    island_->ReapplyMode();
  }
  return result;
}
