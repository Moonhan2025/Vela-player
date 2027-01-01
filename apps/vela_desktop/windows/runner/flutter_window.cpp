#include "flutter_window.h"

#include <dwmapi.h>
#include <dxgi1_6.h>
#include <wrl/client.h>

#pragma comment(lib, "dxgi.lib")
#include <flutter/method_result_functions.h>
#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <cstdint>
#include <cstdlib>
#include <cwchar>
#include <limits>
#include <optional>
#include <string>
#include <thread>
#include <vector>

#include "drop_target.h"
#include "flutter/generated_plugin_registrant.h"
#include "playback_worker.h"
#include "utils.h"
#include "vulkan_probe.h"
#include "window_bounds_guard.h"

namespace {
constexpr ULONGLONG kProbeBudgetMs = 5000;
constexpr UINT_PTR kProbeRecoveryTimerId = 0xB19;
constexpr UINT_PTR kPlaybackStopTimerId = 0xB1A;
constexpr UINT_PTR kVideoRepaintTimerId = 0xB17;
constexpr UINT_PTR kWindowGeometryTimerId = 0xB18;
constexpr UINT kOwnerReenabled = WM_APP + 0x11B;
constexpr UINT kFileDragLeaveMessage = WM_APP + 0x119;
constexpr UINT kStartupEnvProbeCompleteMessage = WM_APP + 0x11A;

// Map this window's GDI monitor to an active display target. A topology
// change can invalidate the snapshot between calls. Unknown stays unknown.
std::optional<int> ReadAdvancedColor(HWND window) {
  MONITORINFOEXW info{};
  info.cbSize = sizeof(info);
  const auto monitor = MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST);
  if (!monitor || !GetMonitorInfoW(monitor, &info)) return std::nullopt;

  UINT32 path_count = 0;
  UINT32 mode_count = 0;
  if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &path_count,
                                  &mode_count) != ERROR_SUCCESS) {
    return std::nullopt;
  }
  std::vector<DISPLAYCONFIG_PATH_INFO> paths(path_count);
  std::vector<DISPLAYCONFIG_MODE_INFO> modes(mode_count);
  if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &path_count, paths.data(),
                         &mode_count, modes.data(), nullptr) != ERROR_SUCCESS) {
    return std::nullopt;
  }
  bool matched = false;
  for (UINT32 i = 0; i < path_count; ++i) {
    const auto& path = paths[i];
    DISPLAYCONFIG_SOURCE_DEVICE_NAME source{};
    source.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
    source.header.size = sizeof(source);
    source.header.adapterId = path.sourceInfo.adapterId;
    source.header.id = path.sourceInfo.id;
    if (DisplayConfigGetDeviceInfo(&source.header) != ERROR_SUCCESS ||
        _wcsicmp(source.viewGdiDeviceName, info.szDevice) != 0) {
      continue;
    }
    // Clones may disagree about the active transfer function.
    if (matched) return std::nullopt;
    matched = true;
  }
  if (!matched) return std::nullopt;

  // Use a fresh DXGI snapshot. Advanced Color can also mean wide-gamut SDR.
  using Microsoft::WRL::ComPtr;
  ComPtr<IDXGIFactory1> factory;
  if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(&factory)))) return std::nullopt;
  std::optional<int> space;
  for (UINT a = 0;; ++a) {
    ComPtr<IDXGIAdapter1> adapter;
    HRESULT hr = factory->EnumAdapters1(a, &adapter);
    if (hr == DXGI_ERROR_NOT_FOUND) break;
    if (FAILED(hr)) return std::nullopt;
    for (UINT o = 0;; ++o) {
      ComPtr<IDXGIOutput> output;
      hr = adapter->EnumOutputs(o, &output);
      if (hr == DXGI_ERROR_NOT_FOUND) break;
      if (FAILED(hr)) return std::nullopt;
      DXGI_OUTPUT_DESC desc{};
      if (FAILED(output->GetDesc(&desc))) return std::nullopt;
      if (!desc.AttachedToDesktop || desc.Monitor != monitor) continue;
      ComPtr<IDXGIOutput6> active;
      DXGI_OUTPUT_DESC1 detail{};
      if (FAILED(output.As(&active)) || FAILED(active->GetDesc1(&detail)) ||
          detail.Monitor != monitor || space.has_value()) return std::nullopt;
      space = static_cast<int>(detail.ColorSpace);
    }
  }
  if (!factory->IsCurrent()) return std::nullopt;
  return space;
}

}  // namespace

namespace {

constexpr const wchar_t kFlutterWindowProp[] = L"VELA_FLUTTER_WINDOW_PTR";

int ReadIntArg(const flutter::EncodableMap& args,
               const char* key,
               int fallback) {
  auto it = args.find(flutter::EncodableValue(key));
  if (it == args.end()) {
    return fallback;
  }
  if (const auto* val = std::get_if<int32_t>(&it->second)) {
    return *val;
  }
  if (const auto* val64 = std::get_if<int64_t>(&it->second)) {
    return static_cast<int>(*val64);
  }
  if (const auto* dbl = std::get_if<double>(&it->second)) {
    return static_cast<int>(*dbl);
  }
  return fallback;
}

bool ReadBoolArg(const flutter::EncodableMap& args,
                 const char* key,
                 bool fallback) {
  auto it = args.find(flutter::EncodableValue(key));
  if (it == args.end()) {
    return fallback;
  }
  if (const auto* val = std::get_if<bool>(&it->second)) {
    return *val;
  }
  return fallback;
}

std::optional<int64_t> ReadWindowCoordinate(
    const flutter::EncodableMap& args, const char* key) {
  const auto it = args.find(flutter::EncodableValue(key));
  if (it == args.end()) return std::nullopt;
  if (const auto* value = std::get_if<int32_t>(&it->second)) return *value;
  if (const auto* value = std::get_if<int64_t>(&it->second)) return *value;
  return std::nullopt;
}

flutter::EncodableMap EncodeWindowRect(const RECT& rect) {
  return {
      {flutter::EncodableValue("left"), flutter::EncodableValue(static_cast<int32_t>(rect.left))},
      {flutter::EncodableValue("top"), flutter::EncodableValue(static_cast<int32_t>(rect.top))},
      {flutter::EncodableValue("width"), flutter::EncodableValue(static_cast<int32_t>(rect.right - rect.left))},
      {flutter::EncodableValue("height"), flutter::EncodableValue(static_cast<int32_t>(rect.bottom - rect.top))},
  };
}

BOOL CALLBACK CollectMonitorWorkArea(HMONITOR monitor, HDC, LPRECT,
                                     LPARAM data) {
  MONITORINFO info{sizeof(MONITORINFO)};
  if (GetMonitorInfoW(monitor, &info)) {
    reinterpret_cast<std::vector<RECT>*>(data)->push_back(info.rcWork);
  }
  return TRUE;
}

std::string WideToUtf8(const std::wstring& wide) {
  if (wide.empty()) {
    return {};
  }
  const int size = WideCharToMultiByte(
      CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()),
      nullptr, 0, nullptr, nullptr);
  if (size <= 0) {
    return {};
  }
  std::string out(static_cast<size_t>(size), '\0');
  WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()),
                      out.data(), size, nullptr, nullptr);
  return out;
}

std::wstring ReadRegistryString(HKEY root,
                                const std::wstring& subkey,
                                const wchar_t* value_name) {
  DWORD type = 0;
  DWORD size = 0;
  if (::RegGetValueW(root, subkey.c_str(), value_name, RRF_RT_REG_SZ, &type,
                     nullptr, &size) != ERROR_SUCCESS ||
      size < sizeof(wchar_t)) {
    return {};
  }
  std::wstring value(size / sizeof(wchar_t), L'\0');
  if (::RegGetValueW(root, subkey.c_str(), value_name, RRF_RT_REG_SZ, &type,
                     value.data(), &size) != ERROR_SUCCESS) {
    return {};
  }
  value.resize(std::wcslen(value.c_str()));
  return value;
}

std::wstring ToRelativeMachineKey(const std::wstring& device_key) {
  constexpr const wchar_t kMachinePrefix[] = L"\\Registry\\Machine\\";
  const size_t prefix_length = std::wcslen(kMachinePrefix);
  if (device_key.size() > prefix_length &&
      _wcsnicmp(device_key.c_str(), kMachinePrefix, prefix_length) == 0) {
    return device_key.substr(prefix_length);
  }
  return device_key;
}

unsigned ParseHexToken(const std::wstring& text, const wchar_t* token) {
  const size_t position = text.find(token);
  if (position == std::wstring::npos) {
    return 0;
  }
  return static_cast<unsigned>(
      std::wcstoul(text.c_str() + position + std::wcslen(token), nullptr, 16));
}

