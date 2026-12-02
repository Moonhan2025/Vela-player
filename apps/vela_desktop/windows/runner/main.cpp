#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Single-instance guard: a second Vela process would spawn a second Plan B
  // video-host popup window that leaks a stale black patch over the desktop.
  // The mutex stays session-local on purpose: an agent/service session must
  // not block the interactive user's instance.
  HANDLE instance_mutex =
      ::CreateMutexW(nullptr, TRUE, L"VelaDesktopSingleInstanceMutex");
  if (instance_mutex == nullptr) {
    PlanBLog(L"single-instance: CreateMutex failed err=%lu", ::GetLastError());
  } else if (::GetLastError() == ERROR_ALREADY_EXISTS) {
    HWND existing = ::FindWindowW(L"VELA_RUNNER_WIN32_WINDOW", nullptr);
    const bool hung = existing != nullptr && ::IsHungAppWindow(existing);
    PlanBLog(L"single-instance: duplicate launch, existing=%p hung=%d",
             existing, hung ? 1 : 0);
    if (existing != nullptr) {
      if (hung) {
        ::MessageBoxW(
            nullptr,
            L"Vela is already running but is not responding.\n"
            L"Please end vela_desktop.exe in Task Manager and try again.",
            L"Vela", MB_OK | MB_ICONWARNING | MB_SETFOREGROUND);
      } else {
        if (::IsIconic(existing)) {
          ::ShowWindow(existing, SW_RESTORE);
        }
        ::SetForegroundWindow(existing);
        ::FlashWindow(existing, TRUE);
      }
    } else {
      // The first instance may still be creating its window; give it a moment
      // before giving up, but do not block the user's launch with a dialog.
      for (int attempt = 0; attempt < 40 && existing == nullptr; ++attempt) {
        ::Sleep(50);
        existing = ::FindWindowW(L"VELA_RUNNER_WIN32_WINDOW", nullptr);
      }
      if (existing != nullptr && !::IsHungAppWindow(existing)) {
        if (::IsIconic(existing)) {
          ::ShowWindow(existing, SW_RESTORE);
        }
        ::SetForegroundWindow(existing);
      }
    }
    ::CloseHandle(instance_mutex);
    return EXIT_SUCCESS;
  }

  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  const Win32Window::Size size(1280, 720);
  HMONITOR monitor = ::MonitorFromPoint(POINT{0, 0}, MONITOR_DEFAULTTOPRIMARY);
  RECT work_area{0, 0, static_cast<LONG>(size.width),
                 static_cast<LONG>(size.height)};
  MONITORINFO mi{};
  mi.cbSize = sizeof(mi);
  if (monitor != nullptr && ::GetMonitorInfoW(monitor, &mi)) {
    work_area = mi.rcWork;
  } else {
    ::SystemParametersInfoW(SPI_GETWORKAREA, 0, &work_area, 0);
  }
  const UINT dpi =
      monitor != nullptr ? ::FlutterDesktopGetDpiForMonitor(monitor) : 96;
  const double scale_factor = dpi > 0 ? (dpi / 96.0) : 1.0;
  const long work_w = work_area.right - work_area.left;
  const long work_h = work_area.bottom - work_area.top;
  const long win_w = static_cast<long>(size.width * scale_factor);
  const long win_h = static_cast<long>(size.height * scale_factor);
  long phys_x = work_area.left + (work_w - win_w) / 2;
  long phys_y = work_area.top + (work_h - win_h) / 2;
  if (phys_x < work_area.left) phys_x = work_area.left;
  if (phys_y < work_area.top) phys_y = work_area.top;
  const long logical_x_raw = static_cast<long>(phys_x / scale_factor);
  const long logical_y_raw = static_cast<long>(phys_y / scale_factor);
  const unsigned int logical_x =
      logical_x_raw > 0 ? static_cast<unsigned int>(logical_x_raw) : 0u;
  const unsigned int logical_y =
      logical_y_raw > 0 ? static_cast<unsigned int>(logical_y_raw) : 0u;
  Win32Window::Point origin(logical_x, logical_y);
  if (!window.Create(L"Vela", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  // The danmu_api sidecar is spawned as a child of this process; Windows does
  // not reap children when the parent exits. Terminate it on normal shutdown so
  // it cannot keep port 9321 or lock files during an uninstall/update.
  TerminateChildProcesses();
  return EXIT_SUCCESS;
}
