// Standalone native regression for the close policy shared by all pickers.
#include "../../windows/runner/flutter_window.h"
#include <cstdio>

#define CHECK(x) do { if (!(x)) { printf("FAIL line %d\n", __LINE__); return 1; } } while (false)

int main() {
  RunnerCloseState close;
  CHECK(!close.allowed);
  close.Disable();
  CHECK(!close.Accept(false));
  CHECK(!close.Accept(true));  // Enabled within Show(), before its reply.
  CHECK(!close.AfterDispatch(true));  // No replay of unsolicited close.
  CHECK(close.Accept(true));
  CHECK(close.RequestOnce());
  CHECK(!close.RequestOnce());
  CHECK(close.Approve(true));
  CHECK(!close.Approve(true));
  CHECK(close.Accept(true));
  CHECK(close.Accept(true));  // Flutter can consume and reissue WM_CLOSE.
  CHECK(!close.AfterDispatch(true));

  close = {};
  close.Disable();
  const auto previous = close.Reenable();
  CHECK(!close.AfterDispatch(true));  // A queued WM_CLOSE precedes the marker.
  CHECK(!close.Accept(true));
  close.Disable();
  const auto latest = close.Reenable();
  close.Observe(previous);
  CHECK(!close.AfterDispatch(true));
  CHECK(!close.Accept(true));
  close.Observe(latest);
  CHECK(!close.Accept(true));  // Marker arrived inside a nested loop.
  CHECK(!close.AfterDispatch(true));
  CHECK(close.Accept(true));

  close = {};
  CHECK(!close.Accept(false));  // Disabled before receiving WM_ENABLE.
  CHECK(!close.Approve(false));
  close.Disable();
  CHECK(!close.AfterDispatch(false));
  const auto approved = close.Reenable();
  CHECK(!close.AfterDispatch(true));
  close.Observe(approved);
  CHECK(!close.Approve(true));
  CHECK(!close.Accept(true));
  CHECK(close.AfterDispatch(true));
  CHECK(!close.AfterDispatch(true));
  CHECK(close.allowed);
  close.Disable();  // A second picker overtakes the posted WM_CLOSE.
  CHECK(!close.Accept(false));
  CHECK(close.AfterDispatch(true));
  CHECK(close.Accept(true));

  close.Disable();
  CHECK(!close.Accept(true));
  close = {};  // HWND destroyed with a pending approved request.
  CHECK(!close.AfterDispatch(true));
  CHECK(!close.allowed);
  CHECK(close.RequestOnce());
  puts("native close policy passed");

  StartupProbePacket packet{};
  CHECK(!packet.Complete(0));
  packet.size = 1;
  CHECK(!packet.Complete(0));
  packet.marker = StartupProbePacket::kReady;
  CHECK(!packet.Complete(0xc0000409));
  CHECK(packet.Complete(0));
  packet.size = 0;
  CHECK(!packet.Complete(0));
  packet.size = sizeof(packet.payload);
  CHECK(packet.Complete(0));
  ++packet.size;
  CHECK(!packet.Complete(0));
  puts("native probe boundary passed");
  StartupProbeMode mode;
  CHECK(mode.Request(false, false));
  CHECK(!mode.Request(true, true));
  CHECK(!mode.compatibility);
  CHECK(mode.Request(true, false));
  CHECK(mode.compatibility);
  CHECK(mode.Request(true, true));
  CHECK(!mode.Request(false, true));
  CHECK(mode.compatibility);
  CHECK(mode.Request(false, false));
  CHECK(!mode.compatibility);
  puts("native probe mode separation passed");
  return 0;
}
