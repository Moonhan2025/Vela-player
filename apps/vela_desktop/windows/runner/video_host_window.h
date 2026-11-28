#ifndef RUNNER_VIDEO_HOST_WINDOW_H_
#define RUNNER_VIDEO_HOST_WINDOW_H_

#include <windows.h>

// Borderless Win32 host window positioned directly behind the Flutter window
// to hold libmpv's native Vulkan swapchain (--wid).
class VideoHostWindow {
 public:
  VideoHostWindow() = default;
  ~VideoHostWindow();

  VideoHostWindow(const VideoHostWindow&) = delete;
  VideoHostWindow& operator=(const VideoHostWindow&) = delete;

  bool Create();
  void Destroy();
  void Hide();
  void SyncToOwner(HWND flutter_hwnd,
                   int left_px,
                   int top_px,
                   int width_px,
                   int height_px,
                   bool visible);

  HWND GetHandle() const { return hwnd_; }
  static LRESULT CALLBACK WndProc(HWND hwnd,
                                  UINT message,
                                  WPARAM wparam,
                                  LPARAM lparam) noexcept;

 private:
  HWND hwnd_ = nullptr;
};

#endif  // RUNNER_VIDEO_HOST_WINDOW_H_
