// Standalone Windows STA test. Link with webview_sniffer_{host,session}
// and WebView2LoaderStatic. No Flutter engine, network or visible window.
#include <flutter/encodable_value.h>
#include <flutter/method_result.h>
#include <flutter/method_result_functions.h>
#include <functional>
#include <memory>
#define private public
#include "../../windows/runner/webview_sniffer_host.h"
#undef private
#include "../../windows/runner/webview_sniffer_internal.h"
#include <cstdio>
#include <fstream>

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
      if (condition()) return true;
    }
    Sleep(5);
  }
  return condition();
}

using Value = flutter::EncodableValue;
int main() {
  Check(SUCCEEDED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED)), "STA");
  Host host;
  flutter::EncodableMap args;
  args[Value("sessionId")] = Value("nested");
  args[Value("url")] = Value("https://fixture.test/");
  args[Value("timeoutMs")] = Value(30000);
  host.Sniff(args, nullptr);
  auto* s = host.sessions.begin()->second.get();
  s->target_url = L"about:blank";
  Check(Pump([&] { return s->controller && s->document_loaded; }), "ready");
  LPWSTR version = nullptr;
  Check(SUCCEEDED(host.shared_environment->get_BrowserVersionString(&version)) &&
        version, "real WebView2 runtime");
  printf("WebView2 %ls\n", version);
  CoTaskMemFree(version);
  // Virtual hosts serve every renderer from disk. A WebResourceRequested
  // fixture alone may miss requests in a deeply nested site-isolated process.
  const auto root = ResolveVelaDataDir() / L"fixture";
  std::filesystem::create_directories(root);
  std::ofstream(root / "index.html") << R"(
    <iframe src="https://one.test/player.html"></iframe>
    <script>onmessage=e=>e.source.postMessage('start',e.origin)</script>)";
  std::ofstream(root / "player.html") << R"(<iframe src="https://two.test/embed.html"></iframe>)";
  std::ofstream(root / "embed.html") << R"(<iframe src="https://three.test/video.html"></iframe>)";
  std::ofstream(root / "video.html") << R"(<body><script>
    onmessage=e=>{if(e.data==='start') setTimeout(()=>{
      const v=document.createElement('video');
      v.src=URL.createObjectURL(new MediaSource());
      v.play=()=>Promise.reject({name:'NotAllowedError'});
      document.body.append(v);
    },4000)};
    top.postMessage('ready','https://fixture.test');
  </script>)";
  std::ofstream(root / "stream.m3u8") << "#EXTM3U\n";
  std::ofstream(root / "empty.html") << R"(<iframe src="https://one.test/empty-player.html"></iframe>)";
  std::ofstream(root / "empty-player.html") << "<body></body>";
  Microsoft::WRL::ComPtr<ICoreWebView2_3> mapping;
  Check(SUCCEEDED(s->webview.As(&mapping)), "virtual host capability");
  for (auto name : {L"fixture.test", L"one.test", L"two.test", L"three.test"}) {
    Check(SUCCEEDED(mapping->SetVirtualHostNameToFolderMapping(
        name, root.c_str(), COREWEBVIEW2_HOST_RESOURCE_ACCESS_KIND_DENY_CORS)), "offline mapping");
  }
  s->webview->Navigate(L"https://fixture.test/index.html");
  bool found = Pump([&] { return s->playback == "activation_required"; }, 7500);
  printf("frames %d, samples %d, failures %d, urls %zu, video %d, playback %s, follow %d\n",
         s->frames_created, s->frame_samples, s->frame_failures, s->discovered.size(),
         s->videos, s->playback.c_str(), s->follow_attempts);
  Check(found,
        "late cross-origin MSE player received top message and play prompt");
  Check(s->frames_created == 3 && s->frames.size() == 3 && s->frame_samples >= 3 &&
        !s->frame_failures && s->discovered.size() == 3, "recursive frame observation");
  Check(s->videos == 1 && s->blobs == 1 && s->mse == 1 && s->candidates.empty() &&
        s->follow_attempts == 0, "blob is evidence, never a lease or follow target");
  for (const auto& entry : s->frames) {
    entry.second.view->ExecuteScript(
        L"if (document.querySelector('video')) fetch('/stream.m3u8')", nullptr);
  }
  Check(Pump([&] { return !s->candidates.empty(); }, 3000) &&
        s->candidates.front().url == L"https://three.test/stream.m3u8",
        "nested frame network candidate retained");
  host.CancelPendingMedia(s);
  s->candidates.clear();
  // Isolate Destroyed from the polling fallback while a sample is in flight.
  Check(KillTimer(s->hwnd, s->TimerId(kPollTimerId)) != 0, "pause poll timer");
  s->poll_timer_active = false;
  host.RunMediaScript(s);
  Check(SUCCEEDED(s->webview->ExecuteScript(
      L"document.querySelector('iframe').remove()", nullptr)), "remove nested tree");
  Check(Pump([&] { return s->frames.empty(); }, 2500),
        "Destroyed retires all three frames without another poll");
  const int ticks = s->poll_ticks;
  host.EnsurePollTimer(s);
  Check(Pump([&] { return s->poll_ticks > ticks && !s->media_script_in_flight; }) &&
        s->main.valid && !s->videos && s->frames.empty(), "polling survives removal");
  auto suppress_destroyed = [](Host::Session::Frame& frame) {
    Check(frame.IsAlive() && frame.listening && frame.watching && frame.has_destroyed &&
          SUCCEEDED(frame.view->remove_Destroyed(frame.destroyed_token)),
          "simulate missed notification on a live frame");
    frame.has_destroyed = false;
  };
  // Force each frames.clear() path to encounter a dead Frame7 directly.
  auto leave_dead_frame = [&] {
    Check(KillTimer(s->hwnd, s->TimerId(kPollTimerId)) &&
          SUCCEEDED(s->webview->ExecuteScript(
              L"document.body.append(document.createElement('iframe'))", nullptr)) &&
          Pump([&] { return s->frames.size() == 1; }, 2500), "create unpolled frame");
    s->poll_timer_active = false;
    suppress_destroyed(s->frames.begin()->second);
    Check(SUCCEEDED(s->webview->ExecuteScript(
        L"document.querySelector('iframe').remove()", nullptr)) &&
        Pump([&] {
          BOOL dead = FALSE;
          return s->frames.size() == 1 &&
                 SUCCEEDED(s->frames.begin()->second.view->IsDestroyed(&dead)) && dead;
        }, 2500), "dead frame retained until clear");
  };
  leave_dead_frame();
  s->webview->Navigate(L"https://fixture.test/empty.html");
  Check(Pump([&] { return s->iframe_follow_count == 1; }, 7500) &&
        s->original_frames == 1 && s->original_status == 200 && !s->videos,
        "empty player followed once after observation, new navigation resets evidence");
  mapping.Reset();
  leave_dead_frame();
  const HWND hwnd = s->hwnd;
  const auto controller = s->controller.Get();
  host.CleanupSession(s->id);
  args[Value("url")] = Value("https://fixture.test/index.html");
  for (int round = 0; round < 2; ++round) {
    const auto parked = host.parked_generation;
    flutter::EncodableMap result;
    host.Sniff(args, std::make_unique<flutter::MethodResultFunctions<Value>>(
        [&result](const Value* value) {
          if (value) result = std::get<flutter::EncodableMap>(*value);
        }, nullptr, nullptr));
    const auto id = std::to_string(host.generation);
    auto current = [&] { return host.FindSession(id); };
    Check(current() && host.blank_pending && !current()->controller &&
          host.generation == parked + 1, "rapid switch waits for blank");
    auto* stale = new BlankPayload();
    stale->generation = parked - 1;
    SendMessageW(host.dispatcher, kMsgBlankReady, 0, reinterpret_cast<LPARAM>(stale));
    Check(host.blank_pending && !current()->controller, "ignore stale blank completion");
    Check(Pump([&] {
      MSG msg{};
      return PeekMessageW(&msg, host.dispatcher, kMsgBlankReady, kMsgBlankReady,
                          PM_NOREMOVE) != 0;
    }) && current() && !current()->controller, "resume deferred to dispatcher");
    Check(Pump([&] {
      auto* active = current();
      return active && active->document_loaded && active->frames.size() == 3 &&
             active->frame_samples >= 3;
    }) && current()->controller.Get() == controller && current()->hwnd == hwnd,
          "same controller samples three new frames");
    if (round == 0) {
      // Simulate a missed notification on a live parent. Polling must erase
      // the dead Frame7 without revoking its two remaining handlers.
      suppress_destroyed(current()->frames.begin()->second);
    }
    const int before = current()->poll_ticks;
    Check(SUCCEEDED(current()->webview->ExecuteScript(
        L"document.querySelector('iframe').remove()", nullptr)), "remove during polling");
    Check(Pump([&] {
      auto* active = current();
      return active && active->frames.empty() && active->poll_ticks > before &&
             !active->media_script_in_flight && active->main.valid;
    }), "main document still sampled after subtree removal");
    Check(SUCCEEDED(current()->webview->ExecuteScript(L"fetch('/stream.m3u8')", nullptr)) &&
          Pump([&] { return !result.empty(); }) && !current() &&
          result.at(Value("status")) == Value("found") &&
          result.at(Value("mediaUrl")) == Value("https://fixture.test/stream.m3u8") &&
          result.at(Value("framesScriptable")) == Value(0),
          "warm sniff completes normally with no retained frames");
  }
  const auto idle_start = GetTickCount64();
  Check(host.idle_timer && IsWindow(hwnd) &&
        Pump([&] { return !IsWindow(hwnd); }, 65000) &&
        GetTickCount64() - idle_start >= 59900 && !host.idle_controller &&
        !host.idle_timer && !host.blank_view, "60 second idle retirement after switches");
  host.Shutdown();
  for (auto file : {"index.html", "player.html", "embed.html", "video.html",
                    "empty.html", "empty-player.html", "stream.m3u8"}) {
    std::filesystem::remove(root / file);
  }
  std::filesystem::remove(root);
  CoUninitialize();
}
