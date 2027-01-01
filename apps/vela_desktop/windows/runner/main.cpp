#include <winsock2.h>

#include <flutter/dart_project.h>
#include <flutter/standard_message_codec.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>
#include <ole2.h>

#include <algorithm>
#include <array>
#include <charconv>
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <limits>
#include <sstream>
#include <string_view>

#include "flutter_window.h"
#include "utils.h"
#include "vulkan_probe.h"

#pragma comment(lib, "Ws2_32.lib")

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
    if (*values[2] < 640 || *values[3] < 360 || right > max || bottom > max) {
      return std::nullopt;
    }
    return StoredWindowBounds{
        {*values[0], *values[1], static_cast<LONG>(right), static_cast<LONG>(bottom)},
        *maximized};
  }

  std::string_view input_;
};

std::optional<StoredWindowBounds> ReadInitialWindowBounds(
    const std::filesystem::path& data_dir) {
  if (data_dir.empty()) return std::nullopt;
  std::ifstream file(data_dir / L"vela_settings.json", std::ios::binary);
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
  auto bounds = SettingsReader(contents).Read();
  if (!bounds) return std::nullopt;
  // SW_SHOWMAXIMIZED still needs a safe normal placement for SW_RESTORE.
  const auto normal = NormalizeWindowBoundsForMonitor(bounds->rect);
  if (!normal) return std::nullopt;
  bounds->rect = *normal;
  return bounds;
}

constexpr wchar_t kMutexSessionEnv[] = L"VELA_STARTUP_MUTEX_SESSION";
constexpr size_t kTokenLength = 64;
constexpr size_t kMaxFrameBytes = 128 * 1024;
constexpr ULONGLONG kForwardBudgetMs = 3200;

struct StartupEndpoint {
  DWORD pid = 0;
  unsigned short port = 0;
  std::string token;
};

std::optional<StartupEndpoint> ReadStartupEndpoint(
    const std::filesystem::path& path, DWORD session) {
  std::ifstream file(path, std::ios::binary);
  if (!file) return std::nullopt;
  std::array<char, 96> bytes{};
  file.read(bytes.data(), bytes.size());
  if (file.bad() || file.gcount() == static_cast<std::streamsize>(bytes.size())) {
    return std::nullopt;
  }
  std::istringstream fields(
      std::string(bytes.data(), static_cast<size_t>(file.gcount())));
  StartupEndpoint endpoint;
  std::string extra;
  DWORD actual_session = 0;
  if (!(fields >> endpoint.pid >> endpoint.port >> endpoint.token) ||
      (fields >> extra) || endpoint.port == 0 ||
      endpoint.pid == 0 || endpoint.pid == ::GetCurrentProcessId() ||
      !::ProcessIdToSessionId(endpoint.pid, &actual_session) ||
      actual_session != session || endpoint.token.size() != kTokenLength ||
      endpoint.token.find_first_not_of("0123456789abcdef") != std::string::npos) {
    return std::nullopt;
  }
  return endpoint;
}

bool WaitForSocket(SOCKET socket, bool reading, ULONGLONG deadline) {
  const auto now = ::GetTickCount64();
  if (now >= deadline) return false;
  const auto remaining = static_cast<long>(deadline - now);
  timeval timeout{remaining / 1000, (remaining % 1000) * 1000};
  fd_set ready, failed;
  FD_ZERO(&ready);
  FD_ZERO(&failed);
  FD_SET(socket, &ready);
  FD_SET(socket, &failed);
  return ::select(0, reading ? &ready : nullptr, reading ? nullptr : &ready,
                  &failed, &timeout) > 0 &&
      FD_ISSET(socket, &ready) && !FD_ISSET(socket, &failed);
}

enum class ForwardResult { unavailable, rejected, accepted };

