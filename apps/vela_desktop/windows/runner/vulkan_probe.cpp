#include "vulkan_probe.h"

#include <windows.h>

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cwchar>
#include <cwctype>
#include <string>
#include <vector>

#include "utils.h"

namespace vela {
namespace {

// ---------------------------------------------------------------------------
// Minimal Vulkan ABI.
//
// The runner must not depend on the Vulkan SDK headers (they are not installed
// on the school machines nor on the CI image). Only the handful of opaque
// structs/enums needed to create one throw-away instance and count physical
// devices are declared here, mirroring vulkan_core.h exactly.
// ---------------------------------------------------------------------------

using VkResult = int32_t;
using VkFlags = uint32_t;

struct VkInstance_T;
using VkInstance = VkInstance_T*;
struct VkPhysicalDevice_T;
using VkPhysicalDevice = VkPhysicalDevice_T*;

constexpr VkResult kVkSuccess = 0;
constexpr VkResult kVkIncomplete = 5;
constexpr uint32_t kVkStructureTypeApplicationInfo = 0;
constexpr uint32_t kVkStructureTypeInstanceCreateInfo = 1;
// VK_MAKE_API_VERSION(0, 1, 0, 0): the probe asks for the lowest stable
// version so old drivers still answer; mpv negotiates its own version later.
constexpr uint32_t kVkApiVersion10 = (1u << 22);

struct VkApplicationInfo {
  uint32_t sType;
  const void* pNext;
  const char* pApplicationName;
  uint32_t applicationVersion;
  const char* pEngineName;
  uint32_t engineVersion;
  uint32_t apiVersion;
};

struct VkInstanceCreateInfo {
  uint32_t sType;
  const void* pNext;
  VkFlags flags;
  const VkApplicationInfo* pApplicationInfo;
  uint32_t enabledLayerCount;
  const char* const* ppEnabledLayerNames;
  uint32_t enabledExtensionCount;
  const char* const* ppEnabledExtensionNames;
};

using PFN_vkVoidFunction = void (*)();
using PFN_vkGetInstanceProcAddr = PFN_vkVoidFunction (*)(VkInstance,
                                                         const char*);
using PFN_vkCreateInstance = VkResult (*)(const VkInstanceCreateInfo*,
                                          const void*,
                                          VkInstance*);
using PFN_vkDestroyInstance = void (*)(VkInstance, const void*);
using PFN_vkEnumeratePhysicalDevices = VkResult (*)(VkInstance,
                                                    uint32_t*,
                                                    VkPhysicalDevice*);
using PFN_vkEnumerateInstanceVersion = VkResult (*)(uint32_t*);

constexpr const wchar_t kIcdRegistryKey[] = L"SOFTWARE\\Khronos\\Vulkan\\Drivers";

std::wstring FileNameOf(const std::wstring& path) {
  const size_t separator = path.find_last_of(L"\\/");
  if (separator == std::wstring::npos) {
    return path;
  }
  return path.substr(separator + 1);
}

std::wstring FormatApiVersion(uint32_t version) {
  const uint32_t major = version >> 22;
  const uint32_t minor = (version >> 12) & 0x3FFu;
  const uint32_t patch = version & 0xFFFu;
  wchar_t buffer[48] = {};
  _snwprintf_s(buffer, _TRUNCATE, L"%u.%u.%u", major, minor, patch);
  return std::wstring(buffer);
}

/// Reads the DWORD values of one `Khronos\Vulkan\Drivers` key. A value data of
/// 0 means the ICD is enabled; any other value is an explicit disable.
void CollectIcds(HKEY root,
                 const wchar_t* subkey,
                 std::vector<VulkanIcdEntry>* out,
                 std::vector<std::wstring>* seen) {
  HKEY key = nullptr;
  if (::RegOpenKeyExW(root, subkey, 0, KEY_READ | KEY_WOW64_64KEY, &key) !=
      ERROR_SUCCESS) {
    return;
  }
  std::vector<wchar_t> name(1024, L'\0');
  for (DWORD index = 0;; ++index) {
    DWORD name_length = static_cast<DWORD>(name.size());
    DWORD type = 0;
    DWORD data = 0;
    DWORD data_size = static_cast<DWORD>(sizeof(data));
    const LONG status = ::RegEnumValueW(
        key, index, name.data(), &name_length, nullptr, &type,
        reinterpret_cast<LPBYTE>(&data), &data_size);
    if (status == ERROR_MORE_DATA) {
      name.resize(static_cast<size_t>(name_length) + 2);
      --index;  // Retry the same entry with a larger buffer.
      continue;
    }
    if (status == ERROR_NO_MORE_ITEMS || status != ERROR_SUCCESS) {
      break;
    }
    if (name_length == 0 || type != REG_DWORD ||
        data_size != sizeof(DWORD) || data != 0) {
      continue;
    }
    const std::wstring json_path(name.data(), name_length);
    if (json_path.empty()) {
      continue;
    }
    const std::wstring display_name = FileNameOf(json_path);
    const std::wstring dedupe_key = display_name.empty() ? json_path
                                                         : display_name;
    if (std::find(seen->begin(), seen->end(), dedupe_key) != seen->end()) {
      continue;
    }
    seen->push_back(dedupe_key);
    out->push_back(VulkanIcdEntry{json_path, display_name});
  }
  ::RegCloseKey(key);
}

struct OsDiagnostics {
  std::wstring product_name;
  std::wstring display_version;
  std::wstring architecture;
  unsigned major = 0;
  unsigned minor = 0;
  unsigned build = 0;
  unsigned ubr = 0;
};

std::wstring ReadRegistrySz(HKEY root,
                            const wchar_t* subkey,
                            const wchar_t* value_name) {
  DWORD type = 0;
  DWORD size = 0;
  if (::RegGetValueW(root, subkey, value_name, RRF_RT_REG_SZ, &type, nullptr,
                     &size) != ERROR_SUCCESS ||
      size < sizeof(wchar_t)) {
    return {};
  }
  std::wstring value(size / sizeof(wchar_t), L'\0');
  if (::RegGetValueW(root, subkey, value_name, RRF_RT_REG_SZ, &type,
                     value.data(), &size) != ERROR_SUCCESS) {
    return {};
  }
  value.resize(std::wcslen(value.c_str()));
  return value;
}

std::wstring ToLowerAsciiOrWide(std::wstring text) {
  for (wchar_t& ch : text) {
    ch = static_cast<wchar_t>(std::towlower(ch));
  }
  return text;
}

std::wstring TrimWide(const std::wstring& text) {
  const size_t start = text.find_first_not_of(L" \t\r\n");
  if (start == std::wstring::npos) {
    return {};
  }
  const size_t end = text.find_last_not_of(L" \t\r\n");
  return text.substr(start, end - start + 1);
}

bool IsFourDigitDriverSubkey(const wchar_t* name, DWORD length) {
  if (name == nullptr || length != 4) {
    return false;
  }
  for (DWORD i = 0; i < 4; ++i) {
    if (!std::iswdigit(name[i])) {
      return false;
    }
  }
  return true;
}

/// Reads `MatchingDeviceId` + `DriverVersion` under the Windows display class
/// registry key (`HKLM\...\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\000*`).
/// Never loads `vulkan-1.dll` or initializes DXGI. Returns empty string if
/// unreadable so the Dart fast-pass policy safely falls back to full probe.
std::wstring BuildGpuDriverFingerprint() {
  constexpr const wchar_t kDisplayClassKey[] =
      L"SYSTEM\\CurrentControlSet\\Control\\Class\\"
      L"{4d36e968-e325-11ce-bfc1-08002be10318}";
  HKEY class_key = nullptr;
  if (::RegOpenKeyExW(HKEY_LOCAL_MACHINE, kDisplayClassKey, 0,
                      KEY_READ | KEY_WOW64_64KEY, &class_key) != ERROR_SUCCESS) {
    return {};
  }

  std::vector<std::wstring> entries;
  wchar_t subkey_name[256] = {};
  for (DWORD index = 0;; ++index) {
    DWORD subkey_len =
        static_cast<DWORD>(sizeof(subkey_name) / sizeof(subkey_name[0]));
    const LONG status = ::RegEnumKeyExW(class_key, index, subkey_name,
                                        &subkey_len, nullptr, nullptr, nullptr,
                                        nullptr);
    if (status == ERROR_NO_MORE_ITEMS) {
      break;
    }
    if (status != ERROR_SUCCESS ||
        !IsFourDigitDriverSubkey(subkey_name, subkey_len)) {
      continue;
    }
    HKEY sub_key = nullptr;
    if (::RegOpenKeyExW(class_key, subkey_name, 0,
                        KEY_READ | KEY_WOW64_64KEY, &sub_key) != ERROR_SUCCESS) {
      continue;
    }
    const std::wstring matching_id = ToLowerAsciiOrWide(
        TrimWide(ReadRegistrySz(sub_key, nullptr, L"MatchingDeviceId")));
    const std::wstring driver_version = ToLowerAsciiOrWide(
        TrimWide(ReadRegistrySz(sub_key, nullptr, L"DriverVersion")));
    ::RegCloseKey(sub_key);

    if (!matching_id.empty() && !driver_version.empty()) {
      entries.push_back(matching_id + L"@" + driver_version);
    }
  }
  ::RegCloseKey(class_key);

  if (entries.empty()) {
    return {};
  }
  std::sort(entries.begin(), entries.end());
  entries.erase(std::unique(entries.begin(), entries.end()), entries.end());
  std::wstring joined;
  for (size_t i = 0; i < entries.size(); ++i) {
    if (i > 0) {
      joined.push_back(L'|');
    }
    joined += entries[i];
  }
  return joined;
}

unsigned ReadRegistryDword(HKEY root,
                           const wchar_t* subkey,
                           const wchar_t* value_name) {
  DWORD value = 0;
  DWORD size = sizeof(value);
  if (::RegGetValueW(root, subkey, value_name, RRF_RT_REG_DWORD, nullptr,
                     &value, &size) != ERROR_SUCCESS) {
    return 0;
  }
  return value;
}

OsDiagnostics ProbeOs() {
  OsDiagnostics os;
  constexpr const wchar_t kCurrentVersion[] =
      L"SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion";
  os.product_name = ReadRegistrySz(HKEY_LOCAL_MACHINE, kCurrentVersion,
                                   L"ProductName");
  os.display_version = ReadRegistrySz(HKEY_LOCAL_MACHINE, kCurrentVersion,
                                      L"DisplayVersion");
  os.ubr = ReadRegistryDword(HKEY_LOCAL_MACHINE, kCurrentVersion, L"UBR");

  // RtlGetVersion reports the real build even when the executable manifest
  // still claims Windows 10 compatibility.
  using RtlGetVersionFn = LONG(WINAPI*)(OSVERSIONINFOEXW*);
  if (HMODULE ntdll = ::GetModuleHandleW(L"ntdll.dll")) {
    const auto rtl_get_version = reinterpret_cast<RtlGetVersionFn>(
        ::GetProcAddress(ntdll, "RtlGetVersion"));
    if (rtl_get_version != nullptr) {
      OSVERSIONINFOEXW info{};
      info.dwOSVersionInfoSize = sizeof(info);
      if (rtl_get_version(&info) == 0) {
        os.major = info.dwMajorVersion;
        os.minor = info.dwMinorVersion;
        os.build = info.dwBuildNumber;
      }
    }
  }
  if (os.build == 0) {
    os.major = 0;
    os.minor = 0;
    os.build = 0;
  }

  SYSTEM_INFO system_info{};
  ::GetNativeSystemInfo(&system_info);
  switch (system_info.wProcessorArchitecture) {
    case PROCESSOR_ARCHITECTURE_AMD64:
      os.architecture = L"x64";
      break;
    case PROCESSOR_ARCHITECTURE_ARM64:
      os.architecture = L"arm64";
      break;
    case PROCESSOR_ARCHITECTURE_INTEL:
      os.architecture = L"x86";
      break;
    default:
      os.architecture = L"unknown";
      break;
  }
  return os;
}

flutter::EncodableMap BuildOsMap(const OsDiagnostics& os) {
  return flutter::EncodableMap{
      {flutter::EncodableValue("productName"),
       flutter::EncodableValue(Utf8FromUtf16(os.product_name.c_str()))},
      {flutter::EncodableValue("displayVersion"),
       flutter::EncodableValue(Utf8FromUtf16(os.display_version.c_str()))},
      {flutter::EncodableValue("major"),
       flutter::EncodableValue(static_cast<int>(os.major))},
      {flutter::EncodableValue("minor"),
       flutter::EncodableValue(static_cast<int>(os.minor))},
      {flutter::EncodableValue("build"),
       flutter::EncodableValue(static_cast<int>(os.build))},
      {flutter::EncodableValue("ubr"),
       flutter::EncodableValue(static_cast<int>(os.ubr))},
      {flutter::EncodableValue("architecture"),
       flutter::EncodableValue(Utf8FromUtf16(os.architecture.c_str()))},
  };
}

flutter::EncodableMap BuildVulkanMap(const VulkanProbeResult& probe) {
  flutter::EncodableList icds;
  icds.reserve(probe.icds.size());
  for (const VulkanIcdEntry& entry : probe.icds) {
    icds.emplace_back(flutter::EncodableMap{
        {flutter::EncodableValue("name"),
         flutter::EncodableValue(Utf8FromUtf16(entry.display_name.c_str()))},
        {flutter::EncodableValue("jsonPath"),
         flutter::EncodableValue(Utf8FromUtf16(entry.json_path.c_str()))},
    });
  }
  return flutter::EncodableMap{
      {flutter::EncodableValue("loaderFound"),
       flutter::EncodableValue(probe.loader_found)},
      {flutter::EncodableValue("loaderPath"),
       flutter::EncodableValue(Utf8FromUtf16(probe.loader_path.c_str()))},
      {flutter::EncodableValue("loaderApiVersion"),
       flutter::EncodableValue(Utf8FromUtf16(probe.loader_api_version.c_str()))},
      {flutter::EncodableValue("icds"), flutter::EncodableValue(icds)},
      {flutter::EncodableValue("instanceCreated"),
       flutter::EncodableValue(probe.instance_created)},
      {flutter::EncodableValue("vkResult"),
       flutter::EncodableValue(probe.vk_result)},
      {flutter::EncodableValue("vkResultValid"),
       flutter::EncodableValue(probe.vk_result_valid)},
      {flutter::EncodableValue("vkResultName"),
       flutter::EncodableValue(Utf8FromUtf16(probe.vk_result_name.c_str()))},
      {flutter::EncodableValue("deviceEnumerationOk"),
       flutter::EncodableValue(probe.device_enumeration_ok)},
      {flutter::EncodableValue("physicalDeviceCount"),
       flutter::EncodableValue(probe.physical_device_count)},
      {flutter::EncodableValue("error"),
       flutter::EncodableValue(Utf8FromUtf16(probe.error.c_str()))},
      {flutter::EncodableValue("elapsedMs"),
       flutter::EncodableValue(probe.elapsed_ms)},
  };
}

}  // namespace

std::string VulkanResultName(int vk_result) {
  switch (vk_result) {
    case 0:
      return "VK_SUCCESS";
    case 1:
      return "VK_NOT_READY";
    case 2:
      return "VK_TIMEOUT";
    case 3:
      return "VK_EVENT_SET";
    case 4:
      return "VK_EVENT_RESET";
    case 5:
      return "VK_INCOMPLETE";
    case -1:
      return "VK_ERROR_OUT_OF_HOST_MEMORY";
    case -2:
      return "VK_ERROR_OUT_OF_DEVICE_MEMORY";
    case -3:
      return "VK_ERROR_INITIALIZATION_FAILED";
    case -4:
      return "VK_ERROR_DEVICE_LOST";
    case -5:
      return "VK_ERROR_MEMORY_MAP_FAILED";
    case -6:
      return "VK_ERROR_LAYER_NOT_PRESENT";
    case -7:
      return "VK_ERROR_EXTENSION_NOT_PRESENT";
    case -8:
      return "VK_ERROR_FEATURE_NOT_PRESENT";
    case -9:
      return "VK_ERROR_INCOMPATIBLE_DRIVER";
    case -10:
      return "VK_ERROR_TOO_MANY_OBJECTS";
    case -11:
      return "VK_ERROR_FORMAT_NOT_SUPPORTED";
    case -12:
      return "VK_ERROR_FRAGMENTED_POOL";
    case -1000000000:
      return "VK_ERROR_SURFACE_LOST_KHR";
    case -1000000001:
      return "VK_ERROR_NATIVE_WINDOW_IN_USE_KHR";
    default:
      return "VK_ERROR_UNKNOWN";
  }
}

VulkanProbeResult ProbeVulkan() {
  VulkanProbeResult probe;
  const ULONGLONG started_at = ::GetTickCount64();

  std::vector<std::wstring> seen_icds;
  CollectIcds(HKEY_LOCAL_MACHINE, kIcdRegistryKey, &probe.icds, &seen_icds);
  CollectIcds(HKEY_CURRENT_USER, kIcdRegistryKey, &probe.icds, &seen_icds);

  HMODULE loader = ::LoadLibraryW(L"vulkan-1.dll");
  if (loader == nullptr) {
    probe.error = L"vulkan-1.dll not found on the search path";
    PlanBLog(L"vulkan-probe: loader missing err=%lu registryIcdEntries=%zu",
             static_cast<unsigned long>(::GetLastError()), probe.icds.size());
    probe.elapsed_ms = static_cast<int>(::GetTickCount64() - started_at);
    return probe;
  }
  probe.loader_found = true;
  wchar_t loader_path[MAX_PATH + 1] = {};
  if (::GetModuleFileNameW(loader, loader_path, MAX_PATH) > 0) {
    probe.loader_path = loader_path;
  }

  const auto get_proc = reinterpret_cast<PFN_vkGetInstanceProcAddr>(
      ::GetProcAddress(loader, "vkGetInstanceProcAddr"));
  if (get_proc == nullptr) {
    probe.error = L"vulkan-1.dll is missing the vkGetInstanceProcAddr export";
    ::FreeLibrary(loader);
    PlanBLog(L"vulkan-probe: missing vkGetInstanceProcAddr loader=\"%s\"",
             probe.loader_path.c_str());
    probe.elapsed_ms = static_cast<int>(::GetTickCount64() - started_at);
    return probe;
  }

  if (const auto enumerate_version =
          reinterpret_cast<PFN_vkEnumerateInstanceVersion>(
              get_proc(nullptr, "vkEnumerateInstanceVersion"))) {
    uint32_t version = 0;
    if (enumerate_version(&version) == kVkSuccess) {
      probe.loader_api_version = FormatApiVersion(version);
      probe.loader_version_known = true;
    }
  }

  const auto create_instance = reinterpret_cast<PFN_vkCreateInstance>(
      get_proc(nullptr, "vkCreateInstance"));
  if (create_instance == nullptr) {
    probe.error = L"vulkan-1.dll is missing the vkCreateInstance export";
    PlanBLog(L"vulkan-probe: missing vkCreateInstance loader=\"%s\"",
             probe.loader_path.c_str());
    ::FreeLibrary(loader);
    probe.elapsed_ms = static_cast<int>(::GetTickCount64() - started_at);
    return probe;
  }

  VkApplicationInfo application_info{};
  application_info.sType = kVkStructureTypeApplicationInfo;
  application_info.pApplicationName = "Vela startup probe";
  application_info.applicationVersion = 1;
  application_info.pEngineName = "Vela";
  application_info.engineVersion = 1;
  application_info.apiVersion = kVkApiVersion10;

  VkInstanceCreateInfo create_info{};
  create_info.sType = kVkStructureTypeInstanceCreateInfo;
  create_info.pApplicationInfo = &application_info;

  VkInstance instance = nullptr;
  const VkResult create_result = create_instance(&create_info, nullptr, &instance);
  probe.vk_result = create_result;
  probe.vk_result_valid = true;
  const std::string create_result_name = VulkanResultName(create_result);
  probe.vk_result_name.assign(create_result_name.begin(),
                              create_result_name.end());

  if (create_result != kVkSuccess || instance == nullptr) {
    probe.error = L"vkCreateInstance failed";
    PlanBLog(L"vulkan-probe: vkCreateInstance=%s (%d) registryIcdEntries=%zu",
             probe.vk_result_name.c_str(), create_result, probe.icds.size());
    ::FreeLibrary(loader);
    probe.elapsed_ms = static_cast<int>(::GetTickCount64() - started_at);
    return probe;
  }
  probe.instance_created = true;

  const auto enumerate_physical_devices =
      reinterpret_cast<PFN_vkEnumeratePhysicalDevices>(
          get_proc(instance, "vkEnumeratePhysicalDevices"));
  const auto destroy_instance = reinterpret_cast<PFN_vkDestroyInstance>(
      get_proc(instance, "vkDestroyInstance"));

  if (enumerate_physical_devices != nullptr) {
    uint32_t device_count = 0;
    VkResult count_result =
        enumerate_physical_devices(instance, &device_count, nullptr);
    if (count_result == kVkSuccess && device_count > 0) {
      std::vector<VkPhysicalDevice> devices(device_count, nullptr);
      count_result =
          enumerate_physical_devices(instance, &device_count, devices.data());
      if (count_result == kVkSuccess || count_result == kVkIncomplete) {
        probe.device_enumeration_ok = true;
      }
    } else if (count_result == kVkSuccess) {
      // VK_SUCCESS with zero devices is the "loader present, no ICD usable"
      // case; keep the count at 0 so the Dart gate blocks startup.
      probe.device_enumeration_ok = true;
    }
    probe.physical_device_count = static_cast<int>(device_count);
  } else {
    probe.error = L"vkEnumeratePhysicalDevices export unavailable";
  }

  // Always destroy the throw-away instance before unloading the loader.
  if (destroy_instance != nullptr) {
    destroy_instance(instance, nullptr);
  } else {
    probe.error = L"vkDestroyInstance export unavailable";
  }

  PlanBLog(L"vulkan-probe: loader=\"%s\" api=\"%s\" registryIcdEntries=%zu created=%d "
           L"runtimeDevices=%d elapsed=%dms error=\"%s\"",
           probe.loader_path.c_str(), probe.loader_api_version.c_str(),
           probe.icds.size(), probe.instance_created ? 1 : 0,
           probe.physical_device_count,
           static_cast<int>(::GetTickCount64() - started_at),
           probe.error.c_str());

  ::FreeLibrary(loader);
  probe.elapsed_ms = static_cast<int>(::GetTickCount64() - started_at);
  return probe;
}

flutter::EncodableMap BuildStartupEnvironmentMap(
    const flutter::EncodableList& gpu_adapters,
    int dxgi_ms,
    const wchar_t* thread_label) {
  const ULONGLONG env_started_at = ::GetTickCount64();
  const OsDiagnostics os = ProbeOs();
  const VulkanProbeResult probe = ProbeVulkan();
  const std::wstring gpu_fingerprint = BuildGpuDriverFingerprint();
  const int total_ms =
      dxgi_ms + static_cast<int>(::GetTickCount64() - env_started_at);
  const wchar_t* label = thread_label != nullptr ? thread_label : L"worker";
  PlanBLog(L"startup-env: thread=%s dxgi_ms=%d vulkan_ms=%d total_ms=%d "
           L"os=%u.%u build=%u ubr=%u gpu=%zu vulkan_loader=%d "
           L"registryIcdEntries=%zu runtimeDevices=%d",
           label, dxgi_ms, probe.elapsed_ms, total_ms,
           os.major, os.minor, os.build, os.ubr, gpu_adapters.size(),
           probe.loader_found ? 1 : 0, probe.icds.size(),
           probe.physical_device_count);
  return flutter::EncodableMap{
      {flutter::EncodableValue("os"),
       flutter::EncodableValue(BuildOsMap(os))},
      {flutter::EncodableValue("gpuAdapters"),
       flutter::EncodableValue(gpu_adapters)},
      {flutter::EncodableValue("vulkan"),
       flutter::EncodableValue(BuildVulkanMap(probe))},
      {flutter::EncodableValue("gpuDriverFingerprint"),
       flutter::EncodableValue(Utf8FromUtf16(gpu_fingerprint.c_str()))},
  };
}

flutter::EncodableMap ProbeStartupEnvironmentSignature() {
  const ULONGLONG started_at = ::GetTickCount64();
  const OsDiagnostics os = ProbeOs();
  const std::wstring gpu_fingerprint = BuildGpuDriverFingerprint();
  const int elapsed_ms = static_cast<int>(::GetTickCount64() - started_at);
  PlanBLog(L"startup-sig: os_build=%u ubr=%u fp_len=%zu elapsed_ms=%d",
           os.build, os.ubr, gpu_fingerprint.size(), elapsed_ms);
  return flutter::EncodableMap{
      {flutter::EncodableValue("osBuild"),
       flutter::EncodableValue(static_cast<int>(os.build))},
      {flutter::EncodableValue("osUbr"),
       flutter::EncodableValue(static_cast<int>(os.ubr))},
      {flutter::EncodableValue("gpuDriverFingerprint"),
       flutter::EncodableValue(Utf8FromUtf16(gpu_fingerprint.c_str()))},
      {flutter::EncodableValue("elapsedMs"),
       flutter::EncodableValue(elapsed_ms)},
  };
}

}  // namespace vela
