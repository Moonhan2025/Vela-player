#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>
#include <ole2.h>

#include <array>
#include <charconv>
#include <filesystem>
#include <fstream>
#include <limits>
#include <string_view>

#include "flutter_window.h"
#include "utils.h"

namespace {

// Bounded reader for the settings file. Validate the complete JSON document
// and extract only the five placement fields from its top-level windowBounds.
class SettingsReader {
 public:
  explicit SettingsReader(std::string_view input) : input_(input) {}

  std::optional<StoredWindowBounds> Read() {
    std::optional<StoredWindowBounds> bounds;
    bool seen = false;
    const bool valid = Object([&](std::string_view key) {
      if (key != "windowBounds") return SkipValue(1);
      if (seen) return false;
      seen = true;
      bounds = ReadBounds();
      return bounds.has_value();
    });
    Space();
    return valid && input_.empty() ? bounds : std::nullopt;
  }

 private:
  void Space() {
    while (!input_.empty() &&
           std::string_view(" \t\r\n").find(input_.front()) !=
               std::string_view::npos) {
      input_.remove_prefix(1);
    }
  }

  bool Take(std::string_view token) {
    Space();
    if (input_.substr(0, token.size()) != token) return false;
    input_.remove_prefix(token.size());
    return true;
  }

  std::optional<std::string_view> String() {
    if (!Take("\"")) return std::nullopt;
    const auto text = input_;
    while (!input_.empty()) {
      const unsigned char c = input_.front();
      input_.remove_prefix(1);
      if (c == '"') return text.substr(0, text.size() - input_.size() - 1);
      if (c < 0x20) return std::nullopt;
      if (c != '\\') continue;
      if (input_.empty()) return std::nullopt;
      const char escape = input_.front();
      input_.remove_prefix(1);
      if (escape == 'u') {
        if (input_.size() < 4 ||
            input_.substr(0, 4).find_first_not_of("0123456789abcdefABCDEF") !=
                std::string_view::npos) return std::nullopt;
        input_.remove_prefix(4);
      } else if (std::string_view("\"\\/bfnrt").find(escape) ==
                 std::string_view::npos) {
        return std::nullopt;
      }
    }
    return std::nullopt;
  }

  bool Digits() {
    const auto start = input_.size();
    while (!input_.empty() && input_.front() >= '0' && input_.front() <= '9') {
      input_.remove_prefix(1);
    }
    return start != input_.size();
  }

  std::string_view Number() {
    Space();
    const auto text = input_;
    if (!input_.empty() && input_.front() == '-') input_.remove_prefix(1);
    if (!input_.empty() && input_.front() == '0') {
      input_.remove_prefix(1);
    } else if (!Digits()) {
      return {};
    }
    if (!input_.empty() && input_.front() == '.') {
      input_.remove_prefix(1);
      if (!Digits()) return {};
    }
    if (!input_.empty() && (input_.front() == 'e' || input_.front() == 'E')) {
      input_.remove_prefix(1);
      if (!input_.empty() && (input_.front() == '+' || input_.front() == '-')) {
        input_.remove_prefix(1);
      }
      if (!Digits()) return {};
    }
    return text.substr(0, text.size() - input_.size());
  }

  template <typename Field>
  bool Object(Field field) {
    if (!Take("{")) return false;
    if (Take("}")) return true;
    do {
      const auto key = String();
      if (!key || !Take(":") || !field(*key)) return false;
    } while (Take(","));
    return Take("}");
  }

  bool SkipValue(int depth) {
    Space();
    if (input_.empty() || depth > 16) return false;
    switch (input_.front()) {
      case '{':
        return Object([&](std::string_view) { return SkipValue(depth + 1); });
      case '[':
        Take("[");
        if (Take("]")) return true;
        do {
          if (!SkipValue(depth + 1)) return false;
        } while (Take(","));
        return Take("]");
      case '"':
        return String().has_value();
      case 't':
        return Take("true");
      case 'f':
        return Take("false");
      case 'n':
        return Take("null");
      default:
        return !Number().empty();
    }
  }

