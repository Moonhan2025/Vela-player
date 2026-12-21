// Standalone timer regression test. Link with the same host, session and
// WebView2LoaderStatic objects as test/native/webview_sniffer_warm_test.cpp.
#include <flutter/encodable_value.h>
#include <flutter/method_result.h>
#include <cstdio>
#include <functional>
#include <memory>
#define private public
#include "webview_sniffer_host.h"
#undef private
#include "webview_sniffer_internal.h"

using Host = WebViewSnifferHost::Impl;

std::filesystem::path ResolveVelaDataDir() { return {}; }
void PlanBLog(const wchar_t*, ...) {}
std::string Utf8FromUtf16(const wchar_t* input) {
  const int bytes = WideCharToMultiByte(CP_UTF8, 0, input, -1, nullptr, 0, nullptr, nullptr);
  std::string result(bytes, 0);
  WideCharToMultiByte(CP_UTF8, 0, input, -1, result.data(), bytes, nullptr, nullptr);
  if (bytes) result.pop_back();
  return result;
}

namespace {
constexpr wchar_t kShort[] = L"https://fixture.invalid/clip.mp4";
constexpr wchar_t kFeature[] = L"https://fixture.invalid/main.m3u8";

void Check(bool ok, const char* label) {
  std::printf("%s %s\n", ok ? "PASS" : "FAIL", label);
  if (!ok) std::exit(1);
}

void CheckShortBlob() {
  Host host;
  const std::string id = "short-blob";
  auto* session = (host.sessions[id] = std::make_unique<Host::Session>()).get();
  session->host = &host;
  session->id = id;
  session->fast_start = true;
  session->stage_deadline = session->hard_deadline = GetTickCount64() + 6000;
  if (!host.CreateSessionWindow(session)) std::exit(2);
  host.Offer(session, {L"https://fixture.invalid/clip.m3u8", {L"hls"}, 99, 200, {}, {}, {}, {}, true});
  auto sample = std::make_unique<Host::ScriptPayload>();
  sample->session_id = id;
  sample->hr = S_OK;
  sample->json = LR"({"mediaUrls":[],"iframeUrls":[],"video":["1","1","0","4","1"],"playback":"play_started","playing":"blob:clip","short":["blob:clip"]})";
  host.OnScriptResult(std::move(sample));
  Check(!session->media_found, "playing a short blob cannot confirm the HLS feature");
  host.Offer(session, {kFeature, {L"hls"}, 95, 200, {}, {}, {}, {}, true});
  host.OnPendingMediaTimeout(session);
  Check(session->media_found && session->found_media_url == kFeature,
        "feature beats the higher-scoring short blob playlist");
}

ULONGLONG Measure(bool fast, bool intro, bool feature) {
  Host host;
  Host::Session session;
  session.host = &host;
  session.fast_start = fast;
  session.id = "timer";
  if (!host.CreateSessionWindow(&session)) std::exit(2);
  const auto start = GetTickCount64();
  session.hard_deadline = session.stage_deadline = start + 6000;
  auto pump = [&](ULONGLONG ms) {
    while (!session.media_found && GetTickCount64() - start < ms) {
      MSG msg{};
      while (PeekMessage(&msg, nullptr, 0, 0, PM_REMOVE)) DispatchMessage(&msg);
      Sleep(2);
    }
  };
  if (intro) {
    host.Offer(&session, {kShort, {L"mp4"}, 99, 206, {}, {}, {}, {}, true});
    // The first script sample may identify the short URL after the response.
    session.short_media.insert(kShort);
    pump(950);
    Check(!session.media_found, "a short clip must wait for a later feature");
  }
  if (feature) {
    host.Offer(&session, {kFeature, {L"hls"}, 95, 200, {}, {}, {}, {}, true});
  }
  pump(4100);
  const auto elapsed = GetTickCount64() - start;
  DestroyWindow(session.hwnd);
  Check(session.media_found && session.found_media_url == (feature ? kFeature : kShort),
        feature ? "verified feature selected" : "sole short episode retained");
  std::printf("fast=%d intro=%d feature=%d elapsed=%llu ms\n", fast, intro, feature, elapsed);
  return elapsed;
}
}  // namespace

int main() {
  CheckShortBlob();
  const auto normal = Measure(false, false, true);
  const auto fast = Measure(true, false, true);
  Check(fast < normal && fast <= vela_sniffer::kPendingMediaFallbackMs,
        "fast verified response beats normal without playback proof");
  Check(Measure(true, true, true) < 2000, "feature ends the extended short-clip wait");
  Check(Measure(true, true, false) >= 2400, "short-only grace preserved");
  return 0;
}
