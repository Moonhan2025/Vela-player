#include "webview_sniffer_internal.h"
#include "webview_sniffer_scripts.h"
#include <WebView2EnvironmentOptions.h>
#include <flutter/method_result_functions.h>
#include <cstdio>

namespace vela_sniffer {

std::string WideToUtf8(const std::wstring& wide) {
  if (wide.empty()) return {};
  return Utf8FromUtf16(wide.c_str());
}

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) return {};
  const int size = MultiByteToWideChar(
      CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(), static_cast<int>(utf8.size()),
      nullptr, 0);
  if (size <= 0) return {};
  std::wstring wide(static_cast<size_t>(size), L'\0');
  MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(),
                      static_cast<int>(utf8.size()), wide.data(), size);
  return wide;
}

bool IsValidSessionId(const std::string& id) {
  if (id.empty() || id.size() > 128) return false;
  if (id == "." || id == ".." || id.find("..") != std::string::npos) {
    return false;
  }
  for (const char c : id) {
    const bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                    (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-';
    if (!ok) return false;
  }
  return true;
}

flutter::EncodableMap ErrorMap(const std::string& code) {
  flutter::EncodableMap map;
  map[flutter::EncodableValue("status")] = flutter::EncodableValue("error");
  map[flutter::EncodableValue("errorCode")] = flutter::EncodableValue(code);
  return map;
}

std::string ReadStringArg(const flutter::EncodableMap& args, const char* key) {
  const auto it = args.find(flutter::EncodableValue(key));
  if (it == args.end()) return {};
  if (const auto* value = std::get_if<std::string>(&it->second)) {
    return *value;
  }
  return {};
}

bool ReadBoolArg(const flutter::EncodableMap& args, const char* key,
                 bool fallback) {
  const auto it = args.find(flutter::EncodableValue(key));
  if (it == args.end()) return fallback;
  if (const auto* value = std::get_if<bool>(&it->second)) return *value;
  return fallback;
}

int ReadIntArg(const flutter::EncodableMap& args, const char* key,
               int fallback) {
  const auto it = args.find(flutter::EncodableValue(key));
  if (it == args.end()) return fallback;
  if (const auto* value = std::get_if<int32_t>(&it->second)) return *value;
  if (const auto* value = std::get_if<int64_t>(&it->second)) {
    if (*value > kMaxSniffTimeoutMs) return kMaxSniffTimeoutMs;
    if (*value < INT_MIN) return INT_MIN;
    return static_cast<int>(*value);
  }
  if (const auto* value = std::get_if<double>(&it->second)) {
    return static_cast<int>(*value);
  }
  return fallback;
}

void ReadHeadersArg(const flutter::EncodableMap& args, std::wstring* referer,
                    std::wstring* user_agent) {
  const auto it = args.find(flutter::EncodableValue("headers"));
  if (it == args.end()) return;
  const auto* headers = std::get_if<flutter::EncodableMap>(&it->second);
  if (headers == nullptr) return;
  for (const auto& entry : *headers) {
    const auto* name = std::get_if<std::string>(&entry.first);
    const auto* value = std::get_if<std::string>(&entry.second);
    if (name == nullptr || value == nullptr) continue;
    const std::wstring wide_value = Utf8ToWide(*value);
    if (!IsSafeHeaderValue(wide_value)) continue;
    const std::wstring key_wide = AsciiLower(Utf8ToWide(*name));
    if (key_wide == L"referer" && referer->empty()) {
      *referer = wide_value;
    } else if (key_wide == L"user-agent" && user_agent->empty()) {
      *user_agent = wide_value;
    }
  }
}

static std::shared_ptr<BrowserDirectory> ClaimDirectory(
    const std::filesystem::path& path, DWORD disposition) {
  auto directory = std::make_shared<BrowserDirectory>(path.wstring());
  directory->marker = CreateFileW((directory->folder + L".pending").c_str(),
      DELETE, 0, nullptr, disposition, FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
  return directory->marker == INVALID_HANDLE_VALUE ? nullptr : directory;
}

bool PostPayload(const std::shared_ptr<UiPost>& ui, UINT message,
                 PostedPayload* payload) {
  std::unique_ptr<PostedPayload> pending(payload);
  if (!ui) return false;
  std::lock_guard<std::mutex> lock(ui->mutex);
  if (!ui->alive) return false;
  if (ui->hwnd && PostMessageW(ui->hwnd, message, 0, reinterpret_cast<LPARAM>(payload))) {
    pending.release();
  } else {
    // The periodic STA timer is armed before admission.
    ui->deferred.emplace_back(message, std::move(pending));
  }
  return true;
}

}  // namespace vela_sniffer

using namespace vela_sniffer;

WebViewSnifferHost::Impl::Impl() {
  EnsureWindowClassRegistered();
  const HINSTANCE instance = GetModuleHandleW(nullptr);
  dispatcher = CreateWindowExW(
      0, kDispatcherClassName, L"", 0, 0, 0, 0, 0, HWND_MESSAGE, nullptr,
      instance, this);
  if (dispatcher && SetTimer(dispatcher, kDrainTimer, 50, nullptr)) {
    ui->hwnd = dispatcher;
    ui->alive = true;
    std::error_code ec;
    const auto temp = std::filesystem::temp_directory_path(ec);
    for (const auto& base : {ResolveVelaDataDir(), temp}) {
      if (base.empty()) continue;
      std::filesystem::directory_iterator it(base, ec), end;
      for (; !ec && it != end; it.increment(ec)) {
        auto path = it->path();
        if (path.extension() != L".pending") continue;
        path.replace_extension();
        const auto name = path.filename().wstring();
        constexpr wchar_t prefix[] = L"webview_sniff_";
        GUID id{};
        if (name.size() != wcslen(prefix) + 38 || name.rfind(prefix, 0) != 0 ||
            name[wcslen(prefix)] != L'{' ||
            FAILED(CLSIDFromString(name.c_str() + wcslen(prefix), &id))) continue;
        if (auto dir = ClaimDirectory(path, OPEN_EXISTING)) directories.push_back(std::move(dir));
      }
    }
  }
}

void WebViewSnifferHost::Impl::CollectDirectories() {
  const auto now = GetTickCount64();
  if (now < next_collection) return;
  next_collection = now + (shut_down ? 50 : 250);
  for (auto it = directories.begin(); it != directories.end();) {
    auto& dir = *it;
    // A slot, pending payload or in-flight creation still owns this directory.
    if (dir.use_count() == 1) {
      std::error_code ec;
      const auto flags = GetFileAttributesW(dir->folder.c_str());
      if (flags != INVALID_FILE_ATTRIBUTES && !(flags & FILE_ATTRIBUTE_REPARSE_POINT))
        std::filesystem::remove_all(dir->folder, ec);
      if (ec || std::filesystem::exists(dir->folder, ec) || ec) {
        dir->absent_since = 0;
      } else if (!dir->absent_since) {
        dir->absent_since = now;
      } else if (now - dir->absent_since >= 200) {
        FILE_DISPOSITION_INFO info{TRUE};
        if (SetFileInformationByHandle(dir->marker, FileDispositionInfo, &info, sizeof(info))) {
          it = directories.erase(it);
          continue;
        }
      }
    }
    ++it;
  }
}

WebViewSnifferHost::Impl::~Impl() { Shutdown(); }

void WebViewSnifferHost::Impl::EnsureWindowClassRegistered() {
  static bool registered = false;
  if (registered) return;
  const HINSTANCE instance = GetModuleHandleW(nullptr);
  WNDCLASSW dispatcher_class{};
  dispatcher_class.lpfnWndProc = DispatcherProc;
  dispatcher_class.hInstance = instance;
  dispatcher_class.lpszClassName = kDispatcherClassName;
  RegisterClassW(&dispatcher_class);

  WNDCLASSW session_class{};
  session_class.style = CS_HREDRAW | CS_VREDRAW;
  session_class.lpfnWndProc = SessionProc;
  session_class.hInstance = instance;
  session_class.hCursor = LoadCursor(nullptr, IDC_ARROW);
  session_class.hbrBackground =
      static_cast<HBRUSH>(GetStockObject(WHITE_BRUSH));
  session_class.lpszClassName = kSessionClassName;
  RegisterClassW(&session_class);
  registered = true;
}

LRESULT CALLBACK WebViewSnifferHost::Impl::DispatcherProc(
    HWND hwnd,
    UINT message,
    WPARAM wparam,
    LPARAM lparam) {
  Impl* self = reinterpret_cast<Impl*>(
      GetWindowLongPtrW(hwnd, GWLP_USERDATA));
  if (message == WM_NCCREATE) {
    const auto* create = reinterpret_cast<const CREATESTRUCTW*>(lparam);
    self = static_cast<Impl*>(create->lpCreateParams);
    SetWindowLongPtrW(hwnd, GWLP_USERDATA,
                      reinterpret_cast<LONG_PTR>(self));
  }
  if (self != nullptr) {
    switch (message) {
      case WM_TIMER:
        if (wparam == kDrainTimer) {
          self->DrainDeferred();
          self->CollectDirectories();
          return 0;
        }
        for (auto& slot : self->slots) {
          if (slot.idle_timer && wparam == slot.idle_timer && slot.active_id.empty()) {
            self->DropIdle(slot);
            self->RetireEnvironment(slot);
          }
        }
        return 0;
      case kMsgEnvCreated: {
        std::unique_ptr<EnvPayload> payload(
            reinterpret_cast<EnvPayload*>(lparam));
        self->OnEnvCreated(std::move(payload));
        return 0;
      }
      case kMsgControllerCreated: {
        std::unique_ptr<ControllerPayload> payload(
            reinterpret_cast<ControllerPayload*>(lparam));
        self->OnControllerCreated(std::move(payload));
        return 0;
      }
      case kMsgComplete: {
        std::unique_ptr<CompletePayload> payload(
            reinterpret_cast<CompletePayload*>(lparam));
        self->OnComplete(std::move(payload));
        return 0;
      }
      case kMsgScriptResult: {
        std::unique_ptr<ScriptPayload> payload(
            reinterpret_cast<ScriptPayload*>(lparam));
        self->OnScriptResult(std::move(payload));
        return 0;
      }
      case kMsgCookiesReady: {
        std::unique_ptr<CookiesPayload> payload(
            reinterpret_cast<CookiesPayload*>(lparam));
        self->OnCookiesReady(std::move(payload));
        return 0;
      }
      case kMsgBlankReady: {
        std::unique_ptr<BlankPayload> payload(reinterpret_cast<BlankPayload*>(lparam));
        if (payload->slot_index >= self->slots.size()) return 0;
        auto& slot = self->slots[payload->slot_index];
        if (self->shut_down || !slot.blank_pending || !slot.idle_controller ||
            payload->generation != slot.parked_generation) return 0;
        self->DetachBlankHandler(slot);
        slot.state = SlotState::kIdle;
        if (auto* waiting = self->FindSession(slot.active_id)) self->ResumeIdle(slot, waiting);
        return 0;
      }
      default:
        break;
    }
  }
  return DefWindowProcW(hwnd, message, wparam, lparam);
}

LRESULT CALLBACK WebViewSnifferHost::Impl::SessionProc(
    HWND hwnd,
    UINT message,
    WPARAM wparam,
    LPARAM lparam) {
  Session* session = reinterpret_cast<Session*>(
      GetWindowLongPtrW(hwnd, GWLP_USERDATA));
  if (message == WM_NCCREATE) {
    const auto* create = reinterpret_cast<const CREATESTRUCTW*>(lparam);
    session = static_cast<Session*>(create->lpCreateParams);
    SetWindowLongPtrW(hwnd, GWLP_USERDATA,
                      reinterpret_cast<LONG_PTR>(session));
    if (session != nullptr) session->hwnd = hwnd;
  }
  if (session != nullptr && session->host != nullptr) {
    switch (message) {
      case WM_SIZE:
        session->host->ResizeWebView(session);
        return 0;
      case WM_COMMAND:
        if (session->confirm_button && reinterpret_cast<HWND>(lparam) == session->confirm_button &&
            HIWORD(wparam) == BN_CLICKED) {
          session->host->ConfirmManual(session);
          return 0;
        }
        break;
      case WM_CLOSE:
        if (session->host != nullptr && !session->host->shut_down) {
          ShowWindow(hwnd, SW_HIDE);
          session->challenge_window_visible = false;
          session->host->OnChallengeWindowClosed(session);
        }
        return 0;
      case WM_TIMER:
        if (wparam == session->TimerId(kTimeoutTimerId)) {
          session->host->OnTimeout(session);
          return 0;
        }
        if (wparam == session->TimerId(kPollTimerId)) {
          session->host->RunPageScripts(session);
          return 0;
        }
        if (wparam == session->TimerId(kPendingMediaTimerId)) {
          session->host->OnPendingMediaTimeout(session);
          return 0;
        }
        if (wparam == session->TimerId(kCookieTimerId)) {
          session->host->OnCookieFetchTimeout(session);
          return 0;
        }
        break;
      case WM_NCDESTROY:
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
        if (session != nullptr) session->hwnd = nullptr;
        break;
      default:
        break;
    }
  }
  return DefWindowProcW(hwnd, message, wparam, lparam);
}

void WebViewSnifferHost::Impl::DrainDeferred() {
  if (!dispatcher) return;
  decltype(ui->deferred) batch;
  {
    std::lock_guard<std::mutex> lock(ui->mutex);
    batch.swap(ui->deferred);
  }
  for (auto& item : batch) {
    if (shut_down && item.first != kMsgComplete) {
      if (item.first == kMsgControllerCreated) {
        auto* pending = static_cast<ControllerPayload*>(item.second.get());
        if (pending->controller) pending->controller->Close();
      }
      continue;
    }
    DispatcherProc(dispatcher, item.first, 0, reinterpret_cast<LPARAM>(item.second.release()));
  }
}

void WebViewSnifferHost::Impl::Shutdown() {
  if (shut_down) return;
  shut_down = true;
  HWND to_destroy = nullptr;
  {
    std::lock_guard<std::mutex> lock(ui->mutex);
    ui->alive = false;
    to_destroy = dispatcher;
    ui->hwnd = nullptr;
  }
  DrainDeferred();
  // Close the posting gate first. Releasing COM payloads can run callbacks.
  std::vector<std::string> ids;
  for (const auto& entry : sessions) ids.push_back(entry.first);
  for (const auto& id : ids) CleanupSession(id);
  for (auto& slot : slots) {
    DropIdle(slot);
    RetireEnvironment(slot);
  }
  RetireEnvironment(verification);
  browser_processes->retiring.clear();
  if (to_destroy != nullptr) {
    MSG msg{};
    while (PeekMessageW(&msg, to_destroy, kMsgMin, kMsgMax, PM_REMOVE)) {
      if (msg.message == kMsgControllerCreated) {
        auto* pending = reinterpret_cast<ControllerPayload*>(msg.lParam);
        if (pending && pending->controller) pending->controller->Close();
      }
      delete reinterpret_cast<PostedPayload*>(msg.lParam);
    }
    DestroyWindow(to_destroy);
  }
  dispatcher = nullptr;
  // Creation completions are marshalled to this STA. Preserve a pending quit
  // message for the outer loop and bound the wait even under message load.
  const auto end = GetTickCount64() + 12000;
  std::optional<int> quit;
  while ((!browser_processes->AllExited() || !directories.empty()) &&
         GetTickCount64() < end) {
    if (browser_processes->AllExited()) CollectDirectories();
    MSG message{};
    for (int i = 0; i < 32 && GetTickCount64() < end &&
         PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE); ++i) {
      if (message.message == WM_QUIT) {
        quit = static_cast<int>(message.wParam);
        continue;
      }
      TranslateMessage(&message);
      DispatchMessageW(&message);
    }
    MsgWaitForMultipleObjectsEx(0, nullptr, 15, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
  }
  shutdown_clean = browser_processes->AllExited() && directories.empty();
  if (!shutdown_clean) {
    PlanBLog(L"webview shutdown pending: creating=%zu directories=%zu exited=%d",
        browser_processes->creating, directories.size(), browser_processes->AllExited());
    directories.clear();  // Retain markers for the next launch.
  }
  if (quit) PostQuitMessage(*quit);
}

void WebViewSnifferHost::Impl::BrowserProcesses::Track(DWORD pid) {
  if (!pid) return;
  auto it = handles.find(pid);
  if (it != handles.end()) {
    if (WaitForSingleObject(it->second, 0) != WAIT_OBJECT_0) return;
    CloseHandle(it->second);
    handles.erase(it);
  }
  if (auto process = OpenProcess(SYNCHRONIZE, FALSE, pid)) handles.emplace(pid, process);
}

void WebViewSnifferHost::Impl::BrowserProcesses::Snapshot(ICoreWebView2Environment* environment) {
  ComPtr<ICoreWebView2Environment8> env;
  ComPtr<ICoreWebView2ProcessInfoCollection> processes;
  for (auto it = handles.begin(); it != handles.end();) {
    if (WaitForSingleObject(it->second, 0) == WAIT_OBJECT_0) {
      retiring.erase(it->first);
      CloseHandle(it->second);
      it = handles.erase(it);
    } else {
      ++it;
    }
  }
  if (!environment || FAILED(environment->QueryInterface(IID_PPV_ARGS(&env))) ||
      FAILED(env->GetProcessInfos(&processes)) || !processes) return;
  UINT count = 0;
  processes->get_Count(&count);
  for (UINT n = 0; n < count; ++n) {
    ComPtr<ICoreWebView2ProcessInfo> process;
    INT32 pid = 0;
    if (SUCCEEDED(processes->GetValueAtIndex(n, &process)) && process &&
        SUCCEEDED(process->get_ProcessId(&pid)) && pid > 0) Track(pid);
  }
}

bool WebViewSnifferHost::Impl::BrowserProcesses::AllExited() const {
  return !creating && std::all_of(handles.begin(), handles.end(), [](const auto& item) {
    return WaitForSingleObject(item.second, 0) == WAIT_OBJECT_0;
  });
}

WebViewSnifferHost::Impl::BrowserProcesses::~BrowserProcesses() {
  for (const auto& item : handles) CloseHandle(item.second);
}

void WebViewSnifferHost::Impl::RetireEnvironment(Slot& slot) {
  slot.state = SlotState::kClosing;
  browser_processes->Snapshot(slot.shared_environment.Get());
  if (!shut_down && slot.tracking_exit && slot.browser_pid && slot.shared_environment) {
    browser_processes->retiring[slot.browser_pid] = slot.shared_environment;
  }
  slot.browser_pid = 0;
  slot.shared_environment.Reset();
  slot.environment_creating = false;
  slot.creating_id.clear();
  slot.visited = false;
  slot.tracking_exit = false;
  ++slot.environment_epoch;
  slot.directory.reset();
  slot.state = SlotState::kEmpty;
}

void WebViewSnifferHost::Impl::EmitEvent(
    const char* method,
    flutter::EncodableMap args) {
  if (event_callback) event_callback(method, std::move(args));
}

WebViewSnifferHost::Impl::Session* WebViewSnifferHost::Impl::FindSession(
    const std::string& id) const {
  const auto it = sessions.find(id);
  if (it == sessions.end()) return nullptr;
  auto* s = it->second.get();
  const auto& slot = s->slot_index == 2 ? verification : slots.at(s->slot_index);
  if (slot.generation != s->slot_generation ||
      (!slot.active_id.empty() && slot.active_id != id)) return nullptr;
  return s;
}

WebViewSnifferHost::Impl::Session* WebViewSnifferHost::Impl::FindPayload(
    const PostedPayload& payload, const std::string& id) const {
  auto* s = FindSession(id);
  return s && payload.slot_index == s->slot_index && payload.slot_generation == s->slot_generation
      ? s : nullptr;
}

void WebViewSnifferHost::Impl::CancelPendingMedia(Session* session) {
  if (session == nullptr) return;
  if (session->pending_media_timer_active && session->hwnd != nullptr) {
    KillTimer(session->hwnd, session->TimerId(kPendingMediaTimerId));
  }
  session->pending_media_timer_active = false;
  session->pending_media_active = false;
  session->waiting_for_response = false;
}

void WebViewSnifferHost::Impl::KillTimers(Session* session) {
  if (session == nullptr || session->hwnd == nullptr) return;
  if (session->timeout_timer_active) {
    KillTimer(session->hwnd, session->TimerId(kTimeoutTimerId));
    session->timeout_timer_active = false;
  }
  if (session->poll_timer_active) {
    KillTimer(session->hwnd, session->TimerId(kPollTimerId));
    session->poll_timer_active = false;
  }
  if (session->cookie_timer_active) {
    KillTimer(session->hwnd, session->TimerId(kCookieTimerId));
    session->cookie_timer_active = false;
  }
  CancelPendingMedia(session);
}

void WebViewSnifferHost::Impl::EmitChallengeWindowClosedAndComplete(
    Session* session) {
  if (session == nullptr || session->completing) return;
  flutter::EncodableMap event;
  event[flutter::EncodableValue("sessionId")] =
      flutter::EncodableValue(session->caller_id);
  EmitEvent("challengeWindowClosed", std::move(event));
  RequestCompletion(session, ErrorMap("challenge_window_closed"));
}

void WebViewSnifferHost::Impl::OnChallengeWindowClosed(Session* session) {
  if (session == nullptr) return;
  session->challenge_window_visible = false;
  if (session->completing) return;
  EmitChallengeWindowClosedAndComplete(session);
}

void WebViewSnifferHost::Impl::NoteProgress(Session* session) {
  if (!session->hwnd || session->challenge_window_visible ||
      session->completing) return;
  const auto now = GetTickCount64();
  const auto until = std::min(session->active_limit ? session->active_limit : session->hard_deadline,
                              session->stage_deadline + 1500);
  if (until <= now || until <= session->stage_deadline) return;
  if (SetTimer(session->hwnd, session->TimerId(kTimeoutTimerId),
               static_cast<UINT>(until - now), nullptr)) {
    session->stage_deadline = until;
  }
}

void WebViewSnifferHost::Impl::OnTimeout(Session* session) {
  if (session == nullptr || session->completing) return;
  if (session->media_found) {
    OnCookieFetchTimeout(session);
    return;
  }
  if (session->pending_media_active) {
    OnPendingMediaTimeout(session);
    if (session->media_found || session->completing) return;
  }
  flutter::EncodableMap error = ErrorMap("timeout");
  error[flutter::EncodableValue("stage")] = flutter::EncodableValue(
      session->capture_html ? "dom" : (session->iframe_follow_count ? "iframe" : "playback"));
  if (session->iframe_follow_count > 0) {
    error[flutter::EncodableValue("iframeDepth")] =
        flutter::EncodableValue(session->iframe_follow_count);
  }
  RequestCompletion(session, std::move(error));
}

bool WebViewSnifferHost::Impl::CreateSessionWindow(Session* session) {
  RECT work{};
  SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0);
  const int work_width = std::max<int>(1, work.right - work.left);
  const int work_height = std::max<int>(1, work.bottom - work.top);
  const int width = std::min<int>(1100, std::max<int>(640,
      static_cast<int>(work_width * 0.72)));
  const int height = std::min<int>(760, std::max<int>(480,
      static_cast<int>(work_height * 0.75)));
  const int left = work.left + (work_width - width) / 2;
  const int top = work.top + (work_height - height) / 2;
  session->hwnd = CreateWindowExW(
      session->foreground ? WS_EX_APPWINDOW : WS_EX_TOOLWINDOW, kSessionClassName,
      session->foreground ? L"Vela - \u624B\u52A8\u9A8C\u8BC1" : kSessionTitle,
      WS_POPUP | WS_CAPTION | WS_SYSMENU | WS_THICKFRAME | WS_MINIMIZEBOX |
          WS_MAXIMIZEBOX,
      left, top, width, height, nullptr, nullptr, GetModuleHandleW(nullptr),
      session);
  if (session->hwnd && session->manual) {
    session->confirm_button = CreateWindowExW(0, L"BUTTON",
        L"\u6211\u5DF2\u5B8C\u6210\u9A8C\u8BC1", WS_CHILD | WS_VISIBLE | WS_DISABLED | BS_PUSHBUTTON,
        8, 4, 180, 32, session->hwnd, nullptr, GetModuleHandleW(nullptr), nullptr);
    if (!session->confirm_button) {
      DestroyWindow(session->hwnd);
      return false;
    }
  }
  return session->hwnd != nullptr;
}

