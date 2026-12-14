#include "win32_window.h"

#include <dwmapi.h>
#include <flutter_windows.h>

#include "resource.h"

namespace {

constexpr const wchar_t kWindowClassName[] = L"FLUTTER_RUNNER_WIN32_WINDOW";

// The number of Win32Window objects that currently exist.
static int g_active_window_count = 0;

// NOTE: newer Windows SDKs already declare a global function named
// EnableNonClientDpiScaling in winuser.h, so a local using-alias with
// the same name triggers C2872 (ambiguous symbol). Renamed to avoid
// colliding with the SDK declaration.
using EnableNonClientDpiScalingFn = BOOL __stdcall(HWND);
int Scale(int source, double scale_factor) {
  return static_cast<int>(source * scale_factor);
}

void CenterRect(HWND window, RECT* rect) {
  RECT screen_rect;
  SystemParametersInfo(SPI_GETWORKAREA, 0, &screen_rect, 0);
  int x = (screen_rect.right - screen_rect.left - rect->right + rect->left) / 2 +
          screen_rect.left;
  int y = (screen_rect.bottom - screen_rect.top - rect->bottom + rect->top) / 2 +
          screen_rect.top;
  OffsetRect(rect, x - rect->left, y - rect->top);
}

}  // namespace

Win32Window::Win32Window() {
  if (g_active_window_count == 0) {
    WNDCLASS window_class{};
    window_class.style = CS_HREDRAW | CS_VREDRAW;
    window_class.lpfnWndProc = &Win32Window::WndProc;
    window_class.hInstance = GetModuleHandle(nullptr);
    window_class.hIcon =
        LoadIcon(window_class.hInstance, MAKEINTRESOURCE(IDI_APP_ICON));
    window_class.hCursor = LoadCursor(nullptr, IDC_ARROW);
    window_class.lpszClassName = kWindowClassName;
    // Register the window class for the app.
    RegisterClass(&window_class);
  }
  ++g_active_window_count;
}

Win32Window::~Win32Window() {
  --g_active_window_count;
  Destroy();
}

bool Win32Window::Create(const std::wstring& title, const Point& origin,
                         const Size& size) {
  Destroy();

  const wchar_t* window_class_name = kWindowClassName;

  // The size here must match the window dimensions to avoid unnecessary
  // surface creation / destruction in the startup path.
  HWND window = CreateWindow(window_class_name, title.c_str(),
                             WS_OVERLAPPEDWINDOW, origin.x, origin.y,
                             size.width, size.height, nullptr, nullptr,
                             GetModuleHandle(nullptr), this);

  if (!window) {
    return false;
  }

  UpdateWindow(window);

  return OnCreate();
}

bool Win32Window::OnCreate() {
  return true;
}

void Win32Window::OnDestroy() {}

void Win32Window::Show() {
  ShowWindow(window_handle_, SW_SHOWNORMAL);
}

void Win32Window::Destroy() {
  OnDestroy();

  if (window_handle_) {
    DestroyWindow(window_handle_);
    window_handle_ = nullptr;
  }
  if (child_content_) {
    child_content_ = nullptr;
  }
}

void Win32Window::SetChildContent(HWND content) {
  child_content_ = content;
  SetParent(content, window_handle_);
  RECT frame = GetClientArea();
  MoveWindow(content, frame.left, frame.top, frame.right - frame.left,
             frame.bottom - frame.top, true);
  SetFocus(child_content_);
}

RECT Win32Window::GetClientArea() {
  RECT frame{};
  GetClientRect(window_handle_, &frame);
  return frame;
}

LRESULT Win32Window::MessageHandler(HWND hwnd, UINT const message,
                                    WPARAM const wparam,
                                    LPARAM const lparam) noexcept {
  switch (message) {
    case WM_DESTROY:
      window_handle_ = nullptr;
      Destroy();
      if (quit_on_close_) {
        PostQuitMessage(0);
      }
      return 0;

    case WM_DPICHANGED: {
      auto newRectSize = reinterpret_cast<RECT*>(lparam);
      LONG newWidth = newRectSize->right - newRectSize->left;
      LONG newHeight = newRectSize->bottom - newRectSize->top;

      SetWindowPos(hwnd, nullptr, newRectSize->left, newRectSize->top,
                   newWidth, newHeight, SWP_NOZORDER | SWP_NOACTIVATE);

      return 0;
    }
    case WM_SIZE: {
      RECT rect = GetClientArea();
      if (child_content_ != nullptr) {
        // Size and position the child content.
        MoveWindow(child_content_, rect.left, rect.top, rect.right - rect.left,
                   rect.bottom - rect.top, TRUE);
      }
      return 0;
    }

    case WM_ACTIVATE:
      if (LOWORD(wparam) != WA_INACTIVE && child_content_ != nullptr) {
        SetFocus(child_content_);
      }
      return 0;
  }

  return DefWindowProc(hwnd, message, wparam, lparam);
}

LRESULT CALLBACK Win32Window::WndProc(HWND const window, UINT const message,
                                      WPARAM const wparam,
                                      LPARAM const lparam) noexcept {
  if (message == WM_NCCREATE) {
    auto window_struct = reinterpret_cast<CREATESTRUCT*>(lparam);
    SetWindowLongPtr(window, GWLP_USERDATA,
                     reinterpret_cast<LONG_PTR>(window_struct->lpCreateParams));

    auto that = static_cast<Win32Window*>(window_struct->lpCreateParams);
    EnableNonClientDpiScalingFn* enable_non_client_dpi_scaling =
        reinterpret_cast<EnableNonClientDpiScalingFn*>(
            GetProcAddress(GetModuleHandle(TEXT("User32.dll")),
                           "EnableNonClientDpiScaling"));
    if (enable_non_client_dpi_scaling != nullptr) {
      enable_non_client_dpi_scaling(window);
    }
    that->window_handle_ = window;
  } else if (Win32Window* that = GetWindowLongPtr(window, GWLP_USERDATA)
                                      ? reinterpret_cast<Win32Window*>(
                                            GetWindowLongPtr(window, GWLP_USERDATA))
                                      : nullptr) {
    return that->MessageHandler(window, message, wparam, lparam);
  }

  return DefWindowProc(window, message, wparam, lparam);
}
