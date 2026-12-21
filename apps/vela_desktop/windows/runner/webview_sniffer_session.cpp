#include "webview_sniffer_internal.h"
#include "webview_sniffer_scripts.h"

namespace vela_sniffer {

using vela_webview_internal::SameOrigin;

bool IsSafeHeaderValue(const std::wstring& value) {
  if (value.empty() || value.size() > 512) return false;
  for (wchar_t c : value) {
    if (c < 0x20 || c == 0x7f) return false;
  }
  return true;
}

bool IsSafeCookieValue(const std::wstring& value) {
  if (value.empty() || value.size() > kMaxCookieHeaderLength) return false;
  for (wchar_t c : value) {
    if (c < 0x20 || c == 0x7f) return false;
  }
  return true;
}

bool IsAdOrTrackerUrl(const std::wstring& uri) {
  static const wchar_t* const kAdMarkers[] = {
      L"doubleclick",
      L"googlesyndication",
      L"adservice",
      L"google-analytics",
      L"googletagmanager",
      L"hm.baidu.com",
      L"cnzz.com",
      L"51.la",
      L"umeng.com",
      L"pagead",
      L"/ads/", L"/ad/", L"/banner", L"advert",
      L"/preroll", L"/pre-roll", L"/trailer", L"/preview", L"/teaser",
      L"adserver",
      L"taboola",
      L"outbrain",
      L"popads",
      L"exoclick",
  };
  const std::wstring lower = AsciiLower(uri);
  for (const wchar_t* marker : kAdMarkers) {
    if (lower.find(marker) != std::wstring::npos) return true;
  }
  return false;
}

bool IsLikelyMediaSegmentPath(const std::wstring& uri) {
  static const wchar_t* const kMediaExts[] = {
      L".m3u8", L".mpd",      L".mp4", L".mknvideo", L".mkv",
      L".m4v",  L".mov",      L".m4s", L".ts",       L".flv",
      L".webm", L".key",      L".aac", L".vtt",
  };
  const std::wstring lower = AsciiLower(uri);
  const size_t scheme_end = lower.find(L"://");
  const size_t start = scheme_end == std::wstring::npos ? 0 : scheme_end + 3;
  const size_t path_end = lower.find_first_of(L"?#", start);
  const std::wstring path = path_end == std::wstring::npos
                                ? lower.substr(start)
                                : lower.substr(start, path_end - start);
  for (const wchar_t* ext : kMediaExts) {
    const size_t len = wcslen(ext);
    if (path.size() >= len && path.compare(path.size() - len, len, ext) == 0) {
      return true;
    }
  }
  return false;
}

bool IsStaticOrScriptPath(const std::wstring& uri) {
  static const wchar_t* const kNonMediaExts[] = {
      L".js",   L".css",  L".png",  L".jpg",  L".jpeg", L".gif",
      L".webp", L".svg",  L".ico",  L".woff", L".woff2", L".ttf",
      L".json", L".html", L".htm",  L".map",  L".php",  L".asp",
      L".aspx", L".jsp",  L".zip",  L".rar",  L".7z",   L".exe",
      L".msi",  L".apk",  L".pdf",
  };
  const std::wstring lower = AsciiLower(uri);
  const size_t scheme_end = lower.find(L"://");
  const size_t start = scheme_end == std::wstring::npos ? 0 : scheme_end + 3;
  const size_t path_end = lower.find_first_of(L"?#", start);
  const std::wstring path = path_end == std::wstring::npos
                                ? lower.substr(start)
                                : lower.substr(start, path_end - start);
  for (const wchar_t* ext : kNonMediaExts) {
    const size_t len = wcslen(ext);
    if (path.size() >= len && path.compare(path.size() - len, len, ext) == 0) {
      return true;
    }
  }
  return false;
}

int64_t ParseLargeStreamBytes(ICoreWebView2HttpResponseHeaders* headers) {
  if (headers == nullptr) return 0;
  int64_t total = 0;
  LPWSTR raw_range = nullptr;
  if (SUCCEEDED(headers->GetHeader(L"Content-Range", &raw_range)) &&
      raw_range != nullptr) {
    std::wstring range(raw_range);
    CoTaskMemFree(raw_range);
    const size_t slash = range.rfind(L'/');
    if (slash != std::wstring::npos && slash + 1 < range.size()) {
      const std::wstring total_str = range.substr(slash + 1);
      wchar_t* end = nullptr;
      const long long parsed = std::wcstoll(total_str.c_str(), &end, 10);
      if (end != total_str.c_str() && parsed > 0) {
        total = static_cast<int64_t>(parsed);
      }
    }
  }
  if (total > 0) return total;
  LPWSTR raw_length = nullptr;
  if (SUCCEEDED(headers->GetHeader(L"Content-Length", &raw_length)) &&
      raw_length != nullptr) {
    std::wstring len_str(raw_length);
    CoTaskMemFree(raw_length);
    wchar_t* end = nullptr;
    const long long parsed = std::wcstoll(len_str.c_str(), &end, 10);
    if (end != len_str.c_str() && parsed > 0) {
      total = static_cast<int64_t>(parsed);
    }
  }
  return total;
}

}  // namespace vela_sniffer

using namespace vela_sniffer;

void WebViewSnifferHost::Impl::RequestCompletion(
    Session* session,
    flutter::EncodableMap result) {
  if (session == nullptr || session->completing) return;
  using Value = flutter::EncodableValue;
  result[Value("iframeDiscovered")] = Value(static_cast<int>(session->discovered.size()));
  result[Value("framesCreated")] = Value(session->frames_created);
  int observed = 0, nested = 0;
  for (const auto& item : session->frames) {
    observed += item.second.snapshot.valid;
    nested += item.second.listening;
  }
  result[Value("framesScriptable")] = Value(static_cast<int>(session->frames.size()));
  result[Value("framesObserved")] = Value(observed);
  result[Value("framesRecursive")] = Value(nested);
  result[Value("frameFailures")] = Value(session->frame_failures);
  result[Value("frameSamples")] = Value(session->frame_samples);
  result[Value("scriptFailures")] = Value(session->script_failures);
  result[Value("videoElementCount")] = Value(session->videos);
  result[Value("mseCount")] = Value(session->mse);
  result[Value("blobCount")] = Value(session->blobs);
  result[Value("srcObjectCount")] = Value(session->streams);
  result[Value("videoReadyState")] = Value(session->ready);
  result[Value("navigationEpoch")] = Value(static_cast<int64_t>(session->epoch));
  result[Value("originalStatus")] = Value(session->original_status);
  result[Value("originalFrames")] = Value(session->original_frames);
  result[Value("followAttempted")] = Value(session->follow_attempts);
  result[Value("navigationCommitted")] = Value(session->iframe_follow_count);
  result[Value("playback")] = Value(session->playback);
  result[Value("candidateCount")] = Value(static_cast<int>(session->candidates.size()));
  result[Value("httpStatusCode")] = Value(session->document_status);
  result[Value("truncated")] = Value(session->truncated);
  result[Value("htmlLength")] = Value(session->html_length);
  session->completing = true;
  KillTimers(session);
  // Park/Close stops the view after the current WebView2 callback unwinds.
  if (session->hwnd != nullptr &&
      session->challenge_window_visible) {
    ShowWindow(session->hwnd, SW_HIDE);
    session->challenge_window_visible = false;
  }
  auto* payload = new CompletePayload();
  payload->session_id = session->id;
  payload->result = std::move(result);
  PostPayload(ui, kMsgComplete, payload);
}