void WebViewSnifferHost::Impl::FailWaitingSessionsForEnvironment(Slot& slot) {
  if (auto* s = FindSession(slot.active_id)) {
    s->waiting_environment = false;
    RequestCompletion(s, ErrorMap("environment_failed"));
  }
}

void WebViewSnifferHost::Impl::StartSharedEnvironmentCreation(
    Slot& slot, bool fail_waiting_on_error) {
  if (shut_down || !ui->alive || slot.shared_environment || slot.environment_creating) return;
  LPWSTR version = nullptr;
  const HRESULT runtime_hr =
      GetAvailableCoreWebView2BrowserVersionString(nullptr, &version);
  if (version != nullptr) CoTaskMemFree(version);
  if (FAILED(runtime_hr)) {
    if (fail_waiting_on_error) FailWaitingSessionsForEnvironment(slot);
    return;
  }
  std::error_code ec;
  const auto base = slot.index == 2 ? std::filesystem::temp_directory_path(ec) : ResolveVelaDataDir();
  GUID uuid{};
  wchar_t unique[40]{};
  if (ec || base.empty() || FAILED(CoCreateGuid(&uuid)) || !StringFromGUID2(uuid, unique, 40)) {
    if (fail_waiting_on_error) FailWaitingSessionsForEnvironment(slot);
    return;
  }
  const auto shared_dir = base / (std::wstring(L"webview_sniff_") + unique);
  std::filesystem::create_directories(base, ec);
  auto directory = ec ? nullptr : ClaimDirectory(shared_dir, CREATE_NEW);
  if (!directory || !std::filesystem::create_directory(shared_dir, ec)) {
    if (directory) {
      FILE_DISPOSITION_INFO info{TRUE};
      SetFileInformationByHandle(directory->marker, FileDispositionInfo, &info, sizeof(info));
    }
    if (fail_waiting_on_error) FailWaitingSessionsForEnvironment(slot);
    return;
  }
  slot.directory = std::move(directory);
  directories.push_back(slot.directory);
  auto options = Microsoft::WRL::Make<CoreWebView2EnvironmentOptions>();
  if (!options || FAILED(options->put_AdditionalBrowserArguments(slot.proxy_arguments.c_str()))) {
    if (fail_waiting_on_error) FailWaitingSessionsForEnvironment(slot);
    return;
  }
  slot.environment_creating = true;
  ++browser_processes->creating;
  const std::shared_ptr<UiPost> post = ui;
  auto handler = Microsoft::WRL::Callback<
      ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler>(
      [post, index = slot.index, epoch = slot.environment_epoch,
       directory = slot.directory, tracker = browser_processes](
          HRESULT result, ICoreWebView2Environment* env) -> HRESULT {
        --tracker->creating;
        tracker->Snapshot(env);
        auto* payload = new EnvPayload();
        payload->directory = directory;
        payload->slot_index = index;
        payload->epoch = epoch;
        payload->hr = result;
        if (SUCCEEDED(result) && env != nullptr) payload->env = env;
        PostPayload(post, kMsgEnvCreated, payload);
        return S_OK;
      });
  const HRESULT hr = CreateCoreWebView2EnvironmentWithOptions(
      nullptr, slot.directory->folder.c_str(), options.Get(), handler.Get());
  if (FAILED(hr)) {
    --browser_processes->creating;
    slot.environment_creating = false;
    if (fail_waiting_on_error) FailWaitingSessionsForEnvironment(slot);
  }
}