flutter::EncodableList BuildGpuDiagnostics();
}  // namespace

void FlutterWindow::StartProbe(bool environment,
                               flutter::EncodableList adapters, int gpu_ms) {
  // One absolute deadline includes invalidations and the environment phase.
  if (!probe_deadline_) {
    probe_deadline_ = ::GetTickCount64() + kProbeBudgetMs;
    if (!::SetTimer(GetHandle(), kProbeRecoveryTimerId, 200, nullptr)) {
      probe_deadline_ = 1;
      DrainProbes();
      return;
    }
  }
  if (probe_worker_.joinable()) {
    probe_rerun_ = true;
    return;
  }
  const auto id = ++next_probe_id_;
  (environment ? environment_job_ : gpu_job_) = id;
  const auto generation = dispatch_->generation;
  std::weak_ptr<ProbeDispatchState> weak = dispatch_;
  try {
    probe_worker_ = std::thread(
        [weak, alive = dispatch_->alive_, id, generation, environment, gpu_ms,
         compatibility = probe_mode_.compatibility,
         deadline = probe_deadline_, adapters = std::move(adapters)]() mutable {
      if (!alive->load(std::memory_order_acquire)) return;
      ProbeReply reply{generation};
      try {
        if (environment) {
          auto map = ProbeInChild(deadline, [&]() {
            const auto state = weak.lock();
            if (!state) return false;
            std::lock_guard<std::mutex> lock(state->mutex);
            return state->alive_->load() && state->generation == generation;
          }, compatibility);
          if (map) {
            PlanBLog(L"startup-env: thread=worker isolated dxgi_ms=%d gpu=%zu",
                     gpu_ms, adapters.size());
            (*map)[flutter::EncodableValue("gpuAdapters")] =
                flutter::EncodableValue(std::move(adapters));
            reply.value = flutter::EncodableValue(std::move(*map));
          } else {
            reply.failed = true;
          }
        } else {
          const auto start = ::GetTickCount64();
          reply.value = flutter::EncodableValue(BuildGpuDiagnostics());
          reply.gpu_ms = static_cast<int>(::GetTickCount64() - start);
        }
      } catch (...) {
        reply.failed = true;
      }
      const auto state = weak.lock();
      if (!state) return;
      std::lock_guard<std::mutex> lock(state->mutex);
      if (!state->alive_->load() || state->generation != generation) return;
      state->completed.emplace(std::move(reply));
      if (!::PostMessageW(state->target, kStartupEnvProbeCompleteMessage,
                          static_cast<WPARAM>(id), 0)) {
        // The platform timer consumes this failure even if the queue was full.
        state->completed->failed = true;
        PlanBLog(L"startup-env: PostMessageW failed err=%lu", ::GetLastError());
      }
    });
  } catch (...) {
    // Thread creation failed. Complete on the platform thread.
    dispatch_->completed.emplace(ProbeReply{generation, 0, true, {}});
    DrainProbes(id);
  }
}

void FlutterWindow::DrainProbes(uint64_t requested_id) {
  const auto state = dispatch_;
  if (!state || !surface_channel_ || !flutter_controller_) return;
  if (probe_deadline_ && ::GetTickCount64() >= probe_deadline_) {
    // Withdraw callbacks, never the physical slot. A hung driver cannot
    // force a join or permit another worker on a later request.
    ResetProbes(false);
    probe_rerun_ = false;
    probe_deadline_ = 0;
    ::KillTimer(state->target, kProbeRecoveryTimerId);
    ProbeRequests gpu;
    ProbeRequests environment;
    gpu.swap(gpu_requests_);
    environment.swap(environment_requests_);
    for (auto* requests : {&gpu, &environment}) {
      for (auto& result : *requests) {
        if (dispatch_ != state || !surface_channel_ || !flutter_controller_) return;
        result->Error("PROBE_TIMEOUT", "Native probe timed out");
      }
    }
    return;
  }
  if (probe_worker_.joinable()) {
    if (::WaitForSingleObject(probe_worker_.native_handle(), 0) != WAIT_OBJECT_0) {
      return;  // PostMessage may arrive before the thread exits. Timer retries.
    }
    probe_worker_.join();
  }
  if (probe_rerun_) {
    probe_rerun_ = false;
    StartProbe(false);
    return;
  }
  const auto id = gpu_job_ ? gpu_job_ : environment_job_;
  if (id && (!requested_id || requested_id == id)) {
    auto reply = std::move(state->completed);
    state->completed.reset();
    if (!reply || reply->generation != state->generation) return;
    const bool full = id == environment_job_;
    (full ? environment_job_ : gpu_job_) = 0;
    ProbeRequests ready;
    ready.swap(full ? environment_requests_ : gpu_requests_);
    if (!full) {
      if (!reply->failed) {
        gpu_snapshot_ = std::get<flutter::EncodableList>(reply->value);
      }
      if (!environment_requests_.empty()) {
        // A failed GPU query must not bypass the independent startup gate.
        StartProbe(true, reply->failed ? flutter::EncodableList{} : gpu_snapshot_,
                   reply->gpu_ms);
      }
    }
    if (full && !gpu_requests_.empty()) StartProbe(false);
    for (auto& result : ready) {
      if (dispatch_ != state || !surface_channel_ || !flutter_controller_) break;
      if (reply->failed) {
        result->Error("PROBE_FAILED", "Native probe unavailable");
      } else {
        result->Success(reply->value);
      }
    }
  }
  if (dispatch_ == state && !gpu_job_ && !environment_job_ && !probe_rerun_) {
    probe_deadline_ = 0;
    ::KillTimer(state->target, kProbeRecoveryTimerId);
  }
}

void FlutterWindow::ResetProbes(bool destroying) {
  const auto state = dispatch_;
  if (!state) return;
  {
    std::lock_guard<std::mutex> lock(state->mutex);
    if (destroying) {
      state->alive_->store(false, std::memory_order_release);
      state->target = nullptr;
    } else {
      ++state->generation;
    }
    state->completed.reset();
  }
  gpu_snapshot_.clear();
  gpu_job_ = environment_job_ = 0;
  if (!destroying) {
    probe_rerun_ = !gpu_requests_.empty() || !environment_requests_.empty();
    return;
  }
  probe_rerun_ = false;
  probe_deadline_ = 0;
  ::KillTimer(GetHandle(), kProbeRecoveryTimerId);
  dispatch_.reset();
  for (auto* requests : {&gpu_requests_, &environment_requests_}) {
    ProbeRequests cancelled;
    cancelled.swap(*requests);
    for (auto& result : cancelled) {
      if (surface_channel_ && flutter_controller_) {
        result->Error("WINDOW_UNAVAILABLE", "Probe cancelled");
      }
    }
  }
}

namespace {
flutter::EncodableList BuildGpuDiagnostics() {
  flutter::EncodableList adapters;
  std::vector<std::wstring> seen;
  for (DWORD index = 0;; ++index) {
    DISPLAY_DEVICEW device{};
    device.cb = sizeof(device);
    if (::EnumDisplayDevicesW(nullptr, index, &device, 0) == FALSE) {
      break;
    }
    if ((device.StateFlags & DISPLAY_DEVICE_MIRRORING_DRIVER) != 0) {
      continue;
    }
    const std::wstring device_id(device.DeviceID);
    if (!device_id.empty() &&
        std::find(seen.begin(), seen.end(), device_id) != seen.end()) {
      continue;
    }
    if (!device_id.empty()) {
      seen.push_back(device_id);
    }
    const std::wstring driver_key =
        ToRelativeMachineKey(std::wstring(device.DeviceKey));
    const std::wstring driver_version =
        driver_key.empty()
            ? std::wstring()
            : ReadRegistryString(HKEY_LOCAL_MACHINE, driver_key,
                                 L"DriverVersion");
    const std::wstring driver_date =
        driver_key.empty()
            ? std::wstring()
            : ReadRegistryString(HKEY_LOCAL_MACHINE, driver_key, L"DriverDate");

    const unsigned vendor_id = ParseHexToken(device_id, L"VEN_");
    const unsigned video_device_id = ParseHexToken(device_id, L"DEV_");
    const bool active = (device.StateFlags & DISPLAY_DEVICE_ACTIVE) != 0;
    PlanBLog(L"gpu[%lu] \"%s\" vendor=%04x device=%04x driver=\"%s\" "
             L"date=\"%s\" active=%d",
             static_cast<unsigned long>(index), device.DeviceString, vendor_id,
             video_device_id, driver_version.c_str(), driver_date.c_str(),
             active ? 1 : 0);

    adapters.emplace_back(flutter::EncodableMap{
        {flutter::EncodableValue("description"),
         flutter::EncodableValue(Utf8FromUtf16(device.DeviceString))},
        {flutter::EncodableValue("deviceIdString"),
         flutter::EncodableValue(Utf8FromUtf16(device_id.c_str()))},
        {flutter::EncodableValue("vendorId"),
         flutter::EncodableValue(static_cast<int>(vendor_id))},
        {flutter::EncodableValue("deviceId"),
         flutter::EncodableValue(static_cast<int>(video_device_id))},
        {flutter::EncodableValue("driverVersion"),
         flutter::EncodableValue(Utf8FromUtf16(driver_version.c_str()))},
        {flutter::EncodableValue("driverDate"),
         flutter::EncodableValue(Utf8FromUtf16(driver_date.c_str()))},
        {flutter::EncodableValue("active"),
         flutter::EncodableValue(active)},
    });
  }
  return adapters;
}

}  // namespace

