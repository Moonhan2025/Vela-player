// Included by the STA pool harness to share its offline WebView2 fixtures.
void RouteTests() {
  Host host;
  host.Prewarm();
  const auto folder = host.slots[0].directory->folder;
  flutter::EncodableMap request{{Value("sessionId"), Value("route")},
      {Value("url"), Value("https://fixture.test/")}, {Value("browserScope"), Value("rule")},
      {Value("proxyMode"), Value("direct")}};
  for (bool custom : {false, true}) {
    if (custom) {
      request[Value("proxyMode")] = Value("custom");
      request[Value("proxyUrl")] = Value("http://proxy.invalid");
    }
    host.Sniff(request, nullptr);
    auto* s = host.FindCaller("route");
    s->target_url = L"about:blank";
    Check(Pump([&] { return s->document_loaded; }), "route ready");
    const auto& slot = host.slots[0];
    // Each creation claims exactly one fresh profile before invoking WebView2.
    const auto env_create_count = host.directories.size();
    if (!custom) {
      Regression(env_create_count == 1 && slot.directory->folder == folder &&
          slot.proxy_arguments == L"--no-proxy-server", "RT3 P2-02 production direct adopts prewarm");
    } else {
      Regression(slot.directory->folder != folder &&
          slot.proxy_arguments == L"--proxy-server=http://proxy.invalid",
          "RT3 P2-02 custom rebuilds");
    }
    host.Cancel(request);
    Check(Pump([&] { return host.sessions.empty(); }), "route drained");
  }
  host.Shutdown();
}

template<class Install>
void NestedConfirmation(Host& host, const flutter::EncodableMap& manual, Install install) {
  flutter::EncodableMap result;
  host.Sniff(manual, std::make_unique<CaptureResult>(result));
  auto* s = host.FindCaller("verify");
  s->target_url = L"about:blank";
  Check(Pump([&] { return s->webview != nullptr; }), "nested controller");
  install(s);
  s->target_url = L"https://www.example.test/play/nested";
  s->webview->Navigate(s->target_url.c_str());
  Check(Pump([&] { return IsWindowEnabled(s->confirm_button) != FALSE; }), "nested ready");
  host.ConfirmManual(s);
  Check(Pump([&] { return !result.empty() || !s->confirming; }), "nested confirmation returned");
  Regression(result.empty() && IsWindowEnabled(s->confirm_button),
             "RT3 P1-06 visible same-origin panel prevents verification");
  if (!result.empty()) return;
  bool cleared = false;
  auto done = Microsoft::WRL::Callback<ICoreWebView2ExecuteScriptCompletedHandler>(
      [&cleared](HRESULT hr, LPCWSTR json) -> HRESULT {
        cleared = SUCCEEDED(hr) && json && std::wstring(json) == L"true";
        return S_OK;
      });
  s->webview->ExecuteScript(L"frames[0].document.querySelector('form').remove();true", done.Get());
  Check(Pump([&] { return cleared; }), "offline panel cleared");
  host.ConfirmManual(s);
  Check(Pump([&] { return !result.empty() || !s->confirming; }) && !result.empty() &&
        std::get<std::string>(result.at(Value("status"))) == "verified",
        "RT3 P1-06 cleared panel and zero-size tracker allow verification");
}

template<class Start, class Ready, class Install>
void FailureOrder(Host& host, Start start, Ready ready, Install install) {
  for (bool blocked : {true, false}) {
    auto* s = host.FindCaller("A");
    install(s);
    s->interactive_challenge_allowed = false;
    s->webview->Navigate(L"https://fixture.test/");
    Check(Pump([&] {
      if (!s->main.valid || s->main.player_count != 1 || s->frame_navigations.size() != 2 ||
          !s->loading_frames.empty() || s->media_script_in_flight || s->challenge_script_in_flight) return false;
      for (auto& frame : s->frames)
        if (!frame.second.snapshot.valid || frame.second.pending) return false;
      return true;
    }), "race fixture sampled");
    auto event = Microsoft::WRL::Make<Navigation>();
    for (auto& pair : s->frame_navigations)
      if (pair.second.selected_player) event->id = pair.first;
    flutter::EncodableMap result;
    s->pending_result = std::make_unique<CaptureResult>(result);
    s->document_status = 200;
    s->media_script_in_flight = s->challenge_script_in_flight = true;
    Check(!host.TryFailPlayerNavigation(s,
        static_cast<ICoreWebView2NavigationCompletedEventArgs2*>(event.Get()), false), "fatal deferred");
    auto deliver = [&](bool challenge, const wchar_t* json) {
      auto p = std::make_unique<ScriptPayload>();
      p->session_id = s->id;
      p->slot_index = s->slot_index;
      p->slot_generation = s->slot_generation;
      p->epoch = s->epoch;
      p->hr = S_OK;
      p->challenge = challenge;
      p->json = json;
      host.OnScriptResult(std::move(p));
    };
    deliver(false, LR"({"mediaUrls":[],"iframeUrls":["https://fixture.test/player"],"video":["0","0","0","0","0"],"playback":"no_video","playing":"","short":[]})");
    Regression(!s->completing, "RT3 P1-04 media waits for pending challenge");
    deliver(true, blocked ? LR"("B\nchallenge-form")" : LR"("0\nordinary")");
    Regression(s->completing && Pump([&] { return !result.empty(); }) &&
        std::get<std::string>(result.at(Value("errorCode"))) ==
            (blocked ? "challenge_detected" : "webview_iframe_failed"),
        blocked ? "RT3 P1-04 challenge wins" : "RT3 P1-04 clear replays immediately");
    start("A");
    Check(Pump(ready), "race replacement");
  }
}