namespace {
constexpr UINT kChannelHeadroomMs = 150;
constexpr UINT kMediaReserveMs = kCookieFetchTimeoutMs + kChannelHeadroomMs;
}  // namespace

void WebViewSnifferHost::Impl::OnPendingMediaTimeout(Session* session) {
  if (session == nullptr || session->completing || session->media_found) {
    return;
  }
  if (session->pending_media_timer_active && session->hwnd != nullptr) {
    KillTimer(session->hwnd, session->TimerId(kPendingMediaTimerId));
  }
  session->pending_media_timer_active = false;
  if (!session->pending_media_active || session->candidates.empty()) return;
  const auto& pool = session->candidates;
  auto best = pool.end();
  for (auto it = pool.begin(); it != pool.end(); ++it) {
    if (session->fast_start &&
        (!it->verified || !it->status || !ValidateWebViewUrl(it->url))) continue;
    // A DOM hint or another short clip must not displace our only playable URL.
    if (best == pool.end()) best = it;
    if (pool.size() == 1 || !session->short_media.count(it->url)) {
      best = it;
      break;
    }
  }
  if (best == pool.end()) return;
  // The DOM poll can identify a short clip *after* the network response.
  // Extend only a short-only pool, once, within the original deadline.
  if (session->fast_start && session->hwnd && session->short_media.count(best->url)) {
    const auto now = GetTickCount64();
    const auto deadline = std::min(session->stage_deadline, session->hard_deadline);
    const auto until = std::min(session->short_media_deadline,
        deadline > kMediaReserveMs ? deadline - kMediaReserveMs : 0);
    if (until > now && SetTimer(session->hwnd, session->TimerId(kPendingMediaTimerId),
                               static_cast<UINT>(until - now), nullptr)) {
      session->pending_media_timer_active = true;
      session->waiting_for_response = true;
      return;
    }
  }
  OnMediaFound(session, best->url, best->match, best->referer, best->origin,
               best->user_agent, best->cookie);
}

namespace {
template <typename Snapshot, typename Candidate>
bool PlaybackConfirms(const Snapshot& sample, const Candidate& item) {
  if (!sample.valid || sample.ready < 2 || sample.state != "play_started" ||
      sample.playing_url.empty()) return false;
  if (sample.playing_url == item.url) return true;
  return (sample.mse || sample.blobs || sample.streams) &&
         (sample.playing_url.rfind(L"blob:", 0) == 0 || sample.playing_url == L"srcObject") &&
         std::wcscmp(item.match.kind, L"hls") == 0;
}
}  // namespace

void WebViewSnifferHost::Impl::Offer(Session* session, Session::Candidate item) {
  if (session->capture_html || session->completing || session->media_found ||
      session->excluded.count(item.url) || IsAdOrTrackerUrl(item.url) ||
      !IsSupportedMediaMatch(item.match) ||
      vela_webview_internal::IsUnsupportedMedia(item.url, L"") ||
      (item.status && item.status != 200 && item.status != 206)) return;
  if (!item.status && session->transient_failures.count(item.url)) return;
  if (item.status) session->transient_failures.erase(item.url);
  auto playing = [&](const Session::Snapshot& sample) {
    return PlaybackConfirms(sample, item);
  };
  if (session->fast_start && item.status && item.verified && !session->short_media.count(item.url) &&
      (playing(session->main) || std::any_of(session->frames.begin(), session->frames.end(),
          [&](const auto& frame) { return playing(frame.second.snapshot); })) &&
      vela_webview_internal::ValidateWebViewUrl(item.url)) {
    OnMediaFound(session, item.url, item.match, item.referer, item.origin,
                 item.user_agent, item.cookie);
    return;
  }
  auto& pool = session->candidates;
  const auto old = std::find_if(pool.begin(), pool.end(),
      [&](const auto& other) { return other.url == item.url; });
  if (old != pool.end()) {
    if (old->score >= item.score) return;
    pool.erase(old);
  }
  if (pool.size() >= 12 && pool.back().score >= item.score) return;
  const bool confirmed = item.status && (!session->fast_start || item.verified);
  const bool short_clip = session->short_media.count(item.url) != 0;
  pool.push_back(std::move(item));
  std::stable_sort(pool.begin(), pool.end(),
      [](const auto& a, const auto& b) { return a.score > b.score; });
  if (pool.size() > 12) pool.pop_back();
  NoteProgress(session);
  // A burst of network responses shares one collection window. A DOM-only
  // hit gets a longer grace period, leaving time for an iframe to load.
  if (!session->pending_media_active) session->short_media_deadline = 0;
  session->pending_media_active = true;
  if (session->hwnd && (!session->pending_media_timer_active ||
      (confirmed && session->waiting_for_response &&
       !(short_clip && session->short_media_deadline)))) {
    UINT delay = confirmed ? kPendingMediaFallbackMs : 3200;
    if (session->fast_start && confirmed) {
      // Allow one DOM poll for duration evidence. A later feature gets the
      // fast grace even when a short clip already armed its fallback.
      const auto now = GetTickCount64();
      const auto deadline = std::min(session->stage_deadline, session->hard_deadline);
      if (deadline <= now + kMediaReserveMs) {
        OnPendingMediaTimeout(session);
        return;
      }
      if (!session->short_media_deadline) {
        session->short_media_deadline = std::min(now + kShortMediaFallbackMs,
                                                 deadline - kMediaReserveMs);
      }
      delay = static_cast<UINT>(std::min<ULONGLONG>(
          kVerifiedMediaGraceMs, deadline - now - kMediaReserveMs));
    }
    session->waiting_for_response = !confirmed;
    session->pending_media_timer_active = SetTimer(
        session->hwnd, session->TimerId(kPendingMediaTimerId),
        delay, nullptr) != 0;
    if (!session->pending_media_timer_active && confirmed && session->fast_start)
      OnPendingMediaTimeout(session);
  }
}

void WebViewSnifferHost::Impl::ReadRequestMediaHeaders(
    ICoreWebView2WebResourceRequest* request,
    std::wstring* referer,
    std::wstring* origin,
    std::wstring* user_agent,
    std::wstring* cookie) {
  if (request == nullptr) return;
  ComPtr<ICoreWebView2HttpRequestHeaders> headers;
  if (FAILED(request->get_Headers(&headers)) || !headers) return;
  auto read_header = [&headers](const wchar_t* name, std::wstring* out) {
    if (out == nullptr) return;
    LPWSTR raw_value = nullptr;
    if (SUCCEEDED(headers->GetHeader(name, &raw_value)) &&
        raw_value != nullptr) {
      *out = raw_value;
      CoTaskMemFree(raw_value);
    }
  };
  read_header(L"Referer", referer);
  read_header(L"Origin", origin);
  read_header(L"User-Agent", user_agent);
  read_header(L"Cookie", cookie);
}

