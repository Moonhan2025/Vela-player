# Third-Party Licenses & External Dependencies

Vela's primary Dart/Flutter source code (`apps/`, `packages/vela_core`), original scripts, configuration templates, and synchronization tooling are licensed under the **MIT License** (see [LICENSE](LICENSE)).

This repository includes modified/unmodified source files from several third-party open-source projects, and integrates with external runtime components. The repository itself stays binary-free; the **Windows portable installer/zip** redistributes the runtime binaries listed in section 3 with their notices.

## 1. Included Open-Source Components

| Component | Upstream Repository | License | Path in Repo | Notes |
| :--- | :--- | :--- | :--- | :--- |
| **uosc** (`5.13.0` baseline) | `https://github.com/tomasklaen/uosc` | **LGPL-2.1** (see [LICENSE.LGPL-2.1](packages/ui-bili-uosc/LICENSE.LGPL-2.1); contains `lib/fzy.lua` under MIT and `lib/utils.lua` FFI snippet from `thumbfast` under MPL-2.0) | `packages/ui-bili-uosc/scripts/uosc/` & `fonts/` | `bin/ziggy-*` binaries are excluded from Git and kept in the runtime directory |
| **uosc_danmaku** | `https://github.com/Tony15246/uosc_danmaku` | **MIT** | `packages/danmaku-engine/scripts/uosc_danmaku/` | Legacy source retains its original `LICENSE`. Vela 1.0.1 excludes the Lua renderer, configuration and history file from Windows packages. |
| **thumbfast** | `https://github.com/po5/thumbfast` | **MPL-2.0** | `packages/mpv-bootstrap/scripts/thumbfast.lua` | Unmodified script with MPL-2.0 header intact |
| **OpenCC** (`ver.1.4.2` character mapping tables) | `https://github.com/BYVoid/OpenCC` | **Apache-2.0** (bundled as `LICENSES/OpenCC-APACHE-2.0.txt`; repository source [LICENSE-OpenCC](packages/vela_core/LICENSE-OpenCC)) | `packages/vela_core/lib/src/danmaku/danmaku_character_pairs.dart` | Derived from `STCharacters.txt` & `TSCharacters.txt` (`BYVoid/OpenCC v1.4.2`) for offline Simplified/Traditional danmaku conversion |
| **Public Suffix List** (`2026-12-18` snapshot) | `https://publicsuffix.org/list/` | **MPL-2.0** | `apps/vela_desktop/lib/src/media/stream_rules/public_suffix_data.dart` | Offline ICANN & PRIVATE ASCII suffix table with MPL-2.0 header intact for in-memory same-origin cookie domain validation |

## 2. External Base Runtime & Optional Sidecars

| Component | Upstream / Origin | License | Integration Boundary |
| :--- | :--- | :--- | :--- |
| **mpv-AnimeJaNai / mpv.net (AJN)** | AnimeJaNai (official manifest pinned at `3.12.5`) & `422415/mpv.net` | **GPL-2.0** (upstream runtime packs: **TensorRT Runtime & RIFE licenses remain explicitly `unresolved`**) | Target runtime host; binaries, models, and managed scripts stay outside this repo (zero rehost). The official manifest pins AnimeJaNai `3.12.5` with 3/3 component SHA-256 digests verified and is not bundled in the app or installer; the portable installer bundles `libmpv` only (see section 3). |
| **danmu_api** | `https://github.com/huangxd-/danmu_api` | **AGPL-3.0** | Independent Node process communicating over loopback HTTP. No sidecar code is linked into Flutter. The portable package includes the modified source and LICENSE. See [modifications](UPSTREAM.md) and [AGPL-3.0.txt](LICENSES/AGPL-3.0.txt). |
| **mpv-handler** | `https://github.com/akiirui/mpv-handler` | **MIT** | Optional browser URL protocol helper; only config templates live in `sidecars/mpv-handler/` |

### Offline schedule and optional cover lookup

