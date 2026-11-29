#include "utils.h"

#include <flutter_windows.h>
#include <io.h>
#include <stdio.h>
#include <tlhelp32.h>
#include <windows.h>

#include <cstdarg>
#include <cwchar>
#include <iostream>
#include <vector>

namespace {

constexpr ULONGLONG kPlanBLogMaxBytes = 4ull * 1024ull * 1024ull;

std::wstring PlanBLogPath() {
  wchar_t temp_path[MAX_PATH + 1] = {};
  const DWORD length = ::GetTempPathW(MAX_PATH, temp_path);
  if (length == 0 || length >= MAX_PATH) {
    return L"vela_planb.log";
  }
  std::wstring path(temp_path, length);
  if (!path.empty() && path.back() != L'\\') {
    path.push_back(L'\\');
  }
  path += L"vela_planb.log";
  return path;
}

void TruncatePlanBLogIfNeeded(const std::wstring& path) {
  WIN32_FILE_ATTRIBUTE_DATA attributes{};
  if (!::GetFileAttributesExW(path.c_str(), GetFileExInfoStandard,
                              &attributes)) {
    return;
  }
  const ULONGLONG size = (static_cast<ULONGLONG>(attributes.nFileSizeHigh) << 32) |
                         attributes.nFileSizeLow;
  if (size > kPlanBLogMaxBytes) {
    ::DeleteFileW(path.c_str());
  }
}

}  // namespace

void TerminateChildProcesses() {
  const DWORD current_process = ::GetCurrentProcessId();
  HANDLE snapshot = ::CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
  if (snapshot == INVALID_HANDLE_VALUE) {
    return;
  }
  std::vector<DWORD> children;
  PROCESSENTRY32W entry{};
  entry.dwSize = sizeof(entry);
  if (::Process32FirstW(snapshot, &entry)) {
    do {
      if (entry.th32ParentProcessID == current_process &&
          entry.th32ProcessID != current_process) {
        children.push_back(entry.th32ProcessID);
      }
    } while (::Process32NextW(snapshot, &entry));
  }
  ::CloseHandle(snapshot);

  for (const DWORD process_id : children) {
    HANDLE process =
        ::OpenProcess(PROCESS_TERMINATE | SYNCHRONIZE, FALSE, process_id);
    if (process == nullptr) {
      continue;
    }
    ::TerminateProcess(process, 0);
    ::WaitForSingleObject(process, 2000);
    ::CloseHandle(process);
  }
  if (!children.empty()) {
    PlanBLog(L"shutdown: terminated %lu child process(es)",
             static_cast<unsigned long>(children.size()));
  }
}

void PlanBLog(const wchar_t* format, ...) {
  if (format == nullptr) {
    return;
  }
  wchar_t message[2048] = {};
  va_list args;
  va_start(args, format);
  _vsnwprintf_s(message, _TRUNCATE, format, args);
  va_end(args);

  SYSTEMTIME local_time{};
  ::GetLocalTime(&local_time);
  wchar_t line[2200] = {};
  _snwprintf_s(line, _TRUNCATE, L"[%02u:%02u:%02u.%03u] %s\r\n",
               local_time.wHour, local_time.wMinute, local_time.wSecond,
               local_time.wMilliseconds, message);

  const std::wstring path = PlanBLogPath();
  TruncatePlanBLogIfNeeded(path);
  const std::string utf8 = Utf8FromUtf16(line);
  if (utf8.empty()) {
    return;
  }
  // Share read/write/delete so the log stays readable while Vela runs (the
  // school agent and the diagnostics workflow read it live).
  HANDLE file = ::CreateFileW(
      path.c_str(), FILE_APPEND_DATA,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
      OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) {
    return;
  }
  DWORD written = 0;
  ::WriteFile(file, utf8.data(), static_cast<DWORD>(utf8.size()), &written,
              nullptr);
  ::CloseHandle(file);
}

void CreateAndAttachConsole() {
  if (::AllocConsole()) {
    FILE *unused;
    if (freopen_s(&unused, "CONOUT$", "w", stdout)) {
      _dup2(_fileno(stdout), 1);
    }
    if (freopen_s(&unused, "CONOUT$", "w", stderr)) {
      _dup2(_fileno(stdout), 2);
    }
    std::ios::sync_with_stdio();
    FlutterDesktopResyncOutputStreams();
  }
}

std::vector<std::string> GetCommandLineArguments() {
  // Convert the UTF-16 command line arguments to UTF-8 for the Engine to use.
  int argc;
  wchar_t** argv = ::CommandLineToArgvW(::GetCommandLineW(), &argc);
  if (argv == nullptr) {
    return std::vector<std::string>();
  }

  std::vector<std::string> command_line_arguments;

  // Skip the first argument as it's the binary name.
  for (int i = 1; i < argc; i++) {
    command_line_arguments.push_back(Utf8FromUtf16(argv[i]));
  }

  ::LocalFree(argv);

  return command_line_arguments;
}

std::string Utf8FromUtf16(const wchar_t* utf16_string) {
  if (utf16_string == nullptr) {
    return std::string();
  }
  // First, find the length of the string with a safe upper bound (CWE-126).
  // UNICODE_STRING_MAX_CHARS (32767) is the maximum length of a UNICODE_STRING.
  int input_length = static_cast<int>(wcsnlen(utf16_string, UNICODE_STRING_MAX_CHARS));
  // Now use that bounded length to determine the required buffer size.
  // When an explicit length is passed, WideCharToMultiByte does not include
  // the null terminator in its returned size.
  int target_length = ::WideCharToMultiByte(
      CP_UTF8, WC_ERR_INVALID_CHARS, utf16_string,
      input_length, nullptr, 0, nullptr, nullptr);
  std::string utf8_string;
  if (target_length == 0 || static_cast<size_t>(target_length) > utf8_string.max_size()) {
    return utf8_string;
  }
  utf8_string.resize(target_length);
  int converted_length = ::WideCharToMultiByte(
      CP_UTF8, WC_ERR_INVALID_CHARS, utf16_string,
      input_length, utf8_string.data(), target_length, nullptr, nullptr);
  if (converted_length == 0) {
    return std::string();
  }
  return utf8_string;
}
