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

  bool Create(int initial_width_px, int initial_height_px);
  void Destroy();
  void Hide();
  void SyncToOwner(HWND flutter_hwnd,
                   int left_px,
                   int top_px,
                   int width_px,
                   int height_px,
                   bool visible);
  // Forces one real WM_SIZE pair on the host surface. Some drivers keep the
  // swapchain at its creation extent until they observe an explicit resize.
  void NudgeSize();

  HWND GetHandle() const { return hwnd_; }
  static LRESULT CALLBACK WndProc(HWND hwnd,
                                  UINT message,
                                  WPARAM wparam,
                                  LPARAM lparam) noexcept;

 private:
  HWND hwnd_ = nullptr;
  bool has_last_log_ = false;
  int last_log_left_ = 0;
  int last_log_top_ = 0;
  int last_log_width_ = 0;
  int last_log_height_ = 0;
  bool last_log_visible_ = false;
  bool last_rgn_rounded_ = false;
  int last_rgn_width_ = 0;
  int last_rgn_height_ = 0;
  int last_rgn_diameter_ = 0;
};

#endif  // RUNNER_VIDEO_HOST_WINDOW_H_