void WebViewSnifferHost::Impl::Prewarm() {
  if (shut_down || !ui->alive) return;
  auto& slot = slots[0];
  if (!slot.active_id.empty() || slot.shared_environment || slot.environment_creating ||
      slot.state == SlotState::kClosing || slot.idle_controller) return;
  slot.proxy_arguments = L"--no-proxy-server";
  StartSharedEnvironmentCreation(slot, false);
}

void WebViewSnifferHost::Impl::CreateEnvironment(Session* session) {
  if (!session || session->completing) return;
  auto& slot = GetSlot(session->slot_index);
  if (slot.shared_environment) {
    StartController(session);
    return;
  }
  session->waiting_environment = true;
  StartSharedEnvironmentCreation(slot, true);
}

void WebViewSnifferHost::Impl::OnEnvCreated(std::unique_ptr<EnvPayload> payload) {
  auto& slot = GetSlot(payload->slot_index);
  if (shut_down || payload->epoch != slot.environment_epoch || !slot.environment_creating) return;
  slot.environment_creating = false;
  if (FAILED(payload->hr) || !payload->env) {
    FailWaitingSessionsForEnvironment(slot);
    return;
  }
  slot.shared_environment = payload->env;
  ComPtr<ICoreWebView2Environment5> env;
  if (SUCCEEDED(slot.shared_environment.As(&env))) {
    auto exited = Microsoft::WRL::Callback<ICoreWebView2BrowserProcessExitedEventHandler>(
        [weak = std::weak_ptr<BrowserProcesses>(browser_processes)](ICoreWebView2Environment*,
            ICoreWebView2BrowserProcessExitedEventArgs* args) -> HRESULT {
          UINT pid = 0;
          if (auto tracker = weak.lock(); tracker && args && SUCCEEDED(args->get_BrowserProcessId(&pid))) {
            ++tracker->exited;
            tracker->retiring.erase(pid);
          }
          return S_OK;
        });
    slot.tracking_exit = SUCCEEDED(env->add_BrowserProcessExited(exited.Get(), &slot.exit_token));
  }
  if (auto* waiting = FindSession(slot.active_id); waiting && waiting->waiting_environment) {
    waiting->waiting_environment = false;
    StartController(waiting);
  } else if (slot.active_id.empty()) {
    slot.state = SlotState::kIdle;
    slot.idle_timer = SetTimer(dispatcher, static_cast<UINT_PTR>(++generation), kWarmIdleMs, nullptr);
    if (!slot.idle_timer) RetireEnvironment(slot);
  }
}

void WebViewSnifferHost::Impl::StartController(Session* session) {
  if (!session || session->completing) return;
  auto& slot = GetSlot(session->slot_index);
  if (!slot.shared_environment) {
    RequestCompletion(session, ErrorMap("environment_failed"));
    return;
  }
  if (slot.idle_controller) {
    ResumeIdle(slot, session);
    return;
  }
  if (!slot.creating_id.empty()) return;
  slot.creating_id = session->id;
  ++browser_processes->creating;
  const std::shared_ptr<UiPost> post = ui;
  const std::string session_id = session->id;
  auto handler = Microsoft::WRL::Callback<
      ICoreWebView2CreateCoreWebView2ControllerCompletedHandler>(
      [post, session_id, index = slot.index, generation_id = slot.generation, epoch = slot.environment_epoch,
       directory = slot.directory, tracker = browser_processes](
          HRESULT result, ICoreWebView2Controller* controller) -> HRESULT {
        --tracker->creating;
        ComPtr<ICoreWebView2> view;
        UINT pid = 0;
        if (controller && SUCCEEDED(controller->get_CoreWebView2(&view)) && view &&
            SUCCEEDED(view->get_BrowserProcessId(&pid))) tracker->Track(pid);
        auto* next = new ControllerPayload();
        next->slot_index = index;
        next->slot_generation = generation_id;
        next->environment_epoch = epoch;
        next->session_id = session_id;
        if (!post->alive && controller) {
          controller->Close();
          delete next;
          return S_OK;
        }
        next->hr = result;
        if (SUCCEEDED(result) && controller != nullptr) {
          next->controller = controller;
        }
        PostPayload(post, kMsgControllerCreated, next);
        return S_OK;
      });
  // Signed URLs and cookies belong to this ephemeral browser session.
  ComPtr<ICoreWebView2Environment10> environment;
  ComPtr<ICoreWebView2ControllerOptions> options;
  HRESULT hr = slot.shared_environment.As(&environment);
  if (SUCCEEDED(hr)) hr = environment->CreateCoreWebView2ControllerOptions(&options);
  if (SUCCEEDED(hr) && !options) hr = E_POINTER;
  if (SUCCEEDED(hr)) hr = options->put_IsInPrivateModeEnabled(TRUE);
  if (SUCCEEDED(hr)) {
    hr = environment->CreateCoreWebView2ControllerWithOptions(
        session->hwnd, options.Get(), handler.Get());
  }
  if (FAILED(hr)) {
    --browser_processes->creating;
    slot.creating_id.clear();
    RequestCompletion(session, ErrorMap("controller_failed"));
  }
}

bool WebViewSnifferHost::Impl::ApplySettings(Session* session) {
  ComPtr<ICoreWebView2Settings> settings;
  if (FAILED(session->webview->get_Settings(&settings)) || !settings) {
    return false;
  }
  settings->put_IsScriptEnabled(TRUE);
  settings->put_IsWebMessageEnabled(FALSE);
  if (FAILED(settings->put_AreDefaultScriptDialogsEnabled(FALSE))) return false;
  settings->put_AreDefaultContextMenusEnabled(FALSE);
  settings->put_AreDevToolsEnabled(FALSE);

  ComPtr<ICoreWebView2Settings2> settings2;
  if (SUCCEEDED(settings.As(&settings2)) && settings2) {
    settings2->put_UserAgent(session->user_agent.c_str());
    LPWSTR ua = nullptr;
    if (SUCCEEDED(settings2->get_UserAgent(&ua)) && ua != nullptr) {
      session->effective_user_agent = ua;
      CoTaskMemFree(ua);
    }
  }
  return true;
}

