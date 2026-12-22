#ifndef RUNNER_WEBVIEW_SNIFFER_INTERNAL_H_
#define RUNNER_WEBVIEW_SNIFFER_INTERNAL_H_

#include "webview_sniffer_host.h"

#include <WebView2.h>
#include <windows.h>
#include <wrl.h>

#include <algorithm>
#include <array>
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

namespace vela_sniffer {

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

inline constexpr wchar_t kDispatcherClassName[] = L"VELA_WEBVIEW_SNIFF_DISPATCHER";
inline constexpr wchar_t kSessionClassName[] = L"VELA_WEBVIEW_SNIFF_HOST";
inline constexpr wchar_t kSessionTitle[] =
    L"\u4EBA\u673A\u9A8C\u8BC1 - Vela\uFF08\u5B8C\u6210\u540E\u81EA\u52A8\u7EE7\u7EED\uFF0C\u82E5\u5DF2\u8FDB\u7AD9\u53EF\u5173\u95ED\u7A97\u53E3\uFF09";

inline constexpr UINT kMsgEnvCreated = WM_APP + 0x301;
inline constexpr UINT kMsgControllerCreated = WM_APP + 0x302;
inline constexpr UINT kMsgComplete = WM_APP + 0x303;
inline constexpr UINT kMsgScriptResult = WM_APP + 0x304;
inline constexpr UINT kMsgCookiesReady = WM_APP + 0x305;
inline constexpr UINT kMsgBlankReady = WM_APP + 0x306;
inline constexpr UINT kMsgMin = kMsgEnvCreated;
inline constexpr UINT kMsgMax = kMsgBlankReady;

inline constexpr UINT_PTR kTimeoutTimerId = 0x5B01;
inline constexpr UINT_PTR kPollTimerId = 0x5B02;
inline constexpr UINT_PTR kPendingMediaTimerId = 0x5B03;
inline constexpr UINT_PTR kCookieTimerId = 0x5B04;
inline constexpr UINT kWarmIdleMs = 60000;
inline constexpr UINT kPollIntervalMs = 400;
inline constexpr UINT kPendingMediaFallbackMs = 800;
inline constexpr UINT kVerifiedMediaGraceMs = 500;
inline constexpr UINT kShortMediaFallbackMs = 3000;
static_assert(kVerifiedMediaGraceMs < kPendingMediaFallbackMs);
inline constexpr UINT kCookieFetchTimeoutMs = 450;
inline constexpr int kDefaultSniffTimeoutMs = 30000;
inline constexpr int kMaxSniffTimeoutMs = 600000;
inline constexpr int kHttpBlockPollTicksThreshold = 10;
inline constexpr int kIframeFollowPollTicksThreshold = 12;
inline constexpr int kMaxIframeFollowDepth = 3;
inline constexpr size_t kMaxCookieHeaderLength = 4096;
inline constexpr int64_t kLargeMediaStreamMinBytes = 5LL * 1024 * 1024;

struct PostedPayload {
  uint32_t slot_index = 0;
  uint64_t slot_generation = 0;
  virtual ~PostedPayload() = default;
};

struct UiPost {
  std::mutex mutex;
  HWND hwnd = nullptr;
  bool alive = false;
  std::vector<std::pair<UINT, std::unique_ptr<PostedPayload>>> deferred;
};

struct BlankPayload : PostedPayload {
  uint64_t generation = 0;
};

// Keep a fresh user-data directory alive across cancelled creation callbacks.
// An exclusive marker permits recovery even after a process exit.
struct BrowserDirectory {
  explicit BrowserDirectory(std::wstring path) : folder(std::move(path)) {}
  ~BrowserDirectory() { if (marker != INVALID_HANDLE_VALUE) CloseHandle(marker); }
  std::wstring folder;
  HANDLE marker = INVALID_HANDLE_VALUE;
  ULONGLONG absent_since = 0;
};

struct EnvPayload : PostedPayload {
  std::shared_ptr<BrowserDirectory> directory;
  uint64_t epoch = 0;
  std::string session_id;
  HRESULT hr = E_FAIL;
  ComPtr<ICoreWebView2Environment> env;
};

struct ControllerPayload : PostedPayload {
  uint64_t environment_epoch = 0;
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
  UINT64 epoch = 0;
  int frame_id = 0;
  int revision = 0;
  bool manual_ua = false;
  bool challenge = false;
  bool page_capture = false;
  bool play_prompt = false;
  HRESULT hr = E_FAIL;
  std::wstring json;
};

struct CookiesPayload : PostedPayload {
  UINT64 epoch = 0;
  std::string session_id;
  HRESULT hr = E_FAIL;
  std::wstring cookie_header;
  flutter::EncodableList verified_cookies;
};

bool PostPayload(const std::shared_ptr<UiPost>& ui, UINT message,
                 PostedPayload* payload);
std::string WideToUtf8(const std::wstring& wide);
std::wstring Utf8ToWide(const std::string& utf8);
bool IsSafeHeaderValue(const std::wstring& value);
flutter::EncodableMap ErrorMap(const std::string& code);

}  // namespace vela_sniffer

