# Upstream Baselines & Modification Manifest

This document records upstream baselines and local modifications for **Vela (`v1.0.1 / 1.0.1+27`)**. Sections 1–4 cover the legacy Lua sources kept in this repository. The Windows desktop packages exclude the legacy `uosc_danmaku` renderer, its configuration and its history file. See [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) for the Windows runtime inventory.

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
- **License**: **MIT**

### Modified Upstream Files (5 files)
- `main.lua` — 120-bucket dynamic-range danmaku density heatmap (`p10`/`p98` normalization) pushed to `uosc`, multi-source matching orchestration, local `user-danmaku/<md5>.json` persistence, send-danmaku commands
- `modules/menu.lua` — Interactive menus for sending danmaku, managing sources, and heatmap/danmaku integration
- `modules/render.lua` — Smooth 120Hz danmaku redraw pacing without `vf_fps` frame-drop overhead, plus Bilibili-style animated slide-in toast notifications
- `sites/bilibili.lua` — Bilibili danmaku fetch & write-back POST support using `bili_jct` from `cookies.txt`
- `apis/dandanplay.lua` — Parallel multi-server matching & aggregator handling adjustments

---

## 3. `thumbfast` (`packages/mpv-bootstrap/scripts/thumbfast.lua`)

- **Upstream**: `https://github.com/po5/thumbfast`
- **License**: **MPL-2.0**
- **Status**: `thumbfast.lua` is unmodified; `packages/mpv-bootstrap/script-opts/thumbfast.conf` sets compact HiDPI thumbnail dimensions (`138x78`) and clears `mpv_path=` in Git (auto-populated at runtime sync for `mpv.net` hosts).

---

## 4. `packages/aji-bridge/scripts/`

- `animejanai_uosc_menu.lua` — AnimeJaNai uosc slot menu integration; syncs live active profile label to `user-data/aji/profile` for `TextButton` / `aji_btn` display and adds `[slot_3]` (`V3.1Sharp1 Balanced`) support.
- `animejanai_rife_sync.lua` — Original Vela MIT script; automatically switches `video-sync=audio` & `interpolation=no` when a RIFE frame-interpolation slot is active, and restores `display-resample` + `interpolation=yes` + `tscale=oversample` on non-RIFE slots.

---

## 5. `danmu_api` (`sidecars/danmu-api/` launchers + packaged `danmu_api/` tree)

- **Upstream**: `https://github.com/huangxd-/danmu_api`
- **License**: **AGPL-3.0** ([LICENSES/AGPL-3.0.txt](LICENSES/AGPL-3.0.txt); the packaged copy also ships `danmu_api/LICENSE`)
- **Baseline Snapshot**: upstream source of **2026-11** — **no commit hash pinned** (see below)
- **Modification Record**: `sidecars/danmu-api/apply_portable_hardening.ps1` (idempotent, anchor-based)

### Snapshot provenance and version pinning

This repository does not vendor the sidecar source. The portable package is
built from a local source archive that carries **no git metadata** (no `.git`
directory), so no commit, tag or branch can be recorded here. The snapshot is
pinned by month plus upstream URL only; re-validating or rebuilding it means:

1. obtaining the then-current `huangxd-/danmu_api` source,
2. running `apply_portable_hardening.ps1` against it — the script aborts when a
   patch anchor is missing or ambiguous, which is the signal that upstream has
   moved and the snapshot needs re-review,
3. keeping `LICENSES/AGPL-3.0.txt` and the packaged `danmu_api/LICENSE`
   compatible with the upstream `LICENSE`.

A commit hash can be added above once the snapshot is fetched with `git clone`
(or the upstream release tag is captured at download time).

### Modified Upstream Files (portable hardening)