std::vector<RECT> GetMonitorWorkAreas() {
  std::vector<RECT> areas;
  EnumDisplayMonitors(nullptr, nullptr, CollectMonitorWorkArea,
                      reinterpret_cast<LPARAM>(&areas));
  return areas;
}

std::optional<RECT> NormalizeWindowBoundsForMonitor(const RECT& rect) {
  // Largest intersection, or the nearest remaining screen after unplugging.
  const auto monitor = MonitorFromRect(&rect, MONITOR_DEFAULTTONEAREST);
  MONITORINFO info{sizeof(MONITORINFO)};
  if (!monitor || !GetMonitorInfoW(monitor, &info)) return std::nullopt;
  return NormalizeNormalWindowRect(rect, info.rcWork,
                                   FlutterDesktopGetDpiForMonitor(monitor));
}

FlutterWindow::FlutterWindow(
    const flutter::DartProject& project,
    std::optional<StoredWindowBounds> initial_bounds)
    : project_(project), initial_bounds_(initial_bounds) {}

FlutterWindow::~FlutterWindow() {
  // Never wait for an unresponsive driver during final process teardown.
  if (probe_worker_.joinable()) probe_worker_.detach();
}

bool FlutterWindow::Show() {
  if (initial_bounds_ && initial_bounds_->maximized) {
    return ShowWindow(GetHandle(), SW_SHOWMAXIMIZED) != FALSE;
  }
  return Win32Window::Show();
}

std::optional<StoredWindowBounds> FlutterWindow::GetWindowBounds() const {
  const HWND hwnd = GetHandle();
  WINDOWPLACEMENT placement{sizeof(WINDOWPLACEMENT)};
  if (hwnd == nullptr || !GetWindowPlacement(hwnd, &placement)) {
    return std::nullopt;
  }
  if (is_fullscreen_) placement = saved_placement_;
  if (is_pip_) placement = pip_saved_placement_;
  RECT rect = placement.rcNormalPosition;
  // A maximized window can move independently of its normal placement.
  const HMONITOR monitor = MonitorFromRect(&rect, MONITOR_DEFAULTTONEAREST);
  MONITORINFO info{sizeof(MONITORINFO)};
  if (!GetMonitorInfoW(monitor, &info)) return std::nullopt;
  // Non-tool-window placement is in workspace coordinates. Persist the
  // corresponding screen coordinates for negative origins and edge taskbars.
  OffsetRect(&rect, info.rcWork.left - info.rcMonitor.left,
             info.rcWork.top - info.rcMonitor.top);
  return StoredWindowBounds{
      rect, placement.showCmd == SW_SHOWMAXIMIZED ||
                (placement.flags & WPF_RESTORETOMAXIMIZED) != 0};
}

bool FlutterWindow::SetWindowBounds(const StoredWindowBounds& bounds) {
  const HWND hwnd = GetHandle();
  if (!hwnd || is_fullscreen_ || is_pip_) return false;
  const auto normal = NormalizeWindowBoundsForMonitor(bounds.rect);
  if (!normal) return false;
  if (IsZoomed(hwnd) || IsIconic(hwnd)) ShowWindow(hwnd, SW_RESTORE);
  const RECT& rect = *normal;
  if (!SetWindowPos(hwnd, nullptr, rect.left, rect.top,
                    rect.right - rect.left, rect.bottom - rect.top,
                    SWP_NOZORDER | SWP_NOACTIVATE)) return false;
  CheckRestoredWindow();
  if (bounds.maximized) ShowWindow(hwnd, SW_MAXIMIZE);
  return true;
}

void FlutterWindow::CheckRestoredWindow() {
  const HWND hwnd = GetHandle();
  if (!hwnd || is_fullscreen_ || is_pip_ || IsZoomed(hwnd) || IsIconic(hwnd) ||
      in_size_move_) {
    return;
  }

  // Keep Windows' actual placement (including Snap and monitor changes).
  // Only fall back to the pre-maximize rectangle for an unusable result.
  RECT actual{};
  const bool valid = GetWindowRect(hwnd, &actual) && !IsRectEmpty(&actual);
  if (!valid && !normal_before_maximize_) return;
  const auto normal = NormalizeWindowBoundsForMonitor(
      valid ? actual : *normal_before_maximize_);
  normal_before_maximize_.reset();
  if (!normal) return;

  RECT client{};
  const bool stale_frame = valid && GetClientRect(hwnd, &client) &&
      (client.right != actual.right - actual.left ||
       client.bottom != actual.bottom - actual.top);
  if (!valid || !EqualRect(&actual, &*normal) || stale_frame) {
    UINT flags = SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOOWNERZORDER;
    if (stale_frame) flags |= SWP_FRAMECHANGED;
    if (!SetWindowPos(hwnd, nullptr, normal->left, normal->top,
                      normal->right - normal->left, normal->bottom - normal->top,
                      flags)) {
      PlanBLog(L"normal window restore failed error=%lu", GetLastError());
    }
  }
  SyncChildContentToClient();
}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  // Win32Window::Create() invokes Destroy() -> OnDestroy() before creating
  // the HWND; issue a fresh lifetime token for this window instance so
  // previous callbacks stay invalidated. The worker slot survives recreation.
  dispatch_ = std::make_shared<ProbeDispatchState>();
  dispatch_->alive_ = std::make_shared<std::atomic<bool>>(true);
  dispatch_->target = GetHandle();
  close_ = {};
  in_size_move_ = false;
  has_emitted_state_ = false;

  // Win32Window::Create accepts unsigned DPI-scaled coordinates. Set exact
  // signed physical placement while hidden, before either surface is created.
  if (initial_bounds_) {
    const RECT& rect = initial_bounds_->rect;
    const HWND hwnd = GetHandle();
    const auto position = [&] {
      return SetWindowPos(hwnd, nullptr, rect.left, rect.top,
                          rect.right - rect.left, rect.bottom - rect.top,
                          SWP_NOZORDER | SWP_NOACTIVATE);
    };
    RECT applied{};
    if (!position() || !GetWindowRect(hwnd, &applied) ||
        (!EqualRect(&applied, &rect) && !position())) {
      initial_bounds_.reset();
    }
  }

  // Also cap the default 1280x720 logical size on small high-DPI screens.
  CheckRestoredWindow();
  EnableTransparentBackdrop();
  RECT frame = GetClientArea();
  const int initial_width = frame.right - frame.left;
  const int initial_height = frame.bottom - frame.top;
  PlanBLog(L"window create client=%dx%d", initial_width, initial_height);
  if (!video_host_.Create(initial_width, initial_height)) {
    return false;
  }
  vela::playback::RegisterHost(GetHandle(), video_host_.GetHandle());

  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetupSurfaceChannel();
  SetupWebViewSnifferChannel();
  SetChildContent(flutter_controller_->view()->GetNativeWindow());
  SubclassChildContent();

  flutter_controller_->engine()->SetNextFrameCallback([this]() {
    this->Show();
    // Commit frame changes first, then enable DWM per-pixel alpha compositing
    // with a zero-area blur region so Win11 honors alpha=0 pixels in windowed mode.
    if (HWND hwnd = this->GetHandle()) {
      SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
                   SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                       SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
    }
    this->EnableTransparentBackdrop();
    this->SyncVideoHost();
    this->EmitWindowStateIfChanged(true);
  });

  flutter_controller_->ForceRedraw();
  return true;
}

