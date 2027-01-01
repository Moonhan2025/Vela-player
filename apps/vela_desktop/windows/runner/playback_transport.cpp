#include "playback_transport.h"

#include <algorithm>
#include <charconv>
#include <cstring>
#include <cwchar>
#include <iterator>

namespace vela::playback {
namespace {
struct Packet {
  uint32_t length;
  uint32_t sequence;
};
constexpr uint32_t kHeader = sizeof(Packet);

void Store(Page& page, uint32_t offset, const void* bytes, uint32_t length) {
  const uint32_t pos = offset % kCapacity;
  const uint32_t first = std::min(length, kCapacity - pos);
  std::memcpy(page.bytes + pos, bytes, first);
  if (first < length) {
    std::memcpy(page.bytes, static_cast<const uint8_t*>(bytes) + first, length - first);
  }
}

void Load(const Page& page, uint32_t offset, void* bytes, uint32_t length) {
  const uint32_t pos = offset % kCapacity;
  const uint32_t first = std::min(length, kCapacity - pos);
  std::memcpy(bytes, page.bytes + pos, first);
  if (first < length) {
    std::memcpy(static_cast<uint8_t*>(bytes) + first, page.bytes, length - first);
  }
}
}  // namespace

uintptr_t WorkerHandle(std::string_view arg) {
  if (arg.substr(0, kWorkerPrefix.size()) != kWorkerPrefix) return 0;
  arg.remove_prefix(kWorkerPrefix.size());
  if (arg.empty() || arg.front() == '0') return 0;
  uintptr_t value = 0;
  const auto end = arg.data() + arg.size();
  const auto parsed = std::from_chars(arg.data(), end, value);
  return parsed.ec == std::errc{} && parsed.ptr == end && value != UINTPTR_MAX
             ? value : 0;
}

std::vector<wchar_t> CompatibilityBlock(const wchar_t* original) {
  constexpr wchar_t option[] = L"DISABLE_VULKAN_OW_OVERLAY_LAYER=1";
  constexpr size_t prefix = std::size(option) - 2;  // Include the '='.
  std::vector<wchar_t> block;
  bool added = false;
  auto append = [&] {
    block.insert(block.end(), std::begin(option), std::end(option));
    added = true;
  };
  for (const wchar_t* p = original; *p; p += std::wcslen(p) + 1) {
    const int order = _wcsnicmp(p, option, prefix);
    if (order == 0) continue;
    if (!added && order > 0) append();
    block.insert(block.end(), p, p + std::wcslen(p) + 1);
  }
  if (!added) append();
  block.push_back(0);
  return block;
}

int32_t Endpoint::Send(const uint8_t* bytes, int32_t size) {
  if (!bytes || size < 1 || size > kPacketLimit) return -1;
  const uint32_t tail = tx_.written.load(std::memory_order_relaxed);
  const uint32_t pending = tail - rx_.consumed.load(std::memory_order_acquire);
  if (pending > kCapacity) return -1;
  const auto length = static_cast<uint32_t>(size);
  if (kHeader + length > kCapacity - pending) return 0;
  const Packet header{length, ++sent_};
  Store(tx_, tail, &header, kHeader);
  Store(tx_, tail + kHeader, bytes, length);
  tx_.written.store(tail + kHeader + length, std::memory_order_release);
  return 1;
}

int32_t Endpoint::Read(uint8_t* out, int32_t capacity) {
  if (!out || capacity < 1) return -1;
  const uint32_t head = tx_.consumed.load(std::memory_order_relaxed);
  const uint32_t pending = rx_.written.load(std::memory_order_acquire) - head;
  if (!pending) return 0;
  if (pending < kHeader || pending > kCapacity) return -1;
  Packet header{};
  Load(rx_, head, &header, kHeader);
  if (header.sequence != received_ + 1 || !header.length ||
      header.length > static_cast<uint32_t>(kPacketLimit) ||
      header.length > static_cast<uint32_t>(capacity) ||
      header.length > pending - kHeader) return -1;
  Load(rx_, head + kHeader, out, header.length);
  ++received_;
  tx_.consumed.store(head + kHeader + header.length, std::memory_order_release);
  return static_cast<int32_t>(header.length);
}
}  // namespace vela::playback
