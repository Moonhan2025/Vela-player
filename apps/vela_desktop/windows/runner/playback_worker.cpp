#include <atomic>

namespace vela::playback {
// A read may observe death before Dart asks us to close. A launch failure
// also sets Connection::closing, but is not a parent close request.
struct WorkerExitEvidence {
  std::atomic<bool> requested{false};
  std::atomic<bool> signal_first{false};

  void Signal() {
    if (!requested.load()) signal_first.store(true);
  }

  template <typename Read>
  bool ReadBeforeRelease(bool resumed, bool owned, bool signaled, Read read) {
    if (!owned || !signaled) return false;
    Signal();
    return resumed && signal_first.load() && read();
  }
};
}  // namespace vela::playback

// The transport test exercises the same ordering without linking Flutter.
#ifndef VELA_WORKER_EXIT_POLICY_ONLY
#include "playback_worker.h"
#include "utils.h"

#include <flutter/dart_project.h>
#include <flutter/flutter_engine.h>

#include <cwchar>
#include <mutex>
#include <new>
#include <optional>
#include <string>
#include <thread>
#include <utility>

namespace vela::playback {
namespace {
constexpr uint32_t kWireVersion = 0x56505701;
using View = std::unique_ptr<Page, decltype(&UnmapViewOfFile)>;

std::wstring ImagePath() {
  std::wstring exe(32768, L'\0');
  const auto n = GetModuleFileNameW(nullptr, exe.data(), static_cast<DWORD>(exe.size()));
  if (!n || n >= exe.size()) return {};
  exe.resize(n);
  return exe;
}

bool OwnedBy(HWND hwnd, DWORD pid, std::wstring_view expected) {
  DWORD actual = 0;
  wchar_t name[80]{};
  return hwnd && pid && GetWindowThreadProcessId(hwnd, &actual) &&
         actual == pid && GetClassNameW(hwnd, name, ARRAYSIZE(name)) &&
         name == expected;
}

bool ValidHost(HWND window, HWND video, DWORD pid) {
  return OwnedBy(window, pid, L"VELA_RUNNER_WIN32_WINDOW") &&
         OwnedBy(video, pid, L"VELA_PLAN_B_VIDEO_HOST");
}

View Map(HANDLE section, DWORD access) {
  return View(static_cast<Page*>(MapViewOfFile(section, access, 0, 0, sizeof(Page))),
              UnmapViewOfFile);
}

bool Allocate(Handle& section, View& view, bool read_only) {
  section.reset(CreateFileMappingW(INVALID_HANDLE_VALUE, nullptr, PAGE_READWRITE,
                                   0, sizeof(Page), nullptr));
  if (!section) return false;
  view = Map(section.get(), FILE_MAP_WRITE);
  if (!view) return false;
  new (view.get()) Page;
  if (read_only) view = Map(section.get(), FILE_MAP_READ);
  return view != nullptr;
}

// Only the Dart endpoint accesses the queues. The supervisor owns the job,
// child handles and launch record and never calls the UI or the Dart engine.
struct Connection {
  Handle commands{nullptr, CloseHandle};
  Handle events{nullptr, CloseHandle};
  View tx{nullptr, UnmapViewOfFile};
  View rx{nullptr, UnmapViewOfFile};
  std::optional<Endpoint> messages;
  HWND window = nullptr;
  HWND video = nullptr;
  Child child;
  Handle parent{nullptr, CloseHandle};
  std::atomic<DWORD> launched{0};
  std::atomic<bool> closing{false};
  std::atomic<bool> finished{false};
  mutable WorkerExitEvidence evidence;
  ULONGLONG close_deadline = 0;

  bool Connected() const {
    if (closing.load() || finished.load()) return false;
    // A starting worker can accept messages even before its engine is live.
    if (!launched.load() && !parent) return true;
    const DWORD wait = WaitForSingleObject(parent ? parent.get() : child.process.get(), 0);
    if (!parent && wait == WAIT_OBJECT_0) evidence.Signal();
    return wait == WAIT_TIMEOUT;
  }

  bool Reaped() const {
    // A wait failure is not evidence of death. Retain the process handle
    // after timeout so that later Close calls can safely check it again.
    return finished.load() && (!child.process ||
           WaitForSingleObject(child.process.get(), 0) == WAIT_OBJECT_0);
  }