void WebViewSnifferHost::Impl::OnDownloadStarting(
    const std::string& session_id,
    ICoreWebView2DownloadStartingEventArgs* args) {
  if (args == nullptr) return;
  args->put_Cancel(TRUE);
  args->put_Handled(TRUE);
  Session* session = FindSession(session_id);
  if (session == nullptr || session->completing || session->media_found ||
      session->capture_html) {
    return;
  }
  ComPtr<ICoreWebView2DownloadOperation> op;
  if (FAILED(args->get_DownloadOperation(&op)) || !op) return;
  LPWSTR raw_uri = nullptr;
  if (FAILED(op->get_Uri(&raw_uri)) || raw_uri == nullptr) return;
  std::wstring uri(raw_uri);
  CoTaskMemFree(raw_uri);
  // A delayed DownloadStarting must not revive an old document's URL.
  const auto fingerprint = std::hash<std::wstring>{}(uri);
  if (uri != session->document_uri && !session->active_media.count(uri) &&
      std::none_of(session->resource_requests.begin(), session->resource_requests.end(),
          [&](const auto& entry) {
            return entry.first.first == fingerprint && entry.second.epoch == session->epoch;
          })) return;
  std::wstring mime;
  LPWSTR raw_mime = nullptr;
  if (SUCCEEDED(op->get_MimeType(&raw_mime)) && raw_mime != nullptr) {
    mime = raw_mime;
    CoTaskMemFree(raw_mime);
  }
  const auto match = ClassifyMediaUrl(uri, mime);
  if (match) Offer(session, {uri, *match, 20, 0, {}, {}, {}, {}});
}

void WebViewSnifferHost::Impl::OnWebResourceRequested(
    const std::string& session_id,
    ICoreWebView2* /*sender*/,
    ICoreWebView2WebResourceRequestedEventArgs* args) {
  Session* session = FindSession(session_id);
  if (!args || !session || session->completing || session->media_found) {
    return;
  }
  COREWEBVIEW2_WEB_RESOURCE_CONTEXT context =
      COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL;
  args->get_ResourceContext(&context);
  ComPtr<ICoreWebView2WebResourceRequest> request;
  if (FAILED(args->get_Request(&request)) || !request) return;
  LPWSTR raw_uri = nullptr;
  if (FAILED(request->get_Uri(&raw_uri)) || raw_uri == nullptr) return;
  std::wstring uri(raw_uri);
  CoTaskMemFree(raw_uri);

  if (context == COREWEBVIEW2_WEB_RESOURCE_CONTEXT_SCRIPT &&
      BlockEmbeddedScript(session->ad_blocker, uri) && shared_environment) {
    ComPtr<ICoreWebView2WebResourceResponse> empty;
    if (SUCCEEDED(shared_environment->CreateWebResourceResponse(
            nullptr, 204, L"No Content", L"", &empty)) && empty &&
        SUCCEEDED(args->put_Response(empty.Get()))) return;
  }
  if (context == COREWEBVIEW2_WEB_RESOURCE_CONTEXT_DOCUMENT) {
    if (uri == session->target_url && !session->referer.empty()) {
      ComPtr<ICoreWebView2HttpRequestHeaders> headers;
      if (SUCCEEDED(request->get_Headers(&headers)) && headers) {
        LPWSTR existing_referer = nullptr;
        const bool has_referer =
            SUCCEEDED(headers->GetHeader(L"Referer", &existing_referer)) &&
            existing_referer != nullptr;
        if (existing_referer != nullptr) CoTaskMemFree(existing_referer);
        if (!has_referer) {
          headers->SetHeader(L"Referer", session->referer.c_str());
        }
      }
    }
  } else if (!session->last_page_url.empty() &&
             SameOrigin(uri, session->last_page_url)) {
    ComPtr<ICoreWebView2HttpRequestHeaders> headers;
    if (SUCCEEDED(request->get_Headers(&headers)) && headers) {
      LPWSTR existing_referer = nullptr;
      const bool has_referer =
          SUCCEEDED(headers->GetHeader(L"Referer", &existing_referer)) &&
          existing_referer != nullptr;
      if (existing_referer != nullptr) CoTaskMemFree(existing_referer);
      if (!has_referer) {
        headers->SetHeader(L"Referer", session->last_page_url.c_str());
      }
    }
  }

  if (session->capture_html) return;
  std::wstring referer;
  ReadRequestMediaHeaders(request.Get(), &referer, nullptr, nullptr);
  const std::hash<std::wstring> hash;
  const auto key = std::make_pair(hash(uri), hash(referer));
  auto& requests = session->resource_requests;
  if (requests.size() >= 512 && !requests.count(key)) return;
  auto& observed = requests.try_emplace(key, Session::ResourceRequest{session->epoch, 0}).first->second;
  ++observed.outstanding;
  if (observed.epoch != session->epoch) return;
  if ((context == COREWEBVIEW2_WEB_RESOURCE_CONTEXT_MEDIA ||
       IsLikelyMediaSegmentPath(uri)) && session->active_media.size() < 128) {
    session->active_media.insert(uri);
  }
}

