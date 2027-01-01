#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <shellapi.h>

#include <atomic>
#include <mutex>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <thread>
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

// A clean exit alone is insufficient (shutdown can stop a child with code 0).
struct StartupProbePacket {
  static constexpr DWORD kPending = 0x56505230, kReady = 0x56505231;
  DWORD marker = kPending;
  DWORD size = 0;
  uint8_t payload[65536];
  bool Complete(DWORD exit_code) const {
    return exit_code == 0 && marker == kReady && size && size <= sizeof(payload);
  }
};

std::optional<flutter::EncodableMap> ProbeInChild(
    ULONGLONG deadline, const std::function<bool()>& current, bool compatibility);

// Calls of a different mode must not share a pending environment result.
struct StartupProbeMode {
  bool compatibility = false;
  bool Request(bool requested, bool pending) {
    if (pending && compatibility != requested) return false;
    compatibility = requested;
    return true;
  }
};

// An owner can be re-enabled while the synchronous picker is still replying.
// Only the application's outer message pump may release that barrier.
struct RunnerCloseState {
  enum class Modal { clear, blocked, pending };
  Modal modal = Modal::clear;
  bool requested = false;
  bool allowed = false;

  WPARAM sequence = 0;
  WPARAM waiting = 0;
  bool repost = false;
  WPARAM Reenable() {
    waiting = ++sequence;
    return waiting;
  }
  void Observe(WPARAM marker) {
    if (waiting == marker) waiting = 0;
  }
  void Disable() {
    waiting = 0;
    repost = false;
    if (modal == Modal::clear) modal = Modal::blocked;
  }
  bool Accept(bool enabled) {
    if (enabled && modal == Modal::clear) return true;
    modal = allowed ? Modal::pending : Modal::blocked;
    return false;
  }
  bool RequestOnce() {
    if (requested) return false;
    requested = true;
    return true;
  }
  bool Approve(bool enabled) {
    if (allowed) return false;
    allowed = true;
    return Accept(enabled);
  }
  bool AfterDispatch(bool enabled) {
    if (!enabled || waiting) return false;
    const bool replay = modal == Modal::pending;
    modal = Modal::clear;
    return replay;
  }
};

// Hosts the transparent Flutter overlay window and coordinates the backing
// Plan B Win32 video host window underneath it.
class FlutterWindow : public Win32Window {
 public:
  explicit FlutterWindow(
      const flutter::DartProject& project,
      std::optional<StoredWindowBounds> initial_bounds = std::nullopt);
  virtual ~FlutterWindow();
  void AfterDispatch();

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
  RunnerCloseState close_;
  bool playback_stop_pending_ = false;
  void ApproveClose(HWND hwnd);
  void PostOwnerMarker(HWND hwnd);

  bool is_fullscreen_ = false;
  bool is_pip_ = false;
  bool is_window_dragging_ = false;
  bool in_size_move_ = false;
  bool last_emitted_in_size_move_ = false;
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

  struct ProbeReply {
    uint64_t generation;
    int gpu_ms = 0;
    bool failed = false;
    flutter::EncodableValue value;
  };
  struct ProbeDispatchState {
    std::mutex mutex;
    std::shared_ptr<std::atomic<bool>> alive_;
    HWND target = nullptr;
    uint64_t generation = 0;
    std::optional<ProbeReply> completed;
  };
  using ProbeRequests = std::vector<
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>>;
  std::shared_ptr<ProbeDispatchState> dispatch_;
  // UI thread owns the physical worker even after logical cancellation.
  std::thread probe_worker_;
  ULONGLONG probe_deadline_ = 0;
  bool probe_rerun_ = false;
  uint64_t next_probe_id_ = 0;
  uint64_t gpu_job_ = 0;
  uint64_t environment_job_ = 0;
  ProbeRequests gpu_requests_;
  ProbeRequests environment_requests_;
  StartupProbeMode probe_mode_;
  flutter::EncodableList gpu_snapshot_;

  void StartProbe(bool environment, flutter::EncodableList adapters = {},
                  int gpu_ms = 0);
  void DrainProbes(uint64_t requested_id = 0);
  void ResetProbes(bool destroying);
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