ForwardResult ExchangeLaunch(SOCKET socket, const StartupEndpoint& endpoint,
                             const std::string& arguments, ULONGLONG deadline) {
  u_long nonblocking = 1;
  if (::ioctlsocket(socket, FIONBIO, &nonblocking) != 0) {
    return ForwardResult::unavailable;
  }
  sockaddr_in address{};
  address.sin_family = AF_INET;
  address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  address.sin_port = htons(endpoint.port);
  if (::connect(socket, reinterpret_cast<const sockaddr*>(&address),
                sizeof(address)) != 0 &&
      (::WSAGetLastError() != WSAEWOULDBLOCK ||
       !WaitForSocket(socket, false, deadline))) {
    return ForwardResult::unavailable;
  }

  // Grant before Dart handles the activation, then renew after its ACK.
  ::AllowSetForegroundWindow(endpoint.pid);
  const auto size = htonl(static_cast<u_long>(endpoint.token.size() + arguments.size()));
  std::string frame(reinterpret_cast<const char*>(&size), sizeof(size));
  frame += endpoint.token;
  frame += arguments;
  size_t sent = 0;
  while (sent < frame.size() && WaitForSocket(socket, false, deadline)) {
    const auto count = ::send(socket, frame.data() + sent,
                              static_cast<int>(frame.size() - sent), 0);
    if (count <= 0) break;
    sent += count;
  }
  char ack = 0;
  if (sent == frame.size() && WaitForSocket(socket, true, deadline) &&
      ::recv(socket, &ack, 1, 0) == 1 && ack == 1) {
    ::AllowSetForegroundWindow(endpoint.pid);
    return ForwardResult::accepted;
  }
  // A complete request may already have been queued. Do not retransmit it.
  return sent == frame.size() ? ForwardResult::rejected
                              : ForwardResult::unavailable;
}

std::wstring StartupMutexName(const std::filesystem::path& data_dir) {
  auto key = data_dir.lexically_normal().make_preferred().native();
  ::CharLowerBuffW(key.data(), static_cast<DWORD>(key.size()));
  uint64_t hash = 14695981039346656037ull;
  for (const auto unit : key) {
    hash ^= unit;
    hash *= 1099511628211ull;
  }
  return L"Local\\VelaDesktopStartup-" + std::to_wstring(hash);
}

std::string EncodeLaunchArguments(const std::vector<std::string>& arguments) {
  std::string encoded;
  for (const auto& argument : arguments) {
    // Relative paths belong to the launcher's working directory. Keep
    // absolute paths exactly as supplied by CommandLineToArgvW.
    const auto path = std::filesystem::u8path(argument);
    std::error_code error;
    if (!argument.empty() && argument.find("://") == std::string::npos &&
        !path.is_absolute()) {
      const auto resolved = std::filesystem::absolute(path, error);
      encoded += error ? argument : Utf8FromUtf16(resolved.c_str());
    } else {
      encoded += argument;
    }
    encoded.push_back('\0');
  }
  return encoded;
}

class StartupInstanceGuard {
 public:
  ~StartupInstanceGuard() {
    if (owned_) ::ReleaseMutex(mutex_);
    if (mutex_) ::CloseHandle(mutex_);
  }

  bool ShouldExit(const std::filesystem::path& data_dir,
                  const std::vector<std::string>& arguments) {
    ::SetEnvironmentVariableW(kMutexSessionEnv, nullptr);
    if (data_dir.empty()) return false;
    const auto marker =
        ::GetFileAttributesW((data_dir / L"vela_multi_instance.flag").c_str());
    if (marker != INVALID_FILE_ATTRIBUTES && !(marker & FILE_ATTRIBUTE_DIRECTORY)) {
      return false;
    }
    DWORD session = 0;
    if (!::ProcessIdToSessionId(::GetCurrentProcessId(), &session)) return false;
    mutex_ = ::CreateMutexW(nullptr, TRUE, StartupMutexName(data_dir).c_str());
    const DWORD creation_status = ::GetLastError();
    if (!mutex_) return false;
    if (creation_status != ERROR_ALREADY_EXISTS) {
      Own(session);
      return false;
    }

    const auto encoded = EncodeLaunchArguments(arguments);
    if (encoded.size() > kMaxFrameBytes - kTokenLength) return false;
    const auto endpoint_path = data_dir /
        (L"vela_single_instance_" + std::to_wstring(session) + L".ipc");
    const auto deadline = ::GetTickCount64() + kForwardBudgetMs;
    WSADATA winsock{};
    if (::WSAStartup(MAKEWORD(2, 2), &winsock) != 0) return false;
    bool forwarded = false;
    while (true) {
      const auto now = ::GetTickCount64();
      const DWORD wait_ms = now < deadline
          ? static_cast<DWORD>((std::min)(deadline - now, 40ull)) : 0;
      const DWORD status = ::WaitForSingleObject(mutex_, wait_ms);
      if (status == WAIT_OBJECT_0 || status == WAIT_ABANDONED) {
        // The original owner exited. This thread atomically becomes primary.
        Own(session);
        break;
      }
      if (status != WAIT_TIMEOUT || ::GetTickCount64() >= deadline) break;
      const auto endpoint = ReadStartupEndpoint(endpoint_path, session);
      if (!endpoint) continue;
      const SOCKET socket = ::socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
      if (socket == INVALID_SOCKET) break;
      const auto result = ExchangeLaunch(socket, *endpoint, encoded, deadline);
      ::closesocket(socket);
      if (result == ForwardResult::unavailable) continue;
      forwarded = result == ForwardResult::accepted;
      if (!forwarded) {
        const DWORD after_exchange = ::WaitForSingleObject(mutex_, 0);
        if (after_exchange == WAIT_OBJECT_0 || after_exchange == WAIT_ABANDONED) {
          Own(session);
        }
      }
      break;
    }
    ::WSACleanup();
    // A live but unresponsive owner retains its mutex and endpoint. Let this
    // launch proceed independently so it cannot strand the user's files.
    return forwarded;
  }