void FlutterWindow::EnableTransparentBackdrop() {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) {
    return;
  }
  // Opt into DWM per-pixel alpha compositing without blurring or drawing
  // an opaque frame material behind the client area.
  HRGN region = CreateRectRgn(0, 0, -1, -1);
  DWM_BLURBEHIND bb{};
  bb.dwFlags = DWM_BB_ENABLE | DWM_BB_BLURREGION;
  bb.fEnable = TRUE;
  bb.hRgnBlur = region;
  DwmEnableBlurBehindWindow(hwnd, &bb);
  if (region != nullptr) {
    DeleteObject(region);
  }
}

void FlutterWindow::SetupSurfaceChannel() {
  surface_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "vela/plan_b_surface",
          &flutter::StandardMethodCodec::GetInstance());

  surface_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "getDisplayColor") {
          const auto space = ReadAdvancedColor(GetHandle());
          flutter::EncodableMap snapshot;
          if (space) {
            snapshot[flutter::EncodableValue("colorSpace")] =
                flutter::EncodableValue(*space);
          }
          result->Success(flutter::EncodableValue(snapshot));
          return;
        }
        if (call.method_name() == "getWid") {
          const auto wid = static_cast<int64_t>(
              reinterpret_cast<intptr_t>(video_host_.GetHandle()));
          result->Success(flutter::EncodableValue(wid));
          return;
        }
        if (call.method_name() == "getWindowState") {
          result->Success(flutter::EncodableValue(BuildWindowStateMap()));
          return;
        }
        if (call.method_name() == "getWindowBounds") {
          const auto bounds = GetWindowBounds();
          if (!bounds) {
            result->Success();
          } else {
            auto map = EncodeWindowRect(bounds->rect);
            map[flutter::EncodableValue("maximized")] =
                flutter::EncodableValue(bounds->maximized);
            result->Success(flutter::EncodableValue(std::move(map)));
          }
          return;
        }
        if (call.method_name() == "getMonitorWorkAreas") {
          flutter::EncodableList encoded;
          for (const RECT& area : GetMonitorWorkAreas()) {
            encoded.emplace_back(EncodeWindowRect(area));
          }
          result->Success(flutter::EncodableValue(std::move(encoded)));
          return;
        }
        if (call.method_name() == "setWindowBounds") {
          const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
          bool applied = false;
          if (args != nullptr) {
            const auto left = ReadWindowCoordinate(*args, "left");
            const auto top = ReadWindowCoordinate(*args, "top");
            const auto width = ReadWindowCoordinate(*args, "width");
            const auto height = ReadWindowCoordinate(*args, "height");
            constexpr auto min = std::numeric_limits<LONG>::min();
            constexpr auto max = std::numeric_limits<LONG>::max();
            if (left && top && width && height &&
                *left >= min && *left <= max && *top >= min && *top <= max &&
                *width >= 640 && *width <= max &&
                *height >= 360 && *height <= max &&
                *left + *width <= max && *top + *height <= max) {
              applied = SetWindowBounds({
                  {static_cast<LONG>(*left), static_cast<LONG>(*top),
                   static_cast<LONG>(*left + *width),
                   static_cast<LONG>(*top + *height)},
                  ReadBoolArg(*args, "maximized", false),
              });
            }
          }
          result->Success(flutter::EncodableValue(applied));
          return;
        }
        if (call.method_name() == "setStageRect") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (args == nullptr) {
            result->Error("INVALID_ARGS", "Expected map for setStageRect");
            return;
          }
          stage_left_ = ReadIntArg(*args, "left", 0);
          stage_top_ = ReadIntArg(*args, "top", 0);
          stage_width_ = ReadIntArg(*args, "width", 0);
          stage_height_ = ReadIntArg(*args, "height", 0);
          stage_visible_ = ReadBoolArg(*args, "visible", true);
          // Flutter global coordinates are relative to the view (client
          // area), so the stage rect is view-relative physical pixels. Store
          // it as-is and add the client origin on each sync; this keeps the
          // video host glued to the stage through moves and resizes.
          stage_offset_x_ = stage_left_;
          stage_offset_y_ = stage_top_;
          PlanBLog(L"setStageRect rect=(%d,%d %dx%d) visible=%d", stage_left_,
                   stage_top_, stage_width_, stage_height_,
                   stage_visible_ ? 1 : 0);
          SyncVideoHost();
          EmitWindowStateIfChanged();
          result->Success();
          return;
        }
        if (call.method_name() == "reassertStageRect") {
          static int last_reassert_width = -1;
          static int last_reassert_height = -1;
          static bool last_reassert_visible = false;
          static bool has_last_reassert_log = false;
          if (!has_last_reassert_log || last_reassert_width != stage_width_ ||
              last_reassert_height != stage_height_ ||
              last_reassert_visible != stage_visible_) {
            has_last_reassert_log = true;
            last_reassert_width = stage_width_;
            last_reassert_height = stage_height_;
            last_reassert_visible = stage_visible_;
            PlanBLog(L"reassertStageRect stage=%dx%d visible=%d", stage_width_,
                     stage_height_, stage_visible_ ? 1 : 0);
          }
          SyncVideoHost();
          video_host_.NudgeSize();
          result->Success();
          return;
        }
        if (call.method_name() == "getStartupEnvironmentSignature") {
          result->Success(flutter::EncodableValue(
              vela::ProbeStartupEnvironmentSignature()));
          return;
        }
        if (call.method_name() == "getStartupEnvironment" ||
            call.method_name() == "getGpuDiagnostics") {
          const bool full = call.method_name() == "getStartupEnvironment";
          if (!dispatch_ || !GetHandle()) {
            PlanBLog(L"startup-env: rejected WINDOW_UNAVAILABLE");
            result->Error("WINDOW_UNAVAILABLE", "Probe window closed");
            return;
          }
          if (!full && !gpu_snapshot_.empty()) {
            result->Success(flutter::EncodableValue(gpu_snapshot_));
            return;
          }
          if (full) {
            const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
            const bool compatibility =
                args && ReadBoolArg(*args, "playbackCompatibility", false);
            if (!probe_mode_.Request(compatibility, !environment_requests_.empty())) {
              result->Error("PROBE_BUSY", "Different environment probe in progress");
              return;
            }
          }
          (full ? environment_requests_ : gpu_requests_)
              .push_back(std::move(result));
          // A full recheck collects fresh driver data. Its GPU phase also
          // serves independent queries without waiting for Vulkan.
          if (!gpu_job_ && !environment_job_ && !probe_rerun_) StartProbe(false);
          return;
        }
        if (call.method_name() == "toggleFullscreen") {
          result->Success(flutter::EncodableValue(ToggleFullscreen()));
          return;
        }
        if (call.method_name() == "togglePip") {
          result->Success(flutter::EncodableValue(TogglePictureInPicture()));
          return;
        }
        if (call.method_name() == "beginDrag") {
          HWND hwnd = GetHandle();
          result->Success();
          if (hwnd != nullptr && !is_fullscreen_) {
            const bool swapped = GetSystemMetrics(SM_SWAPBUTTON) != 0;
            const int primary_btn = swapped ? VK_RBUTTON : VK_LBUTTON;
            // Never enter SC_MOVE if the primary mouse button already released
            // before this async MethodChannel message reached the Win32 thread.
            if ((GetAsyncKeyState(primary_btn) & 0x8000) == 0) {
              ReleaseCapture();
              SynthesizeChildPointerRelease();
              return;
            }

            if (IsZoomed(hwnd)) {
              POINT cursor{};
              GetCursorPos(&cursor);
              HMONITOR monitor =
                  MonitorFromPoint(cursor, MONITOR_DEFAULTTONEAREST);
              MONITORINFO mi{sizeof(MONITORINFO)};
              WINDOWPLACEMENT wp{sizeof(WINDOWPLACEMENT)};
              if (GetMonitorInfoW(monitor, &mi) &&
                  GetWindowPlacement(hwnd, &wp)) {
                const auto normal = NormalizeNormalWindowRect(
                    wp.rcNormalPosition, mi.rcWork,
                    FlutterDesktopGetDpiForMonitor(monitor));
                if (!normal) {
                  ReleaseCapture();
                  SynthesizeChildPointerRelease();
                  return;
                }
                const LONG normal_w = normal->right - normal->left;
                const LONG normal_h = normal->bottom - normal->top;
                const LONG work_w = mi.rcWork.right - mi.rcWork.left;
                const double ratio = std::clamp(
                    static_cast<double>(cursor.x - mi.rcWork.left) / work_w,
                    0.15, 0.85);
                const LONG new_left = std::clamp(
                    static_cast<LONG>(cursor.x - normal_w * ratio),
                    mi.rcWork.left, mi.rcWork.right - normal_w);
                const LONG new_top = std::clamp(
                    cursor.y - 18, mi.rcWork.top, mi.rcWork.bottom - normal_h);
                ShowWindow(hwnd, SW_RESTORE);
                SetWindowPos(hwnd, nullptr, new_left, new_top, normal_w,
                             normal_h,
                             SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
                CheckRestoredWindow();
                SyncVideoHost();
                EmitWindowStateIfChanged();
              }
            }

            ReleaseCapture();
            is_window_dragging_ = true;
            PostMessageW(hwnd, WM_SYSCOMMAND, SC_MOVE | HTCAPTION, 0);
          }
          return;
        }
        if (call.method_name() == "minimize") {
          if (HWND hwnd = GetHandle()) {
            ShowWindow(hwnd, SW_MINIMIZE);
            EmitWindowStateIfChanged();
          }
          result->Success();
          return;
        }
        if (call.method_name() == "maximize") {
          bool maximized = false;
          if (HWND hwnd = GetHandle()) {
            if (is_fullscreen_) {
              ToggleFullscreen();
            }
            if (is_pip_) {
              ExitPipIfActive();
            }
            if (IsZoomed(hwnd)) {
              ShowWindow(hwnd, SW_RESTORE);
              CheckRestoredWindow();
            } else {
              RECT before{};
              normal_before_maximize_.reset();
              if (!is_fullscreen_ && !is_pip_ && !IsIconic(hwnd) &&
                  GetWindowRect(hwnd, &before)) {
                normal_before_maximize_ = NormalizeWindowBoundsForMonitor(before);
              }
              ShowWindow(hwnd, SW_MAXIMIZE);
            }
            maximized = IsZoomed(hwnd) != FALSE;
            EmitWindowStateIfChanged();
          }
          result->Success(flutter::EncodableValue(maximized));
          return;
        }
        if (call.method_name() == "close") {
          ApproveClose(GetHandle());
          result->Success();
          return;
        }
        result->NotImplemented();
      });
}

