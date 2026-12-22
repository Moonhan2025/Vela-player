// Standalone STA pool and navigation regression tests.
#include <flutter/encodable_value.h>
#include <flutter/method_result.h>
#include <functional>
#include <memory>
#define private public
#include "../../windows/runner/webview_sniffer_host.h"
#undef private
#include "../../windows/runner/webview_sniffer_internal.h"
#include "../../windows/runner/webview_sniffer_scripts.h"
#include <cstdio>
#include <shlwapi.h>

using Host = WebViewSnifferHost::Impl;
using namespace vela_sniffer;

std::filesystem::path ResolveVelaDataDir() {
  return std::filesystem::temp_directory_path() /
         (L"vela-pool-test-" + std::to_wstring(GetCurrentProcessId()));
}
void PlanBLog(const wchar_t*, ...) {}
std::string Utf8FromUtf16(const wchar_t* input) {
  const int bytes = WideCharToMultiByte(CP_UTF8, 0, input, -1, nullptr, 0, nullptr, nullptr);
  std::string result(bytes, 0);
  WideCharToMultiByte(CP_UTF8, 0, input, -1, result.data(), bytes, nullptr, nullptr);
  if (bytes) result.pop_back();
  return result;
}

void Check(bool ok, const char* message) {
  printf("%s %s\n", ok ? "PASS" : "FAIL", message);
  fflush(stdout);
  if (!ok) std::exit(1);
}

template <typename F>
bool Pump(F condition, ULONGLONG wait_ms = 12000) {
  const auto end = GetTickCount64() + wait_ms;
  while (!condition() && GetTickCount64() < end) {
    MSG msg{};
    while (PeekMessage(&msg, nullptr, 0, 0, PM_REMOVE)) {
      TranslateMessage(&msg);
      DispatchMessage(&msg);
    }
    Sleep(5);
  }
  return condition();
}

using Value = flutter::EncodableValue;
struct CaptureResult : flutter::MethodResult<Value> {
  explicit CaptureResult(flutter::EncodableMap& data, int* count = nullptr)
      : calls(count), output(data) {}
  int* calls;
  flutter::EncodableMap& output;
  void SuccessInternal(const Value* value) override {
    if (calls) ++*calls;
    if (value) output = std::get<flutter::EncodableMap>(*value);
  }
  void ErrorInternal(const std::string&, const std::string&, const Value*) override {}
  void NotImplementedInternal() override {}
};


struct Navigation final : Microsoft::WRL::RuntimeClass<
    Microsoft::WRL::RuntimeClassFlags<Microsoft::WRL::ClassicCom>,
    Microsoft::WRL::ChainInterfaces<ICoreWebView2NavigationCompletedEventArgs2,
                                    ICoreWebView2NavigationCompletedEventArgs>> {
  UINT64 id = 7;
  int http = 0;
  HRESULT read = S_OK;
  BOOL success = FALSE;
  COREWEBVIEW2_WEB_ERROR_STATUS error = COREWEBVIEW2_WEB_ERROR_STATUS_HOST_NAME_NOT_RESOLVED;
  HRESULT STDMETHODCALLTYPE get_NavigationId(UINT64* out) override { *out = id; return S_OK; }
  HRESULT STDMETHODCALLTYPE get_IsSuccess(BOOL* out) override { *out = success; return read; }
  HRESULT STDMETHODCALLTYPE get_WebErrorStatus(COREWEBVIEW2_WEB_ERROR_STATUS* out) override {
    *out = error;
    return read;
  }
  HRESULT STDMETHODCALLTYPE get_HttpStatusCode(int* out) override { *out = http; return S_OK; }
};

