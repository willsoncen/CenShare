#include "flutter_window.h"

#include <optional>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"
#include "utils.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

void FlutterWindow::AddTrayIcon() {
  if (tray_added_ || !GetHandle()) {
    return;
  }
  ZeroMemory(&tray_icon_, sizeof(tray_icon_));
  tray_icon_.cbSize = sizeof(NOTIFYICONDATAW);
  tray_icon_.hWnd = GetHandle();
  tray_icon_.uID = kTrayIconId;
  tray_icon_.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
  tray_icon_.uCallbackMessage = kTrayCallbackMsg;
  HICON icon = LoadIconW(GetModuleHandleW(nullptr),
                         MAKEINTRESOURCEW(IDI_APP_ICON));
  if (!icon) {
    icon = LoadIconW(nullptr, IDI_APPLICATION);
  }
  tray_icon_.hIcon = icon;
  wcscpy_s(tray_icon_.szTip, L"CenShare");
  if (Shell_NotifyIconW(NIM_ADD, &tray_icon_)) {
    tray_added_ = true;
  }
}

void FlutterWindow::RemoveTrayIcon() {
  if (!tray_added_) {
    return;
  }
  Shell_NotifyIconW(NIM_DELETE, &tray_icon_);
  tray_added_ = false;
}

void FlutterWindow::RestoreFromTray() {
  HWND hwnd = GetHandle();
  if (!hwnd) {
    return;
  }
  ShowWindow(hwnd, SW_SHOW);
  if (IsIconic(hwnd)) {
    ShowWindow(hwnd, SW_RESTORE);
  }
  if (island_) {
    island_->ReapplyMode();
  }
  SetForegroundWindow(hwnd);
}

void FlutterWindow::ShowTrayMenu() {
  HWND hwnd = GetHandle();
  if (!hwnd) {
    return;
  }
  HMENU menu = CreatePopupMenu();
  if (!menu) {
    return;
  }
  AppendMenuW(menu, MF_STRING, kTrayCmdShow, L"\u663E\u793A\u7A97\u53E3");
  AppendMenuW(menu, MF_STRING, kTrayCmdOpenFull,
              L"\u6253\u5F00\u5B8C\u6574\u4E3B\u754C\u9762");
  AppendMenuW(menu, MF_STRING, kTrayCmdToggleIsland,
              L"\u5207\u6362\u7075\u52A8\u5C9B");
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, kTrayCmdExit, L"\u9000\u51FA CenShare");

  POINT pt{};
  GetCursorPos(&pt);
  // Required by Win32 so clicking outside dismisses the tray popup menu.
  SetForegroundWindow(hwnd);
  TrackPopupMenu(menu, TPM_RIGHTBUTTON | TPM_BOTTOMALIGN | TPM_LEFTALIGN, pt.x,
                 pt.y, 0, hwnd, nullptr);
  PostMessageW(hwnd, WM_NULL, 0, 0);
  DestroyMenu(menu);
}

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

  taskbar_created_msg_ = RegisterWindowMessageW(L"TaskbarCreated");
  AddTrayIcon();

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
  RemoveTrayIcon();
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
  if (message == WM_CLOSE && !force_quit_) {
    // Clicking the window close button hides to the system tray instead of
    // terminating; user exits from the taskbar tray icon context menu.
    ShowWindow(hwnd, SW_HIDE);
    return 0;
  }

  if (message == kAppMsgRestore) {
    RestoreFromTray();
    return 0;
  }

  if (message == kAppMsgExit) {
    force_quit_ = true;
    RemoveTrayIcon();
    DestroyWindow(hwnd);
    return 0;
  }

  if (message == kTrayCallbackMsg) {
    const UINT evt = LOWORD(lparam);
    if (evt == WM_LBUTTONUP || evt == WM_LBUTTONDBLCLK) {
      RestoreFromTray();
      return 0;
    }
    if (evt == WM_RBUTTONUP || evt == WM_CONTEXTMENU) {
      ShowTrayMenu();
      return 0;
    }
    return 0;
  }

  if (message == WM_COMMAND) {
    const UINT cmd = LOWORD(wparam);
    if (cmd == kTrayCmdShow) {
      RestoreFromTray();
      return 0;
    }
    if (cmd == kTrayCmdOpenFull) {
      RestoreFromTray();
      if (island_) {
        island_->NotifyTrayAction("onTrayOpenFull");
      }
      return 0;
    }
    if (cmd == kTrayCmdToggleIsland) {
      if (island_) {
        island_->NotifyTrayAction("onTrayToggleIsland");
      }
      return 0;
    }
    if (cmd == kTrayCmdExit) {
      force_quit_ = true;
      RemoveTrayIcon();
      DestroyWindow(hwnd);
      return 0;
    }
  }

  if (taskbar_created_msg_ != 0 && message == taskbar_created_msg_) {
    tray_added_ = false;
    AddTrayIcon();
    return 0;
  }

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
    RemoveTrayIcon();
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