  std::optional<StoredWindowBounds> ReadBounds() {
    constexpr std::array<std::string_view, 4> keys{
        "left", "top", "width", "height"};
    std::array<std::optional<LONG>, 4> values{};
    std::optional<bool> maximized;
    if (!Object([&](std::string_view key) {
          if (key == "maximized") {
            if (maximized) return false;
            if (Take("true")) maximized = true;
            else if (Take("false")) maximized = false;
            return maximized.has_value();
          }
          for (size_t i = 0; i < keys.size(); ++i) {
            if (keys[i] != key) continue;
            const auto raw = Number();
            if (values[i] || raw.empty()) return false;
            LONG number{};
            const auto end = raw.data() + raw.size();
            const auto result = std::from_chars(raw.data(), end, number);
            if (result.ec != std::errc{} || result.ptr != end) return false;
            values[i] = number;
            return true;
          }
          return SkipValue(2);
        })) return std::nullopt;
    if (!maximized || !values[0] || !values[1] || !values[2] || !values[3]) {
      return std::nullopt;
    }
    const auto right = static_cast<int64_t>(*values[0]) + *values[2];
    const auto bottom = static_cast<int64_t>(*values[1]) + *values[3];
    constexpr auto max = std::numeric_limits<LONG>::max();
    if (*values[2] < 900 || *values[3] < 600 || right > max || bottom > max) {
      return std::nullopt;
    }
    return StoredWindowBounds{
        {*values[0], *values[1], static_cast<LONG>(right), static_cast<LONG>(bottom)},
        *maximized};
  }

