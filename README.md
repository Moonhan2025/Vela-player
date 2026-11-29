# Vela (vela-player)

以「剧集身份」为中心的现代 Windows 看番播放器：**片源无关 × 弹幕永存 × 画质越级**。

当前为 **Stage 1 · M2（v0.5.1+2）**：Flutter 透明壳、原生 Plan B 视频宿主、libmpv、AnimeJaNai / RIFE 与独立弹幕侧车。

**[Release 页面](https://github.com/Moonhan2025/Vela-player/releases/tag/m2-portable-r4) · [安装器下载](https://github.com/Moonhan2025/Vela-player/releases/download/m2-portable-r4/Vela-Setup-M2-r4.exe) · [便携包下载](https://github.com/Moonhan2025/Vela-player/releases/download/m2-portable-r4/Vela-m2-portable-r4.zip)**

> Windows 10 / 11 x64 · 显卡驱动需支持 **Vulkan** · 安装器免管理员、未签名（SmartScreen 的“未知发布者”提示属正常）

---

## 下载与安装

| 文件 | 大小 | SHA256 |
| :--- | :--- | :--- |
| `Vela-Setup-M2-r4.exe`（推荐） | 78,340,577 bytes | `a41631583fa87f2322adf136963afa8b0ada2bd6715eca23ec9e059d0d8e73ca` |
| `Vela-m2-portable-r4.zip`（便携） | 139,832,507 bytes | `7d4966be6a251c58300857f24c99a9308a7f15e0ea86fe96acda949b0575fcee` |

- 安装器：双击 → SmartScreen 选择“更多信息 → 仍要运行” → 一路下一步，默认装到 `%LOCALAPPDATA%\Programs\Vela`，无需管理员；桌面/开始菜单会创建快捷方式，卸载入口在系统“应用”列表。
- 便携包：解压后运行 `vela_desktop.exe`，不写注册表（历史仍保存在 `%LOCALAPPDATA%\Vela`）。
- 卸载会保留观看记录与用户弹幕（`%LOCALAPPDATA%\Vela`）。
- 本包不含 AnimeJaNai / RIFE 模型与运行库，默认原画直通；便携环境请先确认显卡驱动包含 Vulkan（安装器会预检）。

## 当前能力

- **B 站式桌面外壳（`apps/vela_desktop`）**：居中底栏、嵌入画面的透明顶栏、3 秒 OSD、暂停水印、竖向音量卡、弹幕/画质/倍速面板、原生画中画与小窗紧凑布局。
- **Plan B 原生视频宿主**：独立 Win32 窗口承接 `libmpv`（`vo=gpu-next` + `gpu-api=vulkan`），Flutter 只绘制透明 UI 叠层；ADR-001 下避开 ANGLE 纹理共享与 AnimeJaNai TensorRT 的 CUDA 上下文冲突。
- **画质引擎**：`animejanai.conf` 槽位热切、Auto-Tuner 档位推荐、RIFE 启用时自动 `video-sync=audio` / `interpolation=no`；在 RTX + AJI 运行时下已验证 4K / RIFE 2x 路径。
- **弹幕管线**：多源聚合、去重、单源时间轴偏移、120Hz 时间窗口查询、高能密度热力条、自发弹幕持久化；支持 Flutter 透明叠层与经典 mpv `uosc_danmaku` 双渲染。
- **本地媒体**：自然序同目录连播、16MB 局部哈希媒体身份、观看历史续播、本地弹幕/字幕侧车文件。
- **独立侧车**：AGPL-3.0 `danmu_api` 以独立 Node 进程运行，HTTP 隔离；便携包内自带 Node，只监听 `127.0.0.1`，默认不启用 5321 转发代理。
- **可移植分发**：单文件 NSIS 安装器、回环侧车、Vulkan 预检、失败日志（`%TEMP%\vela_planb.log`、`%TEMP%\vela_danmu_api.log`）。

## 架构

```text
Flutter UI（透明叠层 / B 站式外壳）
        │  packages/vela_core 四大契约
        ▼
PlayerBackend ── NativeVideoSurfaceHost（Windows Plan B 原生 wid）
        │              └─ libmpv: vo=gpu-next, gpu-api=vulkan, hwdec=nvdec
        ├─ QualityEngine（AnimeJaNai / RIFE / Auto-Tuner）
        ├─ DanmakuPipeline ── danmu_api（AGPL 侧车，HTTP 隔离）
        └─ MediaSource / MediaIdentity
```

`packages/vela_core` 是纯 Dart 领域契约，不依赖 Flutter、libmpv 或 FFI。Windows 播放路径遵循 [ADR-001 / AGENTS.md](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m2-shell/AGENTS.md)；Vulkan 是 Plan B 的硬要求，无 Vulkan 的机器无法播放。

## 仓库结构

```text
apps/vela_desktop/     Flutter 桌面壳、Plan B 宿主桥接与 UI
packages/vela_core/    纯 Dart 契约：播放/画质/弹幕/媒体源
packaging/             NSIS 免管理员安装器脚本
sidecars/danmu-api/    AGPL 侧车启动器与便携硬化脚本
docs/ROADMAP.md        Stage 0 → Stage 1 → Stage 2 演进蓝图
```

Stage 1 源码位于 **`feat/stage1-m2-shell`** 分支（本页链接均指向该分支）。`main` 仍保留 Stage 0 的 uosc / Lua 插件栈（`packages/ui-bili-uosc`、`danmaku-engine`、`aji-bridge`、`mpv-bootstrap`、`profiles/`），作为历史与运行参考。

## 构建与门禁

需要 Flutter Windows 桌面工具链、Visual Studio C++ 桌面负载，以及本机的 `libmpv-2.dll` / AnimeJaNai 运行时。二进制、模型和本机配置均不进入 Git。

```powershell
# 构建（Config 可选 Debug / Release）
pwsh -NoProfile -File apps/vela_desktop/scripts/build_windows.ps1 -Config Debug -Offline -FlutterBin <flutter.bat>

# 门禁
cd packages/vela_core
dart analyze && dart test
cd ../../apps/vela_desktop
flutter analyze && flutter test
```

`vela_runtime.json`（gitignored）负责本机的 `libmpv`、AnimeJaNai 路径和侧车启动器；字段说明见代码与 [AGENTS.md](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m2-shell/AGENTS.md)。

安装器脚本：[`packaging/vela_installer.nsi`](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m2-shell/packaging/vela_installer.nsi)。Git Bash 下调用 `makensis` 需设置 `MSYS2_ARG_CONV_EXCL='*'`，否则 `/S`、`/D=` 会被路径转换。

## 已知限制

- 必须支持 Vulkan；仅有 Microsoft Basic Display 的虚拟机/老机器无法播放。
- 未签名安装器会触发 SmartScreen；属于预期行为。
- 便携包不包含 AnimeJaNai / RIFE 模型与 TensorRT/CUDA 运行库。
- 弹幕源可用性取决于网络；自动匹配只保证命中集号，不保证弹幕数量。
- 当前无自动更新，升级需重新下载安装包。

## 文档与许可

- [Roadmap](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m2-shell/docs/ROADMAP.md) · [Stage 1 M1 契约](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m2-shell/docs/architecture/stage1-m1-contracts.md)
- [Third-Party Licenses](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m2-shell/THIRD_PARTY_LICENSES.md) · [Upstream](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m2-shell/UPSTREAM.md)
- [Bundled Licenses](https://github.com/Moonhan2025/Vela-player/tree/feat/stage1-m2-shell/LICENSES) · [libmpv / FFmpeg notice](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m2-shell/LICENSES/libmpv-FFmpeg-NOTICE.txt)
- 随包 libmpv 对应源码：[the-database/mpv @41868e175](https://github.com/the-database/mpv/tree/41868e1757bea768b07b0e020aa11b9654772c22) · [mpv-winbuild 构建脚本](https://github.com/the-database/mpv-winbuild)
- 本仓库代码采用 **MIT**；`danmu_api` 为独立的 **AGPL-3.0** 侧车进程；随包 `libmpv-2.dll` / `node.exe` 的许可与源码说明见 `LICENSES/`。项目不内置盗版或灰区站点抓取规则。

## 致谢

- **[mpv](https://github.com/mpv-player/mpv) / libmpv / [libplacebo](https://github.com/haasn/libplacebo) / [FFmpeg](https://ffmpeg.org/)**：播放与渲染内核；AnimeJaNai 运行时在此基础上提供超分与补帧。
- **[AnimeJaNai](https://github.com/the-database/mpv-AnimeJaNai) / [RIFE](https://github.com/hzwer/ECCV2022-RIFE) / NVIDIA [TensorRT](https://developer.nvidia.com/tensorrt) & [CUDA](https://developer.nvidia.com/cuda-toolkit)**：超分与补帧能力（外部运行时，不随仓库分发）。
- **[media_kit](https://github.com/media-kit/media-kit)**：Flutter 的 libmpv 绑定；**[Flutter](https://flutter.dev/) / [Dart](https://dart.dev/)**：跨平台 UI 与应用框架。
- **[uosc](https://github.com/tomasklaen/uosc) / [uosc_danmaku](https://github.com/Tony15246/uosc_danmaku) / [thumbfast](https://github.com/po5/thumbfast)**：Stage 0 的 B 站风 UI 与经典弹幕渲染；**[mpv.net](https://github.com/stax76/mpv.net)**：交互参考。
- **[danmu_api](https://github.com/huangxd-/danmu_api)（AGPL-3.0）及[弹弹play](https://www.dandanplay.com/)、[Bangumi](https://bgm.tv/)、[animeko](https://github.com/open-ani/animeko) 等上游源/API**：弹幕与元数据聚合；它们在独立侧车中运行。
- **参与实机测试与反馈的同学、学校环境与社区贡献者**：让这些问题能被看见并修掉。

> 致谢不替代许可。完整许可、修改清单与源码边界见 [THIRD_PARTY_LICENSES.md](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m2-shell/THIRD_PARTY_LICENSES.md)、[UPSTREAM.md](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m2-shell/UPSTREAM.md)；Flutter 构建产物中的 `data/flutter_assets/NOTICES.Z` 汇总了 Dart 依赖许可。

## 反馈

遇到问题时请附：Windows 版本、CPU/显卡/驱动版本、安装或播放截图，以及退出后的两份日志：

```text
%TEMP%\vela_planb.log
%TEMP%\vela_danmu_api.log
```

也可以在 [Issues](https://github.com/Moonhan2025/Vela-player/issues) 中反馈。