void WebViewSnifferHost::Impl::OnWebResourceResponseReceived(
    const std::string& session_id,
    ICoreWebView2* sender,
    ICoreWebView2WebResourceResponseReceivedEventArgs* args) {
  (void)sender;
  Session* session = FindSession(session_id);
  if (!args || !session || session->completing || session->media_found) {
    return;
  }
  ComPtr<ICoreWebView2WebResourceRequest> request;
  if (FAILED(args->get_Request(&request)) || !request) return;
  LPWSTR raw_uri = nullptr;
  if (FAILED(request->get_Uri(&raw_uri)) || raw_uri == nullptr) return;
  std::wstring uri(raw_uri);
  CoTaskMemFree(raw_uri);

  std::wstring request_referer;
  ReadRequestMediaHeaders(request.Get(), &request_referer, nullptr, nullptr);
  const std::hash<std::wstring> hash;
  auto& requests = session->resource_requests;
  const auto observed = requests.find({hash(uri), hash(request_referer)});
  if (observed == requests.end()) return;
  const bool current = observed->second.epoch == session->epoch;
  if (--observed->second.outstanding == 0) requests.erase(observed);
  if (!current) return;

  ComPtr<ICoreWebView2WebResourceResponseView> response;
  if (FAILED(args->get_Response(&response)) || !response) return;
  int status = 0;
  response->get_StatusCode(&status);
  std::wstring content_type;
  ComPtr<ICoreWebView2HttpResponseHeaders> headers;
  if (SUCCEEDED(response->get_Headers(&headers)) && headers) {
    LPWSTR raw_type = nullptr;
    if (SUCCEEDED(headers->GetHeader(L"Content-Type", &raw_type)) &&
        raw_type != nullptr) {
      content_type = raw_type;
      CoTaskMemFree(raw_type);
    }
  }

  auto active = session->active_media.find(uri);
  if (active != session->active_media.end()) {
    session->active_media.erase(active);
    session->quiet_after = GetTickCount64() + 1500;
  }
  if (session->capture_html) return;
  if ((status != 200 && status != 206) ||
      vela_webview_internal::IsUnsupportedMedia(uri, content_type) ||
      IsAdOrTrackerUrl(uri)) {
    auto& pool = session->candidates;
    pool.erase(std::remove_if(pool.begin(), pool.end(),
        [&](const auto& item) { return item.url == uri; }), pool.end());
    if (pool.empty()) CancelPendingMedia(session);
    // Suppress stale DOM hints, but never blacklist a later confirmed
    // success. Unsupported formats and caller exclusions remain hard vetoes.
    if (session->transient_failures.size() < 256 && ClassifyMediaUrl(uri, L"")) {
      session->transient_failures.insert(uri);
    }
    return;
  }
  std::optional<MediaMatch> match = ClassifyMediaUrl(uri, content_type);
  if ((!match || !IsSupportedMediaMatch(*match)) &&
      (status == 200 || status == 206) && headers) {
    std::wstring base_type = AsciiLower(content_type);
    const size_t semi = base_type.find(L';');
    if (semi != std::wstring::npos) base_type = base_type.substr(0, semi);
    while (!base_type.empty() && base_type.back() == L' ') {
      base_type.pop_back();
    }
    while (!base_type.empty() && base_type.front() == L' ') {
      base_type.erase(base_type.begin());
    }
    if ((base_type == L"application/octet-stream" ||
         base_type == L"binary/octet-stream") &&
        vela_webview_internal::ValidateWebViewUrl(uri) &&
        !IsStaticOrScriptPath(uri) && !IsAdOrTrackerUrl(uri)) {
      const int64_t total_bytes = ParseLargeStreamBytes(headers.Get());
      if (total_bytes >= kLargeMediaStreamMinBytes) {
        match = MediaMatch{L"mp4"};
      }
    }
  }
  if (!match || !IsSupportedMediaMatch(*match)) return;
  std::wstring request_origin;
  std::wstring request_user_agent;
  std::wstring request_cookie;
  ReadRequestMediaHeaders(
      request.Get(),
      nullptr,
      &request_origin,
      &request_user_agent,
      &request_cookie);
  const auto type = AsciiLower(content_type);
  const bool hls = std::wcscmp(match->kind, L"hls") == 0;
  const bool mime = type.find(L"mpegurl") != std::wstring::npos ||
                    type.rfind(L"video/", 0) == 0;
  const bool large = headers && ParseLargeStreamBytes(headers.Get()) >= kLargeMediaStreamMinBytes;
  const int score = 40 + (mime ? 30 : 0) + (hls ? 25 : 0) +
                    (large ? 12 : 0) + (status == 206 ? 5 : 0);
  Offer(session, {uri, *match, score, status, request_referer,
                  request_origin, request_user_agent, request_cookie,
                  mime || (large && type.find(L"octet-stream") != std::wstring::npos)});
}

void WebViewSnifferHost::Impl::OnNavigationCompleted(
    const std::string& session_id,
    ICoreWebView2* sender,
    ICoreWebView2NavigationCompletedEventArgs* args) {
  (void)sender;
  Session* session = FindSession(session_id);
  if (!args || !session || session->completing || session->media_found) {
    return;
  }
  UINT64 id = 0;
  if (FAILED(args->get_NavigationId(&id)) || id != session->navigation_id ||
      session->document_uri.empty()) return;
  ComPtr<ICoreWebView2NavigationCompletedEventArgs2> extended;
  if (SUCCEEDED(args->QueryInterface(IID_PPV_ARGS(&extended))) && extended) {
    extended->get_HttpStatusCode(&session->document_status);
  }
  BOOL success = FALSE;
  args->get_IsSuccess(&success);
  if (!success) {
    if (session->document_status == 403 ||
        session->document_status == 503) {
      EnsurePollTimer(session);
      RunPageScripts(session);
      return;
    }
    COREWEBVIEW2_WEB_ERROR_STATUS web_error =
        COREWEBVIEW2_WEB_ERROR_STATUS_UNKNOWN;
    args->get_WebErrorStatus(&web_error);
    if (web_error == COREWEBVIEW2_WEB_ERROR_STATUS_OPERATION_CANCELED ||
        web_error == COREWEBVIEW2_WEB_ERROR_STATUS_CONNECTION_ABORTED) {
      return;
    }
    if (session->pending_media_active) {
      // Leave the collection window open for later responses.
      return;
    }
    flutter::EncodableMap error = ErrorMap("navigation_failed");
    error[flutter::EncodableValue("web_error")] =
        flutter::EncodableValue(static_cast<int>(web_error));
    error[flutter::EncodableValue("http_status")] =
        flutter::EncodableValue(session->document_status);
    RequestCompletion(session, std::move(error));
    return;
  }
  if (id && session->follow_id == id) {
    ++session->iframe_follow_count;
    session->follow_id = 0;
    NoteProgress(session);
  }
  session->document_loaded = true;
  session->loaded_at = GetTickCount64();
  if (session->capture_html) {
    session->poll_ticks = 0;
    session->play_prompt_attempted = false;
    session->capture_stable_url.clear();
    session->capture_stable_ticks = 0;
  }
  EnsurePollTimer(session);
  RunPageScripts(session);
}

void WebViewSnifferHost::Impl::RunPageScripts(Session* session) {
  if (session == nullptr || session->completing || session->media_found ||
      !session->webview) {
    return;
  }
  const bool is_http_block_status =
      session->document_status == 403 || session->document_status == 503;
  if (is_http_block_status && !session->challenge_required_emitted &&
      !session->media_found && !session->challenge_window_visible &&
      !session->page_has_video) {
    session->http_block_poll_ticks += 1;
    if (session->http_block_poll_ticks >= kHttpBlockPollTicksThreshold) {
      PlanBLog(L"webview sniffer http block fast-fail session=%s status=%d",
               Utf8ToWide(session->id).c_str(), session->document_status);
      RequestCompletion(session, ErrorMap("site_blocked"));
      return;
    }
  } else {
    session->http_block_poll_ticks = 0;
  }
  if (session->capture_html) {
    if (!session->challenge_required_emitted) {
      RunChallengeScript(session);
    }
    if (session->document_loaded) RunPageCaptureScript(session);
    return;
  }
  session->poll_ticks += 1;
  RunMediaScript(session);
  if (!session->play_prompt_attempted && (!session->use_legacy_parser || session->frames.empty()) &&
      !session->play_prompt_in_flight) {
    RunPlayPromptScript(session);
  }
  RunChallengeScript(session);
}

