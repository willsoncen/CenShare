#include "island_bridge.h"

#include <algorithm>

#include "utils.h"

// ---------- IslandDropTarget ----------

HRESULT STDMETHODCALLTYPE IslandDropTarget::QueryInterface(
    REFIID riid, void** ppv_object) {
  if (riid == IID_IUnknown || riid == IID_IDropTarget) {
    *ppv_object = static_cast<IDropTarget*>(this);
    AddRef();
    return S_OK;
  }
  *ppv_object = nullptr;
  return E_NOINTERFACE;
}

ULONG STDMETHODCALLTYPE IslandDropTarget::AddRef() {
  return ++ref_count_;
}

ULONG STDMETHODCALLTYPE IslandDropTarget::Release() {
  const ULONG count = --ref_count_;
  if (count == 0) {
    delete this;
  }
  return count;
}

bool IslandDropTarget::HasFiles(IDataObject* data) {
  if (data == nullptr) {
    return false;
  }
  FORMATETC fmt{};
  fmt.cfFormat = CF_HDROP;
  fmt.ptd = nullptr;
  fmt.dwAspect = DVASPECT_CONTENT;
  fmt.lindex = -1;
  fmt.tymed = TYMED_HGLOBAL;
  return data->QueryGetData(&fmt) == S_OK;
}

std::vector<std::string> IslandDropTarget::ExtractPaths(IDataObject* data) {
  std::vector<std::string> paths;
  if (data == nullptr) {
    return paths;
  }
  FORMATETC fmt{};
  fmt.cfFormat = CF_HDROP;
  fmt.ptd = nullptr;
  fmt.dwAspect = DVASPECT_CONTENT;
  fmt.lindex = -1;
  fmt.tymed = TYMED_HGLOBAL;
  STGMEDIUM medium{};
  if (FAILED(data->GetData(&fmt, &medium))) {
    return paths;
  }
  HDROP drop = reinterpret_cast<HDROP>(medium.hGlobal);
  const UINT count = DragQueryFileW(drop, 0xFFFFFFFF, nullptr, 0);
  for (UINT i = 0; i < count; ++i) {
    const UINT len = DragQueryFileW(drop, i, nullptr, 0);
    if (len == 0) {
      continue;
    }
    std::wstring wide(len + 1, L'\0');
    DragQueryFileW(drop, i, wide.data(), len + 1);
    wide.resize(len);
    const int utf8_len = WideCharToMultiByte(CP_UTF8, 0, wide.data(),
                                             static_cast<int>(len), nullptr, 0,
                                             nullptr, nullptr);
    if (utf8_len <= 0) {
      continue;
    }
    std::string utf8(static_cast<size_t>(utf8_len), '\0');
    WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(len),
                        utf8.data(), utf8_len, nullptr, nullptr);
    paths.push_back(utf8);
  }
  ReleaseStgMedium(&medium);
  return paths;
}

HRESULT STDMETHODCALLTYPE IslandDropTarget::DragEnter(IDataObject* data_object,
                                                      DWORD, POINTL,
                                                      DWORD* effect) {
  if (effect == nullptr) {
    return E_INVALIDARG;
  }
  if (bridge_ == nullptr) {
    *effect = DROPEFFECT_NONE;
    return S_OK;
  }
  can_drop_ = HasFiles(data_object);
  if (can_drop_) {
    *effect = DROPEFFECT_COPY;
    bridge_->OnDragEnter();
  } else {
    *effect = DROPEFFECT_NONE;
  }
  return S_OK;
}

HRESULT STDMETHODCALLTYPE IslandDropTarget::DragOver(DWORD, POINTL pt,
                                                     DWORD* effect) {
  if (effect == nullptr) {
    return E_INVALIDARG;
  }
  if (bridge_ == nullptr) {
    *effect = DROPEFFECT_NONE;
    return S_OK;
  }
  *effect = can_drop_ ? DROPEFFECT_COPY : DROPEFFECT_NONE;
  if (can_drop_) {
    double x = 0;
    double y = 0;
    bridge_->ScreenPointToLogical(pt, &x, &y);
    bridge_->OnDragOver(x, y);
  }
  return S_OK;
}

