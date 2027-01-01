// Standalone MSVC test: cl /std:c++17 /EHsc /W4 /WX window_bounds_guard_test.cpp
#include "../runner/window_bounds_guard.h"

#include <climits>
#include <cstdio>
#include <cstdlib>

#ifdef VELA_TEST_CHILD_WINDOW
// Optional integration check. Link win32_window.cpp and the Flutter import
// library. Both HWNDs stay hidden and no Flutter engine is started.
#include "../runner/win32_window.h"
#endif

namespace {
#ifdef VELA_TEST_CHILD_WINDOW
bool CheckChildWindow() {
  Win32Window parent;
  if (!parent.Create(L"Bounds test", {0, 0}, {800, 500})) return false;
  const HWND hwnd = parent.GetHandle();
  const HWND child = CreateWindowW(L"STATIC", L"", WS_CHILD, 9, 7, 40, 20,
                                   hwnd, nullptr, GetModuleHandleW(nullptr),
                                   nullptr);
  if (!child) return false;
  parent.SetChildContent(child);
  const auto matches = [hwnd, child]() {
    RECT client{};
    RECT view{};
    POINT origin{};
    return GetClientRect(hwnd, &client) && GetClientRect(child, &view) &&
           EqualRect(&client, &view) && ClientToScreen(child, &origin) &&
           ScreenToClient(hwnd, &origin) && origin.x == 0 && origin.y == 0;
  };
  if (!matches()) return false;
  constexpr UINT flags = SWP_NOZORDER | SWP_NOACTIVATE;
  for (int i = 0; i < 50; ++i) {
    if (!SetWindowPos(hwnd, nullptr, 0, 0, 1600, 900, flags) || !matches() ||
        !SetWindowPos(hwnd, nullptr, 0, 0, 800, 500, flags) || !matches()) {
      return false;
    }
  }
  // A move without WM_SIZE must also repair a stale child origin.
  return SetWindowPos(child, nullptr, 11, 17, 0, 0, flags | SWP_NOSIZE) &&
         !matches() &&
         SetWindowPos(hwnd, nullptr, 8, 8, 0, 0, flags | SWP_NOSIZE) &&
         matches();
}
#endif

void Check(const char* name, RECT input, RECT work, UINT dpi,
           std::optional<RECT> expected) {
  for (int i = 0; i < 100; ++i) {
    const auto rect = NormalizeNormalWindowRect(input, work, dpi);
    if (rect.has_value() != expected.has_value() ||
        (rect && (rect->left != expected->left || rect->top != expected->top ||
                  rect->right != expected->right ||
                  rect->bottom != expected->bottom))) {
      std::fprintf(stderr, "FAIL %s iteration %d\n", name, i);
      std::exit(1);
    }
    if (!rect) break;
    input = *rect;
  }
  std::printf("PASS %s\n", name);
}
}  // namespace

int main() {
  constexpr RECT historical{756, 265, 756 + 2568, 265 + 1444};
  constexpr RECT work{0, 0, 2560, 1368};
  constexpr RECT other{0, 0, 2560, 1392};
  constexpr RECT legacy{0, 0, 640, 360};
  Check("4K unchanged", historical, {0, 0, 3840, 2064}, 192, historical);
  Check("4K to 1440p 1392", historical, other, 96, other);
  Check("4K to 1440p 1368", historical, work, 144, work);
  Check("negative left overflow", {-35, 0, 2533, 1444}, work, 120, work);
  Check("125 percent", legacy, work, 120, RECT{0, 0, 1600, 900});
  Check("150 percent", legacy, work, 144, RECT{0, 0, 1920, 1080});
  Check("minimum capped", legacy, work, 192, work);
  Check("missing DPI", legacy, work, 0, RECT{0, 0, 1280, 720});
  Check("position only", {2120, 800, 4040, 1880}, work, 144,
        RECT{640, 288, 2560, 1368});
  constexpr RECT negative{-1850, -350, -250, 550};
  Check("negative display", negative, {-1920, -400, 0, 640}, 120, negative);
  Check("display removed", negative, work, 120, RECT{0, 0, 1600, 900});
  Check("edge taskbars", legacy, {48, 64, 1920, 1080}, 96,
        RECT{48, 64, 1328, 784});
  Check("extreme span", {LONG_MIN, LONG_MIN, LONG_MAX, LONG_MAX},
        work, UINT_MAX, work);
  Check("extreme origin", {LONG_MAX - 1, LONG_MIN, LONG_MAX, LONG_MIN + 1},
        work, 96, RECT{1280, 0, 2560, 720});
  Check("zero width", {1, 2, 1, 500}, work, 96, std::nullopt);
  Check("negative height", {0, LONG_MAX, 5, LONG_MIN}, work, 96, std::nullopt);
  Check("empty work area", historical, {}, 96, std::nullopt);
  Check("invalid work extent", legacy, {LONG_MIN, 0, LONG_MAX, 1}, 96,
        std::nullopt);
#ifdef VELA_TEST_CHILD_WINDOW
  if (!CheckChildWindow()) {
    std::fprintf(stderr, "FAIL hidden child geometry\n");
    return 1;
  }
  std::puts("PASS hidden child geometry");
#endif
}
