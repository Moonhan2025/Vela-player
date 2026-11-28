# Upstream Baselines & Modification Manifest

This document tracks the exact upstream versions and file-level modifications maintained in **Vela (`v0.1`)**, so future upstream merges remain auditable.

---

## 1. `uosc` (`packages/ui-bili-uosc/scripts/uosc/`)

- **Upstream**: `https://github.com/tomasklaen/uosc`
- **Baseline Version**: `5.13.0`
- **License**: **LGPL-2.1** (see `packages/ui-bili-uosc/LICENSE.LGPL-2.1`)
- **Excluded Binaries**: `bin/` (`ziggy-windows.exe`, `ziggy-linux`, `ziggy-darwin`) is excluded from Git and preserved in the target runtime folder by `scripts/sync-to-runtime.ps1`.

### Newly Added Elements (4 files)
- `elements/TimeDisplay.lua` — Bottom-left `current / total` duration display with click toggle
- `elements/DanmakuPill.lua` — Centered Bilibili-style quick danmaku send pill button
- `elements/TextButton.lua` — Text action buttons (real-time upscale slot label, speed menu + wheel, subtitles, episodes) with hover/click scale micro-animations (fixed `+85s` skip-OP button hidden in default `uosc.conf`)
- `elements/VolumeButton.lua` — Compact bottom-bar volume button with hover scale animation and pop-up slider

### Modified Upstream Files (10 files)
- `main.lua` — Heatmap integration, custom element registration, Bilibili-style theme defaults & hooks
- `elements/TopBar.lua` — Bilibili desktop visual adjustments and Windows FFI native title-bar window dragging
- `elements/Controls.lua` — Layout support for new elements (`time`, `danmaku_pill`, `text:*`, `aji_btn`, `speed_btn`, `volume_btn`)
- `elements/Timeline.lua` — `above_controls` layout, pink scrubber, dual-tone heatmap rendering, compact thumbnail styling without heavy gray border/chapter clutter
- `elements/Element.lua` — 0.4s hover tooltip delay & z-order/animation support
- `elements/PauseIndicator.lua` — Replaced full-screen dimming with corner Bilibili TV fade-in/out badge
- `elements/Button.lua` — Hover & click scale micro-animations, settings gear rotation, and tooltip refinement
- `elements/Volume.lua` — Adapted for `VolumeButton` pop-up integration
- `lib/utils.lua` — Damping/smoothing animation utilities (`220ms`) and helpers
- `lib/ass.lua` — Rendering helpers and 0.16s cubic ease-out animated tooltip layer

---

## 2. `uosc_danmaku` (`packages/danmaku-engine/scripts/uosc_danmaku/`)

- **Upstream**: `https://github.com/Tony15246/uosc_danmaku`

### Modified Upstream Files (5 files)
- `main.lua` — 120-bucket dynamic-range danmaku density heatmap (`p10`/`p98` normalization) pushed to `uosc`, multi-source matching orchestration, local `user-danmaku/<md5>.json` persistence, send-danmaku commands
- `modules/menu.lua` — Interactive menus for sending danmaku, managing sources, and heatmap/danmaku integration
- `modules/render.lua` — Smooth 120Hz danmaku redraw pacing without `vf_fps` frame-drop overhead, plus Bilibili-style animated slide-in toast notifications
- `sites/bilibili.lua` — Bilibili danmaku fetch & write-back POST support using `bili_jct` from `cookies.txt`
- `apis/dandanplay.lua` — Parallel multi-server matching & aggregator handling adjustments

---

## 3. `thumbfast` (`packages/mpv-bootstrap/scripts/thumbfast.lua`)

- **Upstream**: `https://github.com/po5/thumbfast`
- **Status**: `thumbfast.lua` is unmodified; `packages/mpv-bootstrap/script-opts/thumbfast.conf` sets compact HiDPI thumbnail dimensions (`138x78`) and clears `mpv_path=` in Git (auto-populated at runtime sync for `mpv.net` hosts).

---

## 4. `packages/aji-bridge/scripts/`

- `animejanai_uosc_menu.lua` — AnimeJaNai uosc slot menu integration; syncs live active profile label to `user-data/aji/profile` for `TextButton` / `aji_btn` display and adds `[slot_3]` (`V3.1Sharp1 Balanced`) support.
- `animejanai_rife_sync.lua` — Original Vela MIT script; automatically switches `video-sync=audio` & `interpolation=no` when a RIFE frame-interpolation slot is active, and restores `display-resample` + `interpolation=yes` + `tscale=oversample` on non-RIFE slots.