void WebViewSnifferHost::Impl::OnControllerCreated(
    std::unique_ptr<ControllerPayload> payload) {
  auto& slot = GetSlot(payload->slot_index);
  if (slot.environment_epoch != payload->environment_epoch ||
      slot.generation != payload->slot_generation || slot.active_id != payload->session_id) {
    if (payload->controller) payload->controller->Close();
    return;
  }
  const bool created = slot.creating_id == payload->session_id;
  if (created) slot.creating_id.clear();
  Session* session = FindPayload(*payload, payload->session_id);
  if (shut_down || !session || session->completing) {
    if (payload->controller) payload->controller->Close();
    return;
  }
  slot.state = SlotState::kActive;
  if (FAILED(payload->hr) || !payload->controller) {
    RequestCompletion(session, ErrorMap("controller_failed"));
    return;
  }
  session->controller = payload->controller;
  if (FAILED(session->controller->get_CoreWebView2(&session->webview)) ||
      !session->webview) {
    RequestCompletion(session, ErrorMap("controller_failed"));
    return;
  }
  UINT pid = 0;
  if (SUCCEEDED(session->webview->get_BrowserProcessId(&pid))) {
    slot.browser_pid = pid;
    browser_processes->Track(pid);
  }
  session->webview.As(&session->webview2);
  session->webview.As(&session->webview4);
  if (!ApplySettings(session)) {
    RequestCompletion(session, ErrorMap("controller_failed"));
    return;
  }
  ResizeWebView(session);
  session->controller->put_IsVisible(TRUE);
  // This handler captures no session. Keep it through parking and reuse.
  if (created) {
    auto popup = Microsoft::WRL::Callback<ICoreWebView2NewWindowRequestedEventHandler>(
        [](ICoreWebView2*, ICoreWebView2NewWindowRequestedEventArgs* args) -> HRESULT {
          return args ? args->put_Handled(TRUE) : E_POINTER;
        });
    session->has_popup = SUCCEEDED(session->webview->add_NewWindowRequested(
        popup.Get(), &session->popup_token));
    if (!session->has_popup) {
      RequestCompletion(session, ErrorMap("controller_failed"));
      return;
    }
  } else {
    session->has_popup = true;
  }
  if (session->foreground) ShowForeground(session);

  const std::string session_id = session->id;
  auto requested_handler = Microsoft::WRL::Callback<
      ICoreWebView2WebResourceRequestedEventHandler>(
      [this, post = ui, session_id](ICoreWebView2* sender,
                         ICoreWebView2WebResourceRequestedEventArgs* args)
          -> HRESULT {
        if (post->alive) OnWebResourceRequested(session_id, sender, args);
        return S_OK;
      });
  if (SUCCEEDED(session->webview->add_WebResourceRequested(
          requested_handler.Get(), &session->token_requested))) {
    session->has_token_requested = true;
  }
  if (FAILED(session->webview.As(&session->webview22)) || !session->webview22 ||
      FAILED(session->webview22->AddWebResourceRequestedFilterWithRequestSourceKinds(
          L"*", COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL,
          COREWEBVIEW2_WEB_RESOURCE_REQUEST_SOURCE_KINDS_ALL))) {
    session->webview22.Reset();
    session->webview->AddWebResourceRequestedFilter(
        L"*", COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL);
  }

  // DOCUMENT requests include child frames. Only main navigation establishes
  // a new capture epoch, including redirects with the same navigation id.
  auto starting = Microsoft::WRL::Callback<ICoreWebView2NavigationStartingEventHandler>(
      [this, post = ui, session_id](ICoreWebView2*,
          ICoreWebView2NavigationStartingEventArgs* args) -> HRESULT {
        auto* s = post->alive ? FindSession(session_id) : nullptr;
        if (!args || !s || s->completing) return S_OK;
        LPWSTR raw = nullptr;
        args->get_Uri(&raw);
        std::wstring uri = raw ? raw : L"";
        CoTaskMemFree(raw);
        if (s->manual) {
          if (s->confirming || !vela_webview_internal::SameOrigin(uri, s->target_url)) {
            args->put_Cancel(TRUE);
            return S_OK;
          }
          EnableWindow(s->confirm_button, FALSE);
        }
        if (uri != L"about:blank" && !ValidateWebViewUrl(uri)) {
          args->put_Cancel(TRUE);
          return S_OK;
        }
        if (FAILED(args->get_NavigationId(&s->navigation_id))) {
          args->put_Cancel(TRUE);
          return S_OK;
        }
        if (uri != L"about:blank") GetSlot(s->slot_index).visited = true;
        if (s->follow_pending) {
          if (uri == s->fallback_iframe_url) s->follow_id = s->navigation_id;
          s->follow_pending = false;
        }
        CancelPendingMedia(s);
        s->candidates.clear();
        s->transient_failures.clear();
        s->short_media.clear();
        s->resource_requests.clear();
        s->quiet_after = 0;
        if (s->cookie_timer_active) KillTimer(s->hwnd, s->TimerId(kCookieTimerId));
        s->cookie_timer_active = s->cookie_fetch_pending = s->media_found = false;
        s->found_media_url.clear();
        s->found_media_match = {};
        s->found_media_referer.clear();
        s->found_media_origin.clear();
        s->found_media_user_agent.clear();
        // KillTimer cannot retract a WM_TIMER already in the message queue.
        s->document_timer_base = ++document_sequence * 8;
        ++s->epoch;
        s->document_uri = s->last_page_url = uri;
        s->document_loaded = false;
        s->playback = "observing";
        s->document_status = s->poll_ticks = s->http_block_poll_ticks = 0;
        s->capture_started = 0;
        s->capture_stable_ticks = s->html_length = 0;
        s->capture_stable_url.clear();
        s->fallback_iframe_url.clear();
        s->challenge_required_emitted = s->page_has_video = false;
        s->play_prompt_attempted = s->play_prompt_in_flight = false;
        s->page_script_in_flight = s->media_script_in_flight = false;
        s->challenge_script_in_flight = s->challenge_sample_clear = false;
        s->challenge_resample_pending = false;
        s->loading_frames.clear();
        s->challenge_header = s->multiple_players = false;
        s->frame_navigations.clear();
        s->frames.clear();
        s->main = {};
        s->frames_created = s->frame_failures = s->script_failures = s->frame_samples = 0;
        s->videos = s->blobs = s->streams = s->ready = s->mse = 0;
        s->loaded_at = s->incomplete_since = 0;
        s->discovered.clear();
        s->truncated = false;
        s->active_media.clear();
        if (!s->manual) EnsurePollTimer(s);
        return S_OK;
      });
  session->has_starting = SUCCEEDED(session->webview->add_NavigationStarting(
      starting.Get(), &session->starting));
  if (!session->has_starting) {
    RequestCompletion(session, ErrorMap("navigation_failed"));
    return;
  }
  if (session->webview4) {
    auto created_handler = Microsoft::WRL::Callback<ICoreWebView2FrameCreatedEventHandler>(
        [this, post = ui, session_id](ICoreWebView2*, ICoreWebView2FrameCreatedEventArgs* args) -> HRESULT {
          if (auto* s = post->alive ? FindSession(session_id) : nullptr) {
            ObserveFrame(s, args);
          }
          return S_OK;
        });
    session->has_frame_created = SUCCEEDED(session->webview4->add_FrameCreated(
        created_handler.Get(), &session->frame_created));
  }
  // Controller-level events also cover frames on runtimes without Frame2.
  auto frame_start = Microsoft::WRL::Callback<ICoreWebView2NavigationStartingEventHandler>(
      [this, post = ui, session_id](ICoreWebView2*, ICoreWebView2NavigationStartingEventArgs* args) -> HRESULT {
        if (auto* s = post->alive ? FindSession(session_id) : nullptr) {
          UINT64 id = 0;
          if (args && !s->completing && SUCCEEDED(args->get_NavigationId(&id)))
            s->loading_frames.insert(id);
        }
        return S_OK;
      });
  auto frame_end = Microsoft::WRL::Callback<ICoreWebView2NavigationCompletedEventHandler>(
      [this, post = ui, session_id](ICoreWebView2*, ICoreWebView2NavigationCompletedEventArgs* args) -> HRESULT {
        if (auto* s = post->alive ? FindSession(session_id) : nullptr) {
          UINT64 id = 0;
          if (args && !s->completing && SUCCEEDED(args->get_NavigationId(&id)) &&
              s->loading_frames.erase(id)) {
            if (TryFailPlayerNavigation(s, args, false)) return S_OK;
            s->quiet_after = GetTickCount64() + 1800;
            if (!s->capture_html) RunPageScripts(s);
          }
        }
        return S_OK;
      });
  session->has_frame_start = SUCCEEDED(session->webview->add_FrameNavigationStarting(
      frame_start.Get(), &session->frame_start));
  session->has_frame_end = SUCCEEDED(session->webview->add_FrameNavigationCompleted(
      frame_end.Get(), &session->frame_end));

  auto navigation_handler = Microsoft::WRL::Callback<
      ICoreWebView2NavigationCompletedEventHandler>(
      [this, post = ui, session_id](
          ICoreWebView2* sender,
          ICoreWebView2NavigationCompletedEventArgs* args) -> HRESULT {
        if (post->alive) OnNavigationCompleted(session_id, sender, args);
        return S_OK;
      });
  if (SUCCEEDED(session->webview->add_NavigationCompleted(
          navigation_handler.Get(), &session->token_navigation))) {
    session->has_token_navigation = true;
  }

  if (session->webview2) {
    auto dom = Microsoft::WRL::Callback<ICoreWebView2DOMContentLoadedEventHandler>(
        [this, post = ui, session_id](ICoreWebView2* sender,
            ICoreWebView2DOMContentLoadedEventArgs* args) -> HRESULT {
          auto* s = post->alive ? FindSession(session_id) : nullptr;
          UINT64 id = 0;
          if (s && sender == s->webview.Get() && args && !s->capture_html &&
              !s->document_uri.empty() && SUCCEEDED(args->get_NavigationId(&id)) &&
              id == s->navigation_id) RunPageScripts(s);
          return S_OK;
        });
    session->has_dom = SUCCEEDED(session->webview2->add_DOMContentLoaded(
        dom.Get(), &session->dom_token));
    auto response_handler = Microsoft::WRL::Callback<
        ICoreWebView2WebResourceResponseReceivedEventHandler>(
        [this, post = ui, session_id](
            ICoreWebView2* sender,
            ICoreWebView2WebResourceResponseReceivedEventArgs* args)
            -> HRESULT {
          if (post->alive) OnWebResourceResponseReceived(session_id, sender, args);
          return S_OK;
        });
    if (SUCCEEDED(session->webview2->add_WebResourceResponseReceived(
            response_handler.Get(), &session->token_response))) {
      session->has_token_response = true;
    }
  }

  if (session->webview4) {
    auto post = ui;
    auto download_handler = Microsoft::WRL::Callback<
        ICoreWebView2DownloadStartingEventHandler>(
        [post, this, session_id](
            ICoreWebView2* /*sender*/,
            ICoreWebView2DownloadStartingEventArgs* args) -> HRESULT {
          if (args != nullptr) {
            args->put_Cancel(TRUE);
            args->put_Handled(TRUE);
          }
          if (!post->alive || shut_down) return S_OK;
          OnDownloadStarting(session_id, args);
          return S_OK;
        });
    if (SUCCEEDED(session->webview4->add_DownloadStarting(
            download_handler.Get(), &session->token_download))) {
      session->has_token_download = true;
    }
  }

  PlanBLog(L"webview sniffer navigate session=%s", Utf8ToWide(session_id).c_str());
  if (created && !session->foreground) {
    // Wait for document-start registration before the very first navigation.
    // Warm controllers already have this stateless script. No callback can
    // navigate a replacement session even if the public id was reused.
    auto ready = Microsoft::WRL::Callback<ICoreWebView2AddScriptToExecuteOnDocumentCreatedCompletedHandler>(
        [this, post = ui, session_id](HRESULT, LPCWSTR) -> HRESULT {
          auto* s = post->alive ? FindSession(session_id) : nullptr;
          if (s && s->webview && !s->completing && !s->epoch && s->target_url != L"about:blank")
            GetSlot(s->slot_index).visited = true;
          if (s && s->webview && !s->completing && !s->epoch &&
              FAILED(s->webview->Navigate(s->target_url.c_str()))) {
            RequestCompletion(s, ErrorMap("navigation_failed"));
          }
          return S_OK;
        });
    if (SUCCEEDED(session->webview->AddScriptToExecuteOnDocumentCreated(
            kMediaSourceScript, ready.Get()))) return;
  }
  if (session->target_url != L"about:blank") slot.visited = true;
  if (FAILED(session->webview->Navigate(session->target_url.c_str()))) {
    RequestCompletion(session, ErrorMap("navigation_failed"));
  }
}

