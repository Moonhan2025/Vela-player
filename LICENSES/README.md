# Bundled Licenses and Notices

This directory covers the binaries and third-party components shipped by the
Windows portable installer.

| File | Covers |
| :--- | :--- |
| `Node.LICENSE` | Node.js 22.23.5 (MIT) |
| `NSIS.LICENSE` | NSIS 3.10 installer stub (zlib/libpng + bundled compression notices) |
| `WebView2-LICENSE.txt` and `WebView2-NOTICE.txt` | Microsoft WebView2 SDK 1.0.4402.50 static loader and notices |
| `sqlite3-MIT.txt` | Dart sqlite3 package and its native asset distribution |
| `7zr-LZMA-SDK.NOTICE.txt` | LZMA SDK standalone 7zr.exe extractor for managed enhancement downloads |
| `GPL-2.0.txt` | mpv / libmpv / AnimeJaNai runtime and the FFmpeg build (GPL-2.0) |
| `LGPL-2.1.txt` | libplacebo / uosc (LGPL-2.1) |
| `AGPL-3.0.txt` | danmu_api sidecar (AGPL-3.0) — repository copy of the full FSF text |
| `libmpv-FFmpeg-NOTICE.txt` | Exact runtime versions, build features, upstream links and source availability |
| `OpenCC-APACHE-2.0.txt` | OpenCC 1.4.2 character-mapping tables (Apache-2.0) used for offline danmaku conversion |

Also inside the installed application:

- `data/flutter_assets/NOTICES.Z` — Flutter/Dart package license aggregation.
- `danmu_api/LICENSE` — AGPL-3.0 text for the danmu_api sidecar (source included).
- Root `LICENSE` — Vela's own MIT license.

`AGPL-3.0.txt` is the same GNU AGPL v3 text that the sidecar ships as
`danmu_api/LICENSE` (preamble, all 17 sections and the "How to Apply These
Terms" appendix, no truncation). It lives here so the repository itself keeps a
complete license set even when the danmu_api payload is not staged.

## Not shipped: the ANGLE Vulkan loader

The Flutter Windows runner output contains an older ANGLE `vulkan-1.dll` and
`vk_swiftshader.dll`. `packaging/package_windows.ps1` deletes both from every
payload (payload-hygiene step), so neither is distributed by this directory,
the installer or the portable zip, and neither needs a notice here. A bundled
loader would shadow the system one, and `gpu-api=vulkan` must instead pick up
the graphics vendor's own Vulkan ICD — the path `hwdec=nvdec` and the
AnimeJaNai TensorRT slots depend on (ADR-001). Vela therefore relies on the
Vulkan runtime that ships with the installed GPU driver.

The repository itself does not contain the runtime binaries; the portable
installer and zip redistribute them with the notices listed here.
