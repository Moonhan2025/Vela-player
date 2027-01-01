#include "../../windows/runner/webview_media_url_classifier.h"

#include <cwchar>
#include <iostream>
#include <string>

namespace {

int failures = 0;

const char* KindName(const wchar_t* kind) {
  if (kind == nullptr) return "none";
  if (std::wcscmp(kind, L"hls") == 0) return "hls";
  if (std::wcscmp(kind, L"mp4") == 0) return "mp4";
  if (std::wcscmp(kind, L"webm") == 0) return "webm";
  if (std::wcscmp(kind, L"flv") == 0) return "flv";
  if (std::wcscmp(kind, L"dash") == 0) return "dash";
  return "other";
}

void ExpectKind(const char* name, const std::wstring& url,
                const std::wstring& content_type, const wchar_t* expected) {
  const auto match =
      vela_webview_internal::ClassifyMediaUrl(url, content_type);
  const wchar_t* actual = match ? match->kind : nullptr;
  if (expected == nullptr) {
    if (match) {
      std::cout << "FAIL " << name << ": expected reject, got "
                << KindName(actual) << "\n";
      ++failures;
    }
    return;
  }
  if (!match || std::wcscmp(actual, expected) != 0) {
    std::cout << "FAIL " << name << ": expected " << KindName(expected)
              << ", got " << KindName(actual) << "\n";
    ++failures;
  } else if (!vela_webview_internal::IsSupportedMediaMatch(*match)) {
    std::cout << "FAIL " << name << ": classified match not accepted by host\n";
    ++failures;
  }
}

}  // namespace

