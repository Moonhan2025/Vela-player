#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <shellapi.h>

#include <atomic>
#include <cstdint>
#include <memory>
#include <optional>
#include <unordered_map>
#include <vector>

#include "video_host_window.h"
#include "webview_sniffer_host.h"
#include "win32_window.h"

class DropTarget;

struct StoredWindowBounds {
  RECT rect;
  bool maximized;
};

std::vector<RECT> GetMonitorWorkAreas();
std::optional<RECT> NormalizeWindowBoundsForMonitor(const RECT& rect);

// Hosts the transparent Flutter overlay window and coordinates the backing
// Plan B Win32 video host window underneath it.
class FlutterWindow : public Win32Window {
 public:
  explicit FlutterWindow(
      const flutter::DartProject& project,
      std::optional<StoredWindowBounds> initial_bounds = std::nullopt);
  virtual ~FlutterWindow();

 protected:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  friend class DropTarget;

  bool Show();
  std::optional<StoredWindowBounds> GetWindowBounds() const;
  bool SetWindowBounds(const StoredWindowBounds& bounds);
  void CheckRestoredWindow();
  void EnableTransparentBackdrop();
  void SetupSurfaceChannel();
  void SetupWebViewSnifferChannel();
  void SubclassChildContent();
  void UnsubclassChildContent();
  LRESULT HitTestBorder(HWND hwnd, LPARAM lparam) const;
  static LRESULT CALLBACK ChildWndProc(HWND hwnd,
                                       UINT message,
                                       WPARAM wparam,
                                       LPARAM lparam) noexcept;
  void SyncVideoHost(bool check_z_order = false);
  void EmitWindowStateIfChanged(bool force = false);
  flutter::EncodableMap BuildWindowStateMap() const;
  bool HandleDropFiles(HDROP drop, bool finish_drop = true);
  void EmitFileDragState(bool dragging, double x = 0, double y = 0);
  void ScheduleFileDragLeave();
  bool ToggleFullscreen();
  bool TogglePictureInPicture();
  void ExitPipIfActive();
  void SynthesizeChildPointerRelease();

  flutter::DartProject project_;
  std::optional<StoredWindowBounds> initial_bounds_;
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      surface_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      webview_sniffer_channel_;
  WebViewSnifferHost webview_sniffer_;
  HMONITOR display_monitor_ = nullptr;
  VideoHostWindow video_host_;
  HWND child_hwnd_ = nullptr;
  WNDPROC original_child_proc_ = nullptr;
  DropTarget* drop_target_ = nullptr;
  bool file_dragging_ = false;
  bool file_drag_leave_pending_ = false;

  int stage_left_ = 0;
  int stage_top_ = 0;
  int stage_offset_x_ = 0;
  int stage_offset_y_ = 0;
  bool repaint_timer_active_ = false;
  int stage_width_ = 0;
  int stage_height_ = 0;
  bool stage_visible_ = false;
  bool video_host_visible_ = false;
  RECT last_host_screen_rect_{};
  RECT last_host_client_rect_{};
  bool window_close_requested_ = false;
  bool window_close_allowed_ = false;

  bool is_fullscreen_ = false;
  bool is_pip_ = false;
  bool is_window_dragging_ = false;
  bool in_size_move_ = false;
  bool last_emitted_fullscreen_ = false;
  bool last_emitted_maximized_ = false;
  bool last_emitted_minimized_ = false;
  bool last_emitted_stage_visible_ = false;
  bool last_emitted_pip_ = false;
  bool has_emitted_state_ = false;

  std::optional<RECT> normal_before_maximize_;
  LONG_PTR saved_style_ = 0;
  WINDOWPLACEMENT saved_placement_{sizeof(WINDOWPLACEMENT)};
  WINDOWPLACEMENT pip_saved_placement_{sizeof(WINDOWPLACEMENT)};

  std::shared_ptr<std::atomic<bool>> alive_ =
      std::make_shared<std::atomic<bool>>(true);
  uint64_t next_startup_probe_id_ = 0;
  std::unordered_map<
      uint64_t,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>>
      pending_startup_probes_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