struct WebViewSnifferHost::Impl {
  using UiPost = vela_sniffer::UiPost;
  using EnvPayload = vela_sniffer::EnvPayload;
  using ControllerPayload = vela_sniffer::ControllerPayload;
  using CompletePayload = vela_sniffer::CompletePayload;
  using ScriptPayload = vela_sniffer::ScriptPayload;
  using CookiesPayload = vela_sniffer::CookiesPayload;
  using MediaMatch = vela_sniffer::MediaMatch;
  template <typename T>
  using ComPtr = Microsoft::WRL::ComPtr<T>;

  struct Session {
    Impl* host = nullptr;
    uint32_t slot_index = 0;
    uint64_t slot_generation = 0;
    bool manual = false, confirming = false, detached = false;
    EventRegistrationToken popup_token{};
    bool has_popup = false;
    bool foreground = false;
    HWND confirm_button = nullptr;
    bool challenge_header = false;
    bool multiple_players = false;
    struct FrameNavigation {
      UINT64 epoch, navigation_id;
      int frame_id, revision;
      std::wstring uri;
      bool selected_player;
      bool challenge = false;
      COREWEBVIEW2_WEB_ERROR_STATUS failure = COREWEBVIEW2_WEB_ERROR_STATUS_UNKNOWN;
    };
    std::map<UINT64, FrameNavigation> frame_navigations;
    // Internal, strictly increasing. The public channel id may be reused.
    std::string id;
    std::string caller_id;
    UINT_PTR timer_base = 0;
    UINT_PTR document_timer_base = 0;
    UINT_PTR TimerId(UINT_PTR kind) const {
      const bool document = kind == vela_sniffer::kPendingMediaTimerId ||
                            kind == vela_sniffer::kCookieTimerId;
      return (document ? document_timer_base : timer_base) + kind;
    }
    HWND hwnd = nullptr;
    ComPtr<ICoreWebView2Controller> controller;
    ComPtr<ICoreWebView2> webview;
    ComPtr<ICoreWebView2_2> webview2;
    ComPtr<ICoreWebView2_4> webview4;
    ComPtr<ICoreWebView2_22> webview22;
    EventRegistrationToken starting{}, frame_created{}, frame_start{}, frame_end{};
    bool has_starting = false, has_frame_created = false;
    bool has_frame_start = false, has_frame_end = false;
    UINT64 navigation_id = 0, epoch = 0, follow_id = 0;
    bool follow_pending = false, follow_protected = false;
    int follow_attempts = 0, frames_created = 0;
    struct Snapshot {
      bool valid = false;
      int videos = 0, blobs = 0, streams = 0, ready = 0, mse = 0;
      std::string state = "no_video";
      std::wstring player;
      std::wstring playing_url;
      int player_count = 0;
    };
    struct Frame {
      ComPtr<ICoreWebView2Frame2> view;
      ComPtr<ICoreWebView2Frame7> nested;
      EventRegistrationToken created{}, starting{}, destroyed_token{};
      bool listening = false, watching = false, pending = false;
      bool has_destroyed = false;
      int parent = 0;
      UINT64 navigation_id = 0;
      int revision = 0;
      Snapshot snapshot;
      bool IsAlive() const {
        BOOL destroyed = TRUE;
        return view && SUCCEEDED(view->IsDestroyed(&destroyed)) && !destroyed;
      }
      // A dead frame cannot even revoke its handlers. Drop both interfaces
      // so neither erase nor a late script result can use them again.
      void MarkDestroyed() {
        listening = watching = has_destroyed = pending = false;
        nested.Reset();
        view.Reset();
      }
      ~Frame() {
        if (IsAlive()) {
          if (listening && nested) nested->remove_FrameCreated(created);
          if (watching) view->remove_NavigationStarting(starting);
          if (has_destroyed) view->remove_Destroyed(destroyed_token);
        }
        MarkDestroyed();
      }
    };
    std::map<int, Frame> frames;
    Snapshot main;
    int frame_failures = 0, script_failures = 0, frame_samples = 0;
    int videos = 0, blobs = 0, streams = 0, ready = 0, mse = 0;
    int original_status = 0, original_frames = 0;
    ULONGLONG loaded_at = 0, incomplete_since = 0;
    std::set<std::wstring> discovered;
    std::set<UINT64> loading_frames;
    std::multiset<std::wstring> active_media;
    // WebView2 responses have no navigation id. Retain only fingerprints
    // of outstanding requests (URL, Referer), never stale signed URLs.
    struct ResourceRequest {
      UINT64 epoch;
      size_t outstanding;
      UINT64 document_id = 0;
    };
    std::map<std::pair<size_t, size_t>, ResourceRequest> resource_requests;
    std::set<std::wstring> short_media;
    std::set<std::wstring> transient_failures;
    ULONGLONG quiet_after = 0, capture_started = 0;
    int html_length = 0;
    bool truncated = false;
    std::string playback = "observing";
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
    bool page_has_video = false;
    std::wstring capture_stable_url;
    int capture_stable_ticks = 0;
    bool document_loaded = false;
    bool media_found = false;
    bool completing = false;
    bool media_script_in_flight = false;
    bool challenge_script_in_flight = false;
    bool challenge_sample_clear = false;
    bool challenge_resample_pending = false;
    bool page_script_in_flight = false;
    bool play_prompt_in_flight = false;
    bool play_prompt_attempted = false;
    EventRegistrationToken dom_token{};
    bool has_dom = false;
    bool use_legacy_parser = false;
    bool ad_blocker = true;
    bool fast_start = false;
    bool capture_html = false;
    int iframe_follow_count = 0;
    std::set<std::wstring> visited_iframe_urls;
    bool poll_timer_active = false;
    bool timeout_timer_active = false;
    int poll_ticks = 0;
    int http_block_poll_ticks = 0;
    std::wstring fallback_iframe_url;
    bool waiting_for_response = false;
    bool pending_media_active = false;
    bool pending_media_timer_active = false;
    ULONGLONG short_media_deadline = 0;
    struct Candidate {
      std::wstring url;
      MediaMatch match;
      int score;
      int status;
      std::wstring referer, origin, user_agent, cookie;
      bool verified = false;
    };
    std::vector<Candidate> candidates;
    std::set<std::wstring> excluded;
    ULONGLONG hard_deadline = 0, verification_deadline = 0;
    ULONGLONG stage_deadline = 0;
    ULONGLONG active_limit = 0;
    int verification_window_ms = 0;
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
  void DrainDeferred();
  static constexpr UINT_PTR kDrainTimer = static_cast<UINT_PTR>(-1);
  void CollectDirectories();
  std::vector<std::shared_ptr<vela_sniffer::BrowserDirectory>> directories;
  ULONGLONG next_collection = 0;
  bool shutdown_clean = false;
  std::map<std::string, std::unique_ptr<Session>> sessions;
  struct BrowserProcesses {
    std::map<DWORD, HANDLE> handles;
    size_t exited = 0, creating = 0;
    // Keep event sources alive between Close and BrowserProcessExited.
    std::map<DWORD, ComPtr<ICoreWebView2Environment>> retiring;
    void Track(DWORD pid);
    void Snapshot(ICoreWebView2Environment* environment);
    bool AllExited() const;
    ~BrowserProcesses();
  };
  std::shared_ptr<BrowserProcesses> browser_processes = std::make_shared<BrowserProcesses>();
  std::map<std::string, std::string> callers;
  uint64_t generation = 0;
  UINT_PTR document_sequence = 0;
  enum class SlotState { kEmpty, kCreating, kActive, kDraining, kBlanking, kIdle, kClosing };
  struct Slot {
    explicit Slot(uint32_t number) : index(number) {}
    uint32_t index;
    SlotState state = SlotState::kEmpty;
    std::string active_id;
    EventRegistrationToken exit_token{};
    bool tracking_exit = false;
    DWORD browser_pid = 0;
    ComPtr<ICoreWebView2Environment> shared_environment;
    std::shared_ptr<vela_sniffer::BrowserDirectory> directory;
    std::wstring proxy_arguments;
    std::string browser_scope;
    bool visited = false;
    uint64_t environment_epoch = 0;
    bool environment_creating = false;
    uint64_t generation = 0;
    uint64_t parked_generation = 0;
    std::string creating_id;
    HWND idle_hwnd = nullptr;
    UINT_PTR idle_timer = 0;
    ComPtr<ICoreWebView2Controller> idle_controller;
    ComPtr<ICoreWebView2> blank_view;
    EventRegistrationToken blank_token{};
    bool blank_pending = false;
  };
  std::array<Slot, 2> slots{Slot(0), Slot(1)};
  Slot verification{2};
  Slot& GetSlot(uint32_t index) { return index == 2 ? verification : slots.at(index); }
  Slot* AcquireSlot(const std::wstring& proxy_arguments, const std::string& scope);
  void RetireEnvironment(Slot& slot);
  void DetachBlankHandler(Slot& slot);
  void DropIdle(Slot& slot);
  bool Park(Slot& slot, Session* session);
  void ResumeIdle(Slot& slot, Session* session);
  void DetachListeners(Session* session);
  void CancelAndDrain(const std::string& id);
  void ShowForeground(Session* session);
  void ConfirmManual(Session* session);
  void ReadManualCookies(Session* session);
  static bool IsFatalNavigationError(COREWEBVIEW2_WEB_ERROR_STATUS status) noexcept;
  bool ReplayFrameFailure(Session* session);
  bool TryFailPlayerNavigation(Session* session,
      ICoreWebView2NavigationCompletedEventArgs* args, bool main_document);
  bool IsSelectedPlayer(Session* session, UINT64 id);
  void BindPlayers(Session* session);
  bool CanFailNavigation(Session* s, UINT64 id, bool main_document);
  bool FinishNavigationFailure(Session* s, UINT64 id, bool main_document,
                               COREWEBVIEW2_WEB_ERROR_STATUS error);
  Session* FindPayload(const vela_sniffer::PostedPayload& payload, const std::string& id) const;
  Session* FindCaller(const std::string& caller_id) const;
  WebViewSnifferHost::EventCallback event_callback;
  bool shut_down = false;