void NavigationTests() {
  Host host;
  auto event = Microsoft::WRL::Make<Navigation>();
  auto* args = static_cast<ICoreWebView2NavigationCompletedEventArgs2*>(event.Get());
  Host::Session s;
  s.host = &host;
  s.document_uri = L"https://example.test/player";
  s.navigation_id = s.follow_id = 7;
  s.iframe_follow_count = 2;
  auto fail = [&](bool main = true) { return host.TryFailPlayerNavigation(&s, args, main); };
  Check(!fail(false), "unknown frame");
  s.frame_navigations[7] = {0, 7, 1, 0, L"https://example.test/ad/player", false};
  Check(!fail(false), "unselected ad DNS failure");
  event->success = TRUE;
  Check(!fail(), "success");
  event->success = FALSE;
  event->read = E_FAIL;
  Check(!fail(), "failed getter");
  event->read = S_OK;
  for (int http : {403, 503, 404}) {
    event->http = http;
    Check(!fail(), "HTTP response is not fatal transport failure");
  }
  event->http = 0;
  for (auto error : {COREWEBVIEW2_WEB_ERROR_STATUS_CONNECTION_ABORTED,
                     COREWEBVIEW2_WEB_ERROR_STATUS_OPERATION_CANCELED,
                     COREWEBVIEW2_WEB_ERROR_STATUS_UNKNOWN}) {
    event->error = error;
    Check(!fail(), "nonfatal");
  }
  event->error = COREWEBVIEW2_WEB_ERROR_STATUS_CERTIFICATE_EXPIRED;
  for (bool* flag : {&s.pending_media_active, &s.cookie_fetch_pending, &s.challenge_was_required, &s.media_found}) {
    *flag = true;
    Check(!fail(), "pending or verification guard");
    *flag = false;
  }
  s.mse = 1;
  Check(!fail(), "MSE guard");
  s.mse = 0;
  host.Offer(&s, {L"https://example.test/movie.mp4", {L"mp4"}, 10, 0, {}, {}, {}, {}});
  host.CancelPendingMedia(&s);
  Check(!s.candidates.empty() && !fail(), "DOM candidate guard");
  s.candidates.clear();
  Check(fail(), "follow TLS failure");
  Check(!fail(), "exactly once");
  Host::Session main;
  main.host = &host;
  main.document_uri = s.document_uri;
  main.navigation_id = 7;
  event->error = COREWEBVIEW2_WEB_ERROR_STATUS_HOST_NAME_NOT_RESOLVED;
  Check(host.TryFailPlayerNavigation(&main, args, true), "main DNS");
  const std::wstring jsd = L"/cdn-cgi/challenge-platform/scripts/jsd/main.js";
  Check(!ContainsChallengeMarker(jsd, 200, false, false), "passive JSD");
  Check(ContainsChallengeMarker(jsd, 200, true, false) &&
        ContainsChallengeMarker(jsd, 200, false, true) &&
        ContainsChallengeMarker(jsd + L" Checking your browser", 200, false, false) &&
        ContainsChallengeMarker(jsd, 503, false, false), "strong challenge beats JSD");
}

int failures = 0;
void Regression(bool ok, const char* label) {
  printf("%s %s\n", ok ? "PASS" : "FAIL", label);
  fflush(stdout);
  if (!ok) ++failures;
}

#include "webview_sniffer_test.cpp"

