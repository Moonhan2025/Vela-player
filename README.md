<div align="center">

# Vela

**以「剧集身份」为中心的现代 Windows 看番播放器**

片源无关 · 弹幕永存 · 画质越级

[![Release](https://img.shields.io/github/v/release/Moonhan2025/Vela-player?label=release&color=00AEEC)](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.6.0)
[![License](https://img.shields.io/github/license/Moonhan2025/Vela-player?color=blue)](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m3/THIRD_PARTY_LICENSES.md)
[![Platform](https://img.shields.io/badge/platform-Windows%2010%2F11%20x64-0078D6)](#-下载与安装)
[![Downloads](https://img.shields.io/github/downloads/Moonhan2025/Vela-player/total?color=success)](https://github.com/Moonhan2025/Vela-player/releases)
[![Flutter](https://img.shields.io/badge/Flutter-Windows%20desktop-02569B?logo=flutter)](https://flutter.dev/)

**[⬇️ 下载安装器](https://github.com/Moonhan2025/Vela-player/releases/download/v0.6.0/Vela-Setup-m3.exe)** &nbsp;·&nbsp;
**[📦 便携包](https://github.com/Moonhan2025/Vela-player/releases/download/v0.6.0/Vela-m3-portable.zip)** &nbsp;·&nbsp;
**[📝 Release v0.6.0](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.6.0)**

<sub>Windows 10 / 11 x64 · 显卡驱动需支持 Vulkan · 安装器免管理员、未签名（SmartScreen 提示“未知发布者”属正常）</sub>

</div>

---

> [!NOTE]
> 当前版本 **Stage 1 · M3 — v0.6.0 正式版**：Flutter 透明壳 + 原生 Plan B 视频宿主 + libmpv + AnimeJaNai / RIFE + 独立弹幕侧车，并完成看番闭环（选集抽屉 / 片尾无缝自动连播 / 播放结束页）。
> 学校 Intel 机（Win10 1909 / HD 530）M3.4 验收 **12 PASS / 0 缺陷**；本机自测无缝连播与脱敏诊断导出通过。

## ✨ 核心亮点

| 🎞️ 片源无关 | 💬 弹幕永存 | 🚀 画质越级 |
| :--- | :--- | :--- |
| 以 16MB 局部哈希建立媒体身份，进度、弹幕与历史绑定剧集而非文件路径；本地文件自然序同目录连播。 | 多源聚合、去重、单源时间轴偏移；自发弹幕持久化，本地弹幕/字幕侧车文件随媒体保存。 | `animejanai.conf` 槽位热切、Auto-Tuner 档位推荐；在 RTX + AJI 运行时下已验证 4K / RIFE 2x 路径。 |

**🎬 M3 看番闭环**：选集队列抽屉 → 片尾无缝自动下一集 → 播放结束页与搜索引导；启动时进行 Vulkan / libmpv 诊断，可导出脱敏摘要。

## 📥 下载与安装

| 文件 | 大小 | SHA256 |
| :--- | :--- | :--- |
| [`Vela-Setup-m3.exe`](https://github.com/Moonhan2025/Vela-player/releases/download/v0.6.0/Vela-Setup-m3.exe)（推荐） | 68.3 MB<br><sub>71,623,563 bytes</sub> | `2ab0571fd17a9deda993d4972dea613d68af88837c9fb07efedbe8fb67798f67` |
| [`Vela-m3-portable.zip`](https://github.com/Moonhan2025/Vela-player/releases/download/v0.6.0/Vela-m3-portable.zip)（便携） | 126.1 MB<br><sub>132,215,340 bytes</sub> | `b3adfceddd5736870044c263cf3012b315a7040cd3424c2c86458a569e52508f` |

<sub>校验：`Get-FileHash .\Vela-Setup-m3.exe -Algorithm SHA256`，或对照 Release 附带的 `SHA256SUMS.txt`。</sub>

- **安装器**：双击 → SmartScreen 选择“更多信息 → 仍要运行” → 一路下一步。默认装到 `%LOCALAPPDATA%\Programs\Vela`，无需管理员；创建桌面/开始菜单快捷方式，卸载入口在系统“应用”列表。
- **便携包**：解压后运行 `vela_desktop.exe`，不写注册表（历史仍保存在 `%LOCALAPPDATA%\Vela`）。
- **数据保留**：卸载会保留观看记录与用户弹幕（`%LOCALAPPDATA%\Vela`）。
- **画质组件**：本包不含 AnimeJaNai / RIFE 模型与运行库，默认原画直通；便携环境请先确认显卡驱动包含 Vulkan（安装器会预检）。

## 🧩 当前能力

| 模块 | 能力 |
| :--- | :--- |
| **B 站式桌面外壳**<br><sub>`apps/vela_desktop`</sub> | 居中底栏、嵌入画面的透明顶栏、3 秒 OSD、暂停水印、竖向音量卡、弹幕/画质/倍速面板、原生画中画与小窗紧凑布局。 |
| **Plan B 原生视频宿主** | 独立 Win32 窗口承接 `libmpv`（`vo=gpu-next` + `gpu-api=vulkan`），Flutter 只绘制透明 UI 叠层；遵循 ADR-001，避开 ANGLE 纹理共享与 AnimeJaNai TensorRT 的 CUDA 上下文冲突。 |
| **画质引擎** | `animejanai.conf` 槽位热切、Auto-Tuner 档位推荐；RIFE 启用时自动 `video-sync=audio` / `interpolation=no`；在 RTX + AJI 运行时下已验证 4K / RIFE 2x 路径。 |
| **弹幕管线** | 多源聚合、去重、单源时间轴偏移、120Hz 时间窗口查询、高能密度热力条、自发弹幕持久化；支持 Flutter 透明叠层与经典 mpv `uosc_danmaku` 双渲染。 |
| **本地媒体** | 自然序同目录连播、16MB 局部哈希媒体身份、观看历史续播、本地弹幕/字幕侧车文件。 |
| **看番闭环（M3）** | 选集队列抽屉、片尾无缝自动下一集、播放结束页与搜索引导；启动 Vulkan / libmpv 诊断与脱敏摘要导出。 |
| **独立侧车** | AGPL-3.0 `danmu_api` 以独立 Node 进程运行，HTTP 隔离；便携包内自带 Node，只监听 `127.0.0.1`，默认不启用 5321 转发代理。 |
| **可移植分发** | 单文件 NSIS 安装器、回环侧车、Vulkan 预检、失败日志（`%TEMP%\vela_planb.log`、`%TEMP%\vela_danmu_api.log`）。 |

## 🏗️ 架构

```text
Flutter UI（透明叠层 / B 站式外壳）
        │  packages/vela_core 四大契约
        ▼
PlayerBackend ── NativeVideoSurfaceHost（Windows Plan B 原生 wid）
        │              └─ libmpv: vo=gpu-next, gpu-api=vulkan, hwdec=nvdec
        ├─ QualityEngine   （AnimeJaNai / RIFE / Auto-Tuner）
        ├─ DanmakuPipeline ── danmu_api（AGPL 侧车，HTTP 隔离）
        └─ MediaSource / MediaIdentity
```

- `packages/vela_core` 是纯 Dart 领域契约，不依赖 Flutter、libmpv 或 FFI。
- Windows 播放路径遵循 [ADR-001 / AGENTS.md](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m3/AGENTS.md)；**Vulkan 是 Plan B 的硬要求**，无 Vulkan 的机器无法播放。

## 📂 仓库结构

```text
apps/vela_desktop/     Flutter 桌面壳、Plan B 宿主桥接与 UI
packages/vela_core/    纯 Dart 契约：播放 / 画质 / 弹幕 / 媒体源
packaging/             NSIS 免管理员安装器脚本
sidecars/danmu-api/    AGPL 侧车启动器与便携硬化脚本
docs/ROADMAP.md        Stage 0 → Stage 1 → Stage 2 演进蓝图
```

> [!IMPORTANT]
> Stage 1 源码位于 **`feat/stage1-m3`** 分支（本页链接均指向该分支）。`main` 仍保留 Stage 0 的 uosc / Lua 插件栈（`packages/ui-bili-uosc`、`danmaku-engine`、`aji-bridge`、`mpv-bootstrap`、`profiles/`），作为历史与运行参考。

## 🛠️ 构建与门禁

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

- `vela_runtime.json`（gitignored）负责本机的 `libmpv`、AnimeJaNai 路径和侧车启动器；字段说明见代码与 [AGENTS.md](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m3/AGENTS.md)。
- 安装器脚本：[`packaging/vela_installer.nsi`](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m3/packaging/vela_installer.nsi)。Git Bash 下调用 `makensis` 需设置 `MSYS2_ARG_CONV_EXCL='*'`，否则 `/S`、`/D=` 会被路径转换。

## ⚠️ 已知限制

- 必须支持 Vulkan；仅有 Microsoft Basic Display 的虚拟机/老机器无法播放。
- 未签名安装器会触发 SmartScreen，属于预期行为。
- 便携包不包含 AnimeJaNai / RIFE 模型与 TensorRT / CUDA 运行库。
- 弹幕源可用性取决于网络；自动匹配只保证命中集号，不保证弹幕数量。
- 内置轻量更新检查（对照 GitHub Release 版本）；升级仍需手动下载新安装包。

## 📚 文档与许可

| 类别 | 链接 |
| :--- | :--- |
| 设计文档 | [Roadmap](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m3/docs/ROADMAP.md) · [Stage 1 M1 契约](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m3/docs/architecture/stage1-m1-contracts.md) |
| 第三方许可 | [Third-Party Licenses](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m3/THIRD_PARTY_LICENSES.md) · [Upstream](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m3/UPSTREAM.md) |
| 随包许可 | [Bundled Licenses](https://github.com/Moonhan2025/Vela-player/tree/feat/stage1-m3/LICENSES) · [libmpv / FFmpeg notice](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m3/LICENSES/libmpv-FFmpeg-NOTICE.txt) |
| libmpv 源码 | [the-database/mpv @41868e175](https://github.com/the-database/mpv/tree/41868e1757bea768b07b0e020aa11b9654772c22) · [mpv-winbuild 构建脚本](https://github.com/the-database/mpv-winbuild) |

> [!IMPORTANT]
> 本仓库代码采用 **MIT**；`danmu_api` 为独立的 **AGPL-3.0** 侧车进程（HTTP 边界隔离，不混编进主程序）；随包 `libmpv-2.dll` / `node.exe` 的许可与源码说明见 `LICENSES/`。项目不内置盗版或灰区站点抓取规则。

## 🙏 致谢

- **[mpv](https://github.com/mpv-player/mpv) / libmpv / [libplacebo](https://github.com/haasn/libplacebo) / [FFmpeg](https://ffmpeg.org/)** — 播放与渲染内核；AnimeJaNai 运行时在此基础上提供超分与补帧。
- **[AnimeJaNai](https://github.com/the-database/mpv-AnimeJaNai) / [RIFE](https://github.com/hzwer/ECCV2022-RIFE) / NVIDIA [TensorRT](https://developer.nvidia.com/tensorrt) & [CUDA](https://developer.nvidia.com/cuda-toolkit)** — 超分与补帧能力（外部运行时，不随仓库分发）。
- **[media_kit](https://github.com/media-kit/media-kit)** — Flutter 的 libmpv 绑定；**[Flutter](https://flutter.dev/) / [Dart](https://dart.dev/)** — 跨平台 UI 与应用框架。
- **[uosc](https://github.com/tomasklaen/uosc) / [uosc_danmaku](https://github.com/Tony15246/uosc_danmaku) / [thumbfast](https://github.com/po5/thumbfast)** — Stage 0 的 B 站风 UI 与经典弹幕渲染；**[mpv.net](https://github.com/stax76/mpv.net)** — 交互参考。
- **[danmu_api](https://github.com/huangxd-/danmu_api)（AGPL-3.0）及 [弹弹play](https://www.dandanplay.com/)、[Bangumi](https://bgm.tv/)、[animeko](https://github.com/open-ani/animeko) 等上游源 / API** — 弹幕与元数据聚合；它们在独立侧车中运行。
- **参与实机测试与反馈的同学、学校环境与社区贡献者** — 让这些问题能被看见并修掉。

> 致谢不替代许可。完整许可、修改清单与源码边界见 [THIRD_PARTY_LICENSES.md](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m3/THIRD_PARTY_LICENSES.md)、[UPSTREAM.md](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m3/UPSTREAM.md)；Flutter 构建产物中的 `data/flutter_assets/NOTICES.Z` 汇总了 Dart 依赖许可。

## 💡 反馈

遇到问题时请在 [Issues](https://github.com/Moonhan2025/Vela-player/issues) 中附上：

1. Windows 版本、CPU / 显卡 / 驱动版本；
2. 安装或播放截图；
3. 退出后的两份日志：

```text
%TEMP%\vela_planb.log
%TEMP%\vela_danmu_api.log
```
