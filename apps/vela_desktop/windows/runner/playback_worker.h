#ifndef RUNNER_PLAYBACK_WORKER_H_
#define RUNNER_PLAYBACK_WORKER_H_

#include <windows.h>
#include <functional>
#include <memory>
#include <string_view>
#include "playback_transport.h"

namespace vela::playback {

constexpr UINT kWorkerHandshake = WM_APP + 0x11C;
constexpr ULONGLONG kStopBudgetMs = 1500;
using Handle = std::unique_ptr<void, decltype(&CloseHandle)>;

// Both roles run only this executable. The caller owns the job until exit.
// Only playback starts suspended, to install its single return channel.
struct Child {
  Handle job{nullptr, CloseHandle};
  Handle process{nullptr, CloseHandle};
  Handle thread{nullptr, CloseHandle};
  DWORD pid = 0;

  bool Prepare();
  bool Start(HANDLE mapping, bool playback, bool compatibility,
             const std::function<bool()>& current);
};

int RunPlaybackWorker(std::string_view argument);
void RegisterHost(HWND window, HWND video);
bool ConfirmWorker(WPARAM pid, LPARAM video);
int StopForWindowClose();

}  // namespace vela::playback

extern "C" {
__declspec(dllexport) int32_t __cdecl VelaWorkerStart(int64_t wid, int32_t compatibility);
__declspec(dllexport) int64_t __cdecl VelaWorkerWindow();
__declspec(dllexport) uint8_t* __cdecl VelaWorkerBuffer();
__declspec(dllexport) int32_t __cdecl VelaWorkerSend(const uint8_t* bytes, int32_t size);
__declspec(dllexport) int32_t __cdecl VelaWorkerRead(uint8_t* out, int32_t capacity);
__declspec(dllexport) int32_t __cdecl VelaWorkerClose();
}

#endif  // RUNNER_PLAYBACK_WORKER_H_
