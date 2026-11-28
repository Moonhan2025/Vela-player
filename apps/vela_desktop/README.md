# vela_desktop

Vela desktop shell (Stage 1 M2 Plan B: native Vulkan `wid` video host + transparent Flutter HUD).

## Danmaku renderer (Flutter vs classic mpv OSD)

`vela_runtime.json` (machine-local, gitignored) selects the renderer at startup:

```json
{
  "danmakuRenderer": "flutter",
  "mpvLogFile": ""
}
```

- `flutter` (default): the 120Hz+ transparent Flutter canvas overlay draws danmaku.
- `mpv`: enables the vendored `uosc_danmaku` 2.2.0 script (MIT) inside libmpv, so
  danmaku is rendered as ASS events by the Plan B video host. The Flutter overlay is
  disabled to avoid double danmaku; title bar, Flutter OSD, settings and diagnostics
  stay unchanged.

Restart the app after changing `danmakuRenderer`. `inject_runtime.ps1` copies the
script and `script-opts/uosc_danmaku.conf` from `packages/danmaku-engine/` into the
gitignored build `portable_config` directory; nothing machine-specific is committed.

Classic-mode known limits: the Plan B host window does not receive keyboard/mouse
input, so `uosc_danmaku`'s own hotkeys and right-click search menus are unavailable.
Use Vela's Flutter `Ctrl+D` search/bind dialog instead; the matched episode id is
forwarded to the mpv script via `script-message`. The uosc control bar is not ported.

## Danmaku sources & style parity

Both renderers share one server list: the optional `danmuApiServers` override in
`vela_runtime.json` (machine-local), otherwise the `api_server` line from the
injected `script-opts/uosc_danmaku.conf` (dandanplay-compatible proxy first, local
`danmu_api` sidecar second). The Flutter pipeline mirrors the script's matching:

- 16MB MD5 + filename match per server, then a season-aware search fallback that
  maps absolute episode numbers onto season-local ones (S1 = 14 episodes, so
  absolute 20 → season 2 episode 6) using the official `episodeCount`, not the
  bangumi episode array length (which includes SP/OVA and shifts the mapping).
- Among episode-number-verified candidates the richest comment pool wins;
  server-side hash/filename "matches" are only used when no episode number is
  available (movies). The winning server URL is forwarded to the classic script
  as the 4th `load-danmaku` argument so both renderers bind the same episode
  (e.g. Koori no Jouheki 20 → 「冰之城墙 第二季 · 第6话 文化祭」, 1807 comments
  after merge, identical to the mpv.net reference).

The Flutter overlay uses a fixed logical font size by default (28px at 100%,
so windowed and fullscreen stay visually consistent); enable the
「弹幕随屏幕缩放」 switch to scale with the stage height like the ASS renderer.
Outline 1 and logarithmic merge growth are kept, and the classic script uses a
36px fontsize at 1080p for a comparable look.
Outlines use four-direction offset glyphs instead of stroked text painters:
stroke text re-rasterizes glyph paths every frame and dropped dense scenes to
~45 FPS, while offset glyphs keep the overlay at display refresh rate (160 Hz
measured in Profile). Danmaku shadows are disabled in both renderers.

Comment fetches use `chConvert=1`, i.e. all Traditional Chinese danmaku are
converted to Simplified by the API layer (the classic script already sets the
same option).

## Danmaku settings, gestures and fullscreen

- The in-player `弹幕` popover mirrors the 弹弹play panel: type filters
  (滚动 / 固定 / 彩色 / 高级 placeholder), 显示区域, 不透明度, 弹幕字号,
  弹幕速度, 弹幕随屏幕缩放, 防挡字幕, blocked keywords (comma separated) and
  the mounted-source list with per-source offsets. Settings apply live and the
  popover animates in/out.
- The bottom control bar follows the Bilibili fullscreen layout: a full-width
  gradient strip with a flat icon row (play/time, danmaku on-off + settings,
  send capsule, quality/rate pills, volume, diagnostics, fullscreen) that
  fades and slides away after 3s of inactivity — even while paused. In that
  hidden state a TV-style pause badge sits bottom-right and resumes playback
  when clicked.
- Hold the left mouse button on the video, or hold the Right arrow key, to
  play at 2x (a `» 2x 快进中` badge appears); release restores the previous
  rate. A short Right-arrow tap seeks +5 s. Danmaku font size is adjustable
  from 30% to 200%, and lanes keep a 1.24x font pitch for airy spacing.
- Fullscreen is one click (OSD button, F11/F or double-click on the stage):
  the custom title bar hides immediately and the window covers `rcMonitor`;
  F11/Escape toggles back.
- Vela is single-instance: launching it again restores and focuses the
  existing window instead of spawning a second Plan B video host.
- Danmaku sprites are composited opaquely once and drawn at the configured
  opacity as a group (libass `\alpha` semantics), so the fill stays bright
  while the outline only rims the glyph. The transparent stage hole carries
  alpha=1 and the runner invalidates the window after host syncs, which
  clears stale DWM black patches on Win11 24H2.

## Build

```powershell
apps/vela_desktop/scripts/build_windows.ps1 -Config Debug -Offline -FlutterBin "<flutter-root>\bin\flutter.bat"
```

The script stops a running `vela_desktop.exe` first (LNK1168), injects the local
`libmpv-2.dll`, removes bundled ANGLE Vulkan loaders, and mirrors the local runtime
config plus vendored danmaku assets into the build output.
