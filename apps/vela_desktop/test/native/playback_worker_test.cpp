// Build with playback_transport.cpp, /std:c++17, /EHsc, /W4 and /WX.
#include "../../windows/runner/playback_transport.h"
#define VELA_WORKER_EXIT_POLICY_ONLY
#include "../../windows/runner/playback_worker.cpp"
#undef VELA_WORKER_EXIT_POLICY_ONLY

#include <algorithm>
#include <cstdio>
#include <chrono>
#include <iterator>
#include <memory>
#include <thread>

using namespace vela::playback;

#define CHECK(x) do { if (!(x)) { printf("FAIL line %d\n", __LINE__); return 1; } } while (false)

int main() {
  // The supervisor must never look up a code after closing its job.
  {
    int reads = 0;
    const auto read_code = [&] { ++reads; return true; };
    WorkerExitEvidence cancelled;
    cancelled.requested.store(true);
    CHECK(!cancelled.ReadBeforeRelease(true, true, false, read_code));
    // Even a signal between the request and release cannot prove exit order.
    CHECK(!cancelled.ReadBeforeRelease(true, true, true, read_code));
    CHECK(!cancelled.signal_first.load());
    WorkerExitEvidence failed_launch, unknown_child, live;
    CHECK(!failed_launch.ReadBeforeRelease(false, true, true, read_code));
    CHECK(!failed_launch.requested.load());
    CHECK(!unknown_child.ReadBeforeRelease(true, false, true, read_code));
    CHECK(!live.ReadBeforeRelease(true, true, false, read_code));
    CHECK(reads == 0);

    WorkerExitEvidence first_read, first_wait, unavailable;
    first_read.Signal();
    first_read.requested.store(true);
    CHECK(first_read.ReadBeforeRelease(true, true, true, read_code));
    CHECK(first_wait.ReadBeforeRelease(true, true, true, read_code));
    CHECK(!unavailable.ReadBeforeRelease(true, true, true, [] { return false; }));
    CHECK(reads == 2);
    // An earlier observation cannot replace a valid final pre-release check.
    CHECK(!first_read.ReadBeforeRelease(true, true, false, read_code));
    CHECK(!first_read.ReadBeforeRelease(true, false, true, read_code));
    CHECK(reads == 2);
  }

  CHECK(!WorkerHandle("--vela-playback-worker="));
  CHECK(!WorkerHandle("--vela-startup-probe=42"));
  CHECK(!WorkerHandle("--vela-playback-worker=-1"));
  CHECK(!WorkerHandle("--vela-playback-worker=0"));
  CHECK(!WorkerHandle("--vela-playback-worker=042"));
  CHECK(!WorkerHandle("--vela-playback-worker=18446744073709551615"));
  CHECK(!WorkerHandle("--vela-playback-worker=4 --extra"));
  CHECK(!WorkerHandle("--vela-playback-worker=18446744073709551617"));
  CHECK(WorkerHandle("--vela-playback-worker=42") == 42);

  // Exercise only a synthetic environment. Preserve the pseudo drive entry too.
  const wchar_t ordinary[] = L"=X:=fixture\0AAA=1\0USERPROFILE=unchanged\0";
  const wchar_t expected[] =
      L"=X:=fixture\0AAA=1\0DISABLE_VULKAN_OW_OVERLAY_LAYER=1\0USERPROFILE=unchanged\0";
  const wchar_t existing[] = L"=X:=fixture\0AAA=1\0disable_vulkan_ow_overlay_layer=0\0"
                             L"DISABLE_VULKAN_OW_OVERLAY_LAYER=2\0USERPROFILE=unchanged\0";
  const std::vector<wchar_t> target(std::begin(expected), std::end(expected));
  CHECK(CompatibilityBlock(ordinary) == target);
  CHECK(CompatibilityBlock(existing) == target);
  CHECK(CompatibilityBlock(target.data()) == target);
  const wchar_t overlay[] =
      L"=C:=fixture\0DISABLE_VULKAN_OW_OVERLAY_LAYER_OTHER=0\0"
      L"OBS_VULKAN_CAPTURE=keep\0RTSS_OVERLAY=keep\0STEAM_OVERLAY=keep\0"
      L"VK_INSTANCE_LAYERS=other\0VK_LOADER_LAYERS_DISABLE=user\0";
  const wchar_t isolated[] =
      L"=C:=fixture\0DISABLE_VULKAN_OW_OVERLAY_LAYER=1\0"
      L"DISABLE_VULKAN_OW_OVERLAY_LAYER_OTHER=0\0OBS_VULKAN_CAPTURE=keep\0"
      L"RTSS_OVERLAY=keep\0STEAM_OVERLAY=keep\0VK_INSTANCE_LAYERS=other\0"
      L"VK_LOADER_LAYERS_DISABLE=user\0";
  const std::vector<wchar_t> preserved(std::begin(overlay), std::end(overlay));
  CHECK(CompatibilityBlock(overlay) ==
        std::vector<wchar_t>(std::begin(isolated), std::end(isolated)));
  CHECK(std::equal(preserved.begin(), preserved.end(), overlay));

  auto commands = std::make_unique<Page>();
  auto events = std::make_unique<Page>();
  Endpoint parent(*commands, *events), worker(*events, *commands);
  std::vector<uint8_t> data(kPacketLimit + 1, 0x31), received(kPacketLimit);
  CHECK(!parent.Read(received.data(), kPacketLimit));
  CHECK(!worker.Read(received.data(), kPacketLimit));
  CHECK(parent.Send(nullptr, 1) == -1);
  CHECK(parent.Send(data.data(), 0) == -1);
  CHECK(parent.Send(data.data(), -1) == -1);
  CHECK(parent.Send(data.data(), kPacketLimit + 1) == -1);
  CHECK(worker.Read(nullptr, kPacketLimit) == -1);
  CHECK(worker.Read(received.data(), -1) == -1);

  // Saturate one direction. Do not lose a full-size packet or stall reverse traffic.
  int count = 0;
  while (count < 32) {
    data.front() = static_cast<uint8_t>(count);
    const auto rc = parent.Send(data.data(), kPacketLimit);
    if (rc == 0) break;
    CHECK(rc == 1);
    ++count;
  }
  CHECK(count > 0 && count < 32);
  CHECK(worker.Send(data.data(), 1) == 1);
  CHECK(parent.Read(received.data(), kPacketLimit) == 1 && received[0] == count);
  CHECK(worker.Read(received.data(), kPacketLimit - 1) == -1);
  for (int i = 0; i < count; ++i) {
    CHECK(worker.Read(received.data(), kPacketLimit) == kPacketLimit);
    CHECK(received.front() == i && received.back() == 0x31);
  }
  CHECK(worker.Read(received.data(), kPacketLimit) == 0);

  // Header split and body split at the physical ring boundary, both directions.
  for (int i = 0; i < 50; ++i) {
    const int bytes = kPacketLimit - 9;
    data[0] = static_cast<uint8_t>(i);
    data[bytes - 1] = static_cast<uint8_t>(i + 1);
    CHECK(parent.Send(data.data(), bytes) == 1);
    CHECK(worker.Send(data.data(), bytes) == 1);
    for (auto* side : {&worker, &parent}) {
      CHECK(side->Read(received.data(), kPacketLimit) == bytes);
      CHECK(received.front() == i && received[bytes - 1] == i + 1);
    }
  }

  // A read-only peer cannot rewrite the writer's published tail. Reject
  // malformed sequence/length and out-of-window cursors before indexing.
  auto left = std::make_unique<Page>();
  auto right = std::make_unique<Page>();
  Endpoint tx(*left, *right), rx(*right, *left);
  CHECK(tx.Send(data.data(), 1) == 1);
  const auto tail = left->written.load();
  left->written.store(1);
  CHECK(rx.Read(received.data(), kPacketLimit) == -1);
  left->written.store(UINT32_MAX);
  CHECK(rx.Read(received.data(), kPacketLimit) == -1);
  left->written.store(tail);
  left->bytes[0] ^= 0xff;
  CHECK(rx.Read(received.data(), kPacketLimit) == -1);
  left->bytes[0] ^= 0xff;
  left->bytes[4] ^= 0xff;
  CHECK(rx.Read(received.data(), kPacketLimit) == -1);
  left->bytes[4] ^= 0xff;
  CHECK(rx.Read(received.data(), kPacketLimit) == 1);
  right->consumed.store(tail + 1);
  CHECK(tx.Send(data.data(), 1) == -1);

  // Cross both the 32-bit counter and ring boundaries in the header.
  left->written.store(UINT32_MAX - 2);
  right->consumed.store(UINT32_MAX - 2);
  CHECK(tx.Send(data.data(), 17) == 1);
  CHECK(rx.Read(received.data(), kPacketLimit) == 17);
  CHECK(received.front() == data.front() && received[16] == data[16]);
  CHECK(rx.Read(received.data(), kPacketLimit) == 0);

  // A new generation has no outstanding ACK or queued data from the prior pair.
  auto fresh = std::make_unique<Page>();
  auto reply = std::make_unique<Page>();
  Endpoint next(*fresh, *reply), responder(*reply, *fresh);
  CHECK(!next.Read(received.data(), kPacketLimit));
  std::atomic<bool> ok{true};
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(4);
  std::thread receive([&] {
    uint32_t i = 0;
    while (i < 30000 && ok) {
      uint32_t value = 0;
      const auto size = responder.Read(reinterpret_cast<uint8_t*>(&value), sizeof(value));
      if (size == 0) {
        if (std::chrono::steady_clock::now() >= deadline) ok = false;
        std::this_thread::yield();
      } else if (size != 4 || value != i++) {
        ok = false;
      }
    }
  });
  for (uint32_t i = 0; i < 30000 && ok; ++i) {
    if (next.Send(reinterpret_cast<const uint8_t*>(&i), sizeof(i)) != 1) ok = false;
  }
  receive.join();
  CHECK(ok);
  puts("playback worker transport passed");
  return 0;
}