  std::string_view input_;
};

std::wstring ReadEnvironment(const wchar_t* name) {
  const DWORD size = GetEnvironmentVariableW(name, nullptr, 0);
  if (size == 0) return {};
  std::wstring value(size, L'\0');
  const DWORD length = GetEnvironmentVariableW(name, value.data(), size);
  if (length == 0 || length >= size) return {};
  value.resize(length);
  const auto first = value.find_first_not_of(L" \t\r\n");
  if (first == std::wstring::npos) return {};
  return value.substr(first, value.find_last_not_of(L" \t\r\n") - first + 1);
}

std::optional<StoredWindowBounds> ReadInitialWindowBounds() {
  std::filesystem::path data_dir = ReadEnvironment(L"LOCALAPPDATA");
  if (data_dir.empty()) {
    const auto profile = ReadEnvironment(L"USERPROFILE");
    if (!profile.empty()) {
      data_dir = std::filesystem::path(profile) / L"AppData" / L"Local";
    } else {
      std::error_code error;
      data_dir = std::filesystem::temp_directory_path(error);
      if (error) return std::nullopt;
    }
  }
  std::ifstream file(data_dir / L"Vela" / L"vela_settings.json",
                     std::ios::binary);
  if (!file) return std::nullopt;
  constexpr size_t max_bytes = 64 * 1024;
  std::string contents(max_bytes + 1, '\0');
  file.read(contents.data(), contents.size());
  if (file.bad() || file.gcount() > max_bytes) return std::nullopt;
  contents.resize(static_cast<size_t>(file.gcount()));
  if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, contents.data(),
                         static_cast<int>(contents.size()), nullptr, 0) == 0) {
    return std::nullopt;
  }
  const auto bounds = SettingsReader(contents).Read();
  return bounds && CanRestoreWindowBounds(bounds->rect) ? bounds : std::nullopt;
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Single-instance guard: a second Vela process would spawn a second Plan B
  // video-host popup window that leaks a stale black patch over the desktop.
  // The mutex stays session-local on purpose: an agent/service session must
  // not block the interactive user's instance.
  HANDLE instance_mutex =
      ::CreateMutexW(nullptr, TRUE, L"VelaDesktopSingleInstanceMutex");
  if (instance_mutex == nullptr) {
    PlanBLog(L"single-instance: CreateMutex failed err=%lu", ::GetLastError());
  } else if (::GetLastError() == ERROR_ALREADY_EXISTS) {
    HWND existing = ::FindWindowW(L"VELA_RUNNER_WIN32_WINDOW", nullptr);
    const bool hung = existing != nullptr && ::IsHungAppWindow(existing);
    PlanBLog(L"single-instance: duplicate launch, existing=%p hung=%d",
             existing, hung ? 1 : 0);
    if (existing != nullptr) {
      if (hung) {
        ::MessageBoxW(
            nullptr,
            L"Vela is already running but is not responding.\n"
            L"Please end vela_desktop.exe in Task Manager and try again.",
            L"Vela", MB_OK | MB_ICONWARNING | MB_SETFOREGROUND);
      } else {
        if (::IsIconic(existing)) {
          ::ShowWindow(existing, SW_RESTORE);
        }
        ::SetForegroundWindow(existing);
        ::FlashWindow(existing, TRUE);
      }
    } else {
      // The first instance may still be creating its window; give it a moment
      // before giving up, but do not block the user's launch with a dialog.
      for (int attempt = 0; attempt < 40 && existing == nullptr; ++attempt) {
        ::Sleep(50);
        existing = ::FindWindowW(L"VELA_RUNNER_WIN32_WINDOW", nullptr);
      }
      if (existing != nullptr && !::IsHungAppWindow(existing)) {
        if (::IsIconic(existing)) {
          ::ShowWindow(existing, SW_RESTORE);
        }
        ::SetForegroundWindow(existing);
      }
    }
    ::CloseHandle(instance_mutex);
    return EXIT_SUCCESS;
  }

  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  const HRESULT ole_result = ::OleInitialize(nullptr);
  if (FAILED(ole_result)) {
    PlanBLog(L"file drop: OLE initialization failed hr=%08lx",
             static_cast<unsigned long>(ole_result));
  }

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project, ReadInitialWindowBounds());
  const Win32Window::Size size(1280, 720);
  HMONITOR monitor = ::MonitorFromPoint(POINT{0, 0}, MONITOR_DEFAULTTOPRIMARY);
  RECT work_area{0, 0, static_cast<LONG>(size.width),
                 static_cast<LONG>(size.height)};
  MONITORINFO mi{};
  mi.cbSize = sizeof(mi);
  if (monitor != nullptr && ::GetMonitorInfoW(monitor, &mi)) {
    work_area = mi.rcWork;
  } else {
    ::SystemParametersInfoW(SPI_GETWORKAREA, 0, &work_area, 0);
  }
  const UINT dpi =
      monitor != nullptr ? ::FlutterDesktopGetDpiForMonitor(monitor) : 96;
  const double scale_factor = dpi > 0 ? (dpi / 96.0) : 1.0;
  const long work_w = work_area.right - work_area.left;
  const long work_h = work_area.bottom - work_area.top;
  const long win_w = static_cast<long>(size.width * scale_factor);
  const long win_h = static_cast<long>(size.height * scale_factor);
  long phys_x = work_area.left + (work_w - win_w) / 2;
  long phys_y = work_area.top + (work_h - win_h) / 2;
  if (phys_x < work_area.left) phys_x = work_area.left;
  if (phys_y < work_area.top) phys_y = work_area.top;
  const long logical_x_raw = static_cast<long>(phys_x / scale_factor);
  const long logical_y_raw = static_cast<long>(phys_y / scale_factor);
  const unsigned int logical_x =
      logical_x_raw > 0 ? static_cast<unsigned int>(logical_x_raw) : 0u;
  const unsigned int logical_y =
      logical_y_raw > 0 ? static_cast<unsigned int>(logical_y_raw) : 0u;
  Win32Window::Point origin(logical_x, logical_y);
  if (!window.Create(L"Vela", origin, size)) {
    window.Destroy();
    if (SUCCEEDED(ole_result)) ::OleUninitialize();
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  window.Destroy();
  if (SUCCEEDED(ole_result)) ::OleUninitialize();
  // The danmu_api sidecar is spawned as a child of this process; Windows does
  // not reap children when the parent exits. Terminate it on normal shutdown so
  // it cannot keep port 9321 or lock files during an uninstall/update.
  TerminateChildProcesses();
  return EXIT_SUCCESS;
}