void PoolTests() {
  RouteTests();
  Host host;
  host.Prewarm();
  Check(!host.slots[1].environment_creating, "lazy second slot");
  using Map = flutter::EncodableMap;
  auto args = [](const char* id) {
    return Map{{Value("sessionId"), Value(id)}, {Value("timeoutMs"), Value(120000)},
               {Value("url"), Value("https://media.example.test/")}};
  };
  auto start = [&](const char* id) {
    auto request = args(id);
    request[Value("browserScope")] = Value("pool");
    request[Value("activeTimeoutMs")] = Value(110000);
    request[Value("verificationWindowMs")] = Value(90000);
    request[Value("proxyMode")] = Value(*id == 'A' ? "direct" : "system");
    host.Sniff(request, nullptr);
    auto* s = host.FindCaller(id);
    Check(s && !s->completing, "admitted");
    s->target_url = L"about:blank";
    return s->id;
  };
  auto warm_folder = host.slots[0].directory->folder;
  auto first = start("A");
  Regression(host.slots[0].directory->folder == warm_folder, "P2-02 fresh prewarm adopted");
  start("B");
  Map busy;
  host.Sniff(args("C"), std::make_unique<CaptureResult>(busy));
  Check(std::get<std::string>(busy.at(Value("errorCode"))) == "busy", "third refused");
  host.Cancel(args("A"));
  Check(host.FindCaller("A")->completing && !host.FindCaller("B")->completing, "creation cancel isolated");
  busy.clear();
  host.Sniff(args("A"), std::make_unique<CaptureResult>(busy));
  Check(std::get<std::string>(busy.at(Value("errorCode"))) == "busy", "duplicate id draining");
  Check(Pump([&] { return !host.FindCaller("A"); }), "drain creating");
  Check(start("A") != first, "new id");
  auto ready = [&] {
    return host.FindCaller("A") && host.FindCaller("B") &&
           host.FindCaller("A")->document_loaded && host.FindCaller("B")->document_loaded;
  };
  Check(Pump(ready), "both active");
  auto* a = host.FindCaller("A");
  {
    Microsoft::WRL::ComPtr<ICoreWebView2Settings> settings;
    BOOL dialogs = TRUE;
    Regression(SUCCEEDED(a->webview->get_Settings(&settings)) &&
        SUCCEEDED(settings->get_AreDefaultScriptDialogsEnabled(&dialogs)) &&
        !dialogs && a->has_popup && host.FindCaller("B")->has_popup,
        "P0-03 hidden popup and dialog guard");
    const auto limit = a->hard_deadline - 10000;
    host.NoteProgress(a);
    Regression(a->stage_deadline == limit, "P1-14 active deadline reserves channel time");
    Regression(!ValidateFollowIframeUrl(L"https://fixture.test/analytics/player",
        L"https://fixture.test/"), "P1-04 analytics frame");
  }
  auto stale_script = std::make_unique<ScriptPayload>();
  stale_script->session_id = a->id;
  stale_script->slot_generation = a->slot_generation - 1;
  stale_script->epoch = a->epoch;
  stale_script->page_capture = true;
  a->page_script_in_flight = true;
  host.OnScriptResult(std::move(stale_script));
  Check(a->page_script_in_flight, "same id wrong slot generation ignored");
  a->page_script_in_flight = false;
  Check(a->webview.Get() != host.FindCaller("B")->webview.Get() &&
        host.slots[0].proxy_arguments != host.slots[1].proxy_arguments, "independent proxy environments");
  auto stale = std::make_unique<CookiesPayload>();
  stale->session_id = first;
  stale->epoch = a->epoch;
  a->cookie_fetch_pending = true;
  host.OnCookiesReady(std::move(stale));
  Check(a->cookie_fetch_pending && !a->completing, "old cookie ignored");
  a->cookie_fetch_pending = false;
  auto install = [&](Host::Session* session) {
    EventRegistrationToken token{};
    auto handler = Microsoft::WRL::Callback<ICoreWebView2WebResourceRequestedEventHandler>(
        [&host, index = session->slot_index](ICoreWebView2*,
            ICoreWebView2WebResourceRequestedEventArgs* event) -> HRESULT {
          Microsoft::WRL::ComPtr<ICoreWebView2WebResourceRequest> request;
          event->get_Request(&request);
          LPWSTR raw = nullptr;
          request->get_Uri(&raw);
          std::wstring uri(raw);
          CoTaskMemFree(raw);
          std::string html = "<html><body>fixture</body></html>";
          std::wstring headers = L"Content-Type: text/html";
          if (uri == L"https://fixture.test/") {
            html = R"(<iframe src="https://fixture.test/player"></iframe>
                      <iframe src="https://fixture.test/ad/player"></iframe>)";
          } else if (uri == L"https://fixture.test/block" || uri == L"https://fixture.test/ad/player") {
            headers += L"\r\nCF-Mitigated: Challenge";
          } else if (uri == L"https://www.example.test/play/nested") {
            html = R"(<iframe src="/panel"></iframe><iframe style="width:0;height:0;border:0" src="/panel"></iframe>)";
            headers += L"\r\nSet-Cookie: pref=one; Path=/; Secure";
          } else if (uri == L"https://www.example.test/panel") {
            html = R"(<form id="challenge-form"><input></form>)";
          } else if (uri == L"https://www.example.test/play/frame") {
            html = R"(<iframe src="https://other.test/Challenge"></iframe>)";
            headers += L"\r\nSet-Cookie: pref=one; Path=/; Secure";
          } else if (uri == L"https://www.example.test/play/blocked") {
            html = R"(<form id="challenge-form"><input></form>)";
            headers += L"\r\nSet-Cookie: pref=one; Path=/; Secure";
          } else if (uri == L"https://www.example.test/play") {
            html = R"(<button class="play-btn" onclick="document.title='clicked'">Play</button>)";
            headers += L"\r\nSet-Cookie: fixture=memory-only; Path=/play; Secure; HttpOnly; Domain=example.test";
          }
          Microsoft::WRL::ComPtr<IStream> body;
          body.Attach(SHCreateMemStream(reinterpret_cast<const BYTE*>(html.data()), static_cast<UINT>(html.size())));
          Microsoft::WRL::ComPtr<ICoreWebView2WebResourceResponse> response;
          host.GetSlot(index).shared_environment->CreateWebResourceResponse(
              body.Get(), 200, L"OK", headers.c_str(), &response);
          return event->put_Response(response.Get());
        });
    Check(SUCCEEDED(session->webview->add_WebResourceRequested(handler.Get(), &token)), "offline fixture");
    return token;
  };
  auto manual = args("verify");
  manual[Value("mode")] = Value("manual_verify");
  Map denied;
  host.Sniff(manual, std::make_unique<CaptureResult>(denied));
  Check(!denied.empty() && !host.FindCaller("verify"), "manual opt-in required");
  manual[Value("interactiveChallengeAllowed")] = Value(true);
  host.Sniff(manual, nullptr);
  Check(host.FindCaller("verify") && host.sessions.size() == 3, "manual independent");
  auto cancelled_dir = host.verification.directory->folder;
  host.Cancel(manual);
  Check(Pump([&] { return !host.FindCaller("verify"); }), "manual creation cancelled");
  Map verified;
  host.Sniff(manual, std::make_unique<CaptureResult>(verified));
  auto verified_dir = host.verification.directory->folder;
  auto* visible = host.FindCaller("verify");
  visible->target_url = L"about:blank";
  Check(Pump([&] { return !verified.empty() || visible->webview; }) && verified.empty() &&
        IsWindowVisible(visible->hwnd) && visible->confirm_button && !visible->poll_timer_active,
        "visible separate manual HWND, no polling");
  auto manual_token = install(visible);
  visible->target_url = L"https://www.example.test/play";
  visible->webview->Navigate(visible->target_url.c_str());
  Check(Pump([&] { return IsWindowEnabled(visible->confirm_button) != FALSE; }), "manual document ready");
  Check(!visible->play_prompt_attempted && !visible->poll_timer_active && visible->frames.empty(),
        "manual document does not run playback scripts");
  visible->webview->remove_WebResourceRequested(manual_token);
  // Offline fixture has no CAPTCHA. Exercise the native confirmation handler.
  host.ConfirmManual(visible);
  Check(Pump([&] { return !verified.empty(); }) &&
        std::get<std::string>(verified.at(Value("status"))) == "verified" &&
        !std::get<std::string>(verified.at(Value("userAgent"))).empty() &&
        std::get<flutter::EncodableList>(verified.at(Value("cookies"))).size() == 1 &&
        !verified.count(Value("html")) && !verified.count(Value("finalUrl")),
        "only UA and scoped cookie returned");
  Check(host.slots[0].state == Host::SlotState::kActive &&
        host.slots[1].state == Host::SlotState::kActive, "manual completion leaves both headless slots active");
  for (auto target : {L"https://www.example.test/play/blocked", L"https://www.example.test/play/frame"}) {
    Map challenge;
    host.Sniff(manual, std::make_unique<CaptureResult>(challenge));
    auto* pending = host.FindCaller("verify");
    pending->target_url = L"about:blank";
    Check(Pump([&] { return pending->webview != nullptr; }), "challenge controller");
    install(pending);
    pending->target_url = target;
    pending->webview->Navigate(pending->target_url.c_str());
    Check(Pump([&] { return IsWindowEnabled(pending->confirm_button) != FALSE; }), "challenge ready");
    host.ConfirmManual(pending);
    Check(Pump([&] { return !challenge.empty() || !pending->confirming; }), "confirmation returned");
    Regression(challenge.empty() && IsWindowEnabled(pending->confirm_button),
               "P1-06 visible challenge stays open");
    host.Cancel(manual);
    Check(Pump([&] { return !host.FindCaller("verify"); }), "challenge drained");
  }
  NestedConfirmation(host, manual, install);
  FailureOrder(host, start, ready, install);
  a = host.FindCaller("A");
  auto token = install(a);
  a->webview->Navigate(L"https://fixture.test/");
  Check(Pump([&] { return a->main.valid && a->main.player_count == 1 &&
      a->frame_navigations.size() == 2 && a->loading_frames.empty(); }), "real Frame2 binding");
  auto event = Microsoft::WRL::Make<Navigation>();
  auto* nav_args = static_cast<ICoreWebView2NavigationCompletedEventArgs2*>(event.Get());
  UINT64 player = 0;
  for (auto& item : a->frame_navigations) {
    if (item.second.selected_player) {
      player = item.first;
    } else {
      event->id = item.first;
      Check(!host.TryFailPlayerNavigation(a, nav_args, false), "ad DNS ignored");
    }
  }
  Check(!a->challenge_header && player, "third-party challenge ignored");
  event->id = player;
  auto& record = a->frame_navigations.at(player);
  ++record.revision;
  Check(!host.TryFailPlayerNavigation(a, nav_args, false), "stale frame revision ignored");
  --record.revision;
  a->loading_frames.insert(player + 1);
  Check(!host.TryFailPlayerNavigation(a, nav_args, false), "unfinished sibling prevents early exit");
  a->loading_frames.clear();
  record.failure = COREWEBVIEW2_WEB_ERROR_STATUS_UNKNOWN;
  Check(Pump([&] {
    for (auto& item : a->frames)
      if (item.first != record.frame_id && (!item.second.snapshot.valid || item.second.pending)) return false;
    return !a->media_script_in_flight && !a->challenge_script_in_flight;
  }), "sibling sampled");
  for (auto& item : a->frames) {
    if (item.first == record.frame_id) continue;
    item.second.pending = true;
    Regression(!host.TryFailPlayerNavigation(a, nav_args, false), "P1-04 unsampled sibling");
    if (a->completing) return;
    item.second.pending = false;
  }
  a->webview->remove_WebResourceRequested(token);
  Map failed;
  a->pending_result = std::make_unique<CaptureResult>(failed);
  a->iframe_follow_count = 2;
  Check(host.TryFailPlayerNavigation(a, nav_args, false) && Pump([&] { return !failed.empty(); }) &&
        std::get<std::string>(failed.at(Value("errorCode"))) == "webview_iframe_failed" &&
        std::get<int>(failed.at(Value("iframeDepth"))) == 2, "selected DNS keeps committed depth");
  start("A");
  Check(Pump(ready), "replacement after failure");
  a = host.FindCaller("A");
  token = install(a);
  a->capture_html = true;
  a->interactive_challenge_allowed = false;
  Map blocked;
  a->pending_result = std::make_unique<CaptureResult>(blocked);
  a->webview->Navigate(L"https://fixture.test/block");
  Check(Pump([&] { return !blocked.empty(); }, 5000) &&
        std::get<std::string>(blocked.at(Value("errorCode"))) == "challenge_detected",
        "200 main capture challenge header");
  host.slots[0].blank_view->remove_WebResourceRequested(token);
  start("A");
  Check(Pump(ready), "replacement after challenge");
  a = host.FindCaller("A");
  auto* b = host.FindCaller("B");
  b->interactive_challenge_allowed = true;
  host.MaybeEmitChallenge(b);
  Regression(b->stage_deadline <= GetTickCount64() + 90000 &&
             b->stage_deadline == b->verification_deadline, "P1-14 verification phase bounded");
  host.Cancel(args("B"));
  Check(Pump([&] { return host.sessions.size() == 1; }) && host.FindCaller("A") == a, "cancel B retains A");
  host.Cancel(args("A"));
  Check(Pump([&] { return host.sessions.empty(); }), "empty");
  for (int round = 0; round < 100; ++round) {
    start("A");
    start("B");
    if (!round) {
      auto* old = new BlankPayload();
      old->slot_index = 1;
      old->generation = host.slots[1].parked_generation - 1;
      const bool was_pending = host.slots[1].blank_pending;
      SendMessage(host.dispatcher, kMsgBlankReady, 0, reinterpret_cast<LPARAM>(old));
      Check(host.slots[1].blank_pending == was_pending, "wrong blank generation ignored");
    }
    Check(Pump(ready), "warm reentry");
    host.Cancel(args("A"));
    host.Cancel(args("B"));
    Check(Pump([&] { return host.sessions.empty(); }), "both drained");
  }
  const auto began = GetTickCount64();
  Pump([&] { return GetTickCount64() - began >= 59000; }, 59500);
  Check(host.slots[0].idle_controller && host.slots[1].idle_controller, "both warm at 59s");
  start("A");
  Check(Pump([&] { return !host.slots[1].idle_controller; }, 3000) &&
        GetTickCount64() - began >= 59900 && host.FindCaller("A")->controller, "60s idle only");
  start("B");
  auto processes = host.browser_processes;
  Check(processes->handles.size() >= 3, "owned process handles tracked");
  const auto path = host.slots[0].directory->folder;
  host.Shutdown();
  Regression(host.shutdown_clean && processes->AllExited() && !std::filesystem::exists(path), "P1-05 shutdown barrier");
  host.Shutdown();
  Check(host.sessions.empty() && Pump([&] { return processes->AllExited(); }), "shutdown and late creation");
  Check(!std::filesystem::exists(cancelled_dir) && !std::filesystem::exists(verified_dir),
        "cancelled and verified temporary directories removed");
  printf("BrowserProcessExited events: %zu\n", processes->exited);
  Check(processes->exited > 0, "browser exit event observed");
  {
    Host scoped;
    std::wstring previous;
    int pass = 0;
    for (const char* scope : {"rule1", "rule2", "rule2"}) {
      auto request = args("A");
      request[Value("browserScope")] = Value(scope);
      scoped.Sniff(request, nullptr);
      auto* active = scoped.FindCaller("A");
      active->target_url = L"about:blank";
      Check(Pump([&] { return active->document_loaded; }), "scope ready");
      auto current = scoped.GetSlot(active->slot_index).directory->folder;
      if (!previous.empty()) {
        Regression((previous == current) == (++pass == 2), "P1-01 scope profile identity");
      }
      previous = current;
      scoped.Cancel(request);
      Check(Pump([&] { return scoped.sessions.empty(); }), "scope drain");
    }
  }
}

