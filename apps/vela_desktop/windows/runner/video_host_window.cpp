#include "video_host_window.h"

#include <cmath>

#include "utils.h"

namespace {

constexpr const wchar_t kVideoHostClassName[] = L"VELA_PLAN_B_VIDEO_HOST";
bool g_video_host_class_registered = false;

void EnsureVideoHostClassRegistered() {
  if (g_video_host_class_registered) {
    return;
  }
  WNDCLASSW wc{};
  wc.style = CS_HREDRAW | CS_VREDRAW;
  wc.lpfnWndProc = VideoHostWindow::WndProc;
  wc.hInstance = GetModuleHandle(nullptr);
  wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
  wc.hbrBackground = static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH));
  wc.lpszClassName = kVideoHostClassName;
  if (RegisterClassW(&wc) != 0) {
    g_video_host_class_registered = true;
  }
}

}  // namespace

VideoHostWindow::~VideoHostWindow() {
  Destroy();
}

bool VideoHostWindow::Create(int initial_width_px, int initial_height_px) {
  Destroy();
  EnsureVideoHostClassRegistered();

  // Never start at 1x1: mpv creates its Vulkan swapchain as soon as the VO is
  // pre-warmed, and some drivers keep that initial extent until a later real
  // resize arrives. A realistic birth size avoids the stuck small video frame.
  const int width = initial_width_px > 1 ? initial_width_px : 1280;
  const int height = initial_height_px > 1 ? initial_height_px : 720;

  hwnd_ = CreateWindowExW(
      WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE,
      kVideoHostClassName,
      L"VelaVideoHost",
      WS_POPUP | WS_CLIPCHILDREN,
      0,
      0,
      width,
      height,
      nullptr,
      nullptr,
      GetModuleHandle(nullptr),
      this);
  PlanBLog(L"host create hwnd=%p size=%dx%d", hwnd_, width, height);
  return hwnd_ != nullptr;
}

void VideoHostWindow::Destroy() {
  if (hwnd_ != nullptr) {
    DestroyWindow(hwnd_);
    hwnd_ = nullptr;
  }
  last_rgn_rounded_ = false;
  last_rgn_width_ = 0;
  last_rgn_height_ = 0;
  last_rgn_diameter_ = 0;
}

void VideoHostWindow::Hide() {
  if (hwnd_ != nullptr) {
    ShowWindow(hwnd_, SW_HIDE);
  }
}

