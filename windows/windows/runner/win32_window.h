#ifndef RUNNER_WIN32_WINDOW_H_
#define RUNNER_WIN32_WINDOW_H_

#include <windows.h>

#include <functional>
#include <memory>
#include <string>

// A class abstracting the procedure for initialising and managing a Win32
// window.
class Win32Window {
 public:
  struct Point {
    unsigned int x;
    unsigned int y;
    Point(unsigned int x, unsigned int y) : x(x), y(y) {}
  };

  struct Size {
    unsigned int width;
    unsigned int height;
    Size(unsigned int width, unsigned int height)
        : width(width), height(height) {}
  };

  Win32Window();
  virtual ~Win32Window();

  // Creates and shows a win32 window with |title| and position and size as
  // specified. |origin| is the window's top-left corner in screen coordinates.
  // The window will be created with the styles |style|.
  // Returns true if the window was created successfully.
  bool Create(const std::wstring& title, const Point& origin,
              const Size& size);

  // Shows the window.
  void Show();

  // Release OS resources associated with window.
  void Destroy();

  // Inserts |content| into the window tree.
  void SetChildContent(HWND content);

  // Returns the backing Window handle, or null if the window has been
  // destroyed.
  HWND GetHandle() { return window_handle_; }

  // Sets |callback| to be called when the user requests the window to close.
  void SetQuitOnClose(bool quit_on_close) { quit_on_close_ = quit_on_close; }

  // Returns a rectangle representing the bounds of the current client area.
  RECT GetClientArea();

 protected:
  // Processes and routes incoming window messages for an application window.
  // Called by the window's message handler, and may be overridden by
  // subclasses to add handling.
  virtual LRESULT MessageHandler(HWND window, UINT const message,
                                 WPARAM const wparam,
                                 LPARAM const lparam) noexcept;

  // Called when the window is created.
  virtual bool OnCreate();

  // Called when the window is destroyed.
  virtual void OnDestroy();

 private:
  // The window procedure for this window. This is a static method that
  // forwards messages to the window instance.
  static LRESULT CALLBACK WndProc(HWND const window, UINT const message,
                                  WPARAM const wparam,
                                  LPARAM const lparam) noexcept;

  // The backing window handle.
  HWND window_handle_ = nullptr;

  // Whether the window should quit the application when it is closed.
  bool quit_on_close_ = false;

  // The window's child content.
  HWND child_content_ = nullptr;
};

#endif  // RUNNER_WIN32_WINDOW_H_