 private:
  void Own(DWORD session) {
    owned_ = true;
    ::SetEnvironmentVariableW(kMutexSessionEnv, std::to_wstring(session).c_str());
  }

  HANDLE mutex_ = nullptr;
  bool owned_ = false;
};

BOOL CALLBACK ActivateLaunchWindow(HWND window, LPARAM parameter) {
  DWORD owner = 0;
  wchar_t class_name[64]{};
  ::GetWindowThreadProcessId(window, &owner);
  if (owner != static_cast<DWORD>(parameter) ||
      !::IsWindowVisible(window) ||
      !::GetClassNameW(window, class_name, ARRAYSIZE(class_name)) ||
      std::wstring_view(class_name) != L"VELA_RUNNER_WIN32_WINDOW") {
    return TRUE;
  }
  if (::IsIconic(window)) ::ShowWindowAsync(window, SW_RESTORE);
  ::SetForegroundWindow(window);
  return FALSE;
}

constexpr std::string_view kProbeArg = "--vela-startup-probe=";
using Handle = std::unique_ptr<void, decltype(&CloseHandle)>;
using PacketView = std::unique_ptr<StartupProbePacket, decltype(&UnmapViewOfFile)>;

PacketView MapPacket(HANDLE mapping) {
  return PacketView(static_cast<StartupProbePacket*>(
      MapViewOfFile(mapping, FILE_MAP_WRITE, 0, 0, sizeof(StartupProbePacket))),
      UnmapViewOfFile);
}

int RunProbe(std::string_view arg) {
  uintptr_t raw = 0;
  const auto end = arg.data() + arg.size();
  const auto parsed = std::from_chars(arg.data() + kProbeArg.size(), end, raw);
  if (parsed.ec != std::errc{} || parsed.ptr != end || !raw) return 2;
  HANDLE mapping = reinterpret_cast<HANDLE>(raw);
  DWORD flags = 0;
  if (!GetHandleInformation(mapping, &flags) || !(flags & HANDLE_FLAG_INHERIT) ||
      !SetHandleInformation(mapping, HANDLE_FLAG_INHERIT, 0)) return 3;
  auto packet = MapPacket(mapping);
  if (!packet || packet->marker != StartupProbePacket::kPending ||
      packet->size) return 4;
  SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX);
  auto map = vela::BuildStartupEnvironmentMap({}, 0, L"isolated");
  if (map.empty()) return 5;
  auto data = flutter::StandardMessageCodec::GetInstance().EncodeMessage(
      flutter::EncodableValue(std::move(map)));
  if (!data || data->empty() || data->size() > sizeof(packet->payload)) return 6;
  std::memcpy(packet->payload, data->data(), data->size());
  packet->size = static_cast<DWORD>(data->size());
  packet->marker = StartupProbePacket::kReady;
  return 0;
}

}  // namespace

