# Bundled Licenses and Notices

This directory covers the binaries and third-party components shipped by the
Windows portable installer.

| File | Covers |
| :--- | :--- |
| `Node.LICENSE` | Node.js 22.23.5 (MIT) |
| `NSIS.LICENSE` | NSIS 3.10 installer stub (zlib/libpng + bundled compression notices) |
| `GPL-2.0.txt` | mpv / libmpv / AnimeJaNai runtime and the FFmpeg build (GPL-2.0) |
| `LGPL-2.1.txt` | libplacebo / uosc (LGPL-2.1) |
| `libmpv-FFmpeg-NOTICE.txt` | Exact runtime versions, build features, upstream links and source availability |

Also inside the installed application:

- `data/flutter_assets/NOTICES.Z` — Flutter/Dart package license aggregation.
- `danmu_api/LICENSE` — AGPL-3.0 text for the danmu_api sidecar (source included).
- Root `LICENSE` — Vela's own MIT license.

The repository itself does not contain the runtime binaries; the portable
installer and zip redistribute them with the notices listed here.