HRESULT STDMETHODCALLTYPE IslandDropTarget::DragLeave() {
  can_drop_ = false;
  if (bridge_ != nullptr) {
    bridge_->OnDragLeave();
  }
  return S_OK;
}

HRESULT STDMETHODCALLTYPE IslandDropTarget::Drop(IDataObject* data_object,
                                                 DWORD, POINTL pt,
                                                 DWORD* effect) {
  if (effect == nullptr) {
    return E_INVALIDARG;
  }
  can_drop_ = false;
  if (bridge_ == nullptr) {
    *effect = DROPEFFECT_NONE;
    return S_OK;
  }
  std::vector<std::string> paths = ExtractPaths(data_object);
  if (paths.empty()) {
    *effect = DROPEFFECT_NONE;
    bridge_->OnDragLeave();
    return S_OK;
  }
  *effect = DROPEFFECT_COPY;
  double x = 0;
  double y = 0;
  bridge_->ScreenPointToLogical(pt, &x, &y);
  bridge_->OnDrop(paths, x, y);
  return S_OK;
}

// ---------- IslandBridge ----------

IslandBridge::IslandBridge(HWND window, HWND drop_hwnd,
                           flutter::BinaryMessenger* messenger)
    : window_(window), drop_hwnd_(drop_hwnd ? drop_hwnd : window) {
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "censhare/island",
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { HandleMethodCall(call, std::move(result)); });

  drop_target_ = new IslandDropTarget(this);
  // Flutter's view HWND may already have a drop target registered; revoke it
  // first so RegisterDragDrop does not fail with DRAGDROP_E_ALREADYREGISTERED.
  RevokeDragDrop(drop_hwnd_);
  const HRESULT reg_hr = RegisterDragDrop(drop_hwnd_, drop_target_);
  if (FAILED(reg_hr)) {
    wchar_t buf[128];
    swprintf_s(buf, L"IslandBridge RegisterDragDrop(drop_hwnd) FAILED hr=0x%08X",
               static_cast<unsigned int>(reg_hr));
    LogNative(buf);
    // Drag-and-drop unavailable: the island still works as a clickable
    // pill (opens the full window); dropping files just won't expand it.
    drop_target_->Detach();
    drop_target_->Release();
    drop_target_ = nullptr;
  } else {
    LogNative(L"IslandBridge RegisterDragDrop ok");
    if (window_ != drop_hwnd_) {
      RevokeDragDrop(window_);
      const HRESULT win_hr = RegisterDragDrop(window_, drop_target_);
      if (FAILED(win_hr)) {
        wchar_t buf[128];
        swprintf_s(buf, L"IslandBridge RegisterDragDrop(window) hr=0x%08X",
                   static_cast<unsigned int>(win_hr));
        LogNative(buf);
      }
    }
  }
  SetTimer(window_, kProximityTimerId, 100, nullptr);
}

IslandBridge::~IslandBridge() {
  KillTimer(window_, kProximityTimerId);
  if (drop_target_ != nullptr) {
    drop_target_->Detach();
    if (window_ != drop_hwnd_) {
      RevokeDragDrop(window_);
    }
    RevokeDragDrop(drop_hwnd_);
    drop_target_->Release();
    drop_target_ = nullptr;
  }
}

void IslandBridge::ReapplyMode() {
  if (!island_mode_) {
    return;
  }
  ApplyWindowStyles(true);
  ApplyIslandGeometry();
}

