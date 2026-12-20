#include "webview_sniffer_host.h"

#include <WebView2.h>
#include <windows.h>
#include <wrl.h>

#include <algorithm>
#include <climits>
#include <cwchar>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <filesystem>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "utils.h"
#include "webview_media_url_classifier.h"

namespace {

using Microsoft::WRL::ComPtr;
using vela_webview_internal::AsciiLower;
using vela_webview_internal::ClassifyMediaUrl;
using vela_webview_internal::IsBlockedWebViewHost;
using vela_webview_internal::IsControlOrSpace;
using vela_webview_internal::IsSupportedMediaMatch;
using vela_webview_internal::MediaMatch;
using vela_webview_internal::ParseHttpsHost;
using vela_webview_internal::ValidateHttpsUrl;
using vela_webview_internal::ValidateWebViewUrl;

constexpr wchar_t kDispatcherClassName[] = L"VELA_WEBVIEW_SNIFF_DISPATCHER";
constexpr wchar_t kSessionClassName[] = L"VELA_WEBVIEW_SNIFF_HOST";
constexpr wchar_t kSessionTitle[] =
    L"\u4EBA\u673A\u9A8C\u8BC1 - Vela\uFF08\u5B8C\u6210\u540E\u81EA\u52A8\u7EE7\u7EED\uFF0C\u82E5\u5DF2\u8FDB\u7AD9\u53EF\u5173\u95ED\u7A97\u53E3\uFF09";

constexpr UINT kMsgEnvCreated = WM_APP + 0x301;
constexpr UINT kMsgControllerCreated = WM_APP + 0x302;
constexpr UINT kMsgComplete = WM_APP + 0x303;
constexpr UINT kMsgScriptResult = WM_APP + 0x304;
constexpr UINT kMsgCookiesReady = WM_APP + 0x305;
constexpr UINT kMsgMin = kMsgEnvCreated;
constexpr UINT kMsgMax = kMsgCookiesReady;

constexpr UINT_PTR kTimeoutTimerId = 0x5B01;
constexpr UINT_PTR kPollTimerId = 0x5B02;
constexpr UINT_PTR kPendingMediaTimerId = 0x5B03;
constexpr UINT_PTR kCookieTimerId = 0x5B04;
constexpr UINT kPollIntervalMs = 400;
constexpr UINT kPendingMediaFallbackMs = 800;
constexpr UINT kCookieFetchTimeoutMs = 450;
constexpr UINT kChallengeResumeTimeoutMs = 8000;
constexpr int kDefaultSniffTimeoutMs = 30000;
constexpr int kSilentSniffTimeoutCapMs = 18000;
constexpr int kMaxSniffTimeoutMs = 600000;
constexpr int kHttpBlockPollTicksThreshold = 10;
constexpr int kIframeFollowPollTicksThreshold = 5;
constexpr int kMaxIframeFollowDepth = 3;
constexpr size_t kMaxCookieHeaderLength = 4096;
constexpr int64_t kLargeMediaStreamMinBytes = 5LL * 1024 * 1024;

constexpr wchar_t kMediaScript[] =
    L"(function(){"
    L"var out=[];"
    L"function add(u){if(typeof u!=='string')return;u=u.trim();"
    L"if(/^https?:\\/\\//i.test(u)&&out.indexOf(u)<0)out.push(u);}"
    L"var videos=document.querySelectorAll('video');"
    L"for(var i=0;i<videos.length;i++){add(videos[i].currentSrc);"
    L"add(videos[i].src);"
    L"try{add(videos[i].getAttribute('src'));}catch(e){}"
    L"var sources=videos[i].querySelectorAll('source');"
    L"for(var j=0;j<sources.length;j++){add(sources[j].src);"
    L"add(sources[j].getAttribute('src'));}}"
    L"var tags=document.querySelectorAll('source');"
    L"for(var k=0;k<tags.length;k++){add(tags[k].src);add(tags[k].getAttribute('src'));}"
    L"var frames=document.querySelectorAll('iframe');var scored=[];"
    L"for(var f=0;f<frames.length;f++){try{var el=frames[f];var src=el.src||'';"
    L"var resolved='';if(src){try{resolved=new URL(src,location.href).href;}catch(e){resolved=src;}}"
    L"if(src){try{var parsed=new URL(src,location.href);"
    L"parsed.searchParams.forEach(function(v){add(v);});}catch(e){}}"
    L"if(!/^https?:\\/\\//i.test(resolved))continue;"
    L"var cls=(typeof el.className==='string')?el.className:'';"
    L"var meta=(resolved+' '+(el.id||'')+' '+cls).toLowerCase();"
    L"var hasKey=/(player|play|video|embed|jx|parse|m3u8|dplayer|artplayer)/i.test(meta);"
    L"var rect=el.getBoundingClientRect?el.getBoundingClientRect():{width:0,height:0};"
    L"var w=rect&&rect.width?rect.width:0;var h=rect&&rect.height?rect.height:0;"
    L"if(!hasKey&&(w<80||h<80))continue;"
    L"scored.push({u:resolved,s:(hasKey?1000000:0)+Math.min(w*h,900000)});"
    L"}catch(e){}}"
    L"scored.sort(function(a,b){return b.s-a.s;});"
    L"for(var si=0;si<scored.length;si++){add(scored[si].u);}"
    L"try{var media=document.querySelectorAll('video [data-src],a[data-src],div[data-url]');"
    L"for(var d=0;d<media.length;d++){add(media[d].getAttribute('data-src'));"
    L"add(media[d].getAttribute('data-url'));}}catch(e){}"
    L"try{var res=performance.getEntriesByType('resource')||[];"
    L"for(var r=0;r<res.length;r++){var n=res[r]&&res[r].name;"
    L"if(typeof n==='string'&&/[.](m3u8|mp4|webm|flv|mpd)([?#]|$)/i.test(n))add(n);}}catch(e){}"
    L"return out.slice(0,64);"
    L"})()";

constexpr wchar_t kPageCaptureScript[] =
    L"(function(){try{"
    L"var h=document.documentElement&&document.documentElement.outerHTML?"
    L"String(document.documentElement.outerHTML):'';"
    L"var t='';"
    L"try{t=(document.title||'')+'\\n'+((document.body&&typeof document.body.innerText==='string')?"
    L"document.body.innerText:((document.documentElement&&document.documentElement.textContent)||''));}"
    L"catch(e){t=(document.title||'');}"
    L"var r=String(document.readyState||'');"
    L"return [h.slice(0,1048576),t.slice(0,1048576),r];"
    L"}catch(e){return ['','',''];}})()";

constexpr wchar_t kPlayPromptScript[] =
    L"(function(){"
    L"var clicked=0;"
    L"try{var videos=document.querySelectorAll('video');"
    L"for(var v=0;v<videos.length;v++){try{if(videos[v].paused&&videos[v].play){"
    L"var p=videos[v].play();if(p&&typeof p.catch==='function')p.catch(function(){});"
    L"clicked++;}}catch(e){}}}catch(e){}"
    L"try{var nodes=document.querySelectorAll('button,[role=button],a,div,span');"
    L"var count=0;"
    L"for(var i=0;i<nodes.length&&count<4;i++){var el=nodes[i];"
    L"if(!el||el.offsetParent===null)continue;"
    L"var cls=(typeof el.className==='string')?el.className:'';"
    L"var id=el.id||'';var aria=(el.getAttribute&&el.getAttribute('aria-label'))||'';"
    L"var text=String(el.innerText||el.textContent||'').trim();"
    L"if(text.length>20)continue;"
    L"var marker=(cls+' '+id+' '+aria+' '+text).toLowerCase();"
    L"if(/(play[-_ ]?(btn|button|icon)|big[-_]?play|player[-_]?play|video[-_]?play)/.test(marker)"
    L"||text==='播放'||/^play$/i.test(text)){"
    L"try{el.click();clicked++;count++;}catch(e){}}}}catch(e){}"
    L"return clicked;})()";

constexpr wchar_t kChallengeScript[] =
    L"(function(){var t=(document.title||'');"
    L"var b=(document.body&&document.body.innerText)?"
    L"document.body.innerText.slice(0,4096):'';"
    L"var v=(document.querySelector('video')!=null)?'1':'0';"
    L"return v+'\\n'+t+'\\n'+b;})()";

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

std::wstring UrlHost(const std::wstring& url) {
  std::wstring host;
  if (!ParseHttpsHost(url, &host)) return {};
  return host;
}

bool SameOrigin(const std::wstring& left, const std::wstring& right) {
  const std::wstring a = UrlHost(left);
  const std::wstring b = UrlHost(right);
  return !a.empty() && a == b;
}

bool IsAdOrTrackerUrl(const std::wstring& uri);

bool ValidateFollowIframeUrl(const std::wstring& url,
                             const std::wstring& current_url) {
  if (!vela_webview_internal::ValidateWebViewUrl(url) || url == current_url ||
      IsAdOrTrackerUrl(url)) {
    return false;
  }
  const std::wstring lower = AsciiLower(url);
  static const wchar_t* const kStaticExt[] = {
      L".js",  L".css", L".png", L".jpg", L".jpeg", L".gif",
      L".webp", L".svg", L".ico", L".woff", L".woff2", L".ttf",
      L".json", L".xml",
  };
  const size_t scheme_end = lower.find(L"://");
  const size_t authority_start =
      scheme_end == std::wstring::npos ? 8 : scheme_end + 3;
  const size_t path_end = lower.find_first_of(L"?#", authority_start);
  const std::wstring path = path_end == std::wstring::npos
                                ? lower.substr(authority_start)
                                : lower.substr(authority_start,
                                               path_end - authority_start);
  for (const wchar_t* ext : kStaticExt) {
    const size_t len = wcslen(ext);
    if (path.size() >= len && path.compare(path.size() - len, len, ext) == 0) {
      return false;
    }
  }
  std::wstring host;
  if (!vela_webview_internal::ParseWebViewHost(url, &host) ||
      IsBlockedWebViewHost(host)) {
    return false;
  }
  return true;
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
      L"/ads/",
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

bool ShouldBlockStaticResource(COREWEBVIEW2_WEB_RESOURCE_CONTEXT context,
                               const std::wstring& uri) {
  if (ClassifyMediaUrl(uri, L"").has_value() || IsLikelyMediaSegmentPath(uri)) {
    return false;
  }
  if (context == COREWEBVIEW2_WEB_RESOURCE_CONTEXT_IMAGE ||
      context == COREWEBVIEW2_WEB_RESOURCE_CONTEXT_STYLESHEET ||
      context == COREWEBVIEW2_WEB_RESOURCE_CONTEXT_FONT) {
    return true;
  }
  if (context == COREWEBVIEW2_WEB_RESOURCE_CONTEXT_SCRIPT &&
      IsAdOrTrackerUrl(uri)) {
    return true;
  }
  return false;
}

bool ContainsChallengeMarker(const std::wstring& text) {
  static const wchar_t* const kMarkers[] = {
      L"just a moment",
      L"checking your browser",
      L"cf-chl",
      L"challenge-platform",
      L"g-recaptcha",
      L"h-captcha",
      L"verify you are human",
      L"human verification",
      L"attention required",
      L"\u4EBA\u673A\u9A8C\u8BC1",
      L"\u5B89\u5168\u9A8C\u8BC1",
      L"\u8BBF\u95EE\u9A8C\u8BC1",
      L"\u8BF7\u5B8C\u6210\u9A8C\u8BC1",
  };
  const std::wstring lower = AsciiLower(text);
  for (const wchar_t* marker : kMarkers) {
    if (lower.find(marker) != std::wstring::npos) return true;
  }
  return false;
}

bool ContainsHardBlockMarker(const std::wstring& text) {
  static const wchar_t* const kMarkers[] = {
      L"sorry, you have been blocked",
      L"you are unable to access",
      L"error 1020",
  };
  const std::wstring lower = AsciiLower(text);
  for (const wchar_t* marker : kMarkers) {
    if (lower.find(marker) != std::wstring::npos) return true;
  }
  return false;
}

bool ContainsVideoTag(const std::wstring& html) {
  return AsciiLower(html).find(L"<video") != std::wstring::npos;
}

bool ParseJsonStringAt(const std::wstring& text, size_t* cursor,
                       std::wstring* out) {
  size_t i = *cursor;
  if (i >= text.size() || text[i] != L'"') return false;
  ++i;
  std::wstring value;
  while (i < text.size()) {
    const wchar_t c = text[i++];
    if (c == L'"') {
      *cursor = i;
      *out = std::move(value);
      return true;
    }
    if (c != L'\\') {
      value.push_back(c);
      continue;
    }
    if (i >= text.size()) return false;
    const wchar_t escape = text[i++];
    switch (escape) {
      case L'"':
      case L'\\':
      case L'/':
        value.push_back(escape);
        break;
      case L'b':
        value.push_back(L'\b');
        break;
      case L'f':
        value.push_back(L'\f');
        break;
      case L'n':
        value.push_back(L'\n');
        break;
      case L'r':
        value.push_back(L'\r');
        break;
      case L't':
        value.push_back(L'\t');
        break;
      case L'u': {
        if (i + 4 > text.size()) return false;
        unsigned code = 0;
        for (int n = 0; n < 4; ++n) {
          const wchar_t h = text[i++];
          code <<= 4;
          if (h >= L'0' && h <= L'9') {
            code |= static_cast<unsigned>(h - L'0');
          } else if (h >= L'a' && h <= L'f') {
            code |= static_cast<unsigned>(h - L'a' + 10);
          } else if (h >= L'A' && h <= L'F') {
            code |= static_cast<unsigned>(h - L'A' + 10);
          } else {
            return false;
          }
        }
        value.push_back(static_cast<wchar_t>(code));
        break;
      }
      default:
        value.push_back(escape);
        break;
    }
  }
  return false;
}

void SkipJsonWhitespace(const std::wstring& text, size_t* cursor) {
  while (*cursor < text.size()) {
    const wchar_t c = text[(*cursor)];
    if (c != L' ' && c != L'\n' && c != L'\r' && c != L'\t') break;
    ++(*cursor);
  }
}

bool ParseJsonStringArray(const std::wstring& json,
                          std::vector<std::wstring>* out) {
  size_t i = 0;
  SkipJsonWhitespace(json, &i);
  if (i >= json.size() || json[i] != L'[') return false;
  ++i;
  while (i < json.size()) {
    SkipJsonWhitespace(json, &i);
    if (i < json.size() && json[i] == L']') return true;
    std::wstring value;
    if (!ParseJsonStringAt(json, &i, &value)) return false;
    out->push_back(std::move(value));
    SkipJsonWhitespace(json, &i);
    if (i < json.size() && json[i] == L',') {
      ++i;
      continue;
    }
    if (i < json.size() && json[i] == L']') return true;
    return false;
  }
  return false;
}

bool ParseJsonStringLiteral(const std::wstring& json, std::wstring* out) {
  size_t i = 0;
  SkipJsonWhitespace(json, &i);
  return ParseJsonStringAt(json, &i, out);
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

struct UiPost {
  std::mutex mutex;
  HWND hwnd = nullptr;
  bool alive = false;
};

struct PostedPayload {
  virtual ~PostedPayload() = default;
};

struct EnvPayload : PostedPayload {
  std::string session_id;
  HRESULT hr = E_FAIL;
  ComPtr<ICoreWebView2Environment> env;
};

struct ControllerPayload : PostedPayload {
  std::string session_id;
  HRESULT hr = E_FAIL;
  ComPtr<ICoreWebView2Controller> controller;
};

struct CompletePayload : PostedPayload {
  std::string session_id;
  flutter::EncodableMap result;
};

struct ScriptPayload : PostedPayload {
  std::string session_id;
  bool challenge = false;
  bool page_capture = false;
  bool play_prompt = false;
  HRESULT hr = E_FAIL;
  std::wstring json;
};

struct CookiesPayload : PostedPayload {
  std::string session_id;
  HRESULT hr = E_FAIL;
  std::wstring cookie_header;
};

void PostPayload(const std::shared_ptr<UiPost>& ui, UINT message,
                 PostedPayload* payload) {
  if (!ui) {
    delete payload;
    return;
  }
  std::lock_guard<std::mutex> lock(ui->mutex);
  if (!ui->alive || ui->hwnd == nullptr || !IsWindow(ui->hwnd)) {
    delete payload;
    return;
  }
  if (!PostMessageW(ui->hwnd, message, 0,
                    reinterpret_cast<LPARAM>(payload))) {
    delete payload;
  }
}

}  // namespace

struct WebViewSnifferHost::Impl {
  struct Session {
    Impl* host = nullptr;
    std::string id;
    HWND hwnd = nullptr;
    ComPtr<ICoreWebView2Controller> controller;
    ComPtr<ICoreWebView2> webview;
    ComPtr<ICoreWebView2_2> webview2;
    ComPtr<ICoreWebView2_4> webview4;
    bool waiting_environment = false;
    EventRegistrationToken token_requested{};
    EventRegistrationToken token_response{};
    EventRegistrationToken token_navigation{};
    EventRegistrationToken token_download{};
    bool has_token_requested = false;
    bool has_token_response = false;
    bool has_token_navigation = false;
    bool has_token_download = false;
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
        pending_result;
    std::wstring target_url;
    std::wstring referer;
    std::wstring user_agent;
    std::wstring effective_user_agent;
    std::wstring document_uri;
    std::wstring last_page_url;
    int document_status = 0;
    bool interactive_challenge_allowed = true;
    bool challenge_required_emitted = false;
    bool challenge_was_required = false;
    bool challenge_window_visible = false;
    bool blocked_static_resource = false;
    bool challenge_resume_attempted = false;
    bool page_has_video = false;
    std::wstring capture_stable_url;
    int capture_stable_ticks = 0;
    bool document_loaded = false;
    bool media_found = false;
    bool completing = false;
    bool media_script_in_flight = false;
    bool challenge_script_in_flight = false;
    bool page_script_in_flight = false;
    bool play_prompt_in_flight = false;
    bool play_prompt_attempted = false;
    bool capture_html = false;
    int iframe_follow_count = 0;
    std::set<std::wstring> visited_iframe_urls;
    bool poll_timer_active = false;
    bool timeout_timer_active = false;
    int full_timeout_ms = kDefaultSniffTimeoutMs;
    int poll_ticks = 0;
    int http_block_poll_ticks = 0;
    std::wstring fallback_iframe_url;
    bool pending_media_active = false;
    bool pending_media_timer_active = false;
    std::wstring pending_media_url;
    MediaMatch pending_media_match;
    std::wstring pending_media_referer;
    std::wstring pending_media_origin;
    std::wstring pending_media_user_agent;
    std::wstring pending_media_cookie;
    bool cookie_fetch_pending = false;
    bool cookie_timer_active = false;
    std::wstring found_media_url;
    MediaMatch found_media_match;
    std::wstring found_media_referer;
    std::wstring found_media_origin;
    std::wstring found_media_user_agent;
  };

  std::shared_ptr<UiPost> ui = std::make_shared<UiPost>();
  HWND dispatcher = nullptr;
  std::map<std::string, std::unique_ptr<Session>> sessions;
  ComPtr<ICoreWebView2Environment> shared_environment;
  std::wstring shared_user_data_dir;
  bool environment_creating = false;
  WebViewSnifferHost::EventCallback event_callback;
  bool shut_down = false;

  Impl() {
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

  ~Impl() { Shutdown(); }

  static void EnsureWindowClassRegistered() {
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

  static LRESULT CALLBACK DispatcherProc(HWND hwnd, UINT message,
                                         WPARAM wparam, LPARAM lparam) {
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
        default:
          break;
      }
    }
    return DefWindowProcW(hwnd, message, wparam, lparam);
  }

  static LRESULT CALLBACK SessionProc(HWND hwnd, UINT message, WPARAM wparam,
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
          if (wparam == kTimeoutTimerId) {
            session->host->OnTimeout(session);
            return 0;
          }
          if (wparam == kPollTimerId) {
            session->host->RunPageScripts(session);
            return 0;
          }
          if (wparam == kPendingMediaTimerId) {
            session->host->OnPendingMediaTimeout(session);
            return 0;
          }
          if (wparam == kCookieTimerId) {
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

  void Shutdown() {
    if (shut_down) return;
    shut_down = true;
    std::vector<std::string> ids;
    for (const auto& entry : sessions) ids.push_back(entry.first);
    for (const auto& id : ids) CleanupSession(id);
    HWND to_destroy = nullptr;
    {
      std::lock_guard<std::mutex> lock(ui->mutex);
      ui->alive = false;
      to_destroy = ui->hwnd;
      ui->hwnd = nullptr;
      if (to_destroy != nullptr) {
        MSG msg{};
        while (PeekMessageW(&msg, to_destroy, kMsgMin, kMsgMax,
                            PM_REMOVE)) {
          delete reinterpret_cast<PostedPayload*>(msg.lParam);
        }
      }
    }
    if (to_destroy != nullptr) DestroyWindow(to_destroy);
    dispatcher = nullptr;
    shared_environment.Reset();
    environment_creating = false;
    if (!shared_user_data_dir.empty()) {
      DeleteUserDataDirAsync(shared_user_data_dir);
      shared_user_data_dir.clear();
    }
  }

  void EmitEvent(const char* method, flutter::EncodableMap args) {
    if (event_callback) event_callback(method, std::move(args));
  }

  Session* FindSession(const std::string& id) const {
    const auto it = sessions.find(id);
    return it == sessions.end() ? nullptr : it->second.get();
  }

  void CancelPendingMedia(Session* session) {
    if (session == nullptr) return;
    if (session->pending_media_timer_active && session->hwnd != nullptr) {
      KillTimer(session->hwnd, kPendingMediaTimerId);
    }
    session->pending_media_timer_active = false;
    session->pending_media_active = false;
  }

  void KillTimers(Session* session) {
    if (session == nullptr || session->hwnd == nullptr) return;
    if (session->timeout_timer_active) {
      KillTimer(session->hwnd, kTimeoutTimerId);
      session->timeout_timer_active = false;
    }
    if (session->poll_timer_active) {
      KillTimer(session->hwnd, kPollTimerId);
      session->poll_timer_active = false;
    }
    if (session->cookie_timer_active) {
      KillTimer(session->hwnd, kCookieTimerId);
      session->cookie_timer_active = false;
    }
    CancelPendingMedia(session);
  }

  void RequestCompletion(Session* session, flutter::EncodableMap result) {
    if (session == nullptr || session->completing) return;
    session->completing = true;
    KillTimers(session);
    if (session->webview) session->webview->Stop();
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

  void EmitChallengeWindowClosedAndComplete(Session* session) {
    if (session == nullptr || session->completing) return;
    flutter::EncodableMap event;
    event[flutter::EncodableValue("sessionId")] =
        flutter::EncodableValue(session->id);
    EmitEvent("challengeWindowClosed", std::move(event));
    RequestCompletion(session, ErrorMap("challenge_window_closed"));
  }

  void OnChallengeWindowClosed(Session* session) {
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
        if (SetTimer(session->hwnd, kTimeoutTimerId, kChallengeResumeTimeoutMs,
                     nullptr) != 0) {
          session->timeout_timer_active = true;
        }
      }
      EnsurePollTimer(session);
      if (!session->target_url.empty() &&
          session->last_page_url != session->target_url) {
        session->webview->Navigate(session->target_url.c_str());
      }
      return;
    }
    EmitChallengeWindowClosedAndComplete(session);
  }

  void OnTimeout(Session* session) {
    if (session == nullptr || session->completing) return;
    if (session->challenge_resume_attempted) {
      EmitChallengeWindowClosedAndComplete(session);
      return;
    }
    flutter::EncodableMap error = ErrorMap("timeout");
    if (session->iframe_follow_count > 0) {
      error[flutter::EncodableValue("iframeDepth")] =
          flutter::EncodableValue(session->iframe_follow_count);
    }
    RequestCompletion(session, std::move(error));
  }

  void OnPendingMediaTimeout(Session* session) {
    if (session == nullptr || session->completing || session->media_found) {
      return;
    }
    if (session->pending_media_timer_active && session->hwnd != nullptr) {
      KillTimer(session->hwnd, kPendingMediaTimerId);
    }
    session->pending_media_timer_active = false;
    if (!session->pending_media_active) return;
    session->pending_media_active = false;
    OnMediaFound(
        session,
        session->pending_media_url,
        session->pending_media_match,
        session->pending_media_referer,
        session->pending_media_origin,
        session->pending_media_user_agent,
        session->pending_media_cookie);
  }

  static void ReadRequestMediaHeaders(
      ICoreWebView2WebResourceRequest* request,
      std::wstring* referer,
      std::wstring* origin,
      std::wstring* user_agent,
      std::wstring* cookie = nullptr) {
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

  bool CreateSessionWindow(Session* session) {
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

  void FailWaitingSessionsForEnvironment() {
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

  void StartSharedEnvironmentCreation(bool fail_waiting_on_error) {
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
    const std::filesystem::path shared_dir = base / L"webview_sniff_shared";
    std::error_code ec;
    std::filesystem::create_directories(shared_dir, ec);
    if (ec) {
      if (fail_waiting_on_error) FailWaitingSessionsForEnvironment();
      return;
    }
    environment_creating = true;
    shared_user_data_dir = shared_dir.wstring();
    const std::shared_ptr<UiPost> post = ui;
    auto handler = Microsoft::WRL::Callback<
        ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler>(
        [post](HRESULT result, ICoreWebView2Environment* env) -> HRESULT {
          auto* payload = new EnvPayload();
          payload->hr = result;
          if (SUCCEEDED(result) && env != nullptr) payload->env = env;
          PostPayload(post, kMsgEnvCreated, payload);
          return S_OK;
        });
    const HRESULT hr = CreateCoreWebView2EnvironmentWithOptions(
        nullptr, shared_user_data_dir.c_str(), nullptr, handler.Get());
    if (FAILED(hr)) {
      environment_creating = false;
      if (fail_waiting_on_error) FailWaitingSessionsForEnvironment();
    }
  }

  void Prewarm() {
    if (shut_down || !ui->alive) return;
    if (shared_environment || environment_creating) return;
    PlanBLog(L"webview sniffer prewarm start");
    StartSharedEnvironmentCreation(/*fail_waiting_on_error=*/false);
  }

  void CreateEnvironment(Session* session) {
    if (session == nullptr || session->completing) return;
    if (shared_environment) {
      StartController(session);
      return;
    }
    session->waiting_environment = true;
    if (environment_creating) return;
    StartSharedEnvironmentCreation(/*fail_waiting_on_error=*/true);
  }

  void OnEnvCreated(std::unique_ptr<EnvPayload> payload) {
    if (shut_down) return;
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

  void StartController(Session* session) {
    if (session == nullptr || session->completing) return;
    if (!shared_environment) {
      RequestCompletion(session, ErrorMap("environment_failed"));
      return;
    }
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
    const HRESULT hr = shared_environment->CreateCoreWebView2Controller(
        session->hwnd, handler.Get());
    if (FAILED(hr)) {
      RequestCompletion(session, ErrorMap("controller_failed"));
    }
  }

  void ApplySettings(Session* session) {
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
      if (!session->user_agent.empty()) {
        settings2->put_UserAgent(session->user_agent.c_str());
      }
      LPWSTR ua = nullptr;
      if (SUCCEEDED(settings2->get_UserAgent(&ua)) && ua != nullptr) {
        session->effective_user_agent = ua;
        CoTaskMemFree(ua);
      }
    }
  }

  void OnControllerCreated(std::unique_ptr<ControllerPayload> payload) {
    Session* session = FindSession(payload->session_id);
    if (session == nullptr || session->completing) {
      if (payload->controller) payload->controller->Close();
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
        [this, session_id](ICoreWebView2* sender,
                           ICoreWebView2WebResourceRequestedEventArgs* args)
            -> HRESULT {
          OnWebResourceRequested(session_id, sender, args);
          return S_OK;
        });
    if (SUCCEEDED(session->webview->add_WebResourceRequested(
            requested_handler.Get(), &session->token_requested))) {
      session->has_token_requested = true;
    }
    session->webview->AddWebResourceRequestedFilter(
        L"*", COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL);

    auto navigation_handler = Microsoft::WRL::Callback<
        ICoreWebView2NavigationCompletedEventHandler>(
        [this, session_id](
            ICoreWebView2* sender,
            ICoreWebView2NavigationCompletedEventArgs* args) -> HRESULT {
          OnNavigationCompleted(session_id, sender, args);
          return S_OK;
        });
    if (SUCCEEDED(session->webview->add_NavigationCompleted(
            navigation_handler.Get(), &session->token_navigation))) {
      session->has_token_navigation = true;
    }

    if (session->webview2) {
      auto response_handler = Microsoft::WRL::Callback<
          ICoreWebView2WebResourceResponseReceivedEventHandler>(
          [this, session_id](
              ICoreWebView2* sender,
              ICoreWebView2WebResourceResponseReceivedEventArgs* args)
              -> HRESULT {
            OnWebResourceResponseReceived(session_id, sender, args);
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
    session->webview->Navigate(session->target_url.c_str());
  }

  void OnDownloadStarting(const std::string& session_id,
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
    std::wstring mime;
    LPWSTR raw_mime = nullptr;
    if (SUCCEEDED(op->get_MimeType(&raw_mime)) && raw_mime != nullptr) {
      mime = raw_mime;
      CoTaskMemFree(raw_mime);
    }
    INT64 total_bytes = 0;
    op->get_TotalBytesToReceive(&total_bytes);
    if (!vela_webview_internal::ValidateWebViewUrl(uri)) return;
    std::optional<MediaMatch> match = ClassifyMediaUrl(uri, mime);
    if (!match || !IsSupportedMediaMatch(*match)) {
      const std::wstring lower_mime = AsciiLower(mime);
      const bool is_video_mime = lower_mime.rfind(L"video/", 0) == 0;
      const bool is_large_stream =
          total_bytes >= kLargeMediaStreamMinBytes &&
          !IsStaticOrScriptPath(uri) && !IsAdOrTrackerUrl(uri);
      if (is_video_mime || is_large_stream) {
        match = MediaMatch{L"mp4"};
      }
    }
    if (match && IsSupportedMediaMatch(*match)) {
      OnMediaFound(session, uri, *match);
    }
  }

  void EnsurePollTimer(Session* session) {
    if (session == nullptr || session->hwnd == nullptr ||
        session->poll_timer_active) {
      return;
    }
    if (SetTimer(session->hwnd, kPollTimerId, kPollIntervalMs, nullptr) != 0) {
      session->poll_timer_active = true;
    }
  }

  void ResizeWebView(Session* session) {
    if (session == nullptr || !session->controller ||
        session->hwnd == nullptr) {
      return;
    }
    RECT bounds{};
    if (GetClientRect(session->hwnd, &bounds)) {
      session->controller->put_Bounds(bounds);
    }
  }

  void OnWebResourceRequested(
      const std::string& session_id, ICoreWebView2* /*sender*/,
      ICoreWebView2WebResourceRequestedEventArgs* args) {
    Session* session = FindSession(session_id);
    if (session == nullptr || session->completing || session->media_found) {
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

    if (!session->capture_html && !session->challenge_window_visible &&
        shared_environment && ShouldBlockStaticResource(context, uri)) {
      ComPtr<ICoreWebView2WebResourceResponse> empty_response;
      if (SUCCEEDED(shared_environment->CreateWebResourceResponse(
              nullptr, 204, L"No Content", L"", &empty_response)) &&
          empty_response) {
        session->blocked_static_resource = true;
        args->put_Response(empty_response.Get());
        return;
      }
    }

    if (context == COREWEBVIEW2_WEB_RESOURCE_CONTEXT_DOCUMENT) {
      const bool had_document = !session->document_uri.empty();
      const bool is_main_or_followed =
          !had_document || uri == session->document_uri ||
          uri == session->target_url ||
          session->visited_iframe_urls.count(uri) > 0;
      if (is_main_or_followed) {
        if (session->document_uri != uri) {
          session->document_uri = uri;
          session->last_page_url = uri;
          session->document_status = 0;
          session->document_loaded = false;
          session->challenge_required_emitted = false;
          session->page_has_video = false;
          session->capture_stable_url.clear();
          session->capture_stable_ticks = 0;
          session->poll_ticks = 0;
          session->http_block_poll_ticks = 0;
          session->play_prompt_attempted = false;
        }
      }
      EnsurePollTimer(session);
    }

    if (context == COREWEBVIEW2_WEB_RESOURCE_CONTEXT_DOCUMENT) {
      if (!session->referer.empty()) {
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

    if (!session->capture_html) {
      const auto pending_match = ClassifyMediaUrl(uri, L"");
      if (pending_match && IsSupportedMediaMatch(*pending_match) &&
          session->hwnd != nullptr) {
        std::wstring pending_referer;
        std::wstring pending_origin;
        std::wstring pending_user_agent;
        std::wstring pending_cookie;
        ReadRequestMediaHeaders(
            request.Get(),
            &pending_referer,
            &pending_origin,
            &pending_user_agent,
            &pending_cookie);
        session->pending_media_active = true;
        session->pending_media_url = uri;
        session->pending_media_match = *pending_match;
        session->pending_media_referer = pending_referer;
        session->pending_media_origin = pending_origin;
        session->pending_media_user_agent = pending_user_agent;
        session->pending_media_cookie = pending_cookie;
        if (session->pending_media_timer_active) {
          KillTimer(session->hwnd, kPendingMediaTimerId);
        }
        if (SetTimer(session->hwnd, kPendingMediaTimerId,
                     kPendingMediaFallbackMs, nullptr) != 0) {
          session->pending_media_timer_active = true;
        } else {
          session->pending_media_timer_active = false;
        }
      }
    }
  }

  void OnWebResourceResponseReceived(
      const std::string& session_id, ICoreWebView2* sender,
      ICoreWebView2WebResourceResponseReceivedEventArgs* args) {
    (void)sender;
    Session* session = FindSession(session_id);
    if (session == nullptr || session->completing || session->media_found) {
      return;
    }
    ComPtr<ICoreWebView2WebResourceRequest> request;
    if (FAILED(args->get_Request(&request)) || !request) return;
    LPWSTR raw_uri = nullptr;
    if (FAILED(request->get_Uri(&raw_uri)) || raw_uri == nullptr) return;
    std::wstring uri(raw_uri);
    CoTaskMemFree(raw_uri);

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

    if (session->document_uri == uri || session->last_page_url == uri) {
      session->document_status = status;
      if (status == 403 || status == 503) {
        EnsurePollTimer(session);
      } else {
        session->http_block_poll_ticks = 0;
      }
    }
    if (session->pending_media_active &&
        session->pending_media_url == uri) {
      CancelPendingMedia(session);
    }
    if (session->capture_html) return;
    if (status < 200 || status >= 400) return;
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
    std::wstring request_referer;
    std::wstring request_origin;
    std::wstring request_user_agent;
    std::wstring request_cookie;
    ReadRequestMediaHeaders(
        request.Get(),
        &request_referer,
        &request_origin,
        &request_user_agent,
        &request_cookie);
    OnMediaFound(
        session,
        uri,
        *match,
        request_referer,
        request_origin,
        request_user_agent,
        request_cookie);
  }

  void OnNavigationCompleted(
      const std::string& session_id, ICoreWebView2* sender,
      ICoreWebView2NavigationCompletedEventArgs* args) {
    (void)sender;
    Session* session = FindSession(session_id);
    if (session == nullptr || session->completing || session->media_found) {
      return;
    }
    if (session->document_uri.empty()) return;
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
        OnPendingMediaTimeout(session);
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
    session->document_loaded = true;
    if (session->capture_html) {
      session->poll_ticks = 0;
      session->play_prompt_attempted = false;
      session->capture_stable_url.clear();
      session->capture_stable_ticks = 0;
    }
    EnsurePollTimer(session);
    RunPageScripts(session);
  }

  void RunPageScripts(Session* session) {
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
      RunPageCaptureScript(session);
      return;
    }
    session->poll_ticks += 1;
    if (session->iframe_follow_count < kMaxIframeFollowDepth &&
        !session->fallback_iframe_url.empty() &&
        session->poll_ticks >= kIframeFollowPollTicksThreshold) {
      const std::wstring url = session->fallback_iframe_url;
      session->fallback_iframe_url.clear();
      if (session->visited_iframe_urls.count(url) == 0) {
        session->visited_iframe_urls.insert(url);
        session->iframe_follow_count += 1;
        session->document_loaded = false;
        session->poll_ticks = 0;
        session->http_block_poll_ticks = 0;
        session->play_prompt_attempted = false;
        PlanBLog(L"webview sniffer follow iframe session=%s depth=%d",
                 Utf8ToWide(session->id).c_str(),
                 session->iframe_follow_count);
        CancelPendingMedia(session);
        session->webview->Navigate(url.c_str());
        return;
      }
    }
    RunMediaScript(session);
    if (!session->play_prompt_attempted && session->poll_ticks >= 4 &&
        !session->play_prompt_in_flight) {
      RunPlayPromptScript(session);
    }
    RunChallengeScript(session);
  }

  void RunPlayPromptScript(Session* session) {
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
        [post, session_id](HRESULT error, LPCWSTR result) -> HRESULT {
          auto* payload = new ScriptPayload();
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

  void RunPageCaptureScript(Session* session) {
    if (session->page_script_in_flight) return;
    session->page_script_in_flight = true;
    const std::shared_ptr<UiPost> post = ui;
    const std::string session_id = session->id;
    auto handler = Microsoft::WRL::Callback<
        ICoreWebView2ExecuteScriptCompletedHandler>(
        [post, session_id](HRESULT error, LPCWSTR result) -> HRESULT {
          auto* payload = new ScriptPayload();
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

  void RunMediaScript(Session* session) {
    if (session->media_script_in_flight) return;
    session->media_script_in_flight = true;
    const std::shared_ptr<UiPost> post = ui;
    const std::string session_id = session->id;
    auto handler = Microsoft::WRL::Callback<
        ICoreWebView2ExecuteScriptCompletedHandler>(
        [post, session_id](HRESULT error, LPCWSTR result) -> HRESULT {
          auto* payload = new ScriptPayload();
          payload->session_id = session_id;
          payload->challenge = false;
          payload->hr = error;
          if (SUCCEEDED(error) && result != nullptr) {
            payload->json = result;
          }
          PostPayload(post, kMsgScriptResult, payload);
          return S_OK;
        });
    const HRESULT hr =
        session->webview->ExecuteScript(kMediaScript, handler.Get());
    if (FAILED(hr)) session->media_script_in_flight = false;
  }

  void RunChallengeScript(Session* session) {
    if (session->challenge_script_in_flight) return;
    session->challenge_script_in_flight = true;
    const std::shared_ptr<UiPost> post = ui;
    const std::string session_id = session->id;
    auto handler = Microsoft::WRL::Callback<
        ICoreWebView2ExecuteScriptCompletedHandler>(
        [post, session_id](HRESULT error, LPCWSTR result) -> HRESULT {
          auto* payload = new ScriptPayload();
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

  void OnScriptResult(std::unique_ptr<ScriptPayload> payload) {
    Session* session = FindSession(payload->session_id);
    if (session == nullptr) return;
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
      std::wstring final_url =
          !session->last_page_url.empty() ? session->last_page_url
                                          : session->target_url;
      if (session->challenge_was_required) {
        if (session->capture_stable_url != final_url) {
          session->capture_stable_url = final_url;
          session->capture_stable_ticks = 1;
          return;
        }
        session->capture_stable_ticks += 1;
        if (session->capture_stable_ticks < 2) return;
      }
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
          flutter::EncodableValue(200);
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
        session->page_has_video = has_video;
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
    session->media_script_in_flight = false;
    if (session->completing || session->media_found || FAILED(payload->hr)) {
      return;
    }
    std::vector<std::wstring> urls;
    if (!ParseJsonStringArray(payload->json, &urls)) return;
    for (const auto& url : urls) {
      const auto match = ClassifyMediaUrl(url, L"");
      if (match) {
        OnMediaFound(session, url, *match);
        return;
      }
    }
    if (session->iframe_follow_count < kMaxIframeFollowDepth &&
        session->fallback_iframe_url.empty()) {
      const std::wstring current =
          !session->document_uri.empty() ? session->document_uri
                                         : session->target_url;
      for (const auto& url : urls) {
        if (session->visited_iframe_urls.count(url) == 0 &&
            ValidateFollowIframeUrl(url, current)) {
          session->fallback_iframe_url = url;
          break;
        }
      }
    }
  }

  void MaybeEmitChallenge(Session* session) {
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
        flutter::EncodableValue(session->id);
    event[flutter::EncodableValue("url")] =
        flutter::EncodableValue(WideToUtf8(url));
    PlanBLog(L"webview sniffer challenge session=%s",
             Utf8ToWide(session->id).c_str());
    EmitEvent("challengeRequired", std::move(event));
  }

  void OnMediaFound(Session* session, const std::wstring& url,
                    const MediaMatch& match,
                    const std::wstring& request_referer = L"",
                    const std::wstring& request_origin = L"",
                    const std::wstring& request_user_agent = L"",
                    const std::wstring& request_cookie = L"") {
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
    if (cookie.empty() && session->webview2) {
      ComPtr<ICoreWebView2CookieManager> cookie_manager;
      if (SUCCEEDED(session->webview2->get_CookieManager(&cookie_manager)) &&
          cookie_manager) {
        session->cookie_fetch_pending = true;
        if (session->hwnd != nullptr &&
            SetTimer(session->hwnd, kCookieTimerId, kCookieFetchTimeoutMs,
                     nullptr) != 0) {
          session->cookie_timer_active = true;
        }
        const std::shared_ptr<UiPost> post = ui;
        const std::string session_id = session->id;
        auto handler = Microsoft::WRL::Callback<
            ICoreWebView2GetCookiesCompletedHandler>(
            [post, session_id](HRESULT hr,
                               ICoreWebView2CookieList* list) -> HRESULT {
              auto* payload = new CookiesPayload();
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
          KillTimer(session->hwnd, kCookieTimerId);
          session->cookie_timer_active = false;
        }
      }
    }
    FinishMediaFound(session, cookie);
  }

  void OnCookiesReady(std::unique_ptr<CookiesPayload> payload) {
    Session* session = FindSession(payload->session_id);
    if (session == nullptr || session->completing ||
        !session->cookie_fetch_pending) {
      return;
    }
    session->cookie_fetch_pending = false;
    if (session->cookie_timer_active && session->hwnd != nullptr) {
      KillTimer(session->hwnd, kCookieTimerId);
      session->cookie_timer_active = false;
    }
    const std::wstring cookie =
        (SUCCEEDED(payload->hr) && IsSafeCookieValue(payload->cookie_header))
            ? payload->cookie_header
            : L"";
    FinishMediaFound(session, cookie);
  }

  void OnCookieFetchTimeout(Session* session) {
    if (session == nullptr || session->completing ||
        !session->cookie_fetch_pending) {
      return;
    }
    session->cookie_fetch_pending = false;
    if (session->cookie_timer_active && session->hwnd != nullptr) {
      KillTimer(session->hwnd, kCookieTimerId);
      session->cookie_timer_active = false;
    }
    FinishMediaFound(session, L"");
  }

  void FinishMediaFound(Session* session, const std::wstring& cookie) {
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
    PlanBLog(L"webview sniffer media session=%s kind=%s",
             Utf8ToWide(session->id).c_str(),
             session->found_media_match.kind);
    RequestCompletion(session, std::move(result));
  }

  void OnComplete(std::unique_ptr<CompletePayload> payload) {
    Session* session = FindSession(payload->session_id);
    if (session != nullptr) {
      if (session->pending_result) {
        auto result = std::move(session->pending_result);
        result->Success(
            flutter::EncodableValue(std::move(payload->result)));
      }
    }
    CleanupSession(payload->session_id);
  }

  void CleanupSession(const std::string& id) {
    const auto it = sessions.find(id);
    if (it == sessions.end()) return;
    std::unique_ptr<Session> session = std::move(it->second);
    sessions.erase(it);
    Session* raw = session.get();
    KillTimers(raw);
    if (raw->pending_result) {
      auto pending = std::move(raw->pending_result);
      pending->Success(flutter::EncodableValue(ErrorMap("cancelled")));
    }
    if (raw->webview) {
      if (raw->has_token_requested) {
        raw->webview->remove_WebResourceRequested(raw->token_requested);
        raw->has_token_requested = false;
      }
      if (raw->has_token_navigation) {
        raw->webview->remove_NavigationCompleted(raw->token_navigation);
        raw->has_token_navigation = false;
      }
    }
    if (raw->webview2 && raw->has_token_response) {
      raw->webview2->remove_WebResourceResponseReceived(raw->token_response);
      raw->has_token_response = false;
    }
    if (raw->webview4 && raw->has_token_download) {
      raw->webview4->remove_DownloadStarting(raw->token_download);
      raw->has_token_download = false;
    }
    if (raw->controller) {
      raw->controller->Close();
    }
    raw->controller.Reset();
    raw->webview.Reset();
    raw->webview2.Reset();
    raw->webview4.Reset();
    if (raw->hwnd != nullptr) {
      SetWindowLongPtrW(raw->hwnd, GWLP_USERDATA, 0);
      DestroyWindow(raw->hwnd);
      raw->hwnd = nullptr;
    }
  }

  void Sniff(const flutter::EncodableMap& args,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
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

    CleanupSession(session_id);

    std::wstring referer;
    std::wstring user_agent;
    ReadHeadersArg(args, &referer, &user_agent);
    int timeout_ms = ReadIntArg(args, "timeoutMs", kDefaultSniffTimeoutMs);
    if (timeout_ms <= 0) timeout_ms = kDefaultSniffTimeoutMs;
    if (timeout_ms < 10) timeout_ms = 10;
    if (timeout_ms > kMaxSniffTimeoutMs) timeout_ms = kMaxSniffTimeoutMs;
    const int initial_timeout_ms =
        std::min<int>(timeout_ms, kSilentSniffTimeoutCapMs);

    const std::filesystem::path base = ResolveVelaDataDir();
    if (base.empty()) {
      result->Success(flutter::EncodableValue(ErrorMap("environment_failed")));
      return;
    }

    auto session = std::make_unique<Session>();
    session->host = this;
    session->id = session_id;
    session->target_url = url_utf8;
    session->visited_iframe_urls.insert(url_utf8);
    session->referer = referer;
    session->user_agent = user_agent;
    session->full_timeout_ms = timeout_ms;
    session->capture_html = ReadBoolArg(args, "captureHtml", false);
    session->interactive_challenge_allowed =
        ReadBoolArg(args, "interactiveChallengeAllowed", true);
    if (!CreateSessionWindow(session.get())) {
      result->Success(flutter::EncodableValue(ErrorMap("environment_failed")));
      return;
    }
    Session* raw = session.get();
    raw->pending_result = std::move(result);
    sessions[session_id] = std::move(session);
    if (raw->hwnd != nullptr) {
      if (SetTimer(raw->hwnd, kTimeoutTimerId,
                   static_cast<UINT>(initial_timeout_ms), nullptr) != 0) {
        raw->timeout_timer_active = true;
      }
    }
    CreateEnvironment(raw);
  }

  bool ShowChallenge(const flutter::EncodableMap& args) {
    const std::string session_id = ReadStringArg(args, "sessionId");
    Session* session = FindSession(session_id);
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
    if (!session->capture_html && session->blocked_static_resource) {
      session->blocked_static_resource = false;
      if (session->webview) session->webview->Reload();
    }
    if (SetTimer(session->hwnd, kTimeoutTimerId,
                 static_cast<UINT>(session->full_timeout_ms), nullptr) != 0) {
      session->timeout_timer_active = true;
    }
    return true;
  }

  bool HideChallenge(const flutter::EncodableMap& args) {
    const std::string session_id = ReadStringArg(args, "sessionId");
    Session* session = FindSession(session_id);
    if (session == nullptr) return false;
    if (session->hwnd != nullptr) ShowWindow(session->hwnd, SW_HIDE);
    session->challenge_window_visible = false;
    return true;
  }

  bool Cancel(const flutter::EncodableMap& args) {
    const std::string session_id = ReadStringArg(args, "sessionId");
    Session* session = FindSession(session_id);
    if (session == nullptr) return true;
    if (!session->completing) {
      RequestCompletion(session, ErrorMap("cancelled"));
    }
    return true;
  }
};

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
    result->Success(
        flutter::EncodableValue(ErrorMap("platform_error")));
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