  bool Prepare(HWND owner, HWND host) {
    window = owner;
    video = host;
    if (!child.Prepare() || !Allocate(commands, tx, false) ||
        !Allocate(events, rx, true)) return false;
    messages.emplace(*tx, *rx);
    return true;
  }

  bool Start(bool compatibility) {
    HANDLE raw = nullptr;
    if (!DuplicateHandle(GetCurrentProcess(), commands.get(), GetCurrentProcess(),
                         &raw, FILE_MAP_READ, TRUE, 0)) return false;
    Handle inherited(raw, CloseHandle);
    const bool started = child.Start(inherited.get(), true, compatibility,
                                     [this] { return !closing.load(); });
    inherited.reset();
    commands.reset();
    if (!started || closing.load()) return false;
    HANDLE response = nullptr;
    if (!DuplicateHandle(GetCurrentProcess(), events.get(), child.process.get(),
                         &response, FILE_MAP_WRITE, FALSE, 0)) return false;
    events.reset();
    tx->launch = {kWireVersion, GetCurrentProcessId(), child.pid,
                  reinterpret_cast<uintptr_t>(window),
                  reinterpret_cast<uintptr_t>(video),
                  reinterpret_cast<uintptr_t>(response)};
    launched.store(child.pid);
    if (closing.load() || ResumeThread(child.thread.get()) != 1) return false;
    child.thread.reset();
    return true;
  }

  void Supervise(bool compatibility) {
    bool ready = false;
    try {
      ready = Start(compatibility);
    } catch (...) {
      ready = false;
    }
    if (!ready) closing.store(true);
    DWORD pid = 0, code = 0;
    bool known = false;
    const wchar_t* before = L"unknown";
    bool requested = evidence.requested.load();
    if (child.process) {
      while (ready && !closing.load() &&
             WaitForSingleObject(child.process.get(), 10) == WAIT_TIMEOUT) {}
      const bool owned = child.pid && GetProcessId(child.process.get()) == child.pid;
      if (owned) pid = child.pid;
      const DWORD wait = owned ? WaitForSingleObject(child.process.get(), 0) : WAIT_FAILED;
      if (wait == WAIT_OBJECT_0) before = L"signaled";
      if (wait == WAIT_TIMEOUT) before = L"live";
      known = evidence.ReadBeforeRelease(ready, owned, wait == WAIT_OBJECT_0, [&] {
        return GetExitCodeProcess(child.process.get(), &code) &&
               code != static_cast<DWORD>(STILL_ACTIVE);
      });
      requested = evidence.requested.load();
      // The job is private and non-inheritable. Kill-on-close applies even if
      // cancellation raced CreateProcess or the engine never serviced a command.
      child.job.reset();
      WaitForSingleObject(child.process.get(), static_cast<DWORD>(kStopBudgetMs));
    } else {
      child.job.reset();
    }
    // Only report the snapshot above. Job cleanup can itself signal the child.
    // Finish logging before normal shutdown can release static log storage.
    try {
      wchar_t identity[16] = L"unknown", raw[16] = L"unknown";
      if (pid) swprintf_s(identity, L"%lu", pid);
      if (known) swprintf_s(raw, L"0x%08lx", code);
      PlanBLog(L"worker pid=%ls before_job=%ls close_requested=%d exit=%ls",
               identity, before, static_cast<int>(requested), raw);
    } catch (...) {
      // A logging allocation failure must not terminate the detached thread.
    }
    finished.store(true);
  }