void VideoHostWindow::SyncToOwner(HWND flutter_hwnd,
                                  int left_px,
                                  int top_px,
                                  int width_px,
                                  int height_px,
                                  bool visible) {
  if (hwnd_ == nullptr || flutter_hwnd == nullptr) {
    return;
  }

  const bool has_size = width_px > 0 && height_px > 0;
  const bool owner_visible =
      !IsIconic(flutter_hwnd) && IsWindowVisible(flutter_hwnd) != FALSE;

  POINT origin{left_px, top_px};
  const bool anchored =
      has_size && ClientToScreen(flutter_hwnd, &origin) != FALSE;
  const bool show = visible && has_size && anchored && owner_visible;

  if (anchored) {
    // Keep the hidden host at the latest stage geometry as well: whenever mpv
    // (re)creates its VO while no media is open yet, the surface already has
    // the final size instead of the 1x1 creation placeholder.
    SetWindowPos(hwnd_,
                 show ? flutter_hwnd : nullptr,
                 origin.x,
                 origin.y,
                 width_px,
                 height_px,
                 show ? (SWP_NOACTIVATE | SWP_SHOWWINDOW)
                      : (SWP_NOACTIVATE | SWP_NOZORDER | SWP_HIDEWINDOW));

    HWND top_hwnd = GetAncestor(flutter_hwnd, GA_ROOT);
    if (top_hwnd == nullptr) {
      top_hwnd = flutter_hwnd;
    }
    const bool is_zoomed = IsZoomed(top_hwnd) != FALSE;
    bool is_fullscreen = false;
    RECT top_rect{};
    MONITORINFO monitor_info{};
    monitor_info.cbSize = sizeof(monitor_info);
    HMONITOR monitor = MonitorFromWindow(top_hwnd, MONITOR_DEFAULTTONEAREST);
    if (GetWindowRect(top_hwnd, &top_rect) != FALSE &&
        monitor != nullptr &&
        GetMonitorInfoW(monitor, &monitor_info) != FALSE) {
      is_fullscreen =
          top_rect.left <= monitor_info.rcMonitor.left &&
          top_rect.top <= monitor_info.rcMonitor.top &&
          top_rect.right >= monitor_info.rcMonitor.right &&
          top_rect.bottom >= monitor_info.rcMonitor.bottom;
    }
    const bool should_round = !is_zoomed && !is_fullscreen;
    if (should_round) {
      const UINT raw_dpi = GetDpiForWindow(top_hwnd);
      const UINT dpi = raw_dpi > 0 ? raw_dpi : 96;
      const int diameter =
          static_cast<int>(std::lround(16.0 * static_cast<double>(dpi) / 96.0));
      if (!last_rgn_rounded_ || last_rgn_width_ != width_px ||
          last_rgn_height_ != height_px || last_rgn_diameter_ != diameter) {
        HRGN rgn = CreateRoundRectRgn(0, 0, width_px + 1, height_px + 1,
                                      diameter, diameter);
        if (rgn != nullptr) {
          if (SetWindowRgn(hwnd_, rgn, TRUE) == 0) {
            DeleteObject(rgn);
          } else {
            last_rgn_rounded_ = true;
            last_rgn_width_ = width_px;
            last_rgn_height_ = height_px;
            last_rgn_diameter_ = diameter;
          }
        }
      }
    } else if (last_rgn_rounded_) {
      SetWindowRgn(hwnd_, nullptr, TRUE);
      last_rgn_rounded_ = false;
      last_rgn_width_ = 0;
      last_rgn_height_ = 0;
      last_rgn_diameter_ = 0;
    }
  } else {
    ShowWindow(hwnd_, SW_HIDE);
  }

  if (!has_last_log_ || last_log_left_ != left_px || last_log_top_ != top_px ||
      last_log_width_ != width_px || last_log_height_ != height_px ||
      last_log_visible_ != show) {
    has_last_log_ = true;
    last_log_left_ = left_px;
    last_log_top_ = top_px;
    last_log_width_ = width_px;
    last_log_height_ = height_px;
    last_log_visible_ = show;
    PlanBLog(L"host sync hwnd=%p rect=(%d,%d %dx%d) visible=%d anchored=%d "
             L"ownerVisible=%d",
             hwnd_, left_px, top_px, width_px, height_px, show ? 1 : 0,
             anchored ? 1 : 0, owner_visible ? 1 : 0);
  }
}

void VideoHostWindow::NudgeSize() {
  if (hwnd_ == nullptr || IsWindowVisible(hwnd_) == FALSE) {
    return;
  }
  RECT rect{};
  if (!GetWindowRect(hwnd_, &rect)) {
    return;
  }
  const int width = rect.right - rect.left;
  const int height = rect.bottom - rect.top;
  if (width <= 1 || height <= 1) {
    return;
  }
  SetWindowPos(hwnd_, nullptr, 0, 0, width + 1, height,
               SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
  SetWindowPos(hwnd_, nullptr, 0, 0, width, height,
               SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
  PlanBLog(L"host nudge hwnd=%p size=%dx%d", hwnd_, width, height);
}

// static
LRESULT CALLBACK VideoHostWindow::WndProc(HWND hwnd,
                                          UINT message,
                                          WPARAM wparam,
                                          LPARAM lparam) noexcept {
  if (message == WM_MOUSEACTIVATE) {
    return MA_NOACTIVATE;
  }
  return DefWindowProcW(hwnd, message, wparam, lparam);
}