void FlutterWindow::SetupWebViewSnifferChannel() {
  webview_sniffer_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "vela/webview_sniffer",
          &flutter::StandardMethodCodec::GetInstance());
  webview_sniffer_.SetEventCallback(
      [this](const char* method, flutter::EncodableMap args) {
        if (webview_sniffer_channel_) {
          webview_sniffer_channel_->InvokeMethod(
              method,
              std::make_unique<flutter::EncodableValue>(std::move(args)));
        }
      });
  webview_sniffer_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        const auto* args =
            std::get_if<flutter::EncodableMap>(call.arguments());
        const flutter::EncodableMap empty;
        const flutter::EncodableMap& map = args != nullptr ? *args : empty;
        if (call.method_name() == "sniffMediaPage" ||
            call.method_name() == "capturePage") {
          if (args == nullptr) {
            flutter::EncodableMap error{
                {flutter::EncodableValue("status"),
                 flutter::EncodableValue("error")},
                {flutter::EncodableValue("errorCode"),
                 flutter::EncodableValue("invalid_args")},
            };
            result->Success(flutter::EncodableValue(std::move(error)));
            return;
          }
          webview_sniffer_.Sniff(map, std::move(result));
          return;
        }
        if (call.method_name() == "showChallengeWindow") {
          result->Success(
              flutter::EncodableValue(webview_sniffer_.ShowChallenge(map)));
          return;
        }
        if (call.method_name() == "hideChallengeWindow") {
          result->Success(
              flutter::EncodableValue(webview_sniffer_.HideChallenge(map)));
          return;
        }
        if (call.method_name() == "cancelSession") {
          result->Success(
              flutter::EncodableValue(webview_sniffer_.Cancel(map)));
          return;
        }
        if (call.method_name() == "prewarm") {
          webview_sniffer_.Prewarm();
          result->Success(flutter::EncodableValue(true));
          return;
        }
        result->NotImplemented();
      });
}

void FlutterWindow::SubclassChildContent() {
  if (!flutter_controller_ || !flutter_controller_->view()) {
    return;
  }
  HWND child = flutter_controller_->view()->GetNativeWindow();
  if (child == nullptr || child == child_hwnd_) {
    return;
  }
  UnsubclassChildContent();
  child_hwnd_ = child;
  SetPropW(child_hwnd_, kFlutterWindowProp, this);
  original_child_proc_ = reinterpret_cast<WNDPROC>(SetWindowLongPtrW(
      child_hwnd_, GWLP_WNDPROC, reinterpret_cast<LONG_PTR>(ChildWndProc)));

  drop_target_ = new DropTarget(this, GetHandle(), child_hwnd_);
  drop_target_->Register();
}

void FlutterWindow::UnsubclassChildContent() {
  if (drop_target_ != nullptr) {
    DropTarget* target = drop_target_;
    drop_target_ = nullptr;
    target->Detach();
    target->Release();
    EmitFileDragState(false);
  }
  if (child_hwnd_ == nullptr) {
    return;
  }
  if (original_child_proc_ != nullptr) {
    SetWindowLongPtrW(child_hwnd_, GWLP_WNDPROC,
                      reinterpret_cast<LONG_PTR>(original_child_proc_));
    original_child_proc_ = nullptr;
  }
  RemovePropW(child_hwnd_, kFlutterWindowProp);
  child_hwnd_ = nullptr;
}

LRESULT FlutterWindow::HitTestBorder(HWND hwnd, LPARAM lparam) const {
  if (hwnd == nullptr || is_fullscreen_ || IsZoomed(hwnd)) {
    return HTNOWHERE;
  }
  RECT rect{};
  if (!GetWindowRect(hwnd, &rect)) {
    return HTNOWHERE;
  }
  const int x = static_cast<int>(static_cast<short>(LOWORD(lparam)));
  const int y = static_cast<int>(static_cast<short>(HIWORD(lparam)));
  const UINT dpi = FlutterDesktopGetDpiForHWND(hwnd);
  const int border = static_cast<int>(5.0 * (dpi / 96.0));

  const bool on_left = x >= rect.left && x < rect.left + border;
  const bool on_right = x < rect.right && x >= rect.right - border;
  const bool on_top = y >= rect.top && y < rect.top + border;
  const bool on_bottom = y < rect.bottom && y >= rect.bottom - border;

  if (on_top && on_left) return HTTOPLEFT;
  if (on_top && on_right) return HTTOPRIGHT;
  if (on_bottom && on_left) return HTBOTTOMLEFT;
  if (on_bottom && on_right) return HTBOTTOMRIGHT;
  if (on_left) return HTLEFT;
  if (on_right) return HTRIGHT;
  if (on_top) return HTTOP;
  if (on_bottom) return HTBOTTOM;
  return HTNOWHERE;
}

// static
LRESULT CALLBACK FlutterWindow::ChildWndProc(HWND hwnd,
                                             UINT message,
                                             WPARAM wparam,
                                             LPARAM lparam) noexcept {
  auto* self =
      reinterpret_cast<FlutterWindow*>(GetPropW(hwnd, kFlutterWindowProp));
  if (self != nullptr) {
    if (message == WM_NCHITTEST) {
      if (HWND parent = self->GetHandle()) {
        if (self->HitTestBorder(parent, lparam) != HTNOWHERE) {
          return HTTRANSPARENT;
        }
      }
    } else if (message == WM_DROPFILES) {
      self->HandleDropFiles(reinterpret_cast<HDROP>(wparam));
      return 0;
    } else if (message == WM_NCDESTROY) {
      WNDPROC orig = self->original_child_proc_;
      self->UnsubclassChildContent();
      if (orig != nullptr) {
        return CallWindowProcW(orig, hwnd, message, wparam, lparam);
      }
    }
    if (self->original_child_proc_ != nullptr) {
      return CallWindowProcW(self->original_child_proc_, hwnd, message, wparam,
                             lparam);
    }
  }
  return DefWindowProcW(hwnd, message, wparam, lparam);
}

void FlutterWindow::SynthesizeChildPointerRelease() {
  if (child_hwnd_ == nullptr) {
    return;
  }
  const bool swapped = GetSystemMetrics(SM_SWAPBUTTON) != 0;
  const int primary_btn = swapped ? VK_RBUTTON : VK_LBUTTON;
  if ((GetAsyncKeyState(primary_btn) & 0x8000) == 0) {
    POINT pt{};
    GetCursorPos(&pt);
    ScreenToClient(child_hwnd_, &pt);
    PostMessageW(child_hwnd_, swapped ? WM_RBUTTONUP : WM_LBUTTONUP, 0,
                 MAKELPARAM(pt.x, pt.y));
  }
}