  bool Attach(uintptr_t handle) {
    DWORD flags = 0;
    BOOL in_job = FALSE;
    const auto raw = reinterpret_cast<HANDLE>(handle);
    if (!GetHandleInformation(raw, &flags) || !(flags & HANDLE_FLAG_INHERIT)) return false;
    Handle mapping(raw, CloseHandle);
    if (!SetHandleInformation(mapping.get(), HANDLE_FLAG_INHERIT, 0) ||
        !IsProcessInJob(GetCurrentProcess(), nullptr, &in_job) || !in_job) return false;
    rx = Map(mapping.get(), FILE_MAP_READ);
    if (!rx) return false;
    const Launch request = rx->launch;
    if (request.version != kWireVersion || request.child != GetCurrentProcessId() ||
        request.parent == request.child || !request.response) return false;
    window = reinterpret_cast<HWND>(request.window);
    video = reinterpret_cast<HWND>(request.video);
    if (!ValidHost(window, video, request.parent)) return false;
    parent.reset(OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION,
                             FALSE, request.parent));
    std::wstring owner(32768, L'\0');
    DWORD length = static_cast<DWORD>(owner.size());
    if (!parent || !QueryFullProcessImageNameW(parent.get(), 0, owner.data(), &length) ||
        !length || _wcsicmp(owner.c_str(), ImagePath().c_str()) != 0) return false;
    // A hand-crafted command line, job or mapping is insufficient. The real
    // owner must confirm the still-live launch PID for its own video window.
    DWORD_PTR granted = 0;
    if (!SendMessageTimeoutW(window, kWorkerHandshake, request.child,
                             reinterpret_cast<LPARAM>(video),
                             SMTO_ABORTIFHUNG | SMTO_BLOCK | SMTO_ERRORONEXIT,
                             3000, &granted) || granted != 1) return false;
    Handle response(reinterpret_cast<HANDLE>(request.response), CloseHandle);
    tx = Map(response.get(), FILE_MAP_WRITE);
    if (!tx || tx->written.load() || tx->consumed.load()) return false;
    messages.emplace(*tx, *rx);
    return true;
  }
};

struct Manager {
  std::mutex mutex;
  HWND window = nullptr;
  HWND video = nullptr;
  std::shared_ptr<Connection> link;

  int Close() {
    if (!link) return 1;
    if (!link->parent) link->evidence.requested.store(true);
    link->closing.store(true);
    if (!link->close_deadline) {
      link->close_deadline = GetTickCount64() + kStopBudgetMs;
    }
    if (link->parent) return 1;  // Child: the engine loop now owns shutdown.
    if (!link->Reaped()) {
      return GetTickCount64() < link->close_deadline ? 0 : -1;
    }
    link.reset();
    return 1;
  }
};

Manager manager;
uint8_t scratch[kPacketLimit];

int RunEngine(Connection& connection) {
  SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX);
  flutter::DartProject project(L"data");
  flutter::FlutterEngine engine(project);
  if (!engine.Run("velaPlaybackWorker")) return 5;
  const HANDLE owner = connection.parent.get();
  while (!connection.closing.load()) {
    MSG msg{};
    for (int n = 0; n < 64 && PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE); ++n) {
      if (msg.message == WM_QUIT) return 6;
      TranslateMessage(&msg);
      DispatchMessageW(&msg);
    }
    engine.ProcessMessages();
    const DWORD wait = MsgWaitForMultipleObjects(1, &owner, FALSE, 8, QS_ALLINPUT);
    if (wait == WAIT_OBJECT_0 || wait == WAIT_FAILED) return 7;
  }
  engine.ShutDown();
  return 0;
}
}  // namespace

bool Child::Prepare() {
  job.reset(CreateJobObjectW(nullptr, nullptr));
  JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits{};
  limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
  return job && SetInformationJobObject(job.get(), JobObjectExtendedLimitInformation,
                                       &limits, sizeof(limits));
}

bool Child::Start(HANDLE mapping, bool playback, bool compatibility,
                  const std::function<bool()>& current) {
  const auto exe = ImagePath();
  if (exe.empty() || !job) return false;
  STARTUPINFOEXW start{};
  start.StartupInfo.cb = sizeof(start);
  SIZE_T size = 0;
  InitializeProcThreadAttributeList(nullptr, 2, 0, &size);
  std::vector<uint8_t> storage(size);
  start.lpAttributeList = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(storage.data());
  if (!size || !InitializeProcThreadAttributeList(start.lpAttributeList, 2, 0,
                                                  &size)) return false;
  std::unique_ptr<_PROC_THREAD_ATTRIBUTE_LIST, decltype(&DeleteProcThreadAttributeList)>
      attributes(start.lpAttributeList, DeleteProcThreadAttributeList);
  HANDLE group = job.get();
  if (!UpdateProcThreadAttribute(attributes.get(), 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                                 &mapping, sizeof(mapping), nullptr, nullptr) ||
      !UpdateProcThreadAttribute(attributes.get(), 0, PROC_THREAD_ATTRIBUTE_JOB_LIST,
                                 &group, sizeof(group), nullptr, nullptr)) return false;

  auto cmd = L"\"" + exe + (playback ? L"\" --vela-playback-worker="
                                     : L"\" --vela-startup-probe=") +
             std::to_wstring(reinterpret_cast<uintptr_t>(mapping));
  DWORD flags = EXTENDED_STARTUPINFO_PRESENT | CREATE_NO_WINDOW;
  if (playback) flags |= CREATE_SUSPENDED;
  std::vector<wchar_t> environment;
  if (compatibility) {
    std::unique_ptr<wchar_t, decltype(&FreeEnvironmentStringsW)> original(
        GetEnvironmentStringsW(), FreeEnvironmentStringsW);
    if (!original) return false;
    environment = CompatibilityBlock(original.get());
    flags |= CREATE_UNICODE_ENVIRONMENT;
  }
  PROCESS_INFORMATION info{};
  if (!current() ||
      !CreateProcessW(exe.c_str(), cmd.data(), nullptr, nullptr, TRUE, flags,
                      compatibility ? environment.data() : nullptr,
                      nullptr, &start.StartupInfo, &info)) return false;
  process.reset(info.hProcess);
  thread.reset(info.hThread);
  pid = info.dwProcessId;
  return true;
}