int main() {
  using vela_webview_internal::SameOrigin;
  if (!SameOrigin(L"https://EXAMPLE.test/path", L"https://example.test:443/") ||
      SameOrigin(L"http://example.test/", L"https://example.test/") ||
      SameOrigin(L"https://example.test:81/", L"https://example.test/")) {
    ++failures;
  }
  ExpectKind("reject TS", L"https://fixture.test/clip.ts", L"video/mp2t", nullptr);
  ExpectKind("reject key", L"https://fixture.test/file.key", L"video/mp4", nullptr);
  ExpectKind("reject fragment", L"https://fixture.test/seq.m4s", L"video/mp4", nullptr);
  ExpectKind("hls path with query",
             L"https://cdn.example.test/playlist/master.m3u8?expires=1&sign=2",
             L"", L"hls");
  ExpectKind("hls path with content type",
             L"https://cdn.example.test/playlist/master.m3u8",
             L"application/vnd.apple.mpegurl; charset=utf-8", L"hls");
  ExpectKind("hls upper-case extension",
             L"https://cdn.example.test/playlist/MASTER.M3U8", L"", L"hls");
  ExpectKind("hls extensionless mime",
             L"https://cdn.example.test/getts?url=abc",
             L"application/vnd.apple.mpegurl", L"hls");
  ExpectKind("mp4 path", L"https://cdn.example.test/video/01.mp4?token=1", L"",
             L"mp4");
  ExpectKind("mp4 mime with misleading extension",
             L"https://cdn.example.test/media/01.mp3", L"video/mp4", L"mp4");
  ExpectKind("reject unsupported mime with misleading extension",
             L"https://cdn.example.test/media/01.mp3", L"audio/mpeg", nullptr);
  ExpectKind("allow public http hls", L"http://cdn.example.test/master.m3u8", L"",
             L"hls");
  ExpectKind("allow public http mp4 with port",
             L"http://cdn.example.test:8080/video/01.mp4?token=1", L"", L"mp4");
  ExpectKind("hls in playback query",
             L"https://player.example.test/proxy?url=https%3A%2F%2Fcdn.example.test%2Fmaster.m3u8",
             L"", L"hls");
  ExpectKind("allow generic video mime",
             L"https://cdn.example.test/stream?id=1", L"video/ogg", L"mp4");
  ExpectKind("allow webm content type",
             L"https://cdn.example.test/media/01.bin", L"video/webm", L"webm");
  ExpectKind("allow flv content type",
             L"https://cdn.example.test/media/01.bin", L"video/x-flv", L"flv");
  ExpectKind("reject dash content type",
             L"https://cdn.example.test/media/01.mpd",
             L"application/dash+xml", nullptr);
  ExpectKind("reject static js suffix",
             L"https://cdn.example.test/app.m3u8.js", L"", nullptr);
  ExpectKind("reject static png suffix",
             L"https://cdn.example.test/poster.png", L"", nullptr);
  ExpectKind("reject ad domain hls query",
             L"https://doubleclick.example.test/player?url=x.m3u8", L"", nullptr);
  ExpectKind("reject blob hls", L"blob:https://cdn.example.test/abc", L"",
             nullptr);
  ExpectKind("reject ad path",
             L"https://cdn.example.test/ad/master.m3u8", L"", nullptr);
  ExpectKind("reject userinfo",
             L"https://user@cdn.example.test/master.m3u8", L"", nullptr);
  ExpectKind("reject localhost", L"https://localhost/master.m3u8", L"",
             nullptr);
  ExpectKind("reject localhost http", L"http://localhost/master.m3u8", L"",
             nullptr);
  ExpectKind("reject local domain", L"http://nas.local/master.m3u8", L"",
             nullptr);
  ExpectKind("reject internal domain", L"https://api.internal/master.m3u8", L"",
             nullptr);
  ExpectKind("reject http private 192.168",
             L"http://192.168.1.10/master.m3u8", L"", nullptr);
  ExpectKind("reject http loopback",
             L"http://127.0.0.1/master.m3u8", L"", nullptr);
  ExpectKind("reject http ipv6 loopback", L"http://[::1]/master.m3u8", L"",
             nullptr);
  ExpectKind("reject http ipv6 ula", L"http://[fd00::1]/master.m3u8", L"",
             nullptr);
  ExpectKind("reject http ipv6 link-local", L"http://[fe80::1]/master.m3u8", L"",
             nullptr);
  ExpectKind("reject http ipv6 multicast", L"http://[ff02::1]/master.m3u8", L"",
             nullptr);
  ExpectKind("reject ipv6 loopback", L"https://[::1]/master.m3u8", L"",
             nullptr);
  ExpectKind("reject ipv6 loopback with port",
             L"https://[0:0:0:0:0:0:0:1]:443/master.m3u8", L"", nullptr);
  ExpectKind("reject ipv6 ula fc00",
             L"https://[fc00::1]/master.m3u8", L"", nullptr);
  ExpectKind("reject ipv6 ula fd00",
             L"https://[fd12:3456::1]/master.m3u8", L"", nullptr);
  ExpectKind("reject ipv6 link-local",
             L"https://[fe80::1]/master.m3u8", L"", nullptr);
  ExpectKind("reject ipv6 link-local upper range",
             L"https://[febf::1]/master.m3u8", L"", nullptr);
  ExpectKind("reject private ipv4 192.168",
             L"https://192.168.1.10/master.m3u8", L"", nullptr);
  ExpectKind("reject private ipv4 10",
             L"https://10.0.0.2/master.m3u8", L"", nullptr);
  ExpectKind("allow public ipv6",
             L"https://[2001:4860:4860::8888]/video.mp4", L"", L"mp4");
  ExpectKind("reject html mimetype on player php query hls",
             L"https://player.example.test/player.php?url=https://cdn.example.com/index.m3u8",
             L"text/html; charset=utf-8", nullptr);
  ExpectKind("reject script page query hls without mime",
             L"https://player.example.test/player.php?url=https://cdn.example.com/index.m3u8",
             L"", nullptr);
  ExpectKind("reject xhtml mimetype on player jsp query hls",
             L"https://player.example.test/watch.jsp?url=https://cdn.example.com/index.m3u8",
             L"application/xhtml+xml", nullptr);
  ExpectKind("allow hls mimetype on player php query hls",
             L"https://player.example.test/player.php?url=https://cdn.example.com/index.m3u8",
             L"application/vnd.apple.mpegurl", L"hls");

  ExpectKind("allow mknvideo path",
             L"https://cdn.example.test/video/1.mknvideo?token=abc", L"",
             L"mp4");
  ExpectKind("allow mkv path", L"https://cdn.example.test/video/01.mkv", L"",
             L"mp4");
  ExpectKind("allow m4v path", L"https://cdn.example.test/video/01.m4v", L"",
             L"mp4");
  ExpectKind("allow mov path", L"https://cdn.example.test/video/01.mov", L"",
             L"mp4");
  ExpectKind("allow webm path", L"https://cdn.example.test/video/01.webm", L"",
             L"webm");
  ExpectKind("allow flv path", L"https://cdn.example.test/video/01.flv", L"",
             L"flv");
  ExpectKind("reject mpd path without mime",
             L"https://cdn.example.test/video/manifest.mpd", L"", nullptr);

  if (failures != 0) {
    std::cout << failures << " failure(s)\n";
    return 1;
  }
  std::cout << "PASS webview_media_url_classifier_test\n";
  return 0;
}