void WebViewSnifferHost::Impl::RunPlayPromptScript(Session* session) {
  if (session == nullptr || session->play_prompt_in_flight ||
      session->play_prompt_attempted) {
    return;
  }
  session->play_prompt_attempted = true;
  session->play_prompt_in_flight = true;
  const std::shared_ptr<UiPost> post = ui;
  const std::string session_id = session->id;
  auto handler = Microsoft::WRL::Callback<
      ICoreWebView2ExecuteScriptCompletedHandler>(
      [post, session_id, epoch = session->epoch](HRESULT error, LPCWSTR result) -> HRESULT {
        auto* payload = new ScriptPayload();
        payload->epoch = epoch;
        payload->session_id = session_id;
        payload->play_prompt = true;
        payload->hr = error;
        if (SUCCEEDED(error) && result != nullptr) {
          payload->json = result;
        }
        PostPayload(post, kMsgScriptResult, payload);
        return S_OK;
      });
  const HRESULT hr =
      session->webview->ExecuteScript(kPlayPromptScript, handler.Get());
  if (FAILED(hr)) session->play_prompt_in_flight = false;
}

void WebViewSnifferHost::Impl::RunPageCaptureScript(Session* session) {
  if (session->page_script_in_flight) return;
  session->page_script_in_flight = true;
  const std::shared_ptr<UiPost> post = ui;
  const std::string session_id = session->id;
  auto handler = Microsoft::WRL::Callback<
      ICoreWebView2ExecuteScriptCompletedHandler>(
      [post, session_id, epoch = session->epoch](HRESULT error, LPCWSTR result) -> HRESULT {
        auto* payload = new ScriptPayload();
        payload->epoch = epoch;
        payload->session_id = session_id;
        payload->page_capture = true;
        payload->hr = error;
        if (SUCCEEDED(error) && result != nullptr) {
          payload->json = result;
        }
        PostPayload(post, kMsgScriptResult, payload);
        return S_OK;
      });
  const HRESULT hr =
      session->webview->ExecuteScript(kPageCaptureScript, handler.Get());
  if (FAILED(hr)) session->page_script_in_flight = false;
}

void WebViewSnifferHost::Impl::ObserveFrame(
    Session* session, ICoreWebView2FrameCreatedEventArgs* args) {
  if (!session || !args || session->capture_html || session->completing ||
      session->media_found) return;
  const int key = ++session->frames_created;
  session->quiet_after = GetTickCount64() + 1800;
  ComPtr<ICoreWebView2Frame> frame;
  ComPtr<ICoreWebView2Frame2> scriptable;
  if (session->frames.size() >= 64 || FAILED(args->get_Frame(&frame)) ||
      !frame || FAILED(frame.As(&scriptable))) {
    ++session->frame_failures;
    return;
  }
  auto& record = session->frames[key];
  record.view = std::move(scriptable);
  if (!record.IsAlive()) {
    record.MarkDestroyed();
    session->frames.erase(key);
    return;
  }
  // Frame keys are unique only within a document. Never capture the record.
  auto current = [this, post = ui, id = session->id, epoch = session->epoch,
                  key]() -> Session* {
    auto* s = post->alive ? FindSession(id) : nullptr;
    return s && s->epoch == epoch && s->frames.count(key) ? s : nullptr;
  };
  auto destroyed = Microsoft::WRL::Callback<ICoreWebView2FrameDestroyedEventHandler>(
      [current, key](ICoreWebView2Frame*, IUnknown*) -> HRESULT {
        if (auto* s = current()) {
          s->quiet_after = GetTickCount64() + 1800;
          s->frames.at(key).MarkDestroyed();
          s->frames.erase(key);
        }
        return S_OK;
      });
  record.has_destroyed = SUCCEEDED(record.view->add_Destroyed(
      destroyed.Get(), &record.destroyed_token));
  auto starting = Microsoft::WRL::Callback<ICoreWebView2FrameNavigationStartingEventHandler>(
      [current, key](ICoreWebView2Frame*, ICoreWebView2NavigationStartingEventArgs*) -> HRESULT {
        if (auto* s = current()) {
          auto& f = s->frames.at(key);
          ++f.revision;
          f.pending = false;
          f.snapshot = {};
          s->quiet_after = GetTickCount64() + 1800;
        }
        return S_OK;
      });
  record.watching = SUCCEEDED(record.view->add_NavigationStarting(starting.Get(), &record.starting));
  if (SUCCEEDED(frame.As(&record.nested)) && record.nested) {
    auto child = Microsoft::WRL::Callback<ICoreWebView2FrameChildFrameCreatedEventHandler>(
        [this, current](ICoreWebView2Frame*, ICoreWebView2FrameCreatedEventArgs* event) -> HRESULT {
          if (auto* s = current()) ObserveFrame(s, event);
          return S_OK;
        });
    record.listening = SUCCEEDED(record.nested->add_FrameCreated(child.Get(), &record.created));
  }
}

void WebViewSnifferHost::Impl::RunMediaScript(Session* session) {
  if (session->media_script_in_flight) return;
  session->media_script_in_flight = true;
  const std::shared_ptr<UiPost> post = ui;
  const std::string session_id = session->id;
  auto handler = Microsoft::WRL::Callback<
      ICoreWebView2ExecuteScriptCompletedHandler>(
      [post, session_id, epoch = session->epoch](HRESULT error, LPCWSTR result) -> HRESULT {
        auto* payload = new ScriptPayload();
        payload->epoch = epoch;
        payload->session_id = session_id;
        payload->challenge = false;
        payload->hr = error;
        if (SUCCEEDED(error) && result != nullptr) {
          payload->json = result;
        }
        PostPayload(post, kMsgScriptResult, payload);
        return S_OK;
      });
  // One in-flight snapshot per document. A slow child never blocks siblings.
  if (!session->use_legacy_parser)
    session->webview->ExecuteScript(kFramePlayScript, nullptr);
  for (auto it = session->frames.begin(); it != session->frames.end();) {
    auto& frame = it->second;
    if (!frame.IsAlive()) {
      frame.MarkDestroyed();
      it = session->frames.erase(it);
      continue;
    }
    const int key = it++->first;
    if (frame.pending) continue;
    auto frame_handler = Microsoft::WRL::Callback<ICoreWebView2ExecuteScriptCompletedHandler>(
        [post, session_id, epoch = session->epoch, key, revision = frame.revision]
        (HRESULT hr, LPCWSTR json) -> HRESULT {
          auto* payload = new ScriptPayload();
          payload->session_id = session_id;
          payload->epoch = epoch;
          payload->frame_id = key;
          payload->revision = revision;
          payload->hr = hr;
          if (SUCCEEDED(hr) && json) payload->json = json;
          PostPayload(post, kMsgScriptResult, payload);
          return S_OK;
        });
    if (session->use_legacy_parser || session->document_loaded)
      frame.view->ExecuteScript(kFramePlayScript, nullptr);
    frame.pending = SUCCEEDED(frame.view->ExecuteScript(kMediaScript, frame_handler.Get()));
    if (!frame.pending) {
      frame.snapshot.valid = false;
      ++session->script_failures;
    }
  }
  if (session->use_legacy_parser && session->frames.empty())
    session->webview->ExecuteScript(kFramePlayScript, nullptr);
  const HRESULT hr =
      session->webview->ExecuteScript(kMediaScript, handler.Get());
  if (FAILED(hr)) {
    session->media_script_in_flight = session->main.valid = false;
    ++session->script_failures;
  }
}

