#ifndef RUNNER_WEBVIEW_SNIFFER_HOST_H_
#define RUNNER_WEBVIEW_SNIFFER_HOST_H_

#include <flutter/encodable_value.h>
#include <flutter/method_result.h>

#include <functional>
#include <memory>

// Owns isolated hidden WebView2 host windows used to sniff media URLs and to
// show a visible verification window when the user explicitly requests it.
// It never touches the Plan B video host window or the Flutter render tree.
class WebViewSnifferHost {
 public:
  using EventCallback =
      std::function<void(const char* method, flutter::EncodableMap args)>;

  WebViewSnifferHost();
  ~WebViewSnifferHost();

  WebViewSnifferHost(const WebViewSnifferHost&) = delete;
  WebViewSnifferHost& operator=(const WebViewSnifferHost&) = delete;

  void SetEventCallback(EventCallback callback);
  void Prewarm();
  // Optional bool flags: useLegacyParser=false, adBlocker=true, fastStart=false.
  void Sniff(const flutter::EncodableMap& args,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result);
  // capturePage is routed through Sniff with args["captureHtml"] = true.
  bool ShowChallenge(const flutter::EncodableMap& args);
  bool HideChallenge(const flutter::EncodableMap& args);
  bool Cancel(const flutter::EncodableMap& args);
  void Shutdown();

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

#endif  // RUNNER_WEBVIEW_SNIFFER_HOST_H_