void WebViewSnifferHost::Impl::EnsurePollTimer(Session* session) {
  if (session == nullptr || session->hwnd == nullptr ||
      session->poll_timer_active) {
    return;
  }
  if (SetTimer(session->hwnd, session->TimerId(kPollTimerId), kPollIntervalMs, nullptr) != 0) {
    session->poll_timer_active = true;
  }
}

void WebViewSnifferHost::Impl::ResizeWebView(Session* session) {
  if (session == nullptr || !session->controller ||
      session->hwnd == nullptr) {
    return;
  }
  RECT bounds{};
  if (GetClientRect(session->hwnd, &bounds)) {
    if (session->manual) bounds.top = 40;
    session->controller->put_Bounds(bounds);
  }
}

void WebViewSnifferHost::Impl::MaybeEmitChallenge(Session* session) {
  if (session == nullptr || session->completing || session->media_found ||
      session->challenge_required_emitted) {
    return;
  }
  if (session->foreground) return;
  if (!session->interactive_challenge_allowed) {
    RequestCompletion(session, ErrorMap("challenge_detected"));
    return;
  }
  session->challenge_required_emitted = true;
  session->challenge_was_required = true;
  const auto now = GetTickCount64();
  // The Dart verification watchdog starts when this event is received, not
  // at admission. Its slice can be shorter than the remaining active slice.
  if (session->verification_window_ms > 0) {
    session->verification_deadline = std::min(session->verification_deadline,
        now + session->verification_window_ms);
  }
  if (session->verification_deadline > now && session->verification_deadline != session->stage_deadline &&
      SetTimer(session->hwnd, session->TimerId(kTimeoutTimerId),
               static_cast<UINT>(session->verification_deadline - now), nullptr)) {
    session->stage_deadline = session->verification_deadline;
  }
  session->http_block_poll_ticks = 0;
  flutter::EncodableMap event;
  event[flutter::EncodableValue("sessionId")] =
      flutter::EncodableValue(session->caller_id);
  event[flutter::EncodableValue("iframeDepth")] =
      flutter::EncodableValue(session->iframe_follow_count);
  PlanBLog(L"webview sniffer challenge session=%s",
           Utf8ToWide(session->id).c_str());
  EmitEvent("challengeRequired", std::move(event));
}

WebViewSnifferHost::Impl::Session* WebViewSnifferHost::Impl::FindCaller(
    const std::string& caller_id) const {
  const auto it = callers.find(caller_id);
  return it == callers.end() ? nullptr : FindSession(it->second);
}

WebViewSnifferHost::Impl::Slot* WebViewSnifferHost::Impl::AcquireSlot(
    const std::wstring& arguments, const std::string& scope) {
  for (auto& slot : slots) {
    if (slot.active_id.empty() && slot.state != SlotState::kClosing &&
        slot.proxy_arguments == arguments && slot.browser_scope == scope &&
        (!scope.empty() || !slot.visited) && slot.idle_controller) return &slot;
  }
  for (auto& slot : slots) {
    if (!slot.active_id.empty() || slot.state == SlotState::kClosing) continue;
    if (slot.proxy_arguments == arguments && slot.browser_scope.empty() &&
        !slot.visited && !slot.idle_controller && slot.creating_id.empty()) {
      slot.browser_scope = scope;
    }
    if (slot.proxy_arguments != arguments || slot.browser_scope != scope ||
        (scope.empty() && slot.visited)) {
      slot.browser_scope = scope;
      DropIdle(slot);
      RetireEnvironment(slot);
      slot.proxy_arguments = arguments;
    }
    return &slot;
  }
  return nullptr;
}

void WebViewSnifferHost::Impl::DetachBlankHandler(Slot& slot) {
  auto view = std::move(slot.blank_view);
  if (std::exchange(slot.blank_pending, false) && view)
    view->remove_NavigationCompleted(slot.blank_token);
}

void WebViewSnifferHost::Impl::DropIdle(Slot& slot) {
  if (slot.idle_timer) KillTimer(dispatcher, slot.idle_timer);
  slot.idle_timer = 0;
  DetachBlankHandler(slot);
  if (slot.idle_controller) slot.idle_controller->Close();
  slot.idle_controller.Reset();
  if (slot.idle_hwnd) DestroyWindow(slot.idle_hwnd);
  slot.idle_hwnd = nullptr;
}

bool WebViewSnifferHost::Impl::Park(Slot& slot, Session* session) {
  if (shut_down || !session->has_popup || slot.index == 2 || session->challenge_was_required || !session->controller || !session->webview ||
      !session->hwnd || slot.idle_controller) return false;
  auto* view = session->webview.Get();
  view->Stop();
  session->controller->put_IsVisible(FALSE);
  ShowWindow(session->hwnd, SW_HIDE);
  SetWindowLongPtrW(session->hwnd, GWLP_USERDATA, 0);
  // Do not attach a new session's resource listeners to the old document.
  auto handler = Microsoft::WRL::Callback<ICoreWebView2NavigationCompletedEventHandler>(
      [post = ui, this, index = slot.index, epoch = slot.generation](ICoreWebView2* sender,
          ICoreWebView2NavigationCompletedEventArgs* args) -> HRESULT {
        if (!post->alive) return S_OK;
        const auto& parked = slots[index];
        if (!sender || !args || !parked.blank_pending || sender != parked.blank_view.Get() ||
            epoch != parked.parked_generation) return S_OK;
        BOOL ok = FALSE;
        LPWSTR url = nullptr;
        args->get_IsSuccess(&ok);
        sender->get_Source(&url);
        const bool blank = ok && url && std::wcscmp(url, L"about:blank") == 0;
        CoTaskMemFree(url);
        if (!blank) return S_OK;
        // Keep the gate closed until the dispatcher leaves this event stack.
        auto* payload = new BlankPayload();
        payload->slot_index = index;
        payload->generation = epoch;
        PostPayload(post, kMsgBlankReady, payload);
        return S_OK;
      });
  if (FAILED(view->add_NavigationCompleted(handler.Get(), &slot.blank_token))) return false;
  slot.blank_view = view;
  slot.blank_pending = true;
  slot.state = SlotState::kBlanking;
  slot.parked_generation = slot.generation;
  if (FAILED(view->Navigate(L"about:blank"))) {
    DropIdle(slot);
    return false;
  }
  slot.idle_hwnd = std::exchange(session->hwnd, nullptr);
  slot.idle_controller = std::move(session->controller);
  // KillTimer does not remove already posted WM_TIMER messages.
  slot.idle_timer = SetTimer(dispatcher, static_cast<UINT_PTR>(slot.generation),
                        kWarmIdleMs, nullptr);
  if (!slot.idle_timer) DropIdle(slot);
  return true;
}