void WebViewSnifferHost::Impl::RunChallengeScript(Session* session) {
  if (session->challenge_script_in_flight) return;
  session->challenge_script_in_flight = true;
  const std::shared_ptr<UiPost> post = ui;
  const std::string session_id = session->id;
  auto handler = Microsoft::WRL::Callback<
      ICoreWebView2ExecuteScriptCompletedHandler>(
      [post, session_id, epoch = session->epoch](HRESULT error, LPCWSTR result) -> HRESULT {
        auto* payload = new ScriptPayload();
        payload->epoch = epoch;
        payload->session_id = session_id;
        payload->challenge = true;
        payload->hr = error;
        if (SUCCEEDED(error) && result != nullptr) {
          payload->json = result;
        }
        PostPayload(post, kMsgScriptResult, payload);
        return S_OK;
      });
  const HRESULT hr =
      session->webview->ExecuteScript(kChallengeScript, handler.Get());
  if (FAILED(hr)) session->challenge_script_in_flight = false;
}

void WebViewSnifferHost::Impl::OnScriptResult(
    std::unique_ptr<ScriptPayload> payload) {
  Session* session = FindSession(payload->session_id);
  if (!session || session->epoch != payload->epoch || session->completing) return;
  if (payload->play_prompt) {
    session->play_prompt_in_flight = false;
    return;
  }
  if (payload->page_capture) {
    session->page_script_in_flight = false;
    if (session->completing || session->media_found || FAILED(payload->hr)) {
      return;
    }
    std::vector<std::wstring> parts;
    if (!ParseJsonStringArray(payload->json, &parts) || parts.size() < 2) {
      return;
    }
    const std::wstring& html = parts[0];
    const std::wstring& text = parts[1];
    const std::wstring ready_state =
        parts.size() >= 3 ? parts[2] : L"";
    if (html.empty() && text.empty()) return;
    const bool has_video = ContainsVideoTag(html);
    if (has_video) {
      session->page_has_video = true;
      session->http_block_poll_ticks = 0;
    }
    if (!has_video && ContainsHardBlockMarker(text)) {
      RequestCompletion(session, ErrorMap("site_blocked"));
      return;
    }
    if (!has_video && ContainsChallengeMarker(text)) {
      session->capture_stable_url.clear();
      session->capture_stable_ticks = 0;
      MaybeEmitChallenge(session);
      return;
    }
    if (ready_state != L"complete") {
      session->capture_stable_ticks = 0;
      return;
    }
    if (parts.size() < 6 || !session->document_loaded ||
        !ValidateWebViewUrl(parts[3]) || !SameOrigin(parts[3], session->document_uri)) return;
    const auto& final_url = parts[3];
    const auto now = GetTickCount64();
    if (!session->capture_started) session->capture_started = now;
    const int length = static_cast<int>(std::wcstol(parts[4].c_str(), nullptr, 10));
    if (session->capture_stable_url != final_url || session->html_length != length) {
      session->capture_stable_url = final_url;
      session->capture_stable_ticks = 0;
    }
    session->html_length = length;
    session->truncated = length > 1048576 || parts[5] == L"true";
    const bool skeleton = text.size() < 48 || length < 512;
    ++session->capture_stable_ticks;
    if (now + kPollIntervalMs < session->stage_deadline &&
        now - session->capture_started < 3200 &&
        session->capture_stable_ticks < (skeleton ? 6 : 3)) return;
    flutter::EncodableMap result;
    result[flutter::EncodableValue("status")] =
        flutter::EncodableValue("page");
    result[flutter::EncodableValue("html")] =
        flutter::EncodableValue(WideToUtf8(html));
    result[flutter::EncodableValue("bodyText")] =
        flutter::EncodableValue(WideToUtf8(text));
    result[flutter::EncodableValue("finalUrl")] =
        flutter::EncodableValue(WideToUtf8(final_url));
    result[flutter::EncodableValue("statusCode")] =
        flutter::EncodableValue(session->document_status);
    PlanBLog(L"webview sniffer page session=%s",
             Utf8ToWide(session->id).c_str());
    RequestCompletion(session, std::move(result));
    return;
  }
  if (payload->challenge) {
    session->challenge_script_in_flight = false;
    if (session->completing || session->media_found || FAILED(payload->hr)) {
      return;
    }
    std::wstring text;
    if (ParseJsonStringLiteral(payload->json, &text)) {
      const bool has_video =
          text.size() >= 2 && text[0] == L'1' && text[1] == L'\n';
      session->page_has_video = has_video || session->videos > 0;
      if (has_video) {
        session->http_block_poll_ticks = 0;
      }
      if (!has_video && ContainsHardBlockMarker(text)) {
        RequestCompletion(session, ErrorMap("site_blocked"));
        return;
      }
      if (session->challenge_required_emitted) return;
      if (has_video) return;
      if (ContainsChallengeMarker(text)) {
        MaybeEmitChallenge(session);
      }
    }
    return;
  }
  auto* snapshot = &session->main;
  if (payload->frame_id) {
    auto it = session->frames.find(payload->frame_id);
    if (it == session->frames.end() || it->second.revision != payload->revision) return;
    it->second.pending = false;
    snapshot = &it->second.snapshot;
  } else {
    session->media_script_in_flight = false;
  }
  if (session->completing || session->media_found) return;
  std::vector<std::wstring> urls, frames, video, short_urls;
  std::wstring playback, playing;
  if (FAILED(payload->hr) ||
      !ParseMediaResult(payload->json, &urls, &frames, &playback, &video, &playing, &short_urls)) {
    snapshot->valid = false;
    ++session->script_failures;
    return;
  }
  if (payload->frame_id) ++session->frame_samples;
  *snapshot = {true, _wtoi(video[0].c_str()), _wtoi(video[1].c_str()),
               _wtoi(video[2].c_str()), _wtoi(video[3].c_str()),
               _wtoi(video[4].c_str()), WideToUtf8(playback), {}, playing};
  for (const auto& url : short_urls) {
    if (session->short_media.size() < 64) session->short_media.insert(url);
  }
  auto& pool = session->candidates;
  // MSE reports a blob URL, not the playlist URL. A known short blob is
  // never playback proof. Only associate it with an unambiguous playlist.
  if (session->fast_start && session->short_media.count(playing) &&
      playing.rfind(L"blob:", 0) == 0) {
    snapshot->playing_url.clear();
    const auto verified_hls = [](const auto& c) {
      return c.status && c.verified && std::wcscmp(c.match.kind, L"hls") == 0;
    };
    if (session->short_media.size() < 64 &&
        std::count_if(pool.begin(), pool.end(), verified_hls) == 1) {
      session->short_media.insert(std::find_if(pool.begin(), pool.end(), verified_hls)->url);
    }
  }
  if (session->fast_start && !playing.empty()) {
    const auto found = std::find_if(pool.begin(), pool.end(),
        [&](const auto& c) {
          return c.verified && !session->short_media.count(c.url) && PlaybackConfirms(*snapshot, c);
        });
    if (found != pool.end()) {
      Offer(session, *found);
      if (session->media_found) return;
    }
  }
  for (const auto& url : urls) {
    const auto match = ClassifyMediaUrl(url, L"");
    if (match) {
      Offer(session, {url, *match, 10, 0, {}, {}, {}, {}});
    }
  }
  for (const auto& url : frames) {
    if (!ValidateFollowIframeUrl(url, session->document_uri)) continue;
    if (session->discovered.size() < 64 && session->discovered.insert(url).second)
      session->quiet_after = GetTickCount64() + 1800;
    if (snapshot->player.empty() && !session->visited_iframe_urls.count(url))
      snapshot->player = url;
  }

  session->videos = session->blobs = session->streams = session->ready = session->mse = 0;
  session->fallback_iframe_url.clear();
  bool complete = !session->media_script_in_flight && !session->frame_failures;
  static const std::vector<std::string> states{"no_video", "initializing", "paused",
      "play_rejected", "activation_required", "play_started"};
  int best = 0;
  auto merge = [&](const Session::Snapshot& sample) {
    complete &= sample.valid;
    if (!sample.valid) return;
    session->videos += sample.videos;
    session->blobs += sample.blobs;
    session->streams += sample.streams;
    session->mse += sample.mse;
    session->ready = std::max(session->ready, sample.ready);
    if (session->fallback_iframe_url.empty()) session->fallback_iframe_url = sample.player;
    const auto it = std::find(states.begin(), states.end(), sample.state);
    if (it != states.end()) best = std::max(best, static_cast<int>(it - states.begin()));
  };
  if (!session->use_legacy_parser) merge(session->main);
  for (const auto& item : session->frames) {
    complete &= !item.second.pending && item.second.watching && item.second.listening;
    merge(item.second.snapshot);
  }
  if (session->use_legacy_parser) merge(session->main);
  session->playback = states[best];
  if (!complete && !best) session->playback = "observing";
  // Missing Frame2 support, an empty tag, or an unrelated child's
  // failed script must not veto a validated player in another frame.
  if (session->ready >= 2 || session->mse || session->streams || session->blobs ||
      session->fallback_iframe_url.empty() || !session->document_loaded ||
      session->follow_pending || session->follow_attempts >= kMaxIframeFollowDepth ||
      (!session->use_legacy_parser &&
       (session->poll_ticks < (session->follow_attempts ? 4 : kIframeFollowPollTicksThreshold) ||
        GetTickCount64() < session->loaded_at + (session->follow_attempts ? 1800 : 4500))) ||
      session->challenge_window_visible || session->challenge_required_emitted ||
      session->play_prompt_in_flight ||
      std::any_of(pool.begin(), pool.end(), [](const auto& c) { return c.verified; }) ||
      ((!session->active_media.empty() || !session->loading_frames.empty()) &&
       GetTickCount64() < session->loaded_at + 5500) ||
      GetTickCount64() < session->quiet_after) return;
  // Give the current poll a bounded chance to report a late MSE
  // player. A stuck sibling cannot stall subsequent polls indefinitely.
  if (!complete && !session->incomplete_since) session->incomplete_since = GetTickCount64();
  if (!complete && GetTickCount64() < session->incomplete_since + kPollIntervalMs) return;
  const auto url = session->fallback_iframe_url;
  session->visited_iframe_urls.insert(url);
  session->original_status = session->document_status;
  session->original_frames = session->frames_created;
  ++session->follow_attempts;
  if (SUCCEEDED(session->webview->Navigate(url.c_str()))) {
    session->follow_pending = true;
    session->document_loaded = false;
    ++session->epoch;
    session->challenge_script_in_flight = false;
  }
}