int RunPlaybackWorker(std::string_view argument) {
  const auto handle = WorkerHandle(argument);
  if (!handle) return 2;
  try {
    auto connection = std::make_shared<Connection>();
    if (!connection->Attach(handle)) return 3;
    {
      std::lock_guard<std::mutex> lock(manager.mutex);
      manager.link = connection;
    }
    return RunEngine(*connection);
  } catch (...) {
    return 4;
  }
}

void RegisterHost(HWND window, HWND video) {
  std::lock_guard<std::mutex> lock(manager.mutex);
  manager.window = window;
  manager.video = video;
}

bool ConfirmWorker(WPARAM pid, LPARAM video) {
  std::lock_guard<std::mutex> lock(manager.mutex);
  const auto& link = manager.link;
  return pid && link && !link->parent && link->launched.load() == pid &&
         link->Connected() && link->window == manager.window &&
         link->video == manager.video && manager.video == reinterpret_cast<HWND>(video);
}

int StopForWindowClose() {
  std::lock_guard<std::mutex> lock(manager.mutex);
  manager.window = manager.video = nullptr;
  return manager.Close();
}

}  // namespace vela::playback

using namespace vela::playback;

extern "C" int32_t __cdecl VelaWorkerStart(int64_t wid, int32_t compatibility) {
  if (!wid || (compatibility != 0 && compatibility != 1)) return -1;
  try {
    std::lock_guard<std::mutex> lock(manager.mutex);
    if (manager.link || manager.video != reinterpret_cast<HWND>(wid) ||
        !ValidHost(manager.window, manager.video, GetCurrentProcessId())) return -1;
    auto link = std::make_shared<Connection>();
    if (!link->Prepare(manager.window, manager.video)) return -1;
    std::thread([link, compatibility] { link->Supervise(compatibility == 1); }).detach();
    manager.link = std::move(link);
    return 1;
  } catch (...) {
    return -1;
  }
}

extern "C" int64_t __cdecl VelaWorkerWindow() {
  std::lock_guard<std::mutex> lock(manager.mutex);
  const auto& link = manager.link;
  if (!link || !link->parent || !link->Connected() ||
      !ValidHost(link->window, link->video, GetProcessId(link->parent.get()))) return 0;
  return reinterpret_cast<int64_t>(link->video);
}

extern "C" uint8_t* __cdecl VelaWorkerBuffer() {
  return scratch;
}

extern "C" int32_t __cdecl VelaWorkerSend(const uint8_t* bytes, int32_t size) {
  std::lock_guard<std::mutex> lock(manager.mutex);
  const auto& link = manager.link;
  if (!link || !link->Connected()) return -1;
  return link->messages->Send(bytes, size);
}

extern "C" int32_t __cdecl VelaWorkerRead(uint8_t* out, int32_t capacity) {
  std::lock_guard<std::mutex> lock(manager.mutex);
  const auto& link = manager.link;
  if (!link || !link->Connected()) return -1;
  return link->messages->Read(out, capacity);
}

extern "C" int32_t __cdecl VelaWorkerClose() {
  std::lock_guard<std::mutex> lock(manager.mutex);
  return manager.Close();
}
#endif  // VELA_WORKER_EXIT_POLICY_ONLY