  Impl();
  ~Impl();
  static void EnsureWindowClassRegistered();
  static LRESULT CALLBACK DispatcherProc(HWND hwnd, UINT message,
                                         WPARAM wparam, LPARAM lparam);
  static LRESULT CALLBACK SessionProc(HWND hwnd, UINT message, WPARAM wparam,
                                      LPARAM lparam);
  void Shutdown();
  void EmitEvent(const char* method, flutter::EncodableMap args);
  Session* FindSession(const std::string& id) const;
  void CancelPendingMedia(Session* session);
  void KillTimers(Session* session);
  void RequestCompletion(Session* session, flutter::EncodableMap result);
  void EmitChallengeWindowClosedAndComplete(Session* session);
  void OnChallengeWindowClosed(Session* session);
  void OnTimeout(Session* session);
  void OnPendingMediaTimeout(Session* session);
  void NoteProgress(Session* session);
  void Offer(Session* session, Session::Candidate candidate);
  static void ReadRequestMediaHeaders(
      ICoreWebView2WebResourceRequest* request,
      std::wstring* referer,
      std::wstring* origin,
      std::wstring* user_agent,
      std::wstring* cookie = nullptr);
  bool CreateSessionWindow(Session* session);
  void FailWaitingSessionsForEnvironment(Slot& slot);
  void StartSharedEnvironmentCreation(Slot& slot, bool fail_waiting_on_error);
  void Prewarm();
  void CreateEnvironment(Session* session);
  void OnEnvCreated(std::unique_ptr<EnvPayload> payload);
  void StartController(Session* session);
  bool ApplySettings(Session* session);
  void OnControllerCreated(std::unique_ptr<ControllerPayload> payload);
  void OnDownloadStarting(const std::string& session_id,
                          ICoreWebView2DownloadStartingEventArgs* args);
  void EnsurePollTimer(Session* session);
  void ResizeWebView(Session* session);
  void OnWebResourceRequested(
      const std::string& session_id, ICoreWebView2* /*sender*/,
      ICoreWebView2WebResourceRequestedEventArgs* args);
  void OnWebResourceResponseReceived(
      const std::string& session_id, ICoreWebView2* sender,
      ICoreWebView2WebResourceResponseReceivedEventArgs* args);
  void OnNavigationCompleted(
      const std::string& session_id, ICoreWebView2* sender,
      ICoreWebView2NavigationCompletedEventArgs* args);
  void RunPageScripts(Session* session);
  void RunPlayPromptScript(Session* session);
  void RunPageCaptureScript(Session* session);
  void ObserveFrame(Session* session, ICoreWebView2FrameCreatedEventArgs* args, int parent = 0);
  void RunMediaScript(Session* session);
  void RunChallengeScript(Session* session);
  void OnScriptResult(std::unique_ptr<ScriptPayload> payload);
  void MaybeEmitChallenge(Session* session);
  void OnMediaFound(Session* session, const std::wstring& url,
                    const MediaMatch& match,
                    const std::wstring& request_referer = L"",
                    const std::wstring& request_origin = L"",
                    const std::wstring& request_user_agent = L"",
                    const std::wstring& request_cookie = L"");
  void OnCookiesReady(std::unique_ptr<CookiesPayload> payload);
  void OnCookieFetchTimeout(Session* session);
  void FinishMediaFound(Session* session, const std::wstring& cookie);
  void OnComplete(std::unique_ptr<CompletePayload> payload);
  void CleanupSession(const std::string& id);
  void Sniff(const flutter::EncodableMap& args,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result);
  bool ShowChallenge(const flutter::EncodableMap& args);
  bool HideChallenge(const flutter::EncodableMap& args);
  bool Cancel(const flutter::EncodableMap& args);
};

#endif  // RUNNER_WEBVIEW_SNIFFER_INTERNAL_H_
