#ifndef RUNNER_ISLAND_BRIDGE_H_
#define RUNNER_ISLAND_BRIDGE_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <memory>
#include <string>
#include <vector>

#include <windows.h>
#include <oleidl.h>
#include <shellapi.h>

class IslandBridge;

// Custom window messages shared between main.cpp, IslandBridge, and FlutterWindow.
constexpr UINT kAppMsgExit = WM_APP + 2;
constexpr UINT kAppMsgRestore = WM_APP + 3;

// Minimal IDropTarget: forwards file drag-over / drop events to Dart.
// Only CF_HDROP (files dragged from Explorer etc.) is accepted, so a
// text or image drag from another app is ignored.
class IslandDropTarget : public IDropTarget {
 public:
  explicit IslandDropTarget(IslandBridge* bridge) : bridge_(bridge) {}

  void Detach() { bridge_ = nullptr; }

  // IUnknown
  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid,
                                           void** ppv_object) override;
  ULONG STDMETHODCALLTYPE AddRef() override;
  ULONG STDMETHODCALLTYPE Release() override;

  // IDropTarget
  HRESULT STDMETHODCALLTYPE DragEnter(IDataObject* data_object,
                                      DWORD key_state, POINTL pt,
                                      DWORD* effect) override;
  HRESULT STDMETHODCALLTYPE DragOver(DWORD key_state, POINTL pt,
                                     DWORD* effect) override;
  HRESULT STDMETHODCALLTYPE DragLeave() override;
  HRESULT STDMETHODCALLTYPE Drop(IDataObject* data_object, DWORD key_state,
                                 POINTL pt, DWORD* effect) override;

 private:
  IslandBridge* bridge_;  // Not owned; cleared by Detach().
  ULONG ref_count_ = 1;
  bool can_drop_ = false;

  static bool HasFiles(IDataObject* data);
  static std::vector<std::string> ExtractPaths(IDataObject* data);
};

// Native side of the CenShare island: borderless topmost pill window at a
// screen edge, OLE drag-and-drop of files, MethodChannel to Dart.
// No third-party plugin is used: everything here is plain Win32/COM
// (RegisterDragDrop, SetWindowPos, SetWindowRgn), so it builds with the
// VS2019 toolchain the user already has. If this file ever fails to
// compile, delete it plus the hook in flutter_window.cpp and the island
// degrades to a clickable pill inside the normal window (see README).
class IslandBridge {
 public:
  IslandBridge(HWND window, HWND drop_hwnd, flutter::BinaryMessenger* messenger);
  ~IslandBridge();

  IslandBridge(const IslandBridge&) = delete;
  IslandBridge& operator=(const IslandBridge&) = delete;

  // Re-apply the current mode (used after a DPI change).
  void ReapplyMode();
  void OnTimer(UINT_PTR timer_id);
  void NotifyTrayAction(const std::string& action);

  // Called by IslandDropTarget.
  void OnDragEnter();
  void OnDragOver(double x, double y);
  void OnDragLeave();
  void OnDrop(const std::vector<std::string>& paths, double x, double y);
  void ScreenPointToLogical(POINTL pt, double* out_x, double* out_y) const;

 private:
  static constexpr UINT_PTR kProximityTimerId = 1001;
  HWND window_;
  HWND drop_hwnd_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  IslandDropTarget* drop_target_ = nullptr;  // Owned by the OLE refcount.
  bool island_mode_ = false;
  bool ole_drag_active_ = false;
  bool proximity_expanded_ = false;
  std::string position_ = "top";
  // Logical (Flutter) pixels; converted with the window DPI scale.
  int island_width_ = 240;
  int island_height_ = 48;
  int corner_radius_ = 24;

  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  void SetIslandMode(const std::string& position, int width, int height,
                     int corner_radius);
  void SetFullMode(int width, int height);
  void SetIslandGeometry(const std::string& position, int width, int height,
                         int corner_radius);

  void ApplyIslandGeometry();
  void ApplyWindowStyles(bool island);
  void Invoke(const std::string& method, flutter::EncodableValue args);

  static double DpiScale(HWND window);
  static bool GetStringArg(const flutter::EncodableMap& args,
                           const std::string& key, std::string* out);
  static bool GetIntArg(const flutter::EncodableMap& args,
                        const std::string& key, int* out);
};

#endif  // RUNNER_ISLAND_BRIDGE_H_
