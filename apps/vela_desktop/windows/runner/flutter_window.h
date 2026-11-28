#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <shellapi.h>

#include <memory>

#include "video_host_window.h"
#include "win32_window.h"

// Hosts the transparent Flutter overlay window and coordinates the backing
// Plan B Win32 video host window underneath it.
class FlutterWindow : public Win32Window {
 public:
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  void EnableTransparentBackdrop();
  void SetupSurfaceChannel();
  void SubclassChildContent();
  void UnsubclassChildContent();
  LRESULT HitTestBorder(HWND hwnd, LPARAM lparam) const;
  static LRESULT CALLBACK ChildWndProc(HWND hwnd,
                                       UINT message,
                                       WPARAM wparam,
                                       LPARAM lparam) noexcept;
  void SyncVideoHost();
  void EmitWindowStateIfChanged(bool force = false);
  flutter::EncodableMap BuildWindowStateMap() const;
  void HandleDropFiles(HDROP drop);
  bool ToggleFullscreen();
  bool TogglePictureInPicture();
  void ExitPipIfActive();
  void SynthesizeChildPointerRelease();

  flutter::DartProject project_;
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      surface_channel_;
  VideoHostWindow video_host_;
  HWND child_hwnd_ = nullptr;
  WNDPROC original_child_proc_ = nullptr;

  int stage_left_ = 0;
  int stage_top_ = 0;
  int stage_offset_x_ = 0;
  int stage_offset_y_ = 0;
  bool repaint_timer_active_ = false;
  int stage_width_ = 0;
  int stage_height_ = 0;
  bool stage_visible_ = false;

  bool is_fullscreen_ = false;
  bool is_pip_ = false;
  bool is_window_dragging_ = false;
  bool last_emitted_fullscreen_ = false;
  bool last_emitted_maximized_ = false;
  bool last_emitted_minimized_ = false;
  bool last_emitted_stage_visible_ = false;
  bool last_emitted_pip_ = false;
  bool has_emitted_state_ = false;

  LONG_PTR saved_style_ = 0;
  WINDOWPLACEMENT saved_placement_{sizeof(WINDOWPLACEMENT)};
  WINDOWPLACEMENT pip_saved_placement_{sizeof(WINDOWPLACEMENT)};
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
