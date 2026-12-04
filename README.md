<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/wordmark-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/wordmark-light.svg">
  <img alt="Vela" src="docs/assets/wordmark-dark.svg" width="100%">
</picture>

以剧集为中心的 Windows 看番播放器。原生 mpv Vulkan 渲染，进度、弹幕与画质跟着这一集走，而不是跟着文件名。

**[安装器](https://github.com/Moonhan2025/Vela-player/releases/download/v0.10.0/Vela-Setup-m5.exe)** &nbsp;·&nbsp; **[便携包](https://github.com/Moonhan2025/Vela-player/releases/download/v0.10.0/Vela-m5-portable.zip)** &nbsp;·&nbsp; [Release v0.10.0](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.10.0) &nbsp;·&nbsp; [Changelog](https://github.com/Moonhan2025/Vela-player/blob/v0.10.0/CHANGELOG.md) &nbsp;·&nbsp; [License](https://github.com/Moonhan2025/Vela-player/blob/v0.10.0/LICENSE)

<sub>v0.10.0 &nbsp;·&nbsp; Windows 10 / 11 x64 &nbsp;·&nbsp; 需要 Vulkan 显卡驱动 &nbsp;·&nbsp; 免管理员安装</sub>

</div>

<p align="center">
  <img src="docs/assets/playback.jpg" alt="Vela 播放界面：满屏弹幕、居中底栏、透明顶栏与高能进度条" width="100%">
</p>

<br>

## 核心体验

**认剧集，不认文件名，洗版也能无缝衔接。**
Vela 以文件前 16 MiB 内容哈希（与弹弹play 同口径）为主身份；当片源从 WEB 洗版到 BDRip、更换压制组或挪动目录导致哈希变化时，按已确认的 `(Bangumi ID, 集号)` 与季作用域 `(作品键, 集号)` 逐级精确回退，拒绝跨季与 SP 误猜：

```text
[SubGroup] Bakemonogatari S1 - 12 [WEB 1080p].mkv
  ↓ 改名、挪目录，或洗版替换成不同压制组
BD/Bakemonogatari S1 - 12 [BDRip 1080p].mkv      进度、画质档位与弹幕绑定照旧
```

顶栏、选集与主页会异步回填 Bangumi 中文名与官方封面，主页封面经后台降采样后落盘有界缓存，二次启动零闪现。

**自研弹幕引擎 v2。**
本地弹幕先出，远端多源在后台流式补充。引擎支持跨源高能波形互相关自动对齐、精确 / 近似 / 跨源三层去重，以及同义复读爆发聚类（`×N`），自己发的弹幕永不被合并。内置离线三档简繁转换（OpenCC）、弹幕屏蔽规则中心与剧透防火墙、高能波峰热词直跳；桌面端采用分片滑动时间窗与 24 MB 显存上限 LRU 精灵缓存，维持高刷跟手渲染。

**自由画质工坊：原画直通，按需越级。**
默认提供「原画 / 超分 / 补帧 / 双擎」四档，可按需增删最多 5 个自定义扩展槽并支持排序、克隆与脱敏 JSON 导入导出。无需 NVIDIA 显卡即可使用纯 Vulkan / GLSL 后处理（去色带、锐化、缩放、色彩微调、HDR 色调映射与自备 `.glsl`）；NVIDIA RTX 用户可通过官方源断点续传增量安装或只读导入自备 AnimeJaNai 运行时，支持多条件链、1–3 级模型串联与 RIFE 4.26 补帧（自动切换 `video-sync=audio`）。按住 <kbd>C</kbd> 随时对比原画；缺件或片源超边界时 100% 回落原画直通。

**原生音频、字幕与高频看番细节。**
全原生 `libmpv` / WASAPI 音频系统支持输出设备热选、增益上限、夜间动态均衡与人声下混、按设备延迟记忆、10 段均衡器，以及带互斥保护的 WASAPI 独占与源码直通。字幕支持双字幕同屏、字号与位置调节，自动加载同目录 `Fonts/` 字体及 `Subs/`、`Subtitles/`、`字幕/` 子目录外挂字幕。内置 MKV 章节刻度与 OP/ED 跳过、40 项物理键主备双键录键与 Windows 中文 IME 非编辑态防护、进度条纯 CPU 悬停缩略图预览、播完睡眠定时、<kbd>F12</kbd> 原生截图与播放态防息屏。

**轻量重器，桌面主力底座。**
默认单实例防双开争抢显存与端口（可在设置中放开双开），支持资源管理器多选并发聚合入队、拖放整个文件夹展开连播，以及安装器可选的用户级 `HKCU` 文件关联（默认不强占、卸载清空）。`danmu_api` 弹幕侧车在空态冷启零拉起，开播按需静默启动并在退回空态或空闲后自动回收，同时提供「低内存模式」进一步压缩常驻占用。内置 Windows 原地自更新与强制 `SHA256SUMS.txt` 校验，100% 保护用户数据目录。

## 设计取舍

- **不内置片源站点抓取规则。** 当前版本面向你自己的本地文件；未来的扩展片源层同样不内置盗版或灰区站点。
- **不随包分发 AI 模型与闭源运行时。** AnimeJaNai / RIFE 模型与 TensorRT / CUDA 运行库不入仓、不入包，默认原画直通——安装包体积可控，行为可预期。
- **视频走独立原生窗口 + Vulkan（Plan B）。** Flutter 纹理共享路线在 Windows 下与 TensorRT CUDA 上下文冲突（`cudaError 700`），因此采用独立 Win32 `wid` + `vo=gpu-next` + `gpu-api=vulkan` + 透明 Flutter 叠层；代价是显卡驱动必须支持 Vulkan。
- **弹幕聚合隔离在独立进程。** `danmu_api`（AGPL-3.0）作为独立侧车仅经本机回环 HTTP 通信，不与主程序混编。
- **单一官方视觉系统。** 只打磨一套克制的官方界面（支持精选强调色、不透明 OLED 纯黑与减弱动画），不做换皮商店，也不用“系统标题栏”破坏透明合成基线。
- **目前仅支持 Windows，安装器尚未代码签名。**

## 演进路线

**Stage 1 · v0.x（当前 v0.10.0）** —— 把 Windows 本地看番播放器打磨至主力毕业完成度。已完成 Plan B Vulkan 底座、自由画质工坊、弹幕引擎 v2、原生 WASAPI 音频、物理键与 IME 防护、单实例聚合、洗版精确继承、侧车懒启低内存与原地自更新；后续 `v0.10.x` 将继续通过小版本打磨细节体验。

**Stage 2 · v1.0+（规划中）** —— 在同一 `vela_core` 底座上扩展可自定义导航与初始首页的工作台壳（本地极简主页 / NAS 海报墙 / 流媒体追番页）、私有云与多片源适配（WebDAV / SMB / Emby / Jellyfin）、实测帧耗时自适应画质调优与跨平台支持。

完整蓝图见 [docs/ROADMAP.md](https://github.com/Moonhan2025/Vela-player/blob/v0.10.0/docs/ROADMAP.md)。

## 下载与上手

| 文件 | 大小 | 说明 |
| :--- | ---: | :--- |
| [`Vela-Setup-m5.exe`](https://github.com/Moonhan2025/Vela-player/releases/download/v0.10.0/Vela-Setup-m5.exe) | `68.4 MB` | 推荐。免管理员，支持可选 `HKCU` 文件关联与原地更新 |
| [`Vela-m5-portable.zip`](https://github.com/Moonhan2025/Vela-player/releases/download/v0.10.0/Vela-m5-portable.zip) | `101.4 MB` | 便携版，解压即用，不写注册表 |

| 系统要求 | |
| :--- | :--- |
| 系统 | Windows 10 / 11 x64 |
| 显卡驱动 | 支持 Vulkan 的 NVIDIA / AMD / Intel 原厂驱动（安装器会自动预检） |
| 画面增强（可选） | 纯 Vulkan / GLSL 后处理不限显卡；AI 超分 / RIFE 补帧需 NVIDIA RTX（RTX 40 已完整验证，RTX 20/30 可试跑） |

1. **安装**：运行安装器（可按需勾选「在打开方式和系统默认应用中显示 Vela」），或解压便携包后运行 `vela_desktop.exe`。
2. **打开片源**：将单个视频、框选的多集或整个番剧文件夹拖进窗口，或直接从资源管理器打开；同目录或选中剧集会自动排成自然序连播队列。
3. **弹幕与字幕**：开播后按需自动匹配弹幕，也可拖入本地 `.xml` / `.json` 弹幕或外挂字幕与音轨；同目录 `Fonts/` 字体与 `Subs/`、`Subtitles/`、`字幕/` 子目录字幕自动识别。
4. **增强与续播**：按需在控制中心开启纯 Vulkan 后处理或安装/绑定 AnimeJaNai 运行时；进度、画质档位与弹幕绑定自动持久化，换压制组洗版后同样无缝续播。

<details>
<summary><b>校验、安装细节与已知限制</b></summary>

<br>

**SHA256**

```text
ca7bc4510569c024910ac7ed58763438fbdba8b2a6a4841442431c38155678a5  Vela-Setup-m5.exe  71,719,205 bytes
0de50d86c917e84095f26729f6c45c56d4f1a9eed27183a20354a0244f72b372   Vela-m5-portable.zip  106,301,910 bytes
```

可用 `Get-FileHash .\Vela-Setup-m5.exe -Algorithm SHA256` 校验，或直接对照 Release 附带的 `SHA256SUMS.txt`。

**安装与更新**

- 安装器尚未代码签名，Windows SmartScreen 可能提示“未知发布者”：选择「更多信息 → 仍要运行」即可。
- 默认安装到 `%LOCALAPPDATA%\Programs\Vela`，仅写入当前用户级 `HKCU` 注册表项，卸载时完整清理程序文件、快捷方式与关联项。
- 观看记录、弹幕绑定、配置与自发弹幕保存在 `%LOCALAPPDATA%\Vela`（便携版同样隔离存放，卸载与原地自更新均不会删除）。
- 支持应用内检查更新与原地升级（含 Pre-release 实验版通道），强制校验 `SHA256SUMS.txt`。

**已知限制**

- 仅有 Microsoft Basic Display 的虚拟机或无 Vulkan 驱动的老机器无法播放。
- 弹幕源可用性取决于网络；开启「低内存模式」后开播不自动匹配弹幕，手动搜索时才启动侧车。
- 官方画质增强清单锁定 AnimeJaNai 3.12.5（3/3 组件 SHA-256 已核实，TensorRT Runtime 与 RIFE 许可字段仍显式标为 `unresolved`，零 Rehost，按需从官方源获取）。

</details>

**问题反馈**：在控制中心「诊断与关于」（<kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>D</kbd>）一键复制脱敏诊断摘要，连同截图提交到 [Issues](https://github.com/Moonhan2025/Vela-player/issues)；如有崩溃可附 `%TEMP%\vela_planb.log` 与 `%TEMP%\vela_danmu_api.log`。

---

## 开发者

Stage 1 源码以发布 Tag **`v0.10.0`**（开发分支 `feat/stage1-v0100`）为准，本页文档与代码链接均指向该 Tag。`main` 分支保留 Stage 0 的 uosc / Lua 插件栈作为历史参考，README 与发布索引随正式版同步。

<details>
<summary><b>技术架构</b></summary>

<br>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/architecture-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/architecture-light.svg">
  <img alt="Vela 架构：Flutter 透明 UI 叠层 → vela_core 纯 Dart 契约 → Win32 原生 libmpv 宿主 + 独立 HTTP 隔离侧车" src="docs/assets/architecture-dark.svg" width="100%">
</picture>

| 模块 | 实现 |
| :--- | :--- |
| 桌面外壳与协调器 | `apps/vela_desktop`：分栏控制中心、极简主页（预留 `HomeLandingSlot` Stage 2 插槽）、`ShortcutCoordinator` / `EnhancementCoordinator` / `AudioCoordinator` / `HomeShelfCoordinator` 独立 `ValueNotifier` 局部刷新；诊断直达 <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>D</kbd>。 |
| 视频宿主与平台能力 | 独立 Win32 `wid` 宿主承接 `libmpv`（`vo=gpu-next`、`gpu-api=vulkan`、`hwdec=nvdec`），Flutter 绘制透明叠层；`main.cpp` 单实例 `CreateMutexW` + UTF-8 环回转发、主线程 `SetThreadExecutionState` 防息屏与 `Win32ImeGuard`。详见 [ADR-001 / AGENTS.md](https://github.com/Moonhan2025/Vela-player/blob/v0.10.0/AGENTS.md)。 |
| 画质工坊引擎 | 默认四档 + 最多 5 自定义扩展槽；纯 Vulkan / GLSL 后处理带基线快照还原；AnimeJaNai 3.12.5 官方源增量下载与 BYOR 只读预检、RIFE 音画同步自动切换、缺件/超边界 100% Fail-Open。 |
| 音频与字幕 | 原生 `libmpv` / WASAPI 音频管线（设备延迟记忆、10 段 EQ、夜间动态均衡、独占 Fail-Open、源码直通互斥）；双字幕、同目录 `Fonts/` 与 Windows 分号分隔 `sub-file-paths` 自动扫描。 |
| 弹幕管线与侧车 | 弹幕引擎 v2（互相关对齐、三层去重、爆发聚类、离线 OpenCC、屏蔽与高能波峰）；`danmu_api` 独立 Node 进程仅监听 `127.0.0.1`，空态零拉起、开播按需懒启与空闲自动回收，支持低内存模式与外部侧车零误杀。 |
| 媒体身份与持久化 | 16 MiB MD5 → `(bangumiId, episode)` → 无冲突季作用域 `(seriesKey, episodeNumber)` 三级精确匹配；`VersionedFileStore` 串行原子写（`.tmp` 替换）与 `.corrupt.bak` 坏档恢复；封面后台降采样有界 LRU 磁盘缓存。 |

`packages/vela_core` 保持纯 Dart（仅依赖 `meta`），零 `package:flutter`、`dart:io` 或 `dart:ffi` 依赖。

</details>

<details>
<summary><b>仓库结构与构建</b></summary>

<br>

```text
apps/vela_desktop/   Flutter 桌面壳、Plan B 宿主桥接、协调器与 UI
packages/vela_core/  纯 Dart 契约：播放 / 音频 / 画质 / 弹幕 / 媒体身份 / 启动载荷
packaging/           NSIS 免管理员安装器（含可选 HKCU 关联）与预算哨兵打包脚本
sidecars/danmu-api/  AGPL 侧车启动器与便携加固脚本
docs/                Roadmap、架构契约、验收记录与品牌资产
```

需要 Flutter Windows 桌面工具链、Visual Studio C++ 桌面负载，以及本机的 `libmpv-2.dll` / 可选 AnimeJaNai 运行时。二进制、模型与本机配置均不进入 Git。

```powershell
# 构建（Config 可选 Debug / Release）
pwsh -NoProfile -File apps/vela_desktop/scripts/build_windows.ps1 -Config Release -Offline -FlutterBin <flutter.bat>

# 门禁：两个包均需 0 error / 0 warning、测试全绿（0 skip）
cd packages/vela_core
dart analyze
dart test
cd ../../apps/vela_desktop
flutter analyze
flutter test

# 打包静态预检（体积 / 文件数预算哨兵与合规清单）
pwsh -NoProfile -File packaging/package_windows.ps1 -PlanOnly
```

- `vela_runtime.json`（gitignored）描述本机 `libmpv`、AnimeJaNai 路径与侧车启动器；详细规范见 [AGENTS.md](https://github.com/Moonhan2025/Vela-player/blob/v0.10.0/AGENTS.md)。
- Git Bash 下直接调用 `makensis` 需设置 `MSYS2_ARG_CONV_EXCL='*'`，防止 `/S`、`/D=` 被路径转换。

</details>

## 许可

Vela 主仓库代码以 **MIT** 授权。`danmu_api` 以 **AGPL-3.0** 作为独立侧车进程运行，通过本机 HTTP 通信，不与主程序链接；离线简繁字符映射表来自 `OpenCC v1.4.2`（**Apache-2.0**）；随包 `libmpv-2.dll`、`node.exe`、`7zr.exe` 的许可与对应源码说明见 [`LICENSES/`](https://github.com/Moonhan2025/Vela-player/tree/v0.10.0/LICENSES)。项目不内置盗版或灰区站点抓取规则。

<details>
<summary><b>文档索引与许可文件</b></summary>

<br>

| 类别 | 链接 |
| :--- | :--- |
| 设计文档 | [Roadmap](https://github.com/Moonhan2025/Vela-player/blob/v0.10.0/docs/ROADMAP.md) · [Stage 1 M1 契约](https://github.com/Moonhan2025/Vela-player/blob/v0.10.0/docs/architecture/stage1-m1-contracts.md) · [Changelog](https://github.com/Moonhan2025/Vela-player/blob/v0.10.0/CHANGELOG.md) |
| 第三方许可 | [Third-Party Licenses](https://github.com/Moonhan2025/Vela-player/blob/v0.10.0/THIRD_PARTY_LICENSES.md) · [Upstream](https://github.com/Moonhan2025/Vela-player/blob/v0.10.0/UPSTREAM.md) |
| 随包许可 | [Bundled Licenses](https://github.com/Moonhan2025/Vela-player/tree/v0.10.0/LICENSES) · [libmpv / FFmpeg notice](https://github.com/Moonhan2025/Vela-player/blob/v0.10.0/LICENSES/libmpv-FFmpeg-NOTICE.txt) · [7zr LZMA SDK notice](https://github.com/Moonhan2025/Vela-player/blob/v0.10.0/LICENSES/7zr-LZMA-SDK.NOTICE.txt) · [OpenCC License](https://github.com/Moonhan2025/Vela-player/blob/v0.10.0/packages/vela_core/LICENSE-OpenCC) |
| libmpv 源码 | [the-database/mpv @41868e175](https://github.com/the-database/mpv/tree/41868e1757bea768b07b0e020aa11b9654772c22) · [mpv-winbuild 构建脚本](https://github.com/the-database/mpv-winbuild) |

Flutter 构建产物中的 `data/flutter_assets/NOTICES.Z` 汇总了 Dart 依赖许可。

</details>

<details>
<summary><b>致谢</b></summary>

<br>

- **[mpv](https://github.com/mpv-player/mpv) / libmpv / [libplacebo](https://github.com/haasn/libplacebo) / [FFmpeg](https://ffmpeg.org/)** —— 播放与渲染内核；AnimeJaNai 运行时在此基础上提供超分与补帧。
- **[AnimeJaNai](https://github.com/the-database/mpv-AnimeJaNai) / [RIFE](https://github.com/hzwer/ECCV2022-RIFE) / NVIDIA [TensorRT](https://developer.nvidia.com/tensorrt) & [CUDA](https://developer.nvidia.com/cuda-toolkit)** —— 超分与补帧能力（外部运行时，不随仓库分发）。
- **[media_kit](https://github.com/media-kit/media-kit)** —— Flutter 的 libmpv 绑定；**[Flutter](https://flutter.dev/) / [Dart](https://dart.dev/)** —— 跨平台 UI 与应用框架。
- **[OpenCC](https://github.com/BYVoid/OpenCC)**（Apache-2.0）—— 离线简繁转换字符映射表；**7-Zip LZMA SDK (`7zr.exe`)**（Public Domain）—— 官方源受管运行时合规解包。
- **[uosc](https://github.com/tomasklaen/uosc) / [uosc_danmaku](https://github.com/Tony15246/uosc_danmaku) / [thumbfast](https://github.com/po5/thumbfast)** —— Stage 0 的 B 站风 UI 与经典弹幕渲染；**[mpv.net](https://github.com/stax76/mpv.net)** —— 交互参考。
- **[danmu_api](https://github.com/huangxd-/danmu_api)**（AGPL-3.0）及 **[弹弹play](https://www.dandanplay.com/)、[Bangumi](https://bgm.tv/)、[animeko](https://github.com/open-ani/animeko)** 等上游源 / API —— 弹幕与元数据聚合，在独立侧车中运行。
- **参与实机测试与反馈的同学、学校环境与社区贡献者** —— 让边界问题能被看见并修掉。

致谢不替代许可。完整许可、修改清单与源码边界见 [THIRD_PARTY_LICENSES.md](https://github.com/Moonhan2025/Vela-player/blob/v0.10.0/THIRD_PARTY_LICENSES.md) 与 [UPSTREAM.md](https://github.com/Moonhan2025/Vela-player/blob/v0.10.0/UPSTREAM.md)。

</details>