void IslandBridge::OnTimer(UINT_PTR timer_id) {
  if (timer_id != kProximityTimerId || !island_mode_ || ole_drag_active_) {
    return;
  }
  if (!IsWindowVisible(window_)) {
    if (proximity_expanded_) {
      proximity_expanded_ = false;
      Invoke("onDragLeave", flutter::EncodableValue());
    }
    return;
  }
  const bool left_down = (GetAsyncKeyState(VK_LBUTTON) & 0x8000) != 0;
  if (!left_down) {
    if (proximity_expanded_) {
      proximity_expanded_ = false;
      Invoke("onDragLeave", flutter::EncodableValue());
    }
    return;
  }
  // Only expand when user is dragging from another window (e.g. Explorer).
  if (GetForegroundWindow() == window_) {
    return;
  }
  POINT pt{};
  if (!GetCursorPos(&pt)) {
    return;
  }
  RECT win_rect{};
  if (!GetWindowRect(window_, &win_rect)) {
    return;
  }
  // Keep a tight proximity halo (24dp) around the pill so unrelated window/tab
  // drags near the top of the screen do not accidentally expand the island.
  const int margin = static_cast<int>(24.0 * DpiScale(window_));
  RECT zone = {
      win_rect.left - margin,
      win_rect.top - margin,
      win_rect.right + margin,
      win_rect.bottom + margin,
  };
  const bool near_island = PtInRect(&zone, pt) != FALSE;
  if (near_island && !proximity_expanded_) {
    proximity_expanded_ = true;
    Invoke("onDragEnter", flutter::EncodableValue());
  } else if (!near_island && proximity_expanded_) {
    proximity_expanded_ = false;
    Invoke("onDragLeave", flutter::EncodableValue());
  }
}

void IslandBridge::ScreenPointToLogical(POINTL pt, double* out_x,
                                        double* out_y) const {
  POINT client_pt{pt.x, pt.y};
  ScreenToClient(window_, &client_pt);
  const double scale = DpiScale(window_);
  *out_x = static_cast<double>(client_pt.x) / scale;
  *out_y = static_cast<double>(client_pt.y) / scale;
}

void IslandBridge::OnDragEnter() {
  ole_drag_active_ = true;
  proximity_expanded_ = false;
  Invoke("onDragEnter", flutter::EncodableValue());
}

void IslandBridge::OnDragOver(double x, double y) {
  flutter::EncodableMap args;
  args.emplace(flutter::EncodableValue("x"), flutter::EncodableValue(x));
  args.emplace(flutter::EncodableValue("y"), flutter::EncodableValue(y));
  Invoke("onDragOver", flutter::EncodableValue(std::move(args)));
}

void IslandBridge::OnDragLeave() {
  ole_drag_active_ = false;
  proximity_expanded_ = false;
  Invoke("onDragLeave", flutter::EncodableValue());
}

void IslandBridge::OnDrop(const std::vector<std::string>& paths, double x,
                          double y) {
  ole_drag_active_ = false;
  proximity_expanded_ = false;
  flutter::EncodableList list;
  list.reserve(paths.size());
  for (const std::string& path : paths) {
    list.emplace_back(path);
  }
  flutter::EncodableMap args;
  args.emplace(flutter::EncodableValue("paths"),
               flutter::EncodableValue(std::move(list)));
  args.emplace(flutter::EncodableValue("x"), flutter::EncodableValue(x));
  args.emplace(flutter::EncodableValue("y"), flutter::EncodableValue(y));
  Invoke("onDrop", flutter::EncodableValue(std::move(args)));
}