void FlutterWindow::SyncVideoHost(bool check_z_order) {
  const HWND hwnd = GetHandle();
  const HWND host = video_host_.GetHandle();
  if (hwnd == nullptr || host == nullptr) return;

  POINT origin{stage_offset_x_, stage_offset_y_};
  const bool show = stage_visible_ && stage_width_ > 0 && stage_height_ > 0 &&
                    !IsIconic(hwnd) && IsWindowVisible(hwnd) &&
                    ClientToScreen(hwnd, &origin);
  if (!show && !video_host_visible_) return;
  const RECT screen_rect{origin.x, origin.y, origin.x + stage_width_,
                         origin.y + stage_height_};
  const RECT client_rect{stage_offset_x_, stage_offset_y_,
                         stage_offset_x_ + stage_width_,
                         stage_offset_y_ + stage_height_};
  const bool stage_changed = show != video_host_visible_ ||
      !EqualRect(&client_rect, &last_host_client_rect_);
  const bool restack = show && check_z_order &&
      GetWindow(hwnd, GW_HWNDNEXT) != host;
  if (stage_changed || restack ||
      !EqualRect(&screen_rect, &last_host_screen_rect_)) {
    video_host_visible_ = show;
    last_host_screen_rect_ = screen_rect;
    last_host_client_rect_ = client_rect;
    if (show) {
      video_host_.SyncToOwner(hwnd, stage_offset_x_, stage_offset_y_,
                             stage_width_, stage_height_, true);
    } else {
      video_host_.Hide();
    }
  }

  if (stage_changed) {
    // Win11 24H2 DWM occasionally keeps a stale black sub-rectangle over the
    // transparent client area after the active video rect changes; invalidate
    // the window surface so the alpha=0 stage hole is recomposited.
    RedrawWindow(hwnd, nullptr, nullptr,
                 RDW_INVALIDATE | RDW_ALLCHILDREN);
  }
  // Keep the existing full-recompose heartbeat while the video is visible.
  if (show && !repaint_timer_active_) {
    SetTimer(hwnd, kVideoRepaintTimerId, 1000, nullptr);
    repaint_timer_active_ = true;
  } else if (!show && repaint_timer_active_) {
    KillTimer(hwnd, kVideoRepaintTimerId);
    repaint_timer_active_ = false;
  }
}

flutter::EncodableMap FlutterWindow::BuildWindowStateMap() const {
  HWND hwnd = GetHandle();
  const bool is_maximized =
      hwnd != nullptr && !is_fullscreen_ && (IsZoomed(hwnd) != FALSE);
  const bool is_minimized = hwnd != nullptr && (IsIconic(hwnd) != FALSE);
  const bool stage_effective =
      stage_visible_ && stage_width_ > 0 && stage_height_ > 0;
  return flutter::EncodableMap{
      {flutter::EncodableValue("isFullscreen"),
       flutter::EncodableValue(is_fullscreen_)},
      {flutter::EncodableValue("isMaximized"),
       flutter::EncodableValue(is_maximized)},
      {flutter::EncodableValue("isMinimized"),
       flutter::EncodableValue(is_minimized)},
      {flutter::EncodableValue("isStageVisible"),
       flutter::EncodableValue(stage_effective)},
      {flutter::EncodableValue("isInSizeMove"),
       flutter::EncodableValue(in_size_move_)},
      {flutter::EncodableValue("isPip"),
       flutter::EncodableValue(is_pip_)},
  };
}

void FlutterWindow::EmitWindowStateIfChanged(bool force) {
  if (!surface_channel_) {
    return;
  }
  HWND hwnd = GetHandle();
  const bool is_maximized =
      hwnd != nullptr && !is_fullscreen_ && (IsZoomed(hwnd) != FALSE);
  const bool is_minimized = hwnd != nullptr && (IsIconic(hwnd) != FALSE);
  const bool stage_effective =
      stage_visible_ && stage_width_ > 0 && stage_height_ > 0;

  if (!force && has_emitted_state_ &&
      is_fullscreen_ == last_emitted_fullscreen_ &&
      is_maximized == last_emitted_maximized_ &&
      is_minimized == last_emitted_minimized_ &&
      in_size_move_ == last_emitted_in_size_move_ &&
      is_pip_ == last_emitted_pip_ &&
      stage_effective == last_emitted_stage_visible_) {
    return;
  }

  has_emitted_state_ = true;
  last_emitted_fullscreen_ = is_fullscreen_;
  last_emitted_maximized_ = is_maximized;
  last_emitted_minimized_ = is_minimized;
  last_emitted_in_size_move_ = in_size_move_;
  last_emitted_pip_ = is_pip_;
  last_emitted_stage_visible_ = stage_effective;

  surface_channel_->InvokeMethod(
      "onWindowStateChanged",
      std::make_unique<flutter::EncodableValue>(BuildWindowStateMap()));
}

void FlutterWindow::EmitFileDragState(bool dragging, double x, double y) {
  file_drag_leave_pending_ = false;
  if (!dragging && !file_dragging_) return;
  file_dragging_ = dragging;
  if (!surface_channel_) return;
  flutter::EncodableMap state{
      {flutter::EncodableValue("isDragging"), flutter::EncodableValue(dragging)},
      {flutter::EncodableValue("x"), flutter::EncodableValue(x)},
      {flutter::EncodableValue("y"), flutter::EncodableValue(y)},
  };
  surface_channel_->InvokeMethod(
      "onFileDragStateChanged",
      std::make_unique<flutter::EncodableValue>(std::move(state)));
}

void FlutterWindow::ScheduleFileDragLeave() {
  if (!file_dragging_ || file_drag_leave_pending_) return;
  // A child/frame transition can deliver Leave just before Enter. Give the
  // shared target a chance to receive Enter without flashing the idle state.
  file_drag_leave_pending_ = PostMessage(GetHandle(), kFileDragLeaveMessage,
                                         0, 0) != FALSE;
  if (!file_drag_leave_pending_) EmitFileDragState(false);
}

bool FlutterWindow::HandleDropFiles(HDROP drop, bool finish_drop) {
  EmitFileDragState(false);
  if (drop == nullptr) return false;
  const UINT count = DragQueryFileW(drop, 0xFFFFFFFF, nullptr, 0);
  flutter::EncodableList paths;
  paths.reserve(count);
  for (UINT i = 0; i < count; ++i) {
    const UINT length = DragQueryFileW(drop, i, nullptr, 0);
    if (length == 0) {
      continue;
    }
    std::wstring wide(static_cast<size_t>(length) + 1, L'\0');
    if (DragQueryFileW(drop, i, wide.data(), length + 1) > 0) {
      wide.resize(length);
      const std::string utf8 = WideToUtf8(wide);
      if (!utf8.empty()) {
        paths.emplace_back(utf8);
      }
    }
  }
  if (finish_drop) DragFinish(drop);
  if (paths.empty() || !surface_channel_) return false;
  surface_channel_->InvokeMethod(
      "onFilesDropped",
      std::make_unique<flutter::EncodableValue>(std::move(paths)));
  return true;
}

void FlutterWindow::ExitPipIfActive() {
  if (!is_pip_) {
    return;
  }
  HWND hwnd = GetHandle();
  if (HWND host = video_host_.GetHandle()) {
    SetWindowPos(host, HWND_NOTOPMOST, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOREDRAW);
  }
  // Clear is_pip_ before SetWindowPlacement so WM_GETMINMAXINFO enforces the
  // normal 1280x720 minimum immediately upon restoration.
  is_pip_ = false;
  if (hwnd != nullptr) {
    SetWindowPos(hwnd, HWND_NOTOPMOST, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    SetWindowPlacement(hwnd, &pip_saved_placement_);
    if (!IsZoomed(hwnd) && !IsIconic(hwnd)) {
      RECT rect{};
      MONITORINFO mi{sizeof(MONITORINFO)};
      if (GetWindowRect(hwnd, &rect) &&
          GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST),
                          &mi)) {
        const UINT dpi = FlutterDesktopGetDpiForHWND(hwnd);
        const double scale = dpi > 0 ? (dpi / 96.0) : 1.0;
        const LONG work_w = std::max<LONG>(1, mi.rcWork.right - mi.rcWork.left);
        const LONG work_h = std::max<LONG>(1, mi.rcWork.bottom - mi.rcWork.top);
        const LONG min_w =
            std::min<LONG>(static_cast<LONG>(1280 * scale), work_w);
        const LONG min_h =
            std::min<LONG>(static_cast<LONG>(720 * scale), work_h);
        const LONG cur_w = rect.right - rect.left;
        const LONG cur_h = rect.bottom - rect.top;
        if (cur_w < min_w || cur_h < min_h) {
          const LONG target_w = std::max(cur_w, min_w);
          const LONG target_h = std::max(cur_h, min_h);
          const LONG max_left =
              target_w <= work_w ? mi.rcWork.right - target_w : mi.rcWork.left;
          const LONG max_top =
              target_h <= work_h ? mi.rcWork.bottom - target_h : mi.rcWork.top;
          const LONG new_left =
              std::clamp(rect.left, mi.rcWork.left, max_left);
          const LONG new_top = std::clamp(rect.top, mi.rcWork.top, max_top);
          SetWindowPos(hwnd, nullptr, new_left, new_top, target_w, target_h,
                       SWP_NOZORDER | SWP_NOACTIVATE);
        }
      }
    }
  }
}