void WebViewSnifferHost::Impl::OnMediaFound(
    Session* session,
    const std::wstring& url,
    const MediaMatch& match,
    const std::wstring& request_referer,
    const std::wstring& request_origin,
    const std::wstring& request_user_agent,
    const std::wstring& request_cookie) {
  if (session == nullptr || session->completing || session->media_found) {
    return;
  }
  if (!IsSupportedMediaMatch(match)) return;
  session->media_found = true;
  CancelPendingMedia(session);
  if (session->webview) session->webview->Stop();
  std::wstring cookie =
      IsSafeCookieValue(request_cookie) ? request_cookie : L"";
  session->found_media_url = url;
  session->found_media_match = match;
  session->found_media_referer = request_referer;
  session->found_media_origin = request_origin;
  session->found_media_user_agent = request_user_agent;
  UINT cookie_wait = kCookieFetchTimeoutMs;
  if (session->fast_start) {
    // A verified response can itself arrive in the final part of the budget.
    const auto reserved = GetTickCount64() + kChannelHeadroomMs;
    cookie_wait = session->hard_deadline <= reserved ? 0 :
        static_cast<UINT>(std::min<ULONGLONG>(cookie_wait, session->hard_deadline - reserved));
  }
  if (cookie_wait && cookie.empty() && session->webview2) {
    ComPtr<ICoreWebView2CookieManager> cookie_manager;
    if (SUCCEEDED(session->webview2->get_CookieManager(&cookie_manager)) &&
        cookie_manager) {
      session->cookie_fetch_pending = true;
      if (session->hwnd != nullptr &&
          SetTimer(session->hwnd, session->TimerId(kCookieTimerId), cookie_wait,
                   nullptr) != 0) {
        session->cookie_timer_active = true;
      }
      const std::shared_ptr<UiPost> post = ui;
      const std::string session_id = session->id;
      auto handler = Microsoft::WRL::Callback<
          ICoreWebView2GetCookiesCompletedHandler>(
          [post, session_id, epoch = session->epoch](HRESULT hr,
                             ICoreWebView2CookieList* list) -> HRESULT {
            auto* payload = new CookiesPayload();
            payload->epoch = epoch;
            payload->session_id = session_id;
            payload->hr = hr;
            if (SUCCEEDED(hr) && list != nullptr) {
              UINT count = 0;
              if (SUCCEEDED(list->get_Count(&count))) {
                std::wstring joined;
                for (UINT i = 0; i < count; ++i) {
                  ComPtr<ICoreWebView2Cookie> item;
                  if (FAILED(list->GetValueAtIndex(i, &item)) || !item) {
                    continue;
                  }
                  LPWSTR raw_name = nullptr;
                  LPWSTR raw_value = nullptr;
                  const HRESULT name_hr = item->get_Name(&raw_name);
                  const HRESULT val_hr = item->get_Value(&raw_value);
                  std::wstring name;
                  std::wstring value;
                  if (SUCCEEDED(name_hr) && raw_name != nullptr) {
                    name = raw_name;
                  }
                  if (SUCCEEDED(val_hr) && raw_value != nullptr) {
                    value = raw_value;
                  }
                  if (raw_name != nullptr) CoTaskMemFree(raw_name);
                  if (raw_value != nullptr) CoTaskMemFree(raw_value);
                  if (name.empty()) continue;
                  std::wstring pair = name + L"=" + value;
                  if (!IsSafeCookieValue(pair)) continue;
                  const size_t extra =
                      (joined.empty() ? 0 : 2) + pair.size();
                  if (joined.size() + extra > kMaxCookieHeaderLength) break;
                  if (!joined.empty()) joined += L"; ";
                  joined += pair;
                }
                payload->cookie_header = std::move(joined);
              }
            }
            PostPayload(post, kMsgCookiesReady, payload);
            return S_OK;
          });
      if (SUCCEEDED(cookie_manager->GetCookies(url.c_str(), handler.Get()))) {
        return;
      }
      session->cookie_fetch_pending = false;
      if (session->cookie_timer_active && session->hwnd != nullptr) {
        KillTimer(session->hwnd, session->TimerId(kCookieTimerId));
        session->cookie_timer_active = false;
      }
    }
  }
  FinishMediaFound(session, cookie);
}

