#ifndef RUNNER_PLAYBACK_TRANSPORT_H_
#define RUNNER_PLAYBACK_TRANSPORT_H_

#include <atomic>
#include <cstdint>
#include <string_view>
#include <vector>

namespace vela::playback {

inline constexpr std::string_view kWorkerPrefix = "--vela-playback-worker=";
inline constexpr int32_t kPacketLimit = 1048576;
inline constexpr uint32_t kCapacity = 4U * kPacketLimit;
static_assert(std::atomic<uint32_t>::is_always_lock_free);
static_assert((kCapacity & (kCapacity - 1)) == 0);

uintptr_t WorkerHandle(std::string_view arg);
std::vector<wchar_t> CompatibilityBlock(const wchar_t* original);

// Parent writes the launch record once, before resuming the child. Each
// direction then has a single writer and a read-only view in the other process.
// Acknowledgements are written to the consumer's own outbound page.
struct Launch {
  uint32_t version = 0;
  uint32_t parent = 0;
  uint32_t child = 0;
  uintptr_t window = 0;
  uintptr_t video = 0;
  uintptr_t response = 0;
};

struct Page {
  Launch launch;
  std::atomic<uint32_t> written{0};
  std::atomic<uint32_t> consumed{0};
  uint8_t bytes[kCapacity];
};

// Fresh endpoints and backing sections for every worker. Packet sequence
// and byte positions are monotonic modulo 2^32 within this connection.
class Endpoint {
 public:
  Endpoint(Page& outgoing, const Page& incoming)
      : tx_(outgoing), rx_(incoming) {}
  int32_t Send(const uint8_t* bytes, int32_t size);
  int32_t Read(uint8_t* out, int32_t capacity);

 private:
  Page& tx_;
  const Page& rx_;
  uint32_t sent_ = 0;
  uint32_t received_ = 0;
};

}  // namespace vela::playback

#endif  // RUNNER_PLAYBACK_TRANSPORT_H_
