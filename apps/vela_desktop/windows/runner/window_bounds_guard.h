#ifndef RUNNER_WINDOW_BOUNDS_GUARD_H_
#define RUNNER_WINDOW_BOUNDS_GUARD_H_

#include <windows.h>

#include <algorithm>
#include <cstdint>
#include <limits>
#include <optional>

// Both rectangles are in signed physical screen coordinates. Only the
// logical minimum is DPI-scaled. Reject extents that SetWindowPos cannot take.
inline std::optional<RECT> NormalizeNormalWindowRect(
    const RECT& rect, const RECT& work, UINT dpi) {
  const int64_t width = static_cast<int64_t>(rect.right) - rect.left;
  const int64_t height = static_cast<int64_t>(rect.bottom) - rect.top;
  const int64_t work_width = static_cast<int64_t>(work.right) - work.left;
  const int64_t work_height = static_cast<int64_t>(work.bottom) - work.top;
  constexpr auto limit = (std::numeric_limits<int>::max)();
  if (width <= 0 || height <= 0 || work_width <= 0 || work_height <= 0 ||
      work_width > limit || work_height > limit) {
    return std::nullopt;
  }

  const int64_t scale = dpi == 0 ? 96 : dpi;
  const auto w = std::clamp(width, (std::min)(1280 * scale / 96, work_width),
                            work_width);
  const auto h = std::clamp(height, (std::min)(720 * scale / 96, work_height),
                            work_height);
  const auto x = std::clamp<int64_t>(rect.left, work.left, work.right - w);
  const auto y = std::clamp<int64_t>(rect.top, work.top, work.bottom - h);
  return RECT{static_cast<LONG>(x), static_cast<LONG>(y),
              static_cast<LONG>(x + w), static_cast<LONG>(y + h)};
}

#endif  // RUNNER_WINDOW_BOUNDS_GUARD_H_