void WebViewSnifferHost::Impl::OnCookiesReady(
    std::unique_ptr<CookiesPayload> payload) {
  Session* session = FindSession(payload->session_id);
  if (session == nullptr || session->epoch != payload->epoch || session->completing ||
      !session->cookie_fetch_pending) {
    return;
  }
  session->cookie_fetch_pending = false;
  if (session->cookie_timer_active && session->hwnd != nullptr) {
    KillTimer(session->hwnd, session->TimerId(kCookieTimerId));
    session->cookie_timer_active = false;
  }
  const std::wstring cookie =
      (SUCCEEDED(payload->hr) && IsSafeCookieValue(payload->cookie_header))
          ? payload->cookie_header
          : L"";
  FinishMediaFound(session, cookie);
}

void WebViewSnifferHost::Impl::OnCookieFetchTimeout(Session* session) {
  if (session == nullptr || session->completing ||
      !session->cookie_fetch_pending) {
    return;
  }
  session->cookie_fetch_pending = false;
  if (session->cookie_timer_active && session->hwnd != nullptr) {
    KillTimer(session->hwnd, session->TimerId(kCookieTimerId));
    session->cookie_timer_active = false;
  }
  FinishMediaFound(session, L"");
}

void WebViewSnifferHost::Impl::FinishMediaFound(
    Session* session,
    const std::wstring& cookie) {
  if (session == nullptr || session->completing) return;
  std::wstring referer = session->found_media_referer;
  if (!IsSafeHeaderValue(referer) || !ValidateWebViewUrl(referer)) {
    referer.clear();
  }
  if (referer.empty()) referer = session->referer;
  if (referer.empty()) referer = session->last_page_url;
  std::wstring origin = session->found_media_origin;
  if (!IsSafeHeaderValue(origin) || !ValidateWebViewUrl(origin)) {
    origin.clear();
  }
  std::wstring user_agent =
      IsSafeHeaderValue(session->found_media_user_agent)
          ? session->found_media_user_agent
          : L"";
  if (user_agent.empty()) user_agent = session->user_agent;
  if (user_agent.empty()) user_agent = session->effective_user_agent;
  flutter::EncodableMap headers;
  if (!referer.empty() && ValidateWebViewUrl(referer)) {
    headers[flutter::EncodableValue("Referer")] =
        flutter::EncodableValue(WideToUtf8(referer));
  }
  if (!origin.empty() && ValidateWebViewUrl(origin)) {
    headers[flutter::EncodableValue("Origin")] =
        flutter::EncodableValue(WideToUtf8(origin));
  }
  if (!user_agent.empty()) {
    headers[flutter::EncodableValue("User-Agent")] =
        flutter::EncodableValue(WideToUtf8(user_agent));
  }
  if (IsSafeCookieValue(cookie)) {
    headers[flutter::EncodableValue("Cookie")] =
        flutter::EncodableValue(WideToUtf8(cookie));
  }
  flutter::EncodableMap result;
  result[flutter::EncodableValue("status")] =
      flutter::EncodableValue("found");
  result[flutter::EncodableValue("mediaUrl")] =
      flutter::EncodableValue(WideToUtf8(session->found_media_url));
  result[flutter::EncodableValue("mediaKind")] =
      flutter::EncodableValue(WideToUtf8(session->found_media_match.kind));
  result[flutter::EncodableValue("headers")] =
      flutter::EncodableValue(std::move(headers));
  flutter::EncodableList backups;
  for (const auto& item : session->candidates) {
    if (item.url == session->found_media_url || session->short_media.count(item.url)) continue;
    flutter::EncodableMap entry;
    using Value = flutter::EncodableValue;
    entry[Value("mediaUrl")] = Value(WideToUtf8(item.url));
    entry[Value("mediaKind")] = Value(WideToUtf8(item.match.kind));
    if (item.status) entry[Value("httpStatus")] = Value(item.status);
    flutter::EncodableMap context;
    if (IsSafeCookieValue(item.cookie)) context[Value("Cookie")] = Value(WideToUtf8(item.cookie));
    if (ValidateWebViewUrl(item.referer)) context[Value("Referer")] = Value(WideToUtf8(item.referer));
    if (ValidateWebViewUrl(item.origin)) context[Value("Origin")] = Value(WideToUtf8(item.origin));
    if (IsSafeHeaderValue(item.user_agent)) context[Value("User-Agent")] = Value(WideToUtf8(item.user_agent));
    entry[Value("headers")] = Value(std::move(context));
    backups.emplace_back(std::move(entry));
  }
  result[flutter::EncodableValue("iframeDepth")] = flutter::EncodableValue(session->iframe_follow_count);
  result[flutter::EncodableValue("candidates")] = flutter::EncodableValue(std::move(backups));
  PlanBLog(L"webview sniffer media session=%s kind=%s",
           Utf8ToWide(session->id).c_str(),
           session->found_media_match.kind);
  RequestCompletion(session, std::move(result));
}

void WebViewSnifferHost::Impl::OnComplete(
    std::unique_ptr<CompletePayload> payload) {
  Session* session = FindSession(payload->session_id);
  if (!session) return;
  auto result = std::move(session->pending_result);
  CleanupSession(payload->session_id);
  if (result) result->Success(flutter::EncodableValue(std::move(payload->result)));
}
