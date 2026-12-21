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

std::wstring SessionFolderName(const std::string& id) {
  return std::wstring(id.begin(), id.end());
}

void DeleteUserDataDirAsync(std::wstring folder) {
  if (folder.empty()) return;
  std::thread([folder = std::move(folder)]() {
    const std::filesystem::path path(folder);
    for (int attempt = 0; attempt < 120; ++attempt) {
      std::error_code ec;
      std::filesystem::remove_all(path, ec);
      std::error_code exists_ec;
      const bool still_exists = std::filesystem::exists(path, exists_ec);
      if (!still_exists || exists_ec) break;
      std::this_thread::sleep_for(std::chrono::milliseconds(20));
    }
  }).detach();
}

void PostPayload(const std::shared_ptr<UiPost>& ui, UINT message,
                 PostedPayload* payload) {
  std::unique_ptr<PostedPayload> pending(payload);
  if (!ui) return;
  std::lock_guard<std::mutex> lock(ui->mutex);
  if (ui->alive && ui->hwnd && IsWindow(ui->hwnd) &&
      PostMessageW(ui->hwnd, message, 0, reinterpret_cast<LPARAM>(payload))) {
    pending.release();
  }
}

}  // namespace vela_sniffer

using namespace vela_sniffer;

WebViewSnifferHost::Impl::Impl() {
  EnsureWindowClassRegistered();
  const HINSTANCE instance = GetModuleHandleW(nullptr);
  dispatcher = CreateWindowExW(
      0, kDispatcherClassName, L"", 0, 0, 0, 0, 0, HWND_MESSAGE, nullptr,
      instance, this);
  if (dispatcher != nullptr) {
    ui->hwnd = dispatcher;
    ui->alive = true;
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
        if (self->idle_timer && wparam == self->idle_timer) self->DropIdle();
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
        if (self->shut_down || !self->blank_pending || !self->idle_controller ||
            payload->generation != self->parked_generation) return 0;
        self->DetachBlankHandler();
        if (!self->sessions.empty()) self->ResumeIdle(self->sessions.begin()->second.get());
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

void WebViewSnifferHost::Impl::Shutdown() {
  if (shut_down) return;
  shut_down = true;
  HWND to_destroy = nullptr;
  {
    std::lock_guard<std::mutex> lock(ui->mutex);
    ui->alive = false;
    to_destroy = ui->hwnd;
    ui->hwnd = nullptr;
  }
  // Close the posting gate first. Releasing COM payloads can run callbacks.
  std::vector<std::string> ids;
  for (const auto& entry : sessions) ids.push_back(entry.first);
  for (const auto& id : ids) CleanupSession(id);
  DropIdle();
  if (to_destroy != nullptr) {
    MSG msg{};
    while (PeekMessageW(&msg, to_destroy, kMsgMin, kMsgMax, PM_REMOVE)) {
      delete reinterpret_cast<PostedPayload*>(msg.lParam);
    }
    DestroyWindow(to_destroy);
  }
  dispatcher = nullptr;
  shared_environment.Reset();
  environment_creating = false;
  if (!shared_user_data_dir.empty()) {
    DeleteUserDataDirAsync(shared_user_data_dir);
    shared_user_data_dir.clear();
  }
}

void WebViewSnifferHost::Impl::EmitEvent(
    const char* method,
    flutter::EncodableMap args) {
  if (event_callback) event_callback(method, std::move(args));
}

WebViewSnifferHost::Impl::Session* WebViewSnifferHost::Impl::FindSession(
    const std::string& id) const {
  const auto it = sessions.find(id);
  return it == sessions.end() ? nullptr : it->second.get();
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
  if (!session->media_found && !session->challenge_resume_attempted &&
      session->webview) {
    session->challenge_resume_attempted = true;
    session->http_block_poll_ticks = 0;
    session->poll_ticks = 0;
    session->challenge_required_emitted = false;
    if (session->hwnd != nullptr) {
      ShowWindow(session->hwnd, SW_HIDE);
      const auto now = GetTickCount64();
      const auto left = session->hard_deadline > now ? session->hard_deadline - now : 1;
      if (SetTimer(session->hwnd, session->TimerId(kTimeoutTimerId),
                   static_cast<UINT>(std::min<ULONGLONG>(left, kChallengeResumeTimeoutMs)),
                   nullptr) != 0) {
        session->timeout_timer_active = true;
      }
    }
    EnsurePollTimer(session);
    if (!session->target_url.empty() &&
        session->last_page_url != session->target_url) {
      if (FAILED(session->webview->Navigate(session->target_url.c_str()))) {
        RequestCompletion(session, ErrorMap("navigation_failed"));
      }
    }
    return;
  }
  EmitChallengeWindowClosedAndComplete(session);
}

void WebViewSnifferHost::Impl::NoteProgress(Session* session) {
  if (!session->hwnd || session->challenge_window_visible ||
      session->challenge_resume_attempted || session->completing) return;
  const auto now = GetTickCount64();
  const auto until = std::min(session->hard_deadline, session->stage_deadline + 1500);
  if (until <= now || until <= session->stage_deadline) return;
  if (SetTimer(session->hwnd, session->TimerId(kTimeoutTimerId),
               static_cast<UINT>(until - now), nullptr)) {
    session->stage_deadline = until;
  }
}

void WebViewSnifferHost::Impl::OnTimeout(Session* session) {
  if (session == nullptr || session->completing) return;
  if (session->challenge_resume_attempted) {
    EmitChallengeWindowClosedAndComplete(session);
    return;
  }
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
      WS_EX_TOOLWINDOW, kSessionClassName, kSessionTitle,
      WS_POPUP | WS_CAPTION | WS_SYSMENU | WS_THICKFRAME | WS_MINIMIZEBOX |
          WS_MAXIMIZEBOX,
      left, top, width, height, nullptr, nullptr, GetModuleHandleW(nullptr),
      session);
  return session->hwnd != nullptr;
}

void WebViewSnifferHost::Impl::FailWaitingSessionsForEnvironment() {
  std::vector<std::string> ids;
  for (const auto& entry : sessions) {
    if (entry.second && entry.second->waiting_environment) {
      ids.push_back(entry.first);
    }
  }
  for (const auto& id : ids) {
    Session* session = FindSession(id);
    if (session == nullptr) continue;
    session->waiting_environment = false;
    RequestCompletion(session, ErrorMap("environment_failed"));
  }
}

void WebViewSnifferHost::Impl::StartSharedEnvironmentCreation(
    bool fail_waiting_on_error) {
  if (shut_down || !ui->alive) return;
  if (shared_environment || environment_creating) return;
  LPWSTR version = nullptr;
  const HRESULT runtime_hr =
      GetAvailableCoreWebView2BrowserVersionString(nullptr, &version);
  if (version != nullptr) CoTaskMemFree(version);
  if (FAILED(runtime_hr)) {
    if (fail_waiting_on_error) FailWaitingSessionsForEnvironment();
    return;
  }
  const std::filesystem::path base = ResolveVelaDataDir();
  if (base.empty()) {
    if (fail_waiting_on_error) FailWaitingSessionsForEnvironment();
    return;
  }
  const std::filesystem::path shared_dir = base /
      (L"webview_sniff_shared_" + std::to_wstring(GetCurrentProcessId()) +
       L"_" + std::to_wstring(environment_epoch));
  std::error_code ec;
  std::filesystem::create_directories(shared_dir, ec);
  if (ec) {
    if (fail_waiting_on_error) FailWaitingSessionsForEnvironment();
    return;
  }
  auto options = Microsoft::WRL::Make<CoreWebView2EnvironmentOptions>();
  if (!options || FAILED(options->put_AdditionalBrowserArguments(proxy_arguments.c_str()))) {
    if (fail_waiting_on_error) FailWaitingSessionsForEnvironment();
    return;
  }
  environment_creating = true;
  shared_user_data_dir = shared_dir.wstring();
  const std::shared_ptr<UiPost> post = ui;
  auto handler = Microsoft::WRL::Callback<
      ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler>(
      [post, epoch = environment_epoch](HRESULT result, ICoreWebView2Environment* env) -> HRESULT {
        auto* payload = new EnvPayload();
        payload->epoch = epoch;
        payload->hr = result;
        if (SUCCEEDED(result) && env != nullptr) payload->env = env;
        PostPayload(post, kMsgEnvCreated, payload);
        return S_OK;
      });
  const HRESULT hr = CreateCoreWebView2EnvironmentWithOptions(
      nullptr, shared_user_data_dir.c_str(), options.Get(), handler.Get());
  if (FAILED(hr)) {
    environment_creating = false;
    if (fail_waiting_on_error) FailWaitingSessionsForEnvironment();
  }
}

void WebViewSnifferHost::Impl::Prewarm() {
  if (shut_down || !ui->alive) return;
  if (shared_environment || environment_creating) return;
  PlanBLog(L"webview sniffer prewarm start");
  StartSharedEnvironmentCreation(/*fail_waiting_on_error=*/false);
}

void WebViewSnifferHost::Impl::CreateEnvironment(Session* session) {
  if (session == nullptr || session->completing) return;
  if (shared_environment) {
    StartController(session);
    return;
  }
  session->waiting_environment = true;
  if (environment_creating) return;
  StartSharedEnvironmentCreation(/*fail_waiting_on_error=*/true);
}

void WebViewSnifferHost::Impl::OnEnvCreated(
    std::unique_ptr<EnvPayload> payload) {
  if (shut_down || payload->epoch != environment_epoch) return;
  environment_creating = false;
  if (FAILED(payload->hr) || !payload->env) {
    shared_environment.Reset();
    FailWaitingSessionsForEnvironment();
    return;
  }
  shared_environment = payload->env;
  std::vector<std::string> ids;
  for (const auto& entry : sessions) {
    if (entry.second && entry.second->waiting_environment) {
      ids.push_back(entry.first);
    }
  }
  for (const auto& id : ids) {
    Session* session = FindSession(id);
    if (session == nullptr || session->completing) continue;
    session->waiting_environment = false;
    StartController(session);
  }
}

void WebViewSnifferHost::Impl::StartController(Session* session) {
  if (session == nullptr || session->completing) return;
  if (!shared_environment) {
    RequestCompletion(session, ErrorMap("environment_failed"));
    return;
  }
  if (idle_controller) {
    ResumeIdle(session);
    return;
  }
  // A cancelled asynchronous creation must finish and close before starting
  // another one. Its completion will wake the current session.
  if (!creating_id.empty()) return;
  creating_id = session->id;
  const std::shared_ptr<UiPost> post = ui;
  const std::string session_id = session->id;
  auto handler = Microsoft::WRL::Callback<
      ICoreWebView2CreateCoreWebView2ControllerCompletedHandler>(
      [post, session_id](HRESULT result,
                         ICoreWebView2Controller* controller) -> HRESULT {
        auto* next = new ControllerPayload();
        next->session_id = session_id;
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
  HRESULT hr = shared_environment.As(&environment);
  if (SUCCEEDED(hr)) hr = environment->CreateCoreWebView2ControllerOptions(&options);
  if (SUCCEEDED(hr) && !options) hr = E_POINTER;
  if (SUCCEEDED(hr)) hr = options->put_IsInPrivateModeEnabled(TRUE);
  if (SUCCEEDED(hr)) {
    hr = environment->CreateCoreWebView2ControllerWithOptions(
        session->hwnd, options.Get(), handler.Get());
  }
  if (FAILED(hr)) {
    creating_id.clear();
    RequestCompletion(session, ErrorMap("controller_failed"));
  }
}

void WebViewSnifferHost::Impl::ApplySettings(Session* session) {
  ComPtr<ICoreWebView2Settings> settings;
  if (FAILED(session->webview->get_Settings(&settings)) || !settings) {
    return;
  }
  settings->put_IsScriptEnabled(TRUE);
  settings->put_IsWebMessageEnabled(FALSE);
  settings->put_AreDefaultScriptDialogsEnabled(TRUE);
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
}

void WebViewSnifferHost::Impl::OnControllerCreated(
    std::unique_ptr<ControllerPayload> payload) {
  const bool created = creating_id == payload->session_id;
  if (created) creating_id.clear();
  Session* session = FindSession(payload->session_id);
  if (shut_down || !session || session->completing) {
    if (payload->controller) payload->controller->Close();
    if (!shut_down && created && !sessions.empty() && !sessions.begin()->second->waiting_environment)
      StartController(sessions.begin()->second.get());
    return;
  }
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
  session->webview.As(&session->webview2);
  session->webview.As(&session->webview4);
  ApplySettings(session);
  ResizeWebView(session);
  session->controller->put_IsVisible(TRUE);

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
        if (uri != L"about:blank" && !ValidateWebViewUrl(uri)) {
          args->put_Cancel(TRUE);
          return S_OK;
        }
        if (FAILED(args->get_NavigationId(&s->navigation_id))) {
          args->put_Cancel(TRUE);
          return S_OK;
        }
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
        s->challenge_script_in_flight = false;
        s->loading_frames.clear();
        s->frames.clear();
        s->main = {};
        s->frames_created = s->frame_failures = s->script_failures = s->frame_samples = 0;
        s->videos = s->blobs = s->streams = s->ready = s->mse = 0;
        s->loaded_at = s->incomplete_since = 0;
        s->discovered.clear();
        s->truncated = false;
        s->active_media.clear();
        EnsurePollTimer(s);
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
  if (created) {
    // Wait for document-start registration before the very first navigation.
    // Warm controllers already have this stateless script. No callback can
    // navigate a replacement session even if the public id was reused.
    auto ready = Microsoft::WRL::Callback<ICoreWebView2AddScriptToExecuteOnDocumentCreatedCompletedHandler>(
        [this, post = ui, session_id](HRESULT, LPCWSTR) -> HRESULT {
          auto* s = post->alive ? FindSession(session_id) : nullptr;
          if (s && s->webview && !s->completing && !s->epoch &&
              FAILED(s->webview->Navigate(s->target_url.c_str()))) {
            RequestCompletion(s, ErrorMap("navigation_failed"));
          }
          return S_OK;
        });
    if (SUCCEEDED(session->webview->AddScriptToExecuteOnDocumentCreated(
            kMediaSourceScript, ready.Get()))) return;
  }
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
    session->controller->put_Bounds(bounds);
  }
}

void WebViewSnifferHost::Impl::MaybeEmitChallenge(Session* session) {
  if (session == nullptr || session->completing || session->media_found ||
      session->challenge_required_emitted) {
    return;
  }
  if (session->challenge_resume_attempted) {
    EmitChallengeWindowClosedAndComplete(session);
    return;
  }
  if (!session->interactive_challenge_allowed) {
    RequestCompletion(session, ErrorMap("challenge_detected"));
    return;
  }
  session->challenge_required_emitted = true;
  session->challenge_was_required = true;
  session->http_block_poll_ticks = 0;
  const std::wstring url = !session->last_page_url.empty()
                               ? session->last_page_url
                               : session->target_url;
  flutter::EncodableMap event;
  event[flutter::EncodableValue("sessionId")] =
      flutter::EncodableValue(session->caller_id);
  event[flutter::EncodableValue("url")] =
      flutter::EncodableValue(WideToUtf8(url));
  PlanBLog(L"webview sniffer challenge session=%s",
           Utf8ToWide(session->id).c_str());
  EmitEvent("challengeRequired", std::move(event));
}

WebViewSnifferHost::Impl::Session* WebViewSnifferHost::Impl::FindCaller(
    const std::string& caller_id) const {
  if (sessions.empty()) return nullptr;
  auto* active = sessions.begin()->second.get();
  return active->caller_id == caller_id ? active : nullptr;
}

void WebViewSnifferHost::Impl::DetachBlankHandler() {
  auto view = std::move(blank_view);
  if (std::exchange(blank_pending, false) && view)
    view->remove_NavigationCompleted(blank_token);
}

void WebViewSnifferHost::Impl::DropIdle() {
  if (idle_timer) KillTimer(dispatcher, idle_timer);
  idle_timer = 0;
  DetachBlankHandler();
  if (idle_controller) idle_controller->Close();
  idle_controller.Reset();
  if (idle_hwnd) DestroyWindow(idle_hwnd);
  idle_hwnd = nullptr;
}

bool WebViewSnifferHost::Impl::Park(Session* session) {
  if (shut_down || !session->controller || !session->webview ||
      !session->hwnd || idle_controller) return false;
  auto* view = session->webview.Get();
  view->Stop();
  session->controller->put_IsVisible(FALSE);
  ShowWindow(session->hwnd, SW_HIDE);
  SetWindowLongPtrW(session->hwnd, GWLP_USERDATA, 0);
  // Do not attach a new session's resource listeners to the old document.
  auto handler = Microsoft::WRL::Callback<ICoreWebView2NavigationCompletedEventHandler>(
      [post = ui, this, epoch = generation](ICoreWebView2* sender,
          ICoreWebView2NavigationCompletedEventArgs* args) -> HRESULT {
        if (!post->alive || !sender || !args || !blank_pending || sender != blank_view.Get() ||
            epoch != parked_generation) return S_OK;
        BOOL ok = FALSE;
        LPWSTR url = nullptr;
        args->get_IsSuccess(&ok);
        sender->get_Source(&url);
        const bool blank = ok && url && std::wcscmp(url, L"about:blank") == 0;
        CoTaskMemFree(url);
        if (!blank) return S_OK;
        // Keep the gate closed until the dispatcher leaves this event stack.
        auto* payload = new BlankPayload();
        payload->generation = epoch;
        PostPayload(post, kMsgBlankReady, payload);
        return S_OK;
      });
  if (FAILED(view->add_NavigationCompleted(handler.Get(), &blank_token))) return false;
  blank_view = view;
  blank_pending = true;
  parked_generation = generation;
  if (FAILED(view->Navigate(L"about:blank"))) {
    DropIdle();
    return false;
  }
  idle_hwnd = std::exchange(session->hwnd, nullptr);
  idle_controller = std::move(session->controller);
  // KillTimer does not remove already posted WM_TIMER messages.
  idle_timer = SetTimer(dispatcher, static_cast<UINT_PTR>(generation),
                        kWarmIdleMs, nullptr);
  if (!idle_timer) DropIdle();
  return true;
}

void WebViewSnifferHost::Impl::ResumeIdle(Session* session) {
  if (shut_down || !session || session->completing || !idle_controller ||
      !idle_hwnd || session->hwnd != idle_hwnd) return;
  if (idle_timer) KillTimer(dispatcher, idle_timer);
  idle_timer = 0;
  if (blank_pending) return;
  auto payload = std::make_unique<ControllerPayload>();
  payload->session_id = session->id;
  payload->controller = std::move(idle_controller);
  payload->hr = S_OK;
  idle_hwnd = nullptr;
  OnControllerCreated(std::move(payload));
}

void WebViewSnifferHost::Impl::CleanupSession(const std::string& id) {
  const auto it = sessions.find(id);
  if (it == sessions.end()) return;
  std::unique_ptr<Session> session = std::move(it->second);
  sessions.erase(it);
  Session* raw = session.get();
  KillTimers(raw);
  auto pending = std::move(raw->pending_result);
  raw->frames.clear();
  if (raw->webview) {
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
  if (idle_controller && raw->hwnd == idle_hwnd) {
    // Cancellation while waiting for the blank navigation.
    raw->hwnd = nullptr;
    DropIdle();
  } else if (!Park(raw) && raw->controller) {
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
  if (pending) pending->Success(flutter::EncodableValue(ErrorMap("cancelled")));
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

  if (!sessions.empty()) {
    auto* current = sessions.begin()->second.get();
    if (!current->completing) {
      result->Success(flutter::EncodableValue(ErrorMap("busy")));
      return;
    }
    CleanupSession(current->id);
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
  if (arguments != proxy_arguments) {
    DropIdle();
    shared_environment.Reset();
    if (!shared_user_data_dir.empty()) DeleteUserDataDirAsync(shared_user_data_dir);
    shared_user_data_dir.clear();
    ++environment_epoch;
    environment_creating = false;
    proxy_arguments = std::move(arguments);
  }

  std::wstring referer;
  std::wstring user_agent;
  ReadHeadersArg(args, &referer, &user_agent);
  int timeout_ms = ReadIntArg(args, "timeoutMs", kDefaultSniffTimeoutMs);
  if (timeout_ms <= 0) timeout_ms = kDefaultSniffTimeoutMs;
  if (timeout_ms < 10) timeout_ms = 10;
  if (timeout_ms > kMaxSniffTimeoutMs) timeout_ms = kMaxSniffTimeoutMs;
  const int initial_timeout_ms = std::clamp(
      ReadIntArg(args, "initialTimeoutMs", timeout_ms), 10, timeout_ms);

  const std::filesystem::path base = ResolveVelaDataDir();
  if (base.empty()) {
    result->Success(flutter::EncodableValue(ErrorMap("environment_failed")));
    return;
  }

  auto session = std::make_unique<Session>();
  session->host = this;
  session->caller_id = session_id;
  session->id = std::to_string(++generation);
  session->timer_base = static_cast<UINT_PTR>(generation) * 8;
  session->target_url = url_utf8;
  session->visited_iframe_urls.insert(url_utf8);
  session->referer = referer;
  session->user_agent = user_agent;
  const auto now = GetTickCount64();
  session->hard_deadline = now + timeout_ms;
  session->verification_deadline = now + std::clamp(
      ReadIntArg(args, "verificationTimeoutMs", timeout_ms), initial_timeout_ms, timeout_ms);
  session->stage_deadline = now + initial_timeout_ms;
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
  session->capture_html = ReadBoolArg(args, "captureHtml", false);
  session->interactive_challenge_allowed =
      ReadBoolArg(args, "interactiveChallengeAllowed", true);
  if (idle_controller) {
    session->hwnd = idle_hwnd;
    SetWindowLongPtrW(idle_hwnd, GWLP_USERDATA,
                      reinterpret_cast<LONG_PTR>(session.get()));
  } else if (!CreateSessionWindow(session.get())) {
    result->Success(flutter::EncodableValue(ErrorMap("environment_failed")));
    return;
  }
  Session* raw = session.get();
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
  if (session == nullptr || session->completing ||
      session->hwnd == nullptr) {
    return false;
  }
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
  // The interactive allowance starts at admission too. Reopening the
  // window cannot reset or extend either absolute deadline.
  const auto now = GetTickCount64();
  if (session->verification_deadline > session->stage_deadline &&
      session->verification_deadline > now &&
      SetTimer(session->hwnd, session->TimerId(kTimeoutTimerId),
               static_cast<UINT>(session->verification_deadline - now), nullptr)) {
    session->stage_deadline = session->verification_deadline;
  }
  return true;
}

bool WebViewSnifferHost::Impl::HideChallenge(
    const flutter::EncodableMap& args) {
  const std::string session_id = ReadStringArg(args, "sessionId");
  Session* session = FindCaller(session_id);
  if (session == nullptr) return false;
  if (session->hwnd != nullptr) ShowWindow(session->hwnd, SW_HIDE);
  session->challenge_window_visible = false;
  return true;
}

bool WebViewSnifferHost::Impl::Cancel(const flutter::EncodableMap& args) {
  const std::string session_id = ReadStringArg(args, "sessionId");
  Session* session = FindCaller(session_id);
  if (session == nullptr) return true;
  if (!session->completing) {
    RequestCompletion(session, ErrorMap("cancelled"));
  }
  return true;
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
