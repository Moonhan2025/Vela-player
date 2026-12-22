// Standalone Windows STA test. Link with webview_sniffer_{host,session}
// and WebView2LoaderStatic. No Flutter engine, network or visible window.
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
         (L"vela-warm-test-" + std::to_wstring(GetCurrentProcessId()));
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
  explicit CaptureResult(flutter::EncodableMap& data) : output(data) {}
  flutter::EncodableMap& output;
  void SuccessInternal(const Value* value) override {
    if (value) output = std::get<flutter::EncodableMap>(*value);
  }
  void ErrorInternal(const std::string&, const std::string&, const Value*) override {}
  void NotImplementedInternal() override {}
};

int main() {
  Check(SUCCEEDED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED)), "STA");
  {
    Host host;
    flutter::EncodableMap args;
    args[flutter::EncodableValue("sessionId")] = flutter::EncodableValue("same");
    args[flutter::EncodableValue("url")] =
        flutter::EncodableValue("https://media.example.test/");
    auto start = [&]() {
      host.Sniff(args, nullptr);
      Check(host.sessions.size() == 1, "one session");
      auto* session = host.sessions.begin()->second.get();
      session->target_url = L"about:blank";
      Check(Pump([&]() { return session->controller.Get() != nullptr; }),
            "controller ready");
      return session;
    };
    // Hold the old COM reference so a new controller cannot reuse its address.
    auto* initial = start();
    Check(initial->has_dom && initial->has_token_navigation, "both document events subscribed");
    Check(!initial->use_legacy_parser && initial->ad_blocker && !initial->fast_start,
          "optional flags default");
    args[Value("useLegacyParser")] = Value(true);
    args[Value("adBlocker")] = Value(false);
    args[Value("fastStart")] = Value(true);
    args[Value("verificationTimeoutMs")] = Value(600000);
    const auto initial_id = initial->id;
    host.CleanupSession(initial_id);
    const auto epoch = host.slots[0].environment_epoch;
    auto switch_route = [&](const char* mode, const wchar_t* expected) {
      auto parked = host.slots[0].idle_controller;
      Check(parked.Get() != nullptr, "controller parked before proxy switch");
      args[Value("proxyMode")] = Value(std::string(mode));
      auto* next = start();
      Check(host.slots[0].proxy_arguments == expected &&
            next->controller.Get() != parked.Get(),
            "proxy switch replaces warm controller and browser arguments");
      return next;
    };
    auto* direct = switch_route("direct", L"--no-proxy-server");
    Check(direct->use_legacy_parser && !direct->ad_blocker && direct->fast_start,
          "explicit channel flags");
    Check(BlockEmbeddedScript(direct->ad_blocker, L"https://example.invalid/ad/embed.js") == false &&
          BlockEmbeddedScript(true, L"https://example.invalid/ad/embed.js"),
          "ad blocker can allow embedded player scripts");
    Check(direct->verification_deadline <= direct->hard_deadline, "verification cannot extend hard limit");
    const auto direct_id = direct->id;
    host.Offer(direct, {L"https://example.invalid/a.mp4", {L"mp4"}, 10, 0, {}, {}, {}, {}});
    Check(!direct->media_found, "DOM hint waits for verification");
    host.OnPendingMediaTimeout(direct);
    Check(!direct->media_found, "collection timer is not playback proof");
    host.Offer(direct, {L"https://example.invalid/a.mp4", {L"mp4"}, 80, 206, {}, {}, {}, {}, true});
    Check(!direct->media_found, "HTTP alone cannot prove feature playback");
    host.Offer(direct, {L"https://example.invalid/preroll.mp4", {L"mp4"}, 95, 200, {}, {}, {}, {}, true});
    Check(direct->candidates.size() == 1, "reject preroll");
    Check(kMaxIframeFollowDepth >= 2, "bounded nested frame fallback");
    Check(direct->pending_media_timer_active, "verified response arms grace timer");
    auto sample = [&](const std::wstring& playing, const std::wstring& short_list) {
      auto payload = std::make_unique<ScriptPayload>();
      payload->slot_index = direct->slot_index;
      payload->slot_generation = direct->slot_generation;
      payload->session_id = direct->id;
      payload->epoch = direct->epoch;
      payload->hr = S_OK;
      payload->json = LR"({"mediaUrls":[],"iframeUrls":[],"video":["1","0","0","4","0"],"playback":"play_started","playing":")" +
          playing + LR"(","short":)" + short_list + L"}";
      host.OnScriptResult(std::move(payload));
    };
    sample(L"", LR"(["https://example.invalid/a.mp4"])");
    Check(!direct->media_found && direct->candidates.size() == 1, "only short video retained");
    host.Offer(direct, {L"https://example.invalid/full.mp4", {L"mp4"}, 80, 206, {}, {}, {}, {}, true});
    sample(L"https://example.invalid/other.mp4", L"[]");
    Check(!direct->media_found, "unrelated video is not proof");
    sample(L"https://example.invalid/full.mp4", L"[]");
    Check(direct->media_found && direct->found_media_url == L"https://example.invalid/full.mp4",
          "verified feature outranks short clip and skips remaining budget");
    host.CleanupSession(direct_id);
    direct = start();
    Check(Pump([&] { return direct->document_loaded; }), "MSE fixture loaded");
    flutter::EncodableMap mse_result;
    direct->pending_result = std::make_unique<CaptureResult>(mse_result);
    host.Offer(direct, {L"https://example.invalid/movie.m3u8", {L"hls"}, 95, 200, {}, {}, {}, {}, true});
    // Exercise kMediaScript in WebView2 with an opaque source and live duration.
    Check(SUCCEEDED(direct->webview->ExecuteScript(LR"(
      const v=document.createElement('video');
      v.style.cssText='width:640px;height:360px';
      document.body.append(v);
      Object.defineProperties(v, {
        currentSrc:{value:URL.createObjectURL(new MediaSource())},
        duration:{value:Infinity}, currentTime:{value:2}, paused:{value:false},
        readyState:{value:4}, videoWidth:{value:640}, videoHeight:{value:360}
      });
    )", nullptr)), "install advancing blob fixture");
    host.RunMediaScript(direct);
    const bool mse_won = Pump([&] { return !mse_result.empty(); }, 1800) &&
        std::get<std::string>(mse_result.at(Value("mediaUrl"))) == "https://example.invalid/movie.m3u8";
    Check(mse_won, "playing MSE blob confirms verified HLS before deadline");
    direct = start();
    Check(Pump([&] { return direct->document_loaded; }), "short fixture loaded");
    flutter::EncodableMap short_result;
    direct->pending_result = std::make_unique<CaptureResult>(short_result);
    host.Offer(direct, {L"https://example.invalid/sp.mp4", {L"mp4"}, 80, 206, {}, {}, {}, {}, true});
    sample(L"", LR"(["https://example.invalid/sp.mp4"])");
    const auto began = GetTickCount64();
    const bool short_won = Pump([&] { return !short_result.empty(); }, 4000) &&
        std::get<std::string>(short_result.at(Value("mediaUrl"))) == "https://example.invalid/sp.mp4";
    Check(short_won && GetTickCount64() - began >= 2400, "short episode wins within bounded grace");
    direct = start();
    Check(Pump([&] { return direct->document_loaded; }), "small budget fixture loaded");
    flutter::EncodableMap limited;
    direct->pending_result = std::make_unique<CaptureResult>(limited);
    const auto limit_start = GetTickCount64();
    direct->hard_deadline = direct->stage_deadline = limit_start + 1800;
    host.Offer(direct, {L"https://example.invalid/adshort.mp4", {L"mp4"}, 99, 206, {}, {}, {}, {}, true});
    sample(L"", LR"(["https://example.invalid/adshort.mp4"])");
    host.Offer(direct, {L"https://example.invalid/live.m3u8", {L"hls"}, 95, 200, {}, {}, {}, {}, true});
    Check(Pump([&] { return !limited.empty(); }, 1700) &&
          std::get<std::string>(limited.at(Value("mediaUrl"))) == "https://example.invalid/live.m3u8",
          "verified HLS outranks short clip within small budget");
    direct = start();
    direct->hard_deadline = direct->stage_deadline = GetTickCount64() + 100;
    const auto late_id = direct->id;
    host.Offer(direct, {L"https://example.invalid/late.m3u8", {L"hls"}, 95, 200, {}, {}, {}, {}, true});
    Check(direct->media_found && direct->completing && !direct->cookie_fetch_pending,
          "late verified hit cannot stall on cookies");
    host.CleanupSession(late_id);
    for (const auto* key : {"useLegacyParser", "adBlocker", "fastStart"})
      args[Value(key)] = Value(1);
    auto* first = switch_route("system", L"");
    Check(!first->use_legacy_parser && first->ad_blocker && !first->fast_start,
          "non-boolean flags default");
    Check(host.slots[0].environment_epoch == epoch + 2, "distinct proxy environments");
    const auto old_id = first->id;
    const auto old_timeout = first->TimerId(kTimeoutTimerId);
    const auto hwnd = first->hwnd;
    const auto controller = first->controller.Get();
    host.CleanupSession(old_id);
    Check(IsWindow(hwnd) != 0, "idle host retained");
    const auto old_timer = host.slots[0].idle_timer;
    Check(old_timer != 0, "idle timer armed");
    auto* second = start();
    SendMessage(host.dispatcher, WM_TIMER, old_timer, 0);
    SendMessage(hwnd, WM_TIMER, old_timeout, 0);
    Check(!second->completing && host.slots[0].idle_timer == 0, "stale timer ignored on reentry");
    Check(second->controller.Get() == controller, "same controller");
    Check(second->id != old_id, "new generation with same caller id");
    auto late = std::make_unique<CompletePayload>();
    late->session_id = old_id;
    host.OnComplete(std::move(late));
    Check(host.sessions.size() == 1, "late completion ignored");
    second->page_script_in_flight = true;
    auto script = std::make_unique<ScriptPayload>();
    script->session_id = old_id;
    script->page_capture = true;
    host.OnScriptResult(std::move(script));
    Check(second->page_script_in_flight, "late script ignored");
    // Intercept the fixture before any network access, exercising actual
    // WebView2 HTTP navigation ids and response status.
    EventRegistrationToken fixture{};
    auto intercept = Microsoft::WRL::Callback<ICoreWebView2WebResourceRequestedEventHandler>(
        [&host](ICoreWebView2*, ICoreWebView2WebResourceRequestedEventArgs* event) -> HRESULT {
        Microsoft::WRL::ComPtr<ICoreWebView2WebResourceRequest> request;
        event->get_Request(&request);
        LPWSTR raw = nullptr;
        request->get_Uri(&raw);
        const std::wstring uri(raw);
        CoTaskMemFree(raw);
        std::string html = R"(<html><body><iframe src="https://child.test/player"></iframe><script>
        for (let i=0; i<90; ++i) {
          const lazy=document.createElement('div');
          lazy.dataset.src='https://fixture.test/not-frame/'+i;
          document.body.appendChild(lazy);
        }
        var doc = document;
        for (let depth = 0; depth < 3; depth++) {
          const frame = doc.createElement('iframe');
          doc.body.appendChild(frame);
          doc = frame.contentDocument;
        }
        window.setTimeout(() => {
          const video = doc.createElement('video');
          video.dataset.src = 'https://fixture.test/delayed.mp4';
          doc.body.appendChild(video);
        }, 500);
        </script></body></html>)";
        if (uri == L"https://child.test/player") {
          html = R"(<video></video><script>
            document.querySelector('video').play=()=>Promise.reject({name:'NotAllowedError'});
          </script>)";
        } else if (uri == L"https://fixture.test/capture") {
          html = R"(<html><body><script>
            setTimeout(()=>document.body.append('rendered'+'-late'),650);
          </script></body></html>)";
        }
        Microsoft::WRL::ComPtr<IStream> stream;
        stream.Attach(SHCreateMemStream(reinterpret_cast<const BYTE*>(html.data()), static_cast<UINT>(html.size())));
        Microsoft::WRL::ComPtr<ICoreWebView2WebResourceResponse> response;
        host.slots[0].shared_environment->CreateWebResourceResponse(stream.Get(), 203,
            L"Non-Authoritative Information", L"Content-Type: text/html", &response);
        return event->put_Response(response.Get());
    });
    Check(SUCCEEDED(second->webview->add_WebResourceRequested(intercept.Get(), &fixture)),
          "install offline fixture");
    // This observer runs after the host handler in the same event turn.
    // Suppress the poll fallback so only a document event can start sampling.
    bool sampled_at_dom = false;
    EventRegistrationToken observer{};
    auto observe_dom = Microsoft::WRL::Callback<ICoreWebView2DOMContentLoadedEventHandler>(
        [second, &sampled_at_dom](ICoreWebView2*, ICoreWebView2DOMContentLoadedEventArgs* args) -> HRESULT {
          UINT64 id = 0;
          if (SUCCEEDED(args->get_NavigationId(&id)) && id == second->navigation_id &&
              second->document_uri == L"https://fixture.test/") {
            sampled_at_dom = second->poll_ticks > 0;
          }
          return S_OK;
        });
    KillTimer(hwnd, second->TimerId(kPollTimerId));
    second->poll_timer_active = true;
    Check(SUCCEEDED(second->webview2->add_DOMContentLoaded(observe_dom.Get(), &observer)),
          "install DOM observer");
    second->resource_requests[{11, 42}] = {second->epoch, 1};
    Check(SUCCEEDED(second->webview->Navigate(L"https://fixture.test/")), "offline iframe page");
    Check(Pump([&] { return sampled_at_dom; }, 2500), "DOM triggers sampling without polling");
    Check(!second->resource_requests.count({11, 42}), "navigation retires old outstanding requests");
    second->webview2->remove_DOMContentLoaded(observer);
    second->poll_timer_active = false;
    host.EnsurePollTimer(second);
    const bool observed = Pump([&] { return !second->candidates.empty(); }, 5000);
    if (!observed) printf("epoch %llu polls %d loaded %d frames %d active %d\n",
        second->epoch, second->poll_ticks, second->document_loaded, second->frames_created,
        second->media_script_in_flight);
    Check(observed &&
          second->candidates.front().url == L"https://fixture.test/delayed.mp4",
          "delayed control in three nested frames");
    Check(second->document_status == 203 && second->frames_created >= 1 &&
          second->fallback_iframe_url == L"https://child.test/player",
          "real status and no lazy URL follow");
    Check(Pump([&] { return second->playback == "activation_required"; }, 2200) &&
          second->follow_attempts == 0, "child playback rejection, no follow during candidate grace");
    second->frame_failures = 1;
    second->page_has_video = true;
    second->loaded_at = GetTickCount64() - 6000;
    second->poll_ticks = 20;
    second->quiet_after = 0;
    host.CancelPendingMedia(second);
    second->candidates.clear();
    Check(Pump([&] { return second->iframe_follow_count == 1; }, 3500),
          "unrelated frame failure and empty videos do not veto player fallback");
    second->webview->remove_WebResourceRequested(fixture);
    host.CancelPendingMedia(second);
    second->candidates.clear();
    auto stale = std::make_unique<ScriptPayload>();
    stale->slot_index = second->slot_index;
    stale->slot_generation = second->slot_generation;
    stale->session_id = second->id;
    stale->epoch = second->epoch - 1;
    second->page_script_in_flight = true;
    stale->page_capture = true;
    host.OnScriptResult(std::move(stale));
    Check(second->page_script_in_flight, "old document ignored");
    second->page_script_in_flight = false;
    const std::wstring retry = L"https://fixture.test/retry.mp4";
    second->transient_failures.insert(retry);
    host.Offer(second, {retry, {L"mp4"}, 10, 0, {}, {}, {}, {}});
    Check(second->candidates.empty(), "DOM cannot revive failed response");
    host.Offer(second, {retry, {L"mp4"}, 80, 200, {}, {}, {}, {}});
    Check(second->candidates.size() == 1, "confirmed retry after temporary failure");
    host.CancelPendingMedia(second);
    second->candidates.clear();
    const auto limit = second->hard_deadline;
    second->stage_deadline = limit - 6000;
    for (int depth = 1; depth <= 3; ++depth) {
      second->iframe_follow_count = depth;
      host.NoteProgress(second);
    }
    Check(second->stage_deadline == limit - 1500, "three iframe extensions");
    host.Offer(second, {L"https://fixture.test/ad/clip.mp4", {L"mp4"}, 99, 200, {}, {}, {}, {}});
    host.Offer(second, {L"https://fixture.test/file.ts", {L"mp4"}, 99, 206, {}, {}, {}, {}});
    host.Offer(second, {L"https://fixture.test/jump.mp4", {L"mp4"}, 99, 302, {}, {}, {}, {}});
    Check(second->candidates.empty(), "reject ad, TS and redirect");
    second->excluded.insert(L"https://fixture.test/failed.mp4");
    host.Offer(second, {L"https://fixture.test/failed.mp4", {L"mp4"}, 99, 200, {}, {}, {}, {}});
    host.Offer(second, {L"https://fixture.test/short.mp4", {L"mp4"}, 70, 200, {}, {}, {}, {}});
    Check(!second->media_found, "wait for stronger evidence");
    host.Offer(second, {L"https://fixture.test/full.m3u8", {L"hls"}, 95, 200, {}, {}, {}, {}});
    Check(second->stage_deadline == limit && second->candidates.size() == 2 &&
          second->candidates.front().score == 95, "bounded deadline and ranked backup");
    const auto id = second->id;
    const auto now = GetTickCount64();
    host.CleanupSession(id);
    SendMessage(host.dispatcher, WM_TIMER, old_timer, 0);
    Check(host.slots[0].idle_timer != old_timer && IsWindow(hwnd), "new idle epoch survives previous timer");
    Check(Pump([&]() { return !IsWindow(hwnd); }, 65000) &&
              GetTickCount64() - now >= 59900, "60 second idle retirement");
    auto* last = start();
    // Idle retirement now also releases the environment. Wait for the new
    // controller's document-start registration before the fixture navigates.
    Check(Pump([&] { return last->document_loaded; }), "fresh capture controller loaded");
    const auto last_hwnd = last->hwnd;
    flutter::EncodableMap captured;
    last->capture_html = true;
    last->pending_result = std::make_unique<CaptureResult>(captured);
    Check(SUCCEEDED(last->webview->add_WebResourceRequested(intercept.Get(), &fixture)),
          "install capture fixture");
    Check(SUCCEEDED(last->webview->Navigate(L"https://fixture.test/capture")),
          "start delayed capture");
    Check(Pump([&] { return !captured.empty(); }, 6000) &&
          std::get<int>(captured.at(Value("httpStatusCode"))) == 203 &&
          std::get<std::string>(captured.at(Value("html"))).find("rendered-late") != std::string::npos,
          "capture waits for dynamic DOM and keeps real status");
    if (host.slots[0].blank_view) host.slots[0].blank_view->remove_WebResourceRequested(fixture);
    host.Shutdown();
    Check(!IsWindow(last_hwnd), "shutdown retires warm host");
  }
  CoUninitialize();
}