void WebViewSnifferHost::Impl::ResumeIdle(Slot& slot, Session* session) {
  if (shut_down || !session || session->completing || !slot.idle_controller ||
      !slot.idle_hwnd || session->hwnd != slot.idle_hwnd) return;
  if (slot.idle_timer) KillTimer(dispatcher, slot.idle_timer);
  slot.idle_timer = 0;
  if (slot.blank_pending) return;
  auto payload = std::make_unique<ControllerPayload>();
  payload->slot_index = slot.index;
  payload->slot_generation = slot.generation;
  payload->session_id = session->id;
  payload->environment_epoch = slot.environment_epoch;
  payload->controller = std::move(slot.idle_controller);
  payload->hr = S_OK;
  slot.idle_hwnd = nullptr;
  // Always deliver the controller on a fresh STA turn, including when the
  // previous blank navigation finished before admission.
  PostPayload(ui, kMsgControllerCreated, payload.release());
}

void WebViewSnifferHost::Impl::CleanupSession(const std::string& id) {
  const auto it = sessions.find(id);
  if (it == sessions.end()) return;
  std::unique_ptr<Session> session = std::move(it->second);
  sessions.erase(it);
  Session* raw = session.get();
  KillTimers(raw);
  auto pending = std::move(raw->pending_result);
  auto& slot = GetSlot(raw->slot_index);
  callers.erase(raw->caller_id);
  DetachListeners(raw);
  slot.active_id.clear();
  slot.state = SlotState::kEmpty;
  browser_processes->Snapshot(slot.shared_environment.Get());
  if (slot.idle_controller && raw->hwnd == slot.idle_hwnd) {
    // Cancellation while waiting for the blank navigation.
    raw->hwnd = nullptr;
    DropIdle(slot);
  } else if (!Park(slot, raw) && raw->controller) {
    raw->controller->Close();
  }
  raw->controller.Reset();
  raw->webview.Reset();
  raw->webview2.Reset();
  raw->webview4.Reset();
  raw->webview22.Reset();
  if (raw->hwnd != nullptr) {
    SetWindowLongPtrW(raw->hwnd, GWLP_USERDATA, 0);
    DestroyWindow(raw->hwnd);
    raw->hwnd = nullptr;
  }
  if (!slot.idle_controller) RetireEnvironment(slot);
  if (pending) {
    auto cancelled = ErrorMap("cancelled");
    cancelled[flutter::EncodableValue("iframeDepth")] = flutter::EncodableValue(raw->iframe_follow_count);
    pending->Success(flutter::EncodableValue(cancelled));
  }
}

void WebViewSnifferHost::Impl::DetachListeners(Session* raw) {
  if (std::exchange(raw->detached, true)) return;
  raw->frames.clear();
  if (raw->webview) {
    // Popup suppression lives for the entire controller lifetime.
    if (raw->has_starting) raw->webview->remove_NavigationStarting(raw->starting);
    if (raw->has_frame_created && raw->webview4)
      raw->webview4->remove_FrameCreated(raw->frame_created);
    if (raw->has_frame_start) raw->webview->remove_FrameNavigationStarting(raw->frame_start);
    if (raw->has_frame_end) raw->webview->remove_FrameNavigationCompleted(raw->frame_end);
    if (raw->webview22) {
      raw->webview22->RemoveWebResourceRequestedFilterWithRequestSourceKinds(
          L"*", COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL,
          COREWEBVIEW2_WEB_RESOURCE_REQUEST_SOURCE_KINDS_ALL);
    } else {
      raw->webview->RemoveWebResourceRequestedFilter(
          L"*", COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL);
    }
    if (raw->has_token_requested) {
      raw->webview->remove_WebResourceRequested(raw->token_requested);
      raw->has_token_requested = false;
    }
    if (raw->has_token_navigation) {
      raw->webview->remove_NavigationCompleted(raw->token_navigation);
      raw->has_token_navigation = false;
    }
  }
  if (raw->webview2 && raw->has_dom)
    raw->webview2->remove_DOMContentLoaded(raw->dom_token);
  if (raw->webview2 && raw->has_token_response) {
    raw->webview2->remove_WebResourceResponseReceived(raw->token_response);
    raw->has_token_response = false;
  }
  if (raw->webview4 && raw->has_token_download) {
    raw->webview4->remove_DownloadStarting(raw->token_download);
    raw->has_token_download = false;
  }
}

void WebViewSnifferHost::Impl::Sniff(
    const flutter::EncodableMap& args,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
               result) {
  // Standalone callers can observe the session without a Flutter channel.
  // Give early failures (including a missing runtime) a diagnostic sink too.
  if (!result) {
    using Value = flutter::EncodableValue;
    result = std::make_unique<flutter::MethodResultFunctions<Value>>(
        [](const Value* value) {
          const auto* map = value ? std::get_if<flutter::EncodableMap>(value) : nullptr;
          if (!map) return;
          const auto error = map->find(Value("errorCode"));
          if (error == map->end()) return;
          const auto* code = std::get_if<std::string>(&error->second);
          if (code && *code != "cancelled") std::fprintf(stderr, "Sniff: %s\n", code->c_str());
        }, nullptr, nullptr);
  }
  const std::string session_id = ReadStringArg(args, "sessionId");
  const std::wstring url_utf8 = Utf8ToWide(ReadStringArg(args, "url"));
  if (!IsValidSessionId(session_id)) {
    result->Success(flutter::EncodableValue(ErrorMap("invalid_session")));
    return;
  }
  if (!ValidateHttpsUrl(url_utf8)) {
    result->Success(flutter::EncodableValue(ErrorMap("invalid_url")));
    return;
  }
  if (shut_down || !ui->alive) {
    result->Success(flutter::EncodableValue(ErrorMap("platform_error")));
    return;
  }
  LPWSTR version = nullptr;
  const HRESULT runtime_hr =
      GetAvailableCoreWebView2BrowserVersionString(nullptr, &version);
  if (version != nullptr) CoTaskMemFree(version);
  if (FAILED(runtime_hr)) {
    result->Success(
        flutter::EncodableValue(ErrorMap("webview_runtime_missing")));
    return;
  }

  const bool manual = ReadStringArg(args, "mode") == "manual_verify";
  std::wstring manual_host;
  if (manual && (!ReadBoolArg(args, "interactiveChallengeAllowed", false) ||
                 !ParseHttpsHost(url_utf8, &manual_host) || manual_host.empty() ||
                 manual_host.back() == L'.' || manual_host.find(L'%') != std::wstring::npos ||
                 !vela_webview_internal::SameOrigin(url_utf8, url_utf8) ||
                 AsciiLower(url_utf8).rfind(L"https://", 0) != 0 ||
                 url_utf8.find(L'#') != std::wstring::npos)) {
    result->Success(flutter::EncodableValue(ErrorMap("invalid_url")));
    return;
  }
  if (callers.count(session_id) || (manual && !verification.active_id.empty())) {
    result->Success(flutter::EncodableValue(ErrorMap("busy")));
    return;
  }

  const auto mode = ReadStringArg(args, "proxyMode");
  std::wstring arguments;
  if (mode == "direct") {
    arguments = L"--no-proxy-server";
  } else if (mode == "custom") {
    const auto endpoint = Utf8ToWide(ReadStringArg(args, "proxyUrl"));
    std::wstring host;
    if (!vela_webview_internal::ParseWebViewHost(endpoint, &host) ||
        endpoint.find_first_of(L"/?#", endpoint.find(L"://") + 3) != std::wstring::npos ||
        host.find_first_not_of(L"abcdefghijklmnopqrstuvwxyz0123456789.-:[]") != std::wstring::npos ||
        !vela_webview_internal::SameOrigin(endpoint, endpoint)) {
      result->Success(flutter::EncodableValue(ErrorMap("invalid_proxy")));
      return;
    }
    arguments = L"--proxy-server=" + endpoint;
  } else if (!mode.empty() && mode != "system") {
    result->Success(flutter::EncodableValue(ErrorMap("invalid_proxy")));
    return;
  }
  Slot* slot = manual ? &verification : AcquireSlot(arguments, ReadStringArg(args, "browserScope"));
  if (!slot) {
    result->Success(flutter::EncodableValue(ErrorMap("busy")));
    return;
  }
  if (manual) slot->proxy_arguments = arguments;

  std::wstring referer;
  std::wstring user_agent;
  if (!manual) ReadHeadersArg(args, &referer, &user_agent);
  int timeout_ms = ReadIntArg(args, "timeoutMs", kDefaultSniffTimeoutMs);
  if (timeout_ms <= 0) timeout_ms = kDefaultSniffTimeoutMs;
  if (timeout_ms < 10) timeout_ms = 10;
  if (timeout_ms > kMaxSniffTimeoutMs) timeout_ms = kMaxSniffTimeoutMs;
  const int initial_timeout_ms = std::clamp(
      ReadIntArg(args, "activeTimeoutMs", ReadIntArg(args, "initialTimeoutMs", timeout_ms)),
      10, timeout_ms);

  auto session = std::make_unique<Session>();
  session->host = this;
  session->caller_id = session_id;
  session->id = std::to_string(++generation);
  session->slot_index = slot->index;
  session->slot_generation = generation;
  session->manual = session->foreground = manual;
  session->timer_base = static_cast<UINT_PTR>(generation) * 8;
  session->target_url = url_utf8;
  session->visited_iframe_urls.insert(url_utf8);
  session->referer = referer;
  session->user_agent = user_agent;
  const auto now = GetTickCount64();
  session->hard_deadline = now + timeout_ms;
  session->verification_deadline = now + std::clamp(
      ReadIntArg(args, "verificationTimeoutMs", timeout_ms), initial_timeout_ms, timeout_ms);
  session->verification_window_ms = std::clamp(
      ReadIntArg(args, "verificationWindowMs", 0), 0, timeout_ms);
  session->stage_deadline = now + initial_timeout_ms;
  if (args.count(flutter::EncodableValue("activeTimeoutMs"))) {
    session->active_limit = session->stage_deadline;
  }
  const auto excluded = args.find(flutter::EncodableValue("excludedUrls"));
  if (excluded != args.end()) {
    if (auto list = std::get_if<flutter::EncodableList>(&excluded->second)) {
      for (const auto& item : *list) {
        if (session->excluded.size() >= 32) break;
        const auto* text = std::get_if<std::string>(&item);
        if (text && text->size() <= 4096) session->excluded.insert(Utf8ToWide(*text));
      }
    }
  }
  session->use_legacy_parser = ReadBoolArg(args, "useLegacyParser", false);
  session->ad_blocker = ReadBoolArg(args, "adBlocker", true);
  session->fast_start = ReadBoolArg(args, "fastStart", false);
  session->capture_html = manual || ReadBoolArg(args, "captureHtml", false);
  session->interactive_challenge_allowed =
      ReadBoolArg(args, "interactiveChallengeAllowed", true);
  if (manual) session->ad_blocker = false;
  if (slot->idle_controller) {
    session->hwnd = slot->idle_hwnd;
    SetWindowLongPtrW(slot->idle_hwnd, GWLP_USERDATA,
                      reinterpret_cast<LONG_PTR>(session.get()));
  } else if (!CreateSessionWindow(session.get())) {
    result->Success(flutter::EncodableValue(ErrorMap("environment_failed")));
    return;
  }
  Session* raw = session.get();
  if (slot->idle_timer) KillTimer(dispatcher, slot->idle_timer);
  slot->idle_timer = 0;
  slot->active_id = callers[session_id] = raw->id;
  slot->generation = raw->slot_generation;
  slot->state = SlotState::kCreating;
  raw->pending_result = std::move(result);
  sessions[raw->id] = std::move(session);
  if (raw->hwnd != nullptr) {
    if (SetTimer(raw->hwnd, raw->TimerId(kTimeoutTimerId),
                 static_cast<UINT>(initial_timeout_ms), nullptr) != 0) {
      raw->timeout_timer_active = true;
    }
  }
  if (!raw->timeout_timer_active) {
    RequestCompletion(raw, ErrorMap("timeout"));
    return;
  }
  CreateEnvironment(raw);
}

