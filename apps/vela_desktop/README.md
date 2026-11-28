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

## Build

```powershell
apps/vela_desktop/scripts/build_windows.ps1 -Config Debug -Offline -FlutterBin "H:\Tools\flutter\bin\flutter.bat"
```

The script stops a running `vela_desktop.exe` first (LNK1168), injects the local
`libmpv-2.dll`, removes bundled ANGLE Vulkan loaders, and mirrors the local runtime
config plus vendored danmaku assets into the build output.