bool FlutterWindow::TogglePictureInPicture() {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) {
    return is_pip_;
  }

  if (!is_pip_) {
    if (is_fullscreen_) {
      ToggleFullscreen();
    }
    if (IsZoomed(hwnd)) {
      ShowWindow(hwnd, SW_RESTORE);
    }
    pip_saved_placement_.length = sizeof(WINDOWPLACEMENT);
    GetWindowPlacement(hwnd, &pip_saved_placement_);

    MONITORINFO mi{sizeof(MONITORINFO)};
    if (GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST),
                        &mi)) {
      // Set the flag before resizing so WM_GETMINMAXINFO allows the 16:9
      // PiP height (the normal window minimum is 720 logical px tall).
      is_pip_ = true;
      const UINT dpi = FlutterDesktopGetDpiForHWND(hwnd);
      const double scale = dpi / 96.0;
      const int margin = static_cast<int>(24 * scale);
      const int work_w =
          std::max<int>(1, mi.rcWork.right - mi.rcWork.left);
      int width = static_cast<int>(640 * scale);
      width = std::min(width, std::max(320, work_w - margin * 2));
      const int height = static_cast<int>(width * 9.0 / 16.0);
      const int left = mi.rcWork.right - width - margin;
      const int top = mi.rcWork.bottom - height - margin;
      // Promote the video host to topmost BEFORE the Flutter window so
      // SetWindowPos(hwnd, HWND_TOPMOST, ...) keeps Flutter above the host
      // and never covers danmaku/OSD behind the opaque Vulkan surface.
      if (HWND host = video_host_.GetHandle()) {
        SetWindowPos(host, HWND_TOPMOST, 0, 0, 0, 0,
                     SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOREDRAW);
      }
      SetWindowPos(hwnd, HWND_TOPMOST, left, top, width, height,
                   SWP_NOACTIVATE | SWP_FRAMECHANGED);
    }
  } else {
    ExitPipIfActive();
    SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOOWNERZORDER |
                     SWP_FRAMECHANGED);
  }

  EnableTransparentBackdrop();
  SyncVideoHost(/*check_z_order=*/true);
  if (IsWindowVisible(hwnd)) {
    RedrawWindow(hwnd, nullptr, nullptr,
                 RDW_INVALIDATE | RDW_ERASE | RDW_FRAME | RDW_ALLCHILDREN |
                     RDW_UPDATENOW);
    DwmFlush();
  }
  EmitWindowStateIfChanged();
  PlanBLog(L"togglePip is_pip=%d", is_pip_ ? 1 : 0);
  return is_pip_;
}

bool FlutterWindow::ToggleFullscreen() {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) {
    return is_fullscreen_;
  }
  if (is_pip_) {
    ExitPipIfActive();
  }
  const bool was_fullscreen = is_fullscreen_;

  if (!is_fullscreen_) {
    saved_style_ = GetWindowLongPtr(hwnd, GWL_STYLE);
    saved_placement_.length = sizeof(WINDOWPLACEMENT);
    GetWindowPlacement(hwnd, &saved_placement_);

    MONITORINFO mi{sizeof(MONITORINFO)};
    if (GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST),
                        &mi)) {
      is_fullscreen_ = true;
      SetWindowLongPtr(
          hwnd, GWL_STYLE,
          saved_style_ & ~(WS_OVERLAPPEDWINDOW | WS_MAXIMIZE));
      SetWindowPos(hwnd,
                   HWND_TOP,
                   mi.rcMonitor.left,
                   mi.rcMonitor.top,
                   mi.rcMonitor.right - mi.rcMonitor.left,
                   mi.rcMonitor.bottom - mi.rcMonitor.top,
                   SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
    }
  } else {
    is_fullscreen_ = false;
    SetWindowLongPtr(hwnd, GWL_STYLE, saved_style_);
    SetWindowPlacement(hwnd, &saved_placement_);
    SetWindowPos(hwnd,
                 nullptr,
                 0,
                 0,
                 0,
                 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                     SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
    if (IsZoomed(hwnd)) {
      // Restoring a maximized placement straight from the fullscreen rect can
      // leave the client at the full monitor height (the taskbar strip stays
      // painted below the video). Re-run the maximize path so WM_NCCALCSIZE
      // snaps the client back to rcWork.
      ShowWindow(hwnd, SW_RESTORE);
      ShowWindow(hwnd, SW_MAXIMIZE);
    }
  }

  EnableTransparentBackdrop();
  SyncVideoHost();
  if (was_fullscreen && !is_fullscreen_) {
    // DWM can retain the fullscreen-sized redirection surface after the window
    // shrinks back to maximized; the stale OSD strip then floats over the
    // taskbar and is not hit-testable. Force a complete recompose.
    RedrawWindow(hwnd, nullptr, nullptr,
                 RDW_INVALIDATE | RDW_ERASE | RDW_FRAME | RDW_ALLCHILDREN |
                     RDW_UPDATENOW);
    DwmFlush();
  }
  EmitWindowStateIfChanged();
  return is_fullscreen_;
}

void FlutterWindow::ApproveClose(HWND hwnd) {
  if (!dispatch_ || !hwnd || hwnd != GetHandle()) return;
  if (close_.Approve(IsWindowEnabled(hwnd) != FALSE) &&
      !PostMessageW(hwnd, WM_CLOSE, 0, 0)) {
    PlanBLog(L"close: post failed err=%lu", GetLastError());
    close_.modal = RunnerCloseState::Modal::pending;
  }
}

void FlutterWindow::PostOwnerMarker(HWND hwnd) {
  close_.repost = !PostMessageW(hwnd, kOwnerReenabled, close_.waiting, 0);
}

void FlutterWindow::AfterDispatch() {
  HWND hwnd = GetHandle();
  if (close_.modal == RunnerCloseState::Modal::clear) return;
  // A full queue will naturally give us another dispatch. Do not release
  // the barrier early or spin while waiting for a free slot.
  if (dispatch_ && hwnd && close_.repost) PostOwnerMarker(hwnd);
  if (dispatch_ && hwnd && close_.AfterDispatch(IsWindowEnabled(hwnd) != FALSE)) {
    // Outside every nested modal pump. Consume once, keeping Dart's approval.
    SendMessageW(hwnd, WM_CLOSE, 0, 0);
  }
}

