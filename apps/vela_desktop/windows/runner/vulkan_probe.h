#ifndef RUNNER_VULKAN_PROBE_H_
#define RUNNER_VULKAN_PROBE_H_

#include <flutter/encodable_value.h>

#include <string>
#include <vector>

namespace vela {

/// One Vulkan Installable Client Driver registered under
/// `SOFTWARE\Khronos\Vulkan\Drivers` (HKLM or HKCU).
struct VulkanIcdEntry {
  /// Registry value name exactly as written by the driver installer
  /// (normally an absolute path to the ICD json).
  std::wstring json_path;
  /// File name of the ICD json, used for display/diagnostics.
  std::wstring display_name;
};

/// Result of the read-only startup pre-flight. The probe never creates a
/// surface, swapchain, or mpv object: it only loads the Vulkan loader, creates
/// one throw-away VkInstance, counts physical devices, and destroys it.
struct VulkanProbeResult {
  bool loader_found = false;
  std::wstring loader_path;
  bool loader_version_known = false;
  std::wstring loader_api_version;  // e.g. "1.3.280"

  std::vector<VulkanIcdEntry> icds;

  bool instance_created = false;
  bool vk_result_valid = false;
  int vk_result = 0;  // VkResult of vkCreateInstance (0 == VK_SUCCESS)
  std::wstring vk_result_name;

  bool device_enumeration_ok = false;
  int physical_device_count = 0;

  /// Probe-level failure (missing export, unloadable loader, ...). Empty when
  /// the probe completed, even if Vulkan itself is unusable.
  std::wstring error;
  int elapsed_ms = 0;
};

/// Runs the Vulkan pre-flight on the calling (UI) thread. Every step is
/// best-effort; a failure is recorded in [VulkanProbeResult::error] instead of
/// aborting startup.
VulkanProbeResult ProbeVulkan();

/// Maps a VkResult code to its Vulkan enum name for diagnostics.
std::string VulkanResultName(int vk_result);

/// Builds the `getStartupEnvironment` payload: OS build, GPU adapters (passed
/// in from the runner's existing display enumeration), and the Vulkan probe.
flutter::EncodableMap BuildStartupEnvironmentMap(
    const flutter::EncodableList& gpu_adapters,
    int dxgi_ms = 0,
    const wchar_t* thread_label = L"worker");

/// Lightweight (<2 ms) read-only signature probe: OS build/UBR and display
/// driver registry keys only. Never loads `vulkan-1.dll` or initializes DXGI.
flutter::EncodableMap ProbeStartupEnvironmentSignature();

}  // namespace vela

#endif  // RUNNER_VULKAN_PROBE_H_