int main() {
  Check(SUCCEEDED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED)), "STA");
  NavigationTests();
  {
    Host host;
    flutter::EncodableMap result;
    flutter::EncodableMap request{{Value("sessionId"), Value("lost")},
        {Value("url"), Value("https://fixture.test/")}};
    int calls = 0;
    host.Sniff(request, std::make_unique<CaptureResult>(result, &calls));
    auto dispatcher = host.dispatcher;
    host.dispatcher = nullptr;
    host.ui->hwnd = nullptr;
    host.Cancel(request);
    host.dispatcher = dispatcher;
    host.ui->hwnd = host.dispatcher;
    host.Cancel(request);
    Regression(calls == 1, "P1-03 synchronous cancel fallback");
    Regression(Pump([&] { return !result.empty() && host.sessions.empty(); }, 2000) && calls == 1 && host.AcquireSlot(L"", "") != nullptr,
        "P1-03 completion post failure drained");
    host.Shutdown();
  }
  {
    Host creating;
    creating.Prewarm();
    auto tracker = creating.browser_processes;
    auto folder = creating.slots[0].directory->folder;
    auto lock = CreateFileW((std::filesystem::path(folder) / L"fixture.lock").c_str(),
        GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    Check(lock != INVALID_HANDLE_VALUE, "temporary profile occupied");
    std::thread release([lock] { Sleep(6100); CloseHandle(lock); });
    creating.Shutdown();
    release.join();
    Regression(creating.shutdown_clean && tracker->AllExited() && !std::filesystem::exists(folder),
               "P1-05 creating shutdown barrier");
  }
  {
    Host host;
    host.Prewarm();
    host.ui->hwnd = nullptr;
    Check(Pump([&] { return host.slots[0].shared_environment != nullptr; }),
          "P1-15 lost environment notification");
    host.ui->hwnd = host.dispatcher;
    flutter::EncodableMap request{{Value("sessionId"), Value("cold")},
        {Value("url"), Value("https://fixture.test/")}};
    request[Value("proxyMode")] = Value(host.slots[0].proxy_arguments.empty() ? "system" : "direct");
    host.Sniff(request, nullptr);
    auto* active = host.FindCaller("cold");
    active->target_url = L"about:blank";
    auto stale = std::make_unique<ControllerPayload>();
    stale->slot_index = active->slot_index;
    stale->slot_generation = active->slot_generation;
    stale->session_id = active->id;
    stale->environment_epoch = host.slots[0].environment_epoch + 1;
    host.OnControllerCreated(std::move(stale));
    Check(host.slots[0].creating_id == active->id && !active->completing,
          "P1-15 stale environment cannot consume creating id");
    host.ui->hwnd = nullptr;
    Regression(Pump([&] { return active->controller != nullptr; }, 4000) &&
               host.slots[0].creating_id.empty(), "P1-15 lost controller notification");
    host.ui->hwnd = host.dispatcher;
    host.Cancel(request);
    Check(Pump([&] { return host.sessions.empty(); }), "cold drained");
    host.slots[0].visited = true;
    auto* slot = host.AcquireSlot(host.slots[0].proxy_arguments, "");
    Regression(slot && !slot->idle_controller && !slot->directory, "P1-01 unscoped visited profile retired");
  }
  {
    Host retained;
    retained.Prewarm();
    auto late = retained.slots[0].directory;
    const auto folder = late->folder;
    retained.Shutdown();
    Regression(!retained.shutdown_clean && std::filesystem::exists(folder + L".pending"),
               "P1-05 late creation retained for recovery");
    late.reset();
    Host recovered;
    recovered.Shutdown();
    Regression(recovered.shutdown_clean && !std::filesystem::exists(folder) &&
               !std::filesystem::exists(folder + L".pending"), "P1-05 next launch recovery");
  }
  PoolTests();
  CoUninitialize();
  return failures ? 1 : 0;
}