// The Vulkan loader runs third-party initialization code which can terminate
// its process. Inherit just one anonymous mapping, never the startup mutex.
std::optional<flutter::EncodableMap> ProbeInChild(
    ULONGLONG deadline, const std::function<bool()>& current) {
  std::wstring exe(32768, L'\0');
  const auto len = GetModuleFileNameW(nullptr, exe.data(),
                                      static_cast<DWORD>(exe.size()));
  if (!len || len >= exe.size()) return {};
  exe.resize(len);
  SECURITY_ATTRIBUTES sa{sizeof(sa), nullptr, TRUE};
  Handle mapping(CreateFileMappingW(INVALID_HANDLE_VALUE, &sa, PAGE_READWRITE,
                                   0, sizeof(StartupProbePacket), nullptr),
                 CloseHandle);
  if (!mapping) return {};
  auto packet = MapPacket(mapping.get());
  if (!packet) return {};
  new (packet.get()) StartupProbePacket;
  Handle job(CreateJobObjectW(nullptr, nullptr), CloseHandle);
  JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits{};
  limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
  if (!job || !SetInformationJobObject(job.get(), JobObjectExtendedLimitInformation,
                                       &limits, sizeof(limits))) return {};

  STARTUPINFOEXW start{};
  start.StartupInfo.cb = sizeof(start);
  SIZE_T size = 0;
  InitializeProcThreadAttributeList(nullptr, 2, 0, &size);
  std::vector<uint8_t> storage(size);
  start.lpAttributeList = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(storage.data());
  if (!size || !InitializeProcThreadAttributeList(start.lpAttributeList, 2, 0,
                                                  &size)) return {};
  std::unique_ptr<_PROC_THREAD_ATTRIBUTE_LIST, decltype(&DeleteProcThreadAttributeList)>
      attributes(start.lpAttributeList, DeleteProcThreadAttributeList);
  HANDLE shared = mapping.get(), group = job.get();
  if (!UpdateProcThreadAttribute(attributes.get(), 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                                 &shared, sizeof(shared), nullptr, nullptr) ||
      !UpdateProcThreadAttribute(attributes.get(), 0, PROC_THREAD_ATTRIBUTE_JOB_LIST,
                                 &group, sizeof(group), nullptr, nullptr)) return {};

  auto cmd = L"\"" + exe + L"\" --vela-startup-probe=" +
             std::to_wstring(reinterpret_cast<uintptr_t>(shared));
  PROCESS_INFORMATION child{};
  if (!current() || GetTickCount64() >= deadline) return {};
  if (!CreateProcessW(exe.c_str(), cmd.data(), nullptr, nullptr, TRUE,
                      EXTENDED_STARTUPINFO_PRESENT | CREATE_NO_WINDOW,
                      nullptr, nullptr, &start.StartupInfo, &child)) {
    PlanBLog(L"startup-env: create probe failed err=%lu", GetLastError());
    return {};
  }
  mapping.reset();  // The mapped view survives. Stop further inheritance now.
  Handle process(child.hProcess, CloseHandle);
  CloseHandle(child.hThread);
  for (;;) {
    const auto now = GetTickCount64();
    if (!current() || now >= deadline) return {};
    const auto wait = WaitForSingleObject(process.get(),
        static_cast<DWORD>(std::min<ULONGLONG>(50, deadline - now)));
    if (wait == WAIT_TIMEOUT) continue;
    DWORD code = STILL_ACTIVE;
    if (wait != WAIT_OBJECT_0 || !GetExitCodeProcess(process.get(), &code) ||
        !packet->Complete(code)) {
      PlanBLog(L"startup-env: probe pid=%lu failed exit=0x%08lx",
               child.dwProcessId, code);
      return {};
    }
    if (!current() || GetTickCount64() >= deadline) return {};
    auto value = flutter::StandardMessageCodec::GetInstance().DecodeMessage(
        packet->payload, packet->size);
    auto map = std::get_if<flutter::EncodableMap>(value.get());
    if (!map || map->empty()) return {};
    return std::move(*map);
  }
}

extern "C" __declspec(dllexport) void VelaActivatePrimaryFromLaunch() {
  ::EnumWindows(ActivateLaunchWindow, ::GetCurrentProcessId());
}

int APIENTRY wWinMain(_In_ HINSTANCE, _In_opt_ HINSTANCE,
                      _In_ wchar_t*, _In_ int) {
  auto command_line_arguments = GetCommandLineArguments();
  if (!command_line_arguments.empty() &&
      command_line_arguments.front().compare(0, kProbeArg.size(), kProbeArg) == 0) {
    return command_line_arguments.size() == 1 ? RunProbe(command_line_arguments.front()) : 2;
  }
  const auto data_dir = ResolveVelaDataDir();
  StartupInstanceGuard instance_guard;
  if (instance_guard.ShouldExit(data_dir, command_line_arguments)) return EXIT_SUCCESS;

  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  const HRESULT ole_result = ::OleInitialize(nullptr);
  if (FAILED(ole_result)) {
    PlanBLog(L"file drop: OLE initialization failed hr=%08lx",
             static_cast<unsigned long>(ole_result));
  }

  flutter::DartProject project(L"data");

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project, ReadInitialWindowBounds(data_dir));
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
  BOOL result;
  while ((result = ::GetMessage(&msg, nullptr, 0, 0)) > 0) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
    window.AfterDispatch();
  }

  if (result < 0) PlanBLog(L"GetMessage failed err=%lu", GetLastError());
  window.Destroy();
  if (SUCCEEDED(ole_result)) ::OleUninitialize();
  // The danmu_api sidecar is spawned as a child of this process; Windows does
  // not reap children when the parent exits. Terminate it on normal shutdown so
  // it cannot keep port 9321 or lock files during an uninstall/update.
  TerminateChildProcesses();
  return result == 0 ? EXIT_SUCCESS : EXIT_FAILURE;
}
