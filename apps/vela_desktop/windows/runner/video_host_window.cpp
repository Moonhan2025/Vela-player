#include "video_host_window.h"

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