void IslandBridge::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const std::string& method = call.method_name();
  const flutter::EncodableValue* args = call.arguments();
  flutter::EncodableMap map;
  if (args != nullptr &&
      std::holds_alternative<flutter::EncodableMap>(*args)) {
    map = std::get<flutter::EncodableMap>(*args);
  }

  if (method == "setIslandMode") {
    std::string position;
    int width = 240;
    int height = 48;
    int corner_radius = 24;
    GetStringArg(map, "position", &position);
    GetIntArg(map, "width", &width);
    GetIntArg(map, "height", &height);
    GetIntArg(map, "cornerRadius", &corner_radius);
    SetIslandMode(position, width, height, corner_radius);
    result->Success(flutter::EncodableValue(true));
  } else if (method == "setFullMode") {
    int width = 920;
    int height = 640;
    GetIntArg(map, "width", &width);
    GetIntArg(map, "height", &height);
    SetFullMode(width, height);
    result->Success(flutter::EncodableValue(true));
  } else if (method == "setIslandGeometry") {
    std::string position;
    int width = 240;
    int height = 48;
    int corner_radius = 24;
    GetStringArg(map, "position", &position);
    GetIntArg(map, "width", &width);
    GetIntArg(map, "height", &height);
    GetIntArg(map, "cornerRadius", &corner_radius);
    SetIslandGeometry(position, width, height, corner_radius);
    result->Success(flutter::EncodableValue(true));
  } else if (method == "showWindow") {
    PostMessageW(window_, kAppMsgRestore, 0, 0);
    result->Success(flutter::EncodableValue(true));
  } else if (method == "exitApp") {
    PostMessageW(window_, kAppMsgExit, 0, 0);
    result->Success(flutter::EncodableValue(true));
  } else {
    result->NotImplemented();
  }
}

void IslandBridge::SetIslandMode(const std::string& position, int width,
                                 int height, int corner_radius) {
  island_mode_ = true;
  position_ = position;
  island_width_ = width;
  island_height_ = height;
  corner_radius_ = corner_radius;
  ApplyWindowStyles(true);
  ApplyIslandGeometry();
  ShowWindow(window_, SW_SHOWNOACTIVATE);
}

void IslandBridge::NotifyTrayAction(const std::string& action) {
  Invoke(action, flutter::EncodableValue());
}

void IslandBridge::SetFullMode(int width, int height) {
  island_mode_ = false;
  ApplyWindowStyles(false);
  // Full window: no rounded region, normal frame, centered on work area.
  SetWindowRgn(window_, nullptr, TRUE);
  RECT work{};
  if (!SystemParametersInfo(SPI_GETWORKAREA, 0, &work, 0)) {
    work.left = 0;
    work.top = 0;
    work.right = GetSystemMetrics(SM_CXSCREEN);
    work.bottom = GetSystemMetrics(SM_CYSCREEN);
  }
  const double scale = DpiScale(window_);
  const int w = static_cast<int>(width * scale + 0.5);
  const int h = static_cast<int>(height * scale + 0.5);
  const int x = work.left + (work.right - work.left - w) / 2;
  const int y = work.top + (work.bottom - work.top - h) / 2;
  SetWindowPos(window_, HWND_NOTOPMOST, x, y, w, h,
               SWP_SHOWWINDOW | SWP_FRAMECHANGED);
  ShowWindow(window_, IsIconic(window_) ? SW_RESTORE : SW_SHOW);
  SetForegroundWindow(window_);
}

void IslandBridge::SetIslandGeometry(const std::string& position, int width,
                                     int height, int corner_radius) {
  position_ = position;
  island_width_ = width;
  island_height_ = height;
  corner_radius_ = corner_radius;
  if (island_mode_) {
    ApplyIslandGeometry();
  }
}