bool WebViewSnifferHost::Impl::ShowChallenge(
    const flutter::EncodableMap& args) {
  const std::string session_id = ReadStringArg(args, "sessionId");
  Session* session = FindCaller(session_id);
  if (!session || session->completing || !session->interactive_challenge_allowed ||
      !session->hwnd || session->verification_deadline <= GetTickCount64()) return false;
  if (session->foreground) {
    ShowForeground(session);
    return true;
  }
  if (!session->challenge_required_emitted || !verification.active_id.empty()) return false;

  // The existing challenge UI keeps its public id and original MethodResult.
  // A fresh private controller takes over. Never expose a parked browser.
  auto next = std::make_unique<Session>();
  next->host = this;
  next->caller_id = session_id;
  next->slot_index = verification.index;
  next->foreground = next->challenge_was_required = true;
  next->target_url = session->target_url;
  next->visited_iframe_urls.insert(next->target_url);
  next->capture_html = session->capture_html;
  next->ad_blocker = false;
  next->excluded = session->excluded;
  next->iframe_follow_count = session->iframe_follow_count;
  next->hard_deadline = session->hard_deadline;
  next->stage_deadline = next->verification_deadline = session->verification_deadline;
  if (!CreateSessionWindow(next.get())) return false;
  verification.proxy_arguments = GetSlot(session->slot_index).proxy_arguments;
  next->pending_result = std::move(session->pending_result);
  const auto original = session->id;
  CleanupSession(original);
  auto* raw = next.get();
  raw->id = std::to_string(++generation);
  raw->timer_base = static_cast<UINT_PTR>(generation) * 8;
  raw->slot_generation = verification.generation = generation;
  verification.active_id = callers[session_id] = raw->id;
  verification.state = SlotState::kCreating;
  sessions[raw->id] = std::move(next);
  const auto now = GetTickCount64();
  if (raw->stage_deadline <= now || !SetTimer(raw->hwnd, raw->TimerId(kTimeoutTimerId),
          static_cast<UINT>(raw->stage_deadline - now), nullptr)) {
    RequestCompletion(raw, ErrorMap("timeout"));
    return false;
  }
  raw->timeout_timer_active = true;
  CreateEnvironment(raw);
  return true;
}

void WebViewSnifferHost::Impl::ShowForeground(Session* session) {
  ShowWindow(session->hwnd, SW_RESTORE);
  ShowWindow(session->hwnd, SW_SHOWNORMAL);
  SetWindowPos(session->hwnd, HWND_TOPMOST, 0, 0, 0, 0,
               SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);
  SetWindowPos(session->hwnd, HWND_NOTOPMOST, 0, 0, 0, 0,
               SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);
  SetForegroundWindow(session->hwnd);
  if (session->controller) {
    session->controller->put_IsVisible(TRUE);
    session->controller->MoveFocus(
        COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
  }
  session->challenge_window_visible = true;
  session->http_block_poll_ticks = 0;
}

bool WebViewSnifferHost::Impl::HideChallenge(
    const flutter::EncodableMap& args) {
  const std::string session_id = ReadStringArg(args, "sessionId");
  Session* session = FindCaller(session_id);
  if (session == nullptr) return false;
  if (session->foreground) {
    CancelAndDrain(session->id);
    return true;
  }
  if (session->hwnd != nullptr) ShowWindow(session->hwnd, SW_HIDE);
  session->challenge_window_visible = false;
  return true;
}

bool WebViewSnifferHost::Impl::Cancel(const flutter::EncodableMap& args) {
  const std::string session_id = ReadStringArg(args, "sessionId");
  Session* session = FindCaller(session_id);
  if (session == nullptr) return true;
  CancelAndDrain(session->id);
  return true;
}

void WebViewSnifferHost::Impl::CancelAndDrain(const std::string& id) {
  auto* s = FindSession(id);
  if (s && !s->completing) {
    RequestCompletion(s, ErrorMap("cancelled"));
    if (s->webview) s->webview->Stop();
    DetachListeners(s);
  }
  // This channel entry is outside WebView callbacks. Draining can destroy s.
  DrainDeferred();
}

WebViewSnifferHost::WebViewSnifferHost() : impl_(std::make_unique<Impl>()) {}

WebViewSnifferHost::~WebViewSnifferHost() {
  if (impl_) impl_->Shutdown();
}

void WebViewSnifferHost::SetEventCallback(EventCallback callback) {
  if (impl_) impl_->event_callback = std::move(callback);
}

void WebViewSnifferHost::Prewarm() {
  if (impl_) impl_->Prewarm();
}

void WebViewSnifferHost::Sniff(
    const flutter::EncodableMap& args,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (!impl_) {
    if (result) result->Success(flutter::EncodableValue(ErrorMap("platform_error")));
    return;
  }
  impl_->Sniff(args, std::move(result));
}

bool WebViewSnifferHost::ShowChallenge(const flutter::EncodableMap& args) {
  return impl_ && impl_->ShowChallenge(args);
}

bool WebViewSnifferHost::HideChallenge(const flutter::EncodableMap& args) {
  return impl_ && impl_->HideChallenge(args);
}

bool WebViewSnifferHost::Cancel(const flutter::EncodableMap& args) {
  return impl_ && impl_->Cancel(args);
}

void WebViewSnifferHost::Shutdown() {
  if (impl_) impl_->Shutdown();
}
