#ifndef VELA_WEBVIEW_MEDIA_URL_CLASSIFIER_H_
#define VELA_WEBVIEW_MEDIA_URL_CLASSIFIER_H_

#include <cwchar>
#include <optional>
#include <string>
#include <vector>

namespace vela_webview_internal {

struct MediaMatch {
  const wchar_t* kind = L"";
};

inline std::wstring AsciiLower(std::wstring value) {
  for (wchar_t& c : value) {
    if (c >= L'A' && c <= L'Z') c = static_cast<wchar_t>(c - L'A' + L'a');
  }
  return value;
}

inline bool IsControlOrSpace(wchar_t c) {
  return c <= 0x20 || c == 0x7f;
}

inline bool EndsWithToken(const std::wstring& value, const wchar_t* suffix) {
  const size_t len = std::wcslen(suffix);
  return value.size() >= len &&
         value.compare(value.size() - len, len, suffix) == 0;
}

inline bool ParseHexHextet(const std::wstring& text, unsigned* value) {
  if (text.empty() || text.size() > 4) return false;
  unsigned parsed = 0;
  for (wchar_t c : text) {
    parsed <<= 4;
    if (c >= L'0' && c <= L'9') {
      parsed |= static_cast<unsigned>(c - L'0');
    } else if (c >= L'a' && c <= L'f') {
      parsed |= static_cast<unsigned>(c - L'a' + 10);
    } else if (c >= L'A' && c <= L'F') {
      parsed |= static_cast<unsigned>(c - L'A' + 10);
    } else {
      return false;
    }
  }
  *value = parsed;
  return true;
}

inline bool ParseIpv6Groups(const std::wstring& raw_host,
                            std::vector<unsigned>* groups) {
  std::wstring host = AsciiLower(raw_host);
  if (host.size() >= 2 && host.front() == L'[' && host.back() == L']') {
    host = host.substr(1, host.size() - 2);
  }
  if (host.empty() || host.size() > 45 ||
      host.find(L'%') != std::wstring::npos ||
      host.find(L'.') != std::wstring::npos) {
    return false;
  }
  const size_t double_colon = host.find(L"::");
  if (double_colon != std::wstring::npos &&
      host.find(L"::", double_colon + 2) != std::wstring::npos) {
    return false;
  }
  auto parse_side = [](const std::wstring& side,
                       std::vector<unsigned>* out) -> bool {
    if (side.empty()) return true;
    size_t start = 0;
    while (start <= side.size()) {
      const size_t colon = side.find(L':', start);
      const std::wstring part =
          colon == std::wstring::npos ? side.substr(start)
                                      : side.substr(start, colon - start);
      unsigned value = 0;
      if (!ParseHexHextet(part, &value)) return false;
      out->push_back(value);
      if (colon == std::wstring::npos) break;
      start = colon + 1;
      if (start == side.size()) return false;
    }
    return true;
  };
  std::vector<unsigned> left;
  std::vector<unsigned> right;
  if (double_colon == std::wstring::npos) {
    if (!parse_side(host, &left) || left.size() != 8) return false;
    *groups = std::move(left);
    return true;
  }
  const std::wstring left_text = host.substr(0, double_colon);
  const std::wstring right_text = host.substr(double_colon + 2);
  if (!parse_side(left_text, &left) || !parse_side(right_text, &right)) {
    return false;
  }
  if (left.size() + right.size() >= 8) return false;
  groups->clear();
  groups->insert(groups->end(), left.begin(), left.end());
  groups->insert(groups->end(), 8 - left.size() - right.size(), 0u);
  groups->insert(groups->end(), right.begin(), right.end());
  return groups->size() == 8;
}

inline bool IsBlockedWebViewHost(const std::wstring& raw_host) {
  if (raw_host.empty()) return true;
  std::wstring host = AsciiLower(raw_host);
  if (host.find(L'%') != std::wstring::npos ||
      host.find(L'@') != std::wstring::npos) {
    return true;
  }
  if (host.front() == L'[') {
    std::vector<unsigned> groups;
    if (!ParseIpv6Groups(host, &groups)) return true;
    bool all_zero = true;
    for (const unsigned group : groups) {
      if (group != 0) all_zero = false;
    }
    if (all_zero) return true;
    bool loopback_prefix = groups[7] == 1;
    for (size_t i = 0; i < 7; ++i) {
      if (groups[i] != 0) loopback_prefix = false;
    }
    if (loopback_prefix) return true;
    if ((groups[0] & 0xfe00u) == 0xfc00u) return true;
    if ((groups[0] & 0xffc0u) == 0xfe80u) return true;
    if ((groups[0] & 0xff00u) == 0xff00u) return true;
    return false;
  }
  if (host.find(L':') != std::wstring::npos) return true;
  while (!host.empty() && host.back() == L'.') host.pop_back();
  if (host == L"localhost" || EndsWithToken(host, L".localhost") ||
      EndsWithToken(host, L".local") || EndsWithToken(host, L".internal")) {
    return true;
  }
  if (host.rfind(L"127.", 0) == 0 || host.rfind(L"10.", 0) == 0 ||
      host.rfind(L"192.168.", 0) == 0 || host.rfind(L"169.254.", 0) == 0 ||
      host.rfind(L"0.", 0) == 0) {
    return true;
  }
  if (host.rfind(L"172.", 0) == 0) {
    const size_t dot2 = host.find(L'.', 4);
    if (dot2 != std::wstring::npos) {
      int second = 0;
      for (size_t i = 4; i < dot2; ++i) {
        if (host[i] < L'0' || host[i] > L'9') {
          second = -1;
          break;
        }
        second = second * 10 + static_cast<int>(host[i] - L'0');
      }
      if (second >= 16 && second <= 31) return true;
    }
  }
  return false;
}

inline bool ParseWebViewHost(const std::wstring& url, std::wstring* host_out) {
  if (url.size() < 8 || url.size() > 4096) return false;
  size_t scheme_len = 0;
  if (AsciiLower(url.substr(0, 8)) == L"https://") {
    scheme_len = 8;
  } else if (url.size() >= 7 && AsciiLower(url.substr(0, 7)) == L"http://") {
    scheme_len = 7;
  } else {
    return false;
  }
  for (wchar_t c : url) {
    if (IsControlOrSpace(c) || c == L'<' || c == L'>' || c == L'"' ||
        c == L'\\') {
      return false;
    }
  }
  const size_t host_end = url.find_first_of(L"/?#", scheme_len);
  const std::wstring authority =
      url.substr(scheme_len, host_end == std::wstring::npos
                                 ? std::wstring::npos
                                 : host_end - scheme_len);
  if (authority.empty() || authority.find(L'@') != std::wstring::npos) {
    return false;
  }
  std::wstring host;
  if (authority.front() == L'[') {
    const size_t close = authority.find(L']');
    if (close == std::wstring::npos || close <= 1) return false;
    host = authority.substr(0, close + 1);
    if (close + 1 < authority.size()) {
      if (authority[close + 1] != L':') return false;
      const std::wstring port = authority.substr(close + 2);
      if (port.empty()) return false;
      for (wchar_t c : port) {
        if (c < L'0' || c > L'9') return false;
      }
    }
  } else {
    const size_t colon = authority.find(L':');
    if (colon != std::wstring::npos) {
      const std::wstring port = authority.substr(colon + 1);
      if (port.empty()) return false;
      for (wchar_t c : port) {
        if (c < L'0' || c > L'9') return false;
      }
      host = authority.substr(0, colon);
    } else {
      host = authority;
    }
    if (host.empty() || host.find(L':') != std::wstring::npos) return false;
  }
  *host_out = AsciiLower(host);
  return true;
}

inline bool SameOrigin(const std::wstring& left, const std::wstring& right) {
  auto origin = [](const std::wstring& url) -> std::wstring {
    std::wstring host;
    if (!ParseWebViewHost(url, &host)) return {};
    const auto scheme = AsciiLower(url.substr(0, url.find(L':')));
    const auto end = scheme.size() + 3 + host.size();
    long port = scheme == L"https" ? 443 : 80;
    if (end < url.size() && url[end] == L':') {
      port = std::wcstol(url.c_str() + end + 1, nullptr, 10);
      if (port <= 0 || port > 65535) return {};
    }
    return scheme + L"://" + host + L":" + std::to_wstring(port);
  };
  const auto a = origin(left);
  return !a.empty() && a == origin(right);
}

inline bool ValidateWebViewUrl(const std::wstring& url) {
  std::wstring host;
  if (!ParseWebViewHost(url, &host)) return false;
  return !IsBlockedWebViewHost(host);
}

inline bool ParseHttpsHost(const std::wstring& url, std::wstring* host_out) {
  return ParseWebViewHost(url, host_out);
}

inline bool ValidateHttpsUrl(const std::wstring& url) {
  return ValidateWebViewUrl(url);
}

inline bool IsUnsupportedMedia(const std::wstring& url, const std::wstring& mime) {
  const auto path = AsciiLower(url.substr(0, url.find_first_of(L"?#")));
  auto type = AsciiLower(mime.substr(0, mime.find(L';')));
  const auto first = type.find_first_not_of(L" 	");
  if (first != std::wstring::npos) {
    type = type.substr(first, type.find_last_not_of(L" 	") - first + 1);
  }
  if (type == L"application/dash+xml" || type == L"video/mp2t" ||
      type == L"application/json" || type == L"text/html") return true;
  for (const auto* ext : {L".ts", L".mts", L".m4s", L".mpd", L".key",
                          L".aac", L".vtt", L".cmfv", L".cmfa"}) {
    const auto n = std::wcslen(ext);
    if (path.size() >= n && path.compare(path.size() - n, n, ext) == 0) return true;
  }
  return false;
}

inline std::optional<MediaMatch> ClassifyMediaUrl(
    const std::wstring& raw_url, const std::wstring& content_type) {
  if (!ValidateWebViewUrl(raw_url) || IsUnsupportedMedia(raw_url, content_type)) return std::nullopt;
  std::wstring type = AsciiLower(content_type);
  const size_t semi = type.find(L';');
  if (semi != std::wstring::npos) type = type.substr(0, semi);
  while (!type.empty() && (type.front() == L' ' || type.front() == L'\t')) {
    type.erase(type.begin());
  }
  while (!type.empty() && (type.back() == L' ' || type.back() == L'\t')) {
    type.pop_back();
  }
  if (type == L"text/html" || type == L"application/xhtml+xml") {
    return std::nullopt;
  }
  const std::wstring lower = AsciiLower(raw_url);
  if (lower.find(L"blob:") != std::wstring::npos) return std::nullopt;
  const size_t scheme_end = lower.find(L"://");
  if (scheme_end == std::wstring::npos) return std::nullopt;
  const size_t authority_start = scheme_end + 3;
  const size_t authority_end =
      lower.find_first_of(L"/?#", authority_start);
  const std::wstring authority =
      authority_end == std::wstring::npos
          ? lower.substr(authority_start)
          : lower.substr(authority_start, authority_end - authority_start);
  if (authority.find(L"doubleclick") != std::wstring::npos ||
      authority.find(L"googlesyndication") != std::wstring::npos ||
      authority.find(L"googletagmanager") != std::wstring::npos ||
      authority.find(L"prebid") != std::wstring::npos) {
    return std::nullopt;
  }
  std::wstring path = L"/";
  if (authority_end != std::wstring::npos &&
      lower[authority_end] == L'/') {
    const size_t query = lower.find_first_of(L"?#", authority_end);
    path = lower.substr(
        authority_end, query == std::wstring::npos ? std::wstring::npos
                                                   : query - authority_end);
  }
  if (path.find(L"/ads/") != std::wstring::npos ||
      path.find(L"/ad/") != std::wstring::npos ||
      path.find(L"advert") != std::wstring::npos ||
      path.find(L"/banner") != std::wstring::npos) {
    return std::nullopt;
  }
  static const wchar_t* const kStaticExt[] = {
      L".js",   L".css", L".png",  L".jpg",  L".jpeg", L".gif",
      L".webp", L".svg", L".ico",  L".woff", L".woff2", L".ttf",
      L".json", L".html", L".htm", L".map",
  };
  for (const wchar_t* ext : kStaticExt) {
    const size_t len = std::wcslen(ext);
    if (path.size() >= len && path.compare(path.size() - len, len, ext) == 0) {
      return std::nullopt;
    }
  }
  bool script_page_path = false;
  static const wchar_t* const kScriptExt[] = {
      L".php", L".asp", L".aspx", L".jsp",
  };
  for (const wchar_t* ext : kScriptExt) {
    const size_t len = std::wcslen(ext);
    if (path.size() >= len && path.compare(path.size() - len, len, ext) == 0) {
      script_page_path = true;
      break;
    }
  }
  auto has_suffix = [&](const wchar_t* ext) {
    const size_t len = std::wcslen(ext);
    return path.size() >= len &&
           path.compare(path.size() - len, len, ext) == 0;
  };
  if (has_suffix(L".m3u8")) {
    return MediaMatch{L"hls"};
  }
  if (!script_page_path && lower.find(L".m3u8") != std::wstring::npos) {
    return MediaMatch{L"hls"};
  }
  if (has_suffix(L".mp4") || has_suffix(L".mknvideo") || has_suffix(L".mkv") ||
      has_suffix(L".m4v") || has_suffix(L".mov")) {
    return MediaMatch{L"mp4"};
  }
  if (has_suffix(L".webm")) {
    return MediaMatch{L"webm"};
  }
  if (has_suffix(L".flv")) {
    return MediaMatch{L"flv"};
  }
  if (type == L"application/vnd.apple.mpegurl" ||
      type == L"application/x-mpegurl" || type == L"audio/mpegurl" ||
      type == L"audio/x-mpegurl") {
    return MediaMatch{L"hls"};
  }
  if (type == L"video/mp4") return MediaMatch{L"mp4"};
  if (type == L"video/webm") return MediaMatch{L"webm"};
  if (type == L"video/x-flv") return MediaMatch{L"flv"};
  if (type.rfind(L"video/", 0) == 0) return MediaMatch{L"mp4"};
  return std::nullopt;
}

inline bool IsSupportedMediaMatch(const MediaMatch& match) {
  if (match.kind == nullptr) return false;
  return std::wcscmp(match.kind, L"hls") == 0 ||
         std::wcscmp(match.kind, L"mp4") == 0 ||
         std::wcscmp(match.kind, L"webm") == 0 ||
         std::wcscmp(match.kind, L"flv") == 0;
}

}  // namespace vela_webview_internal

#endif  // VELA_WEBVIEW_MEDIA_URL_CLASSIFIER_H_