void IslandBridge::ApplyIslandGeometry() {
  RECT work{};
  if (!SystemParametersInfo(SPI_GETWORKAREA, 0, &work, 0)) {
    work.left = 0;
    work.top = 0;
    work.right = GetSystemMetrics(SM_CXSCREEN);
    work.bottom = GetSystemMetrics(SM_CYSCREEN);
  }
  const double scale = DpiScale(window_);
  const int w = static_cast<int>(island_width_ * scale + 0.5);
  const int h = static_cast<int>(island_height_ * scale + 0.5);
  int x = work.left;
  int y = work.top;
  if (position_ == "top") {
    x = work.left + (work.right - work.left - w) / 2;
    y = work.top;
  } else if (position_ == "bottom") {
    x = work.left + (work.right - work.left - w) / 2;
    y = work.bottom - h;
  } else if (position_ == "left") {
    x = work.left;
    y = work.top + (work.bottom - work.top - h) / 2;
  } else if (position_ == "right") {
    x = work.right - w;
    y = work.top + (work.bottom - work.top - h) / 2;
  } else {
    // Unknown position: fall back to top-center.
    x = work.left + (work.right - work.left - w) / 2;
    y = work.top;
  }
  const int radius = std::max(
      0, static_cast<int>(corner_radius_ * scale + 0.5));
  HRGN region =
      CreateRoundRectRgn(0, 0, w + 1, h + 1, radius * 2, radius * 2);
  if (region != nullptr) {
    // SetWindowRgn takes ownership of the region on success; delete on failure.
    if (SetWindowRgn(window_, region, TRUE) == 0) {
      DeleteObject(region);
    }
  }
  SetWindowPos(window_, HWND_TOPMOST, x, y, w, h,
               SWP_SHOWWINDOW | SWP_FRAMECHANGED | SWP_NOACTIVATE);
}

void IslandBridge::ApplyWindowStyles(bool island) {
  LONG_PTR style = GetWindowLongPtr(window_, GWL_STYLE);
  LONG_PTR ex_style = GetWindowLongPtr(window_, GWL_EXSTYLE);
  if (island) {
    // Borderless pill: no caption/frame, topmost, no taskbar button, no focus theft.
    style = (style & ~static_cast<LONG_PTR>(WS_OVERLAPPEDWINDOW)) |
            static_cast<LONG_PTR>(WS_POPUP | WS_VISIBLE);
    ex_style = (ex_style | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE) &
               ~static_cast<LONG_PTR>(WS_EX_APPWINDOW);
  } else {
    // Normal window: restore the frame, show a taskbar button.
    style = (style & ~static_cast<LONG_PTR>(WS_POPUP)) |
            static_cast<LONG_PTR>(WS_OVERLAPPEDWINDOW | WS_VISIBLE);
    ex_style = (ex_style & ~static_cast<LONG_PTR>(WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE)) |
               WS_EX_APPWINDOW;
  }
  SetWindowLongPtr(window_, GWL_STYLE, style);
  SetWindowLongPtr(window_, GWL_EXSTYLE, ex_style);
}

void IslandBridge::Invoke(const std::string& method,
                          flutter::EncodableValue args) {
  if (channel_ == nullptr) {
    return;
  }
  channel_->InvokeMethod(
      method, std::make_unique<flutter::EncodableValue>(std::move(args)));
}

double IslandBridge::DpiScale(HWND window) {
  using GetDpiForWindowFn = UINT(WINAPI*)(HWND);
  auto get_dpi = reinterpret_cast<GetDpiForWindowFn>(
      GetProcAddress(GetModuleHandleW(L"user32.dll"), "GetDpiForWindow"));
  if (get_dpi != nullptr) {
    const UINT dpi = get_dpi(window);
    if (dpi > 0) {
      return static_cast<double>(dpi) / 96.0;
    }
  }
  return 1.0;
}

bool IslandBridge::GetStringArg(const flutter::EncodableMap& args,
                                const std::string& key, std::string* out) {
  const auto it = args.find(flutter::EncodableValue(key));
  if (it == args.end() ||
      !std::holds_alternative<std::string>(it->second)) {
    return false;
  }
  *out = std::get<std::string>(it->second);
  return true;
}

bool IslandBridge::GetIntArg(const flutter::EncodableMap& args,
                             const std::string& key, int* out) {
  const auto it = args.find(flutter::EncodableValue(key));
  if (it == args.end()) {
    return false;
  }
  if (std::holds_alternative<int32_t>(it->second)) {
    *out = std::get<int32_t>(it->second);
    return true;
  }
  if (std::holds_alternative<int64_t>(it->second)) {
    *out = static_cast<int>(std::get<int64_t>(it->second));
    return true;
  }
  return false;
}
