# Third-Party Licenses & External Dependencies

Vela's original scripts, configuration templates, and synchronization tooling are licensed under the **MIT License** (see [LICENSE](LICENSE)).

This repository includes modified/unmodified source files from several third-party open-source projects, and integrates with external runtime components that are **not bundled** in this repository.

## 1. Included Open-Source Components

| Component | Upstream Repository | License | Path in Repo | Notes |
| :--- | :--- | :--- | :--- | :--- |
| **uosc** (`5.13.0` baseline) | `https://github.com/tomasklaen/uosc` | **LGPL-2.1** (see [LICENSE.LGPL-2.1](packages/ui-bili-uosc/LICENSE.LGPL-2.1); contains `lib/fzy.lua` under MIT and `lib/utils.lua` FFI snippet from `thumbfast` under MPL-2.0) | `packages/ui-bili-uosc/scripts/uosc/` & `fonts/` | `bin/ziggy-*` binaries are excluded from Git and kept in the runtime directory |
| **uosc_danmaku** | `https://github.com/Tony15246/uosc_danmaku` | **MIT** | `packages/danmaku-engine/scripts/uosc_danmaku/` | Preserves original `LICENSE` inside component folder |
| **thumbfast** | `https://github.com/po5/thumbfast` | **MPL-2.0** | `packages/mpv-bootstrap/scripts/thumbfast.lua` | Unmodified script with MPL-2.0 header intact |

## 2. External Base Runtime & Optional Sidecars (Not Bundled)

| Component | Upstream / Origin | License | Integration Boundary |
| :--- | :--- | :--- | :--- |
| **mpv-AnimeJaNai / mpv.net (AJN)** | AnimeJaNai & `422415/mpv.net` | **GPL-2.0** (plus proprietary NVIDIA CUDA / TensorRT runtime packs in upstream releases) | Target runtime host; binaries, models, and managed scripts stay outside this repo |
| **danmu_api** | `https://github.com/huangxd-/danmu_api` | **AGPL-3.0** | Optional external HTTP sidecar; only portable launcher templates live in `sidecars/danmu-api/` |
| **mpv-handler** | `https://github.com/akiirui/mpv-handler` | **MIT** | Optional browser URL protocol helper; only config templates live in `sidecars/mpv-handler/` |