void FlutterWindow::OnDestroy() {
  close_ = {};
  if (playback_stop_pending_ && GetHandle()) KillTimer(GetHandle(), kPlaybackStopTimerId);
  playback_stop_pending_ = false;
  vela::playback::StopForWindowClose();
  ResetProbes(true);
  if (repaint_timer_active_) {
    if (HWND hwnd = GetHandle()) {
      KillTimer(hwnd, kVideoRepaintTimerId);
    }
    repaint_timer_active_ = false;
  }
  UnsubclassChildContent();
  // Win32Window::Create() invokes Destroy() -> OnDestroy() before the HWND
  // exists; only tear down the WebView sniffer once the controller is live.
  if (flutter_controller_) {
    webview_sniffer_.Shutdown();
    webview_sniffer_channel_.reset();
  }
  surface_channel_.reset();
  video_host_.Destroy();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == vela::playback::kWorkerHandshake) {
    return dispatch_ && hwnd == GetHandle() && !close_.allowed &&
           vela::playback::ConfirmWorker(wparam, lparam) ? 1 : 0;
  }
  if (message == WM_TIMER && wparam == kPlaybackStopTimerId) {
    if (playback_stop_pending_ && vela::playback::StopForWindowClose() != 0) {
      KillTimer(hwnd, kPlaybackStopTimerId);
      playback_stop_pending_ = false;
      SendMessageW(hwnd, WM_CLOSE, 0, 0);
    }
    return 0;
  }
  if (message == WM_CLOSE &&
      (!dispatch_ || !hwnd || hwnd != GetHandle() ||
       !close_.Accept(IsWindowEnabled(hwnd) != FALSE))) {
    return 0;
  }
  // Normal Dart close has already released the engine. On fallback paths
  // pump UI messages while the private job drains, then re-enter the same
  // modal close policy before destroying either window.
  if (message == WM_CLOSE && close_.allowed &&
      vela::playback::StopForWindowClose() == 0) {
    if (playback_stop_pending_) return 0;
    playback_stop_pending_ = SetTimer(hwnd, kPlaybackStopTimerId, 20, nullptr) != 0;
    if (playback_stop_pending_) return 0;
  }
  if (message == kOwnerReenabled) {
    close_.Observe(wparam);
    return 0;
  }
  if (message == WM_ENABLE && dispatch_ && hwnd == GetHandle()) {
    if (!wparam) {
      close_.Disable();
    } else if (close_.modal != RunnerCloseState::Modal::clear) {
      // Drain closes posted while disabled, even if they missed the nested loop.
      close_.Reenable();
      PostOwnerMarker(hwnd);
    }
  }
  if (message == WM_DISPLAYCHANGE && dispatch_) ResetProbes(false);
  if (surface_channel_ && (message == WM_WINDOWPOSCHANGED ||
                           message == WM_DISPLAYCHANGE)) {
    const auto monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
    if (message == WM_DISPLAYCHANGE || monitor != display_monitor_) {
      display_monitor_ = monitor;
      surface_channel_->InvokeMethod("onDisplayChanged", nullptr);
    }
  }
  if (message == WM_DROPFILES) {
    HandleDropFiles(reinterpret_cast<HDROP>(wparam));
    return 0;
  }
  if (message == kFileDragLeaveMessage) {
    if (file_drag_leave_pending_) EmitFileDragState(false);
    return 0;
  }
  if (message == kStartupEnvProbeCompleteMessage) {
    if (wparam) DrainProbes(static_cast<uint64_t>(wparam));
    return 0;
  }
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      if (message == WM_SIZE || message == WM_WINDOWPOSCHANGED) {
        SyncChildContentToClient();
      }
      return *result;
    }
  }

  switch (message) {
    case WM_TIMER:
      if (wparam == kProbeRecoveryTimerId) {
        DrainProbes();
        return 0;
      }
      if (wparam == kWindowGeometryTimerId) {
        KillTimer(hwnd, kWindowGeometryTimerId);
        if (surface_channel_ && !in_size_move_) {
          surface_channel_->InvokeMethod("onWindowGeometrySettled", nullptr);
        }
        return 0;
      }
      if (wparam == kVideoRepaintTimerId) {
        if (hwnd != nullptr && stage_visible_) {
          // Reapply the blur-behind trigger so DWM rebuilds the cached
          // backdrop behind the transparent stage; a stale cached region
          // otherwise keeps showing an older video frame (the hard vertical
          // seam users see as "half the screen went dark").
          EnableTransparentBackdrop();
          RedrawWindow(hwnd, nullptr, nullptr,
                       RDW_INVALIDATE | RDW_ALLCHILDREN);
          DwmFlush();
        }
        return 0;
      }
      break;
    case WM_CLOSE:
      if (surface_channel_ && !close_.allowed) {
        if (close_.RequestOnce()) {
          // The startup error page may have no Dart surface host.
          const auto close_without_settings = [this, hwnd, life = dispatch_->alive_]() {
            if (life->load()) ApproveClose(hwnd);
          };
          surface_channel_->InvokeMethod(
              "onWindowCloseRequested", nullptr,
              std::make_unique<flutter::MethodResultFunctions<>>(
                  nullptr,
                  [close_without_settings](const std::string&,
                                           const std::string&,
                                           const flutter::EncodableValue*) {
                    close_without_settings();
                  },
                  close_without_settings));
        }
        return 0;
      }
      break;
    case WM_NCCALCSIZE: {
      if (wparam == TRUE) {
        if (!is_fullscreen_ && IsZoomed(hwnd)) {
          auto* params = reinterpret_cast<NCCALCSIZE_PARAMS*>(lparam);
          HMONITOR monitor =
              MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
          MONITORINFO mi{sizeof(MONITORINFO)};
          if (GetMonitorInfoW(monitor, &mi)) {
            params->rgrc[0] = mi.rcWork;
            if (EqualRect(&mi.rcWork, &mi.rcMonitor)) {
              params->rgrc[0].bottom -= 1;
            }
          }
        }
        return 0;
      }
      break;
    }
    case WM_GETMINMAXINFO: {
      auto* mmi = reinterpret_cast<MINMAXINFO*>(lparam);
      const UINT dpi = FlutterDesktopGetDpiForHWND(hwnd);
      const double scale = dpi > 0 ? (dpi / 96.0) : 1.0;
      const LONG target_min_w =
          static_cast<LONG>((is_pip_ ? 640 : 1280) * scale);
      const LONG target_min_h =
          static_cast<LONG>((is_pip_ ? 360 : 720) * scale);
      HMONITOR monitor =
          MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
      MONITORINFO mi{sizeof(MONITORINFO)};
      const bool has_monitor =
          monitor != nullptr && GetMonitorInfoW(monitor, &mi) != FALSE;
      if (!is_pip_ && has_monitor) {
        const LONG work_w = std::max<LONG>(1, mi.rcWork.right - mi.rcWork.left);
        const LONG work_h = std::max<LONG>(1, mi.rcWork.bottom - mi.rcWork.top);
        mmi->ptMinTrackSize.x = std::min(target_min_w, work_w);
        mmi->ptMinTrackSize.y = std::min(target_min_h, work_h);
      } else {
        mmi->ptMinTrackSize.x = target_min_w;
        mmi->ptMinTrackSize.y = target_min_h;
      }
      if (!is_fullscreen_ && has_monitor) {
        mmi->ptMaxPosition.x = mi.rcWork.left - mi.rcMonitor.left;
        mmi->ptMaxPosition.y = mi.rcWork.top - mi.rcMonitor.top;
        mmi->ptMaxSize.x = mi.rcWork.right - mi.rcWork.left;
        mmi->ptMaxSize.y = mi.rcWork.bottom - mi.rcWork.top;
      }
      return 0;
    }
    case WM_NCHITTEST: {
      const LRESULT hit = HitTestBorder(hwnd, lparam);
      if (hit != HTNOWHERE) {
        return hit;
      }
      break;
    }
    case WM_DWMCOMPOSITIONCHANGED:
      EnableTransparentBackdrop();
      break;
    case WM_ENTERSIZEMOVE:
      in_size_move_ = true;
      EmitWindowStateIfChanged();
      KillTimer(hwnd, kWindowGeometryTimerId);
      break;
    case WM_EXITSIZEMOVE:
      in_size_move_ = false;
      if (is_window_dragging_) {
        is_window_dragging_ = false;
        SynthesizeChildPointerRelease();
      }
      SyncVideoHost();
      EmitWindowStateIfChanged();
      // Ask Flutter for one fresh stage rect after the move/resize settles;
      // channel messages can race the final WM_MOVE and leave a stale offset.
      if (surface_channel_) {
        surface_channel_->InvokeMethod("onWindowGeometrySettled", nullptr);
      }
      break;
    case WM_ACTIVATE:
      if (LOWORD(wparam) == WA_INACTIVE && is_window_dragging_) {
        is_window_dragging_ = false;
        SynthesizeChildPointerRelease();
      }
      break;
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  const LRESULT base_result =
      Win32Window::MessageHandler(hwnd, message, wparam, lparam);

  if (message == WM_SYSCOMMAND && (wparam & 0xfff0) == SC_RESTORE) {
    CheckRestoredWindow();
    EmitWindowStateIfChanged();
  }

  if (message == WM_WINDOWPOSCHANGED && surface_channel_ && !in_size_move_ &&
      !is_fullscreen_ && !is_pip_ && IsWindowVisible(hwnd) && !IsIconic(hwnd)) {
    const auto* pos = reinterpret_cast<const WINDOWPOS*>(lparam);
    constexpr UINT no_geometry_change = SWP_NOMOVE | SWP_NOSIZE;
    if (pos != nullptr && (pos->flags & no_geometry_change) != no_geometry_change) {
      SetTimer(hwnd, kWindowGeometryTimerId, 250, nullptr);
    }
  }

  switch (message) {
    case WM_MOVE:
    case WM_SIZE:
    case WM_WINDOWPOSCHANGED:
    case WM_ACTIVATE:
    case WM_SHOWWINDOW:
      SyncVideoHost(message == WM_ACTIVATE || message == WM_WINDOWPOSCHANGED);
      EmitWindowStateIfChanged();
      break;
  }

  return base_result;
}
