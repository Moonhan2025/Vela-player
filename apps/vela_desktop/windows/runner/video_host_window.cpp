#include "video_host_window.h"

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

bool VideoHostWindow::Create() {
  Destroy();
  EnsureVideoHostClassRegistered();

  hwnd_ = CreateWindowExW(
      WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE,
      kVideoHostClassName,
      L"VelaVideoHost",
      WS_POPUP | WS_CLIPCHILDREN,
      0,
      0,
      1,
      1,
      nullptr,
      nullptr,
      GetModuleHandle(nullptr),
      this);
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
  if (!visible || width_px <= 0 || height_px <= 0 ||
      IsIconic(flutter_hwnd) || !IsWindowVisible(flutter_hwnd)) {
    ShowWindow(hwnd_, SW_HIDE);
    return;
  }

  POINT origin{left_px, top_px};
  if (!ClientToScreen(flutter_hwnd, &origin)) {
    return;
  }

  SetWindowPos(hwnd_,
               flutter_hwnd,
               origin.x,
               origin.y,
               width_px,
               height_px,
               SWP_NOACTIVATE | SWP_SHOWWINDOW);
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