Vela can fetch [bangumi-data](https://github.com/bangumi-data/bangumi-data) by the bangumi-data contributors under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). Vela also includes an offline selection adapted from [bangumi-data 0.3.242](https://github.com/bangumi-data/bangumi-data/tree/719e1f51a25cfea3f440e170eeac5389ada4c5b3) dated 2026-12-25. It covers 121 TV and web titles from 2026 Q4 and 2027 Q1. The selection retains subject IDs, media types, scheduled starts, original titles and deduplicated Chinese translations. It omits images and site links. It does not distribute the full dataset or claim rights to cover artwork.

## 3. Bundled Runtime Binaries (Portable Installer)

The Vela 1.0.1 Windows installer and portable zip include the components listed below. The NSIS stub applies only to the installer. The installer also loads VelaWelcome.dll, built from Vela’s own MIT-licensed packaging/vela_welcome.cpp using Windows GDI+. The desktop storage adapter uses the MIT-licensed Dart `sqlite3` package. Its underlying SQLite engine is public domain. The table lists their versions and notices separately.

| Component | Version | License | Notice / Source |
| :--- | :--- | :--- | :--- |
| **libmpv-2.dll** (mpv / AnimeJaNai build) | `v0.42.0-dev-g41868e175` | **GPL-2.0** | [LICENSES/libmpv-FFmpeg-NOTICE.txt](LICENSES/libmpv-FFmpeg-NOTICE.txt), [GPL-2.0.txt](LICENSES/GPL-2.0.txt); source: `https://github.com/the-database/mpv/tree/41868e1757bea768b07b0e020aa11b9654772c22`; build: `https://github.com/the-database/mpv-winbuild` |
| **FFmpeg** (inside libmpv) | `N-128915-g3d16b774d` | **GPL-2.0** for this AnimeJaNai build (upstream may be LGPL-2.1+/GPL-2.0+ by flags) | [LICENSES/libmpv-FFmpeg-NOTICE.txt](LICENSES/libmpv-FFmpeg-NOTICE.txt); `https://ffmpeg.org/legal.html` |
| **libplacebo** (inside libmpv) | `v7.392.0` | **LGPL-2.1-or-later** | [LICENSES/libmpv-FFmpeg-NOTICE.txt](LICENSES/libmpv-FFmpeg-NOTICE.txt), [LGPL-2.1.txt](LICENSES/LGPL-2.1.txt); `https://github.com/haasn/libplacebo` |
| **node.exe** | `22.23.5` | **MIT** | [LICENSES/Node.LICENSE](LICENSES/Node.LICENSE); `https://nodejs.org/` |
| **tools/7zr.exe** | `26.06 (x64)` | **Public Domain (LZMA SDK)** | [LICENSES/7zr-LZMA-SDK.NOTICE.txt](LICENSES/7zr-LZMA-SDK.NOTICE.txt); `https://www.7-zip.org/sdk.html` (`lzma2606.7z` -> `bin/x64/7zr.exe`, SHA-256 pinned in `packaging/package_windows.ps1`) |
| **NSIS installer stub** | `3.10` | **zlib/libpng** (plus bundled compression notices) | [LICENSES/NSIS.LICENSE](LICENSES/NSIS.LICENSE); `https://nsis.sourceforge.io/` |
| **sqlite3** (Dart bindings and build hook) | `3.9.3` | **MIT** (Simon Binder) | [LICENSES/sqlite3-MIT.txt](LICENSES/sqlite3-MIT.txt), [package source](https://pub.dev/packages/sqlite3/versions/3.9.3). Desktop storage adapter only. |
| **html / csslib** | `html 0.15.7` / `csslib 1.0.2` | **BSD-3-Clause** | [package source](https://pub.dev/packages/html), [package source](https://pub.dev/packages/csslib). Dart HTML5 parser and CSS selector support for read-only rule page parsing. |
| **Microsoft WebView2 Loader** | `1.0.4402.50` | **BSD-3-Clause** | [NuGet package](https://www.nuget.org/packages/Microsoft.Web.WebView2/1.0.4402.50). Statically linked into the Windows runner. See `LICENSES/WebView2-LICENSE.txt` and `LICENSES/WebView2-NOTICE.txt`. |
| **sqlite3.dll** (Windows x64) | `SQLite 3.54.1` | [SQLite Public Domain](https://sqlite.org/copyright.html) | The Dart package's default Native Assets hook downloads [sqlite3.x64.windows.dll](https://github.com/simolus3/sqlite3.dart/releases/download/sqlite3-3.9.3/sqlite3.x64.windows.dll) from the package maintainer's release and verifies SHA-256 `61c94505a71d0517cc4ad2739419b2392fd9c0300e8d00a6e7435fe9368df292`. Flutter bundles it beside the executable. |
| **Flutter / Dart packages** | build-dependent | **BSD-3-Clause / per package** | `data/flutter_assets/NOTICES.Z` in the installed app |
| **danmu_api** | package snapshot of the 2026-11 upstream source (commit not pinned — see [UPSTREAM.md](UPSTREAM.md)) | **AGPL-3.0** | `danmu_api/LICENSE` (source included in the package), [AGPL-3.0.txt](LICENSES/AGPL-3.0.txt) |

### Not bundled: the ANGLE Vulkan loader

Flutter's Windows runner output carries an older ANGLE `vulkan-1.dll` plus
`vk_swiftshader.dll`. `packaging/package_windows.ps1` removes both from every
payload before the installer or portable zip is produced, so they are not
redistributed with Vela and carry no notice here: `gpu-api=vulkan` must load the
GPU vendor's system ICD (required by `hwdec=nvdec` and the AnimeJaNai TensorRT
path, see ADR-001), and a bundled loader would shadow it.

The bundled libmpv-2.dll corresponds to the public `the-database/mpv` fork at commit `41868e1757bea768b07b0e020aa11b9654772c22` (version `v0.42.0-dev-g41868e175`); Windows build scripts are in `the-database/mpv-winbuild`. No local-only modifications are required to rebuild it. AnimeJaNai models, TensorRT, CUDA and NVIDIA runtime packs are **not** bundled. `tools/7zr.exe` is a standalone LZMA SDK extractor only: the official `.7z` enhancement archives it unpacks at runtime are downloaded from their upstream release pages on demand and are never rehosted in this repository, the installer or the portable zip (zero rehost). The payload hygiene step in `packaging/package_windows.ps1` also refuses `*.7z`, `aji*.dll` and `nvinfer_*.dll` so no runtime dependency can slip into a build.
