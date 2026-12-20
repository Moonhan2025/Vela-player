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
#include <cstdio>

using Host = WebViewSnifferHost::Impl;
using namespace vela_sniffer;

std::filesystem::path ResolveVelaDataDir() {
  return std::filesystem::temp_directory_path() /
         (L"vela-warm-test-" + std::to_wstring(GetCurrentProcessId()));
}
void PlanBLog(const wchar_t*, ...) {}
std::string Utf8FromUtf16(const wchar_t*) { return {}; }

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
    auto* first = start();
    const auto old_id = first->id;
    const auto old_timeout = first->TimerId(kTimeoutTimerId);
    const auto hwnd = first->hwnd;
    const auto controller = first->controller.Get();
    host.CleanupSession(old_id);
    Check(IsWindow(hwnd) != 0, "idle host retained");
    const auto old_timer = host.idle_timer;
    Check(old_timer != 0, "idle timer armed");
    auto* second = start();
    SendMessage(host.dispatcher, WM_TIMER, old_timer, 0);
    SendMessage(hwnd, WM_TIMER, old_timeout, 0);
    Check(!second->completing && host.idle_timer == 0, "stale timer ignored on reentry");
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
    // NavigateToString has no HTTP document request to arm the poller.
    second->document_uri = L"about:blank";
    host.EnsurePollTimer(second);
    Check(SUCCEEDED(second->webview->NavigateToString(
        LR"(<html><body><script>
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
        </script></body></html>)")), "offline iframe page");
    Check(Pump([&] { return !second->candidates.empty(); }, 5000) &&
          second->candidates.front().url == L"https://fixture.test/delayed.mp4",
          "delayed control in three nested frames");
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
    Check(host.idle_timer != old_timer && IsWindow(hwnd), "new idle epoch survives previous timer");
    Check(Pump([&]() { return !IsWindow(hwnd); }, 65000) &&
              GetTickCount64() - now >= 59900, "60 second idle retirement");
    auto* last = start();
    const auto last_hwnd = last->hwnd;
    host.CleanupSession(last->id);
    host.Shutdown();
    Check(!IsWindow(last_hwnd), "shutdown retires warm host");
  }
  CoUninitialize();
}