- `danmu_api/utils/server-listen-util.js` — binds `127.0.0.1` by default (`DANMU_API_HOST` can still opt into `::` / `0.0.0.0`)
- `danmu_api/server.js` — the unauthenticated forwarder on port 5321 requires explicit `DANMU_API_ENABLE_PROXY=1`. Setting `PROXY_URL` alone no longer starts it.
- M3 outbound requests use `VELA_OUTBOUND_PROXY_URL` independently of the forwarder. The HTTP adapter checks direct URLs and redirect hops against the allowlist and SSRF rules. HTTP, HTTPS and SOCKS5H proxies resolve hostnames remotely, so local DNS checks are skipped for those routes while forbidden hosts and literal addresses remain blocked. Direct and SOCKS5 routes use local DNS checks.
- Local management routes under `/_vela/admin/` require a loopback client and the `x-vela-admin-token` header matching `VELA_ADMIN_TOKEN`. Log filtering redacts the token, proxy credentials and direct URLs.
- `danmu_api/apis/dandan-api.js` — per-source 6s deadline (`DANMU_API_SOURCE_TIMEOUT_MS`) and a 10 minute breaker after two consecutive failures
- `danmu_api/apis/dandan-api.js` — `/api/v2/search/anime` without `keyword` returns HTTP 400 instead of a server error
- Vela added an optional managed search stream in `danmu_api/server.js` and `danmu_api/worker.js`. The `apis/dandan-api.js` changes report each source as it finishes. The `utils/cache-util.js` changes keep episode IDs for active selections separate from other results. The standard JSON route remains available.
- Build pruning — dev-only packages (`esbuild`, `drizzle-orm`, `@electric-sql/pglite`) and deploy manifests are dropped from the packaged copy

### M4 managed launch (desktop adapter)

`apps/vela_desktop/lib/src/danmaku/sidecar_process_lifecycle.dart` probes IPv4 and IPv6 loopback for conflicts and checks service identity before reusing an existing listener. On conflict it selects a free port and passes `DANMU_API_HOST=127.0.0.1` and a dynamic `DANMU_API_PORT` to the child. The launcher clears `PROXY_URL`, sets `DANMU_API_ENABLE_PROXY=0` and supplies the outbound proxy and management token through the child environment. The active endpoint is scoped to this run. Runtime JSON files stay unchanged.

---

## 6. `OpenCC` (`packages/vela_core/lib/src/danmaku/danmaku_character_pairs.dart`)

- **Upstream**: `https://github.com/BYVoid/OpenCC` (`v1.4.2`)
- **License**: **Apache-2.0** (bundled as `LICENSES/OpenCC-APACHE-2.0.txt`; repository notice in `packages/vela_core/LICENSE-OpenCC`)
- **Usage**: Offline Simplified/Traditional danmaku character mapping tables derived from `STCharacters.txt` and `TSCharacters.txt`.

---

## 7. `AnimeJaNai` Official Manifest (Metadata Only, Zero Rehost)

- **Upstream**: AnimeJaNai official release manifest pinned at **`3.12.5`**
- **Integrity & Distribution**: Records metadata and **3/3 verified SHA-256** digests only; no binaries, models, or runtime archives are bundled or rehosted (zero Rehost; on-demand download and local SHA-256 verification only).
- **License Status**: **TensorRT Runtime and RIFE component licenses remain explicitly `unresolved`.**

---

## 8. SQLite (Windows desktop storage)

- **Bindings**: [sqlite3 3.9.3](https://pub.dev/packages/sqlite3/versions/3.9.3), locked in `apps/vela_desktop/pubspec.lock` and used only by the desktop adapter. See [MIT license](LICENSES/sqlite3-MIT.txt).
- **Native asset**: The package build hook supplies SQLite 3.54.1 for Windows x64. The packaging script checks both the SHA-256 of `sqlite3.dll` and its Flutter Native Assets mapping. The [runtime inventory](THIRD_PARTY_LICENSES.md) records the download URL, expected digest and public-domain notice.

---

## 9. HTML5 parser (`html` / `csslib`)

- **Packages**: `html 0.15.7` and its `csslib 1.0.2` dependency, locked in `apps/vela_desktop/pubspec.lock` and resolved from the Dart Pub cache.
- **License**: **BSD-3-Clause** style terms (see each package's `LICENSE`; html is Copyright 2006-2012 The Authors / Google LLC Dart port, csslib is Copyright 2013 the Dart project authors).
- **Usage**: Read-only tolerant HTML5 DOM parsing for user-supplied stream rule pages, feeding the unified lightweight XPath evaluator; no script execution, no external site content is bundled.

---

## 10. Microsoft WebView2 Loader

The Windows runner links `WebView2LoaderStatic.lib` from [Microsoft.Web.WebView2 1.0.4402.50](https://www.nuget.org/packages/Microsoft.Web.WebView2/1.0.4402.50) to handle pages that require a browser. The WebView2 Runtime is supplied separately by the system. The SDK license and notices are reproduced in `LICENSES/WebView2-LICENSE.txt` and `LICENSES/WebView2-NOTICE.txt`.
