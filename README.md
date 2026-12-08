<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/wordmark-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/wordmark-light.svg">
  <img alt="Vela" src="docs/assets/wordmark-dark.svg" width="100%">
</picture>

以剧集为中心的 Windows 看番播放器。原生 mpv Vulkan 渲染，进度、弹幕与画质跟着这一集走，而不是跟着文件名。

**[安装器](https://github.com/Moonhan2025/Vela-player/releases/download/v0.10.6/Vela-Setup-m5.exe)** &nbsp;·&nbsp; **[便携包](https://github.com/Moonhan2025/Vela-player/releases/download/v0.10.6/Vela-m5-portable.zip)** &nbsp;·&nbsp; [Release v0.10.6](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.10.6) &nbsp;·&nbsp; [Changelog](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-v0106/CHANGELOG.md) &nbsp;·&nbsp; [License](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-v0106/LICENSE)

<sub>v0.10.6 &nbsp;·&nbsp; Windows 10 / 11 x64 &nbsp;·&nbsp; 需要 Vulkan 显卡驱动 &nbsp;·&nbsp; 免管理员安装</sub>

</div>

<p align="center">
  <img src="docs/assets/playback.jpg" alt="Vela 播放界面：满屏弹幕、居中底栏、透明顶栏与高能进度条" width="100%">
</p>

<br>

## 核心体验

**认剧集，不认文件名。**
Vela 取文件前 16 MiB 内容哈希（与弹弹play 同方案）作为这一集的身份；如果之后从 WEB 洗版到 BDRip、换了压制组或挪了文件夹，也能按已确认的 Bangumi 条目或同一季的集号精准接上，跨季与 SP 绝不乱猜：

```text
[ANi] 化物語 - 12 [1080P][WEB].mkv
  ↓ 改名、挪进新文件夹，或换压制组洗版
[VCB-Studio] 化物語 [12][Ma10p_1080p].mkv    进度、画质档位与弹幕照旧
```

顶栏、选集与首页会异步补上 Bangumi 中文名与官方封面，二次打开直接呈现。

**弹幕永存，看得清爽。**
本地弹幕先出，远端多源在后台分批补充，并自动对齐不同来源之间的时间轴偏移。三层去重与刷屏折叠（`×N`）让满屏弹幕更有秩序，你自己发的弹幕永远不会被合并掉。支持离线简繁转换、关键词 / 正则屏蔽、一键剧透防火墙与高能波峰直跳；每一集的弹幕绑定都会缓存，手动绑定优先，再次打开直接加载。

**原画直通，按需越级。**
默认原画直出，不强加任何滤镜。没有 NVIDIA 显卡也能启用纯 Vulkan 后处理（去色带、锐化、色彩微调、HDR 色调映射）或挂载自备 `.glsl` 着色器；NVIDIA RTX 用户可按需从官方源安装或导入自备 AnimeJaNai 运行时，在「原画 / 超分 / 补帧 / 双擎」之外自由扩展自定义画质槽，开启 RIFE 补帧时自动匹配音画同步。按住 <kbd>C</kbd> 随时对比原画，片源超界或缺件时自动退回原画。

**安静顺手的看番闭环。**
拖入单个视频、框选多集或整个文件夹，都会自动排成自然序连播队列；默认单实例防止误开多窗抢占显存（可在设置中放开双开），安装时可选登记系统「打开方式」。原生 WASAPI 音频支持设备热切、分设备延迟记忆、10 段均衡器与独占 / 直通；字幕支持双语同屏，自动加载同目录 `Fonts/` 字体以及 `Subs/`、`Subtitles/`、`字幕/` 子目录。中文输入法下快捷键不弹候选框，播放期间自动防息屏；不需要弹幕时后台服务零常驻，也提供低内存模式与原地自更新。

## 设计取舍

- **不内置片源站点抓取规则。** 当前版本面向你自己的本地文件；将来的规则源接口也不会内置盗版或灰区站点。
- **不随包分发 AI 模型与闭源运行时。** AnimeJaNai / RIFE 模型与 TensorRT / CUDA 运行库不进安装包，默认原画直通——体积可控，行为可预期。
- **视频走独立原生窗口 + Vulkan（Plan B）。** Flutter 纹理共享在 Windows 下与 TensorRT 的 CUDA 上下文冲突，因此采用独立原生窗口承接 `libmpv`；代价是显卡驱动必须支持 Vulkan。
- **弹幕聚合隔离在独立进程。** `danmu_api`（AGPL-3.0）作为独立进程仅经本机 HTTP 通信，不与主程序混编，空闲或退回首页后自动关闭。
- **目前只有 Windows，安装器尚未代码签名。**

## 演进路线

**Stage 1 · v0.x（当前 v0.10.6）** —— 把 Windows 本地看番播放器的基本功打透：原生 Vulkan 渲染、剧集身份与洗版继承、混拼番名与系列级手动 Bangumi 修正、多源弹幕管线、自由画质工坊与 AI 组件自定义存储目录、原生音频、耳机/锁屏自动暂停、非正片连播过滤、`.vela-profile` 脱敏备份、`Ctrl+K` 命令面板、`/S` 真静默更新，以及高密黑曜石暗码织物、`5×2` 响应式海报墙、影院熄灯幕布转场与无抖动极限冷启动体验。

**Stage 2 · v1.0+（规划中）** —— 在同一底座上扩展可自定义主页与多片源层（私有云 / NAS：WebDAV、SMB、Emby、Jellyfin 与开放的社区规则源）、自适应画质调优，并逐步走向 macOS、Linux 与移动端。

完整蓝图见 [docs/ROADMAP.md](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-v0106/docs/ROADMAP.md)。

## 下载与上手

| 文件 | 大小 | 说明 |
| :--- | ---: | :--- |
| [`Vela-Setup-m5.exe`](https://github.com/Moonhan2025/Vela-player/releases/download/v0.10.6/Vela-Setup-m5.exe) | 68.6 MB | 推荐。免管理员，支持可选文件关联与原地更新 |
| [`Vela-m5-portable.zip`](https://github.com/Moonhan2025/Vela-player/releases/download/v0.10.6/Vela-m5-portable.zip) | 101.6 MB | 便携版，解压即用，不写注册表 |

| 系统要求 | |
| :--- | :--- |
| 系统 | Windows 10 / 11 x64 |
| 显卡驱动 | 支持 Vulkan 的 NVIDIA / AMD / Intel 原厂驱动（安装器会预检） |
| 画面增强（可选） | 纯 Vulkan / `.glsl` 后处理不限显卡；AI 超分 / 补帧需 NVIDIA RTX（RTX 40 已完整验证，RTX 20/30 可试跑） |

1. **安装**：运行安装器（可按需勾选系统「打开方式」），或解压便携包后运行 `vela_desktop.exe`。
2. **打开一集**：拖入视频、多选几集或整个文件夹，或直接从资源管理器打开；其余集数会自动排成连播队列。
3. **弹幕与字幕**：开播后按需自动匹配弹幕，匹配不到时手动选番即可；也支持拖入本地 `.xml` / `.json` 弹幕、外挂字幕或音轨。
4. **续播与增强**：进度、画质档位与弹幕绑定会自动记忆，洗版替换片源也能无缝接着看；需要画面增强时在控制中心按需开启。

<details>
<summary><b>校验、安装细节与已知限制</b></summary>

<br>

**SHA256**

```text
4ce40db5f1adfa752d72ce1d67e9c8d994533b24f2248f2624f41d59a1e77ca5  Vela-Setup-m5.exe  71,933,276 bytes
a01c7a47c8e7c547601a2e173600c4b9244f8bf8ff01bb6ba5ad255fb7efb555  Vela-m5-portable.zip  106,584,437 bytes
```

可用 `Get-FileHash .\Vela-Setup-m5.exe -Algorithm SHA256` 校验，或对照 Release 附带的 `SHA256SUMS.txt`。

**安装与更新**

- 安装器尚未代码签名，SmartScreen 会提示“未知发布者”：选择「更多信息 → 仍要运行」即可。
- 默认安装到 `%LOCALAPPDATA%\Programs\Vela`，仅写入当前用户级 `HKCU` 注册表项，卸载时完整清理快捷方式与关联项。
- 观看记录、弹幕绑定与自发弹幕保存在 `%LOCALAPPDATA%\Vela`；便携版同样使用此目录，卸载与原地更新均不会删除。
- 支持应用内检查更新与原地升级（含实验版通道），升级前强制校验 `SHA256SUMS.txt`。

**已知限制**

- 仅有 Microsoft Basic Display 的虚拟机或无 Vulkan 驱动的老机器无法播放。
- 弹幕源可用性取决于网络；开启「低内存模式」后开播不自动匹配弹幕，手动搜索时才启动后台服务。
- AI 超分 / 补帧依赖外部 AnimeJaNai 运行时，需在控制中心按需下载官方包或导入本地目录。

</details>

**问题反馈**：按 <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>D</kbd> 打开诊断页一键复制脱敏摘要，连同截图提交到 [Issues](https://github.com/Moonhan2025/Vela-player/issues)；如有崩溃可附 `%TEMP%\vela_planb.log` 与 `%TEMP%\vela_danmu_api.log`。

---

## 开发者

Stage 1 源码位于 **`feat/stage1-v0106`** 分支（最新正式发布 Tag `v0.10.6`），本页文档与源码链接均指向该分支。`main` 保留 Stage 0 的 uosc / Lua 插件栈作为历史参考，仅同步最新 README。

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
| 桌面外壳 | `apps/vela_desktop`：居中底栏、透明顶栏、分栏控制中心与极简主页（预留 `HomeLandingSlot` Stage 2 插槽）；`ShortcutCoordinator` / `EnhancementCoordinator` / `AudioCoordinator` / `HomeShelfCoordinator` 独立 `ValueNotifier` 局部刷新；诊断入口 <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>D</kbd>。 |
| 视频宿主与平台 | 独立 Win32 `wid` 窗口承接 `libmpv`（`vo=gpu-next`、`gpu-api=vulkan`、`hwdec=nvdec`），Flutter 只绘制透明叠层；`main.cpp` 单实例 `CreateMutexW` + UTF-8 回环转发、主线程 `SetThreadExecutionState` 防息屏与 `Win32ImeGuard`。见 [ADR-001 / AGENTS.md](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-v0106/AGENTS.md)。 |
| 画质引擎 | 默认四档 + 最多 5 个自定义扩展槽；纯 Vulkan / `.glsl` 后处理带基线快照还原；AnimeJaNai 3.12.5 官方源增量下载与 BYOR 只读预检、RIFE 音画同步自动切换，异常安全回落原画。 |
| 音频与字幕 | 原生 `libmpv` / WASAPI 音频管线（设备延迟记忆、10 段 EQ、夜间均衡、独占与源码直通互斥）；双字幕、`Fonts/` 字体目录与 Windows 分号分隔 `sub-file-paths` 自动扫描。 |
| 弹幕与侧车 | 本地先出 + 远端分批流式补充、跨源波形互相关对齐、三层去重、复读聚类、离线 OpenCC 简繁、屏蔽与高能波峰；`danmu_api` 独立 Node 进程仅监听 `127.0.0.1`，按需懒启与空闲自动回收，不误杀外部侧车。 |
| 媒体身份与存储 | 16 MiB MD5 → `(bangumiId, episode)` → 无冲突 `(seriesKey, episodeNumber)` 三级精确继承；`VersionedFileStore` 串行原子写（`.tmp` 替换）与 `.corrupt.bak` 坏档恢复；封面后台降采样 LRU 磁盘缓存。 |

`packages/vela_core` 是纯 Dart 领域契约（仅依赖 `meta`），不依赖 Flutter、libmpv 或 FFI。

</details>

<details>
<summary><b>仓库结构与构建</b></summary>

<br>

```text
apps/vela_desktop/   Flutter 桌面壳、Plan B 宿主桥接与 UI
packages/vela_core/  纯 Dart 契约：播放 / 音频 / 画质 / 弹幕 / 媒体身份
packaging/           NSIS 免管理员安装器（含可选 HKCU 关联）与打包脚本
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

# 打包静态预检
pwsh -NoProfile -File packaging/package_windows.ps1 -PlanOnly
```

- `vela_runtime.json`（gitignored）描述本机 `libmpv`、AnimeJaNai 路径与侧车启动器；字段说明见 [AGENTS.md](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-v0106/AGENTS.md)。
- Git Bash 下调用 `makensis` 需设置 `MSYS2_ARG_CONV_EXCL='*'`，防止 `/S`、`/D=` 被路径转换。

</details>

## 许可

Vela 主仓库代码以 **MIT** 授权。`danmu_api` 以 **AGPL-3.0** 作为独立进程运行，通过本机 HTTP 通信，不与主程序链接；离线简繁映射表来自 `OpenCC v1.4.2`（**Apache-2.0**）；随包 `libmpv-2.dll`、`node.exe`、`7zr.exe` 的许可与对应源码说明见 [`LICENSES/`](https://github.com/Moonhan2025/Vela-player/tree/feat/stage1-v0106/LICENSES)。项目不内置盗版或灰区站点抓取规则。

<details>
<summary><b>文档索引与许可文件</b></summary>

<br>

| 类别 | 链接 |
| :--- | :--- |
| 设计文档 | [Roadmap](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-v0106/docs/ROADMAP.md) · [Stage 1 M1 契约](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-v0106/docs/architecture/stage1-m1-contracts.md) · [Changelog](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-v0106/CHANGELOG.md) |
| 第三方许可 | [Third-Party Licenses](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-v0106/THIRD_PARTY_LICENSES.md) · [Upstream](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-v0106/UPSTREAM.md) |
| 随包许可 | [Bundled Licenses](https://github.com/Moonhan2025/Vela-player/tree/feat/stage1-v0106/LICENSES) · [libmpv / FFmpeg notice](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-v0106/LICENSES/libmpv-FFmpeg-NOTICE.txt) · [7zr LZMA SDK notice](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-v0106/LICENSES/7zr-LZMA-SDK.NOTICE.txt) · [OpenCC License](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-v0106/packages/vela_core/LICENSE-OpenCC) |
| libmpv 源码 | [the-database/mpv @41868e175](https://github.com/the-database/mpv/tree/41868e1757bea768b07b0e020aa11b9654772c22) · [mpv-winbuild 构建脚本](https://github.com/the-database/mpv-winbuild) |

官方画质增强清单锁定上游 AnimeJaNai 3.12.5 且仅记录元信息（3/3 组件 SHA-256 已核实，TensorRT Runtime 与 RIFE 许可字段仍显式标为 `unresolved`，零 Rehost）。Flutter 构建产物中的 `data/flutter_assets/NOTICES.Z` 汇总了 Dart 依赖许可。

</details>

<details>
<summary><b>致谢</b></summary>

<br>

- **[mpv](https://github.com/mpv-player/mpv) / libmpv / [libplacebo](https://github.com/haasn/libplacebo) / [FFmpeg](https://ffmpeg.org/)** —— 播放与渲染内核；AnimeJaNai 运行时在此基础上提供超分与补帧。
- **[AnimeJaNai](https://github.com/the-database/mpv-AnimeJaNai) / [RIFE](https://github.com/hzwer/ECCV2022-RIFE) / NVIDIA [TensorRT](https://developer.nvidia.com/tensorrt) & [CUDA](https://developer.nvidia.com/cuda-toolkit)** —— 超分与补帧能力（外部运行时，不随仓库分发）。
- **[media_kit](https://github.com/media-kit/media-kit)** —— Flutter 的 libmpv 绑定；**[Flutter](https://flutter.dev/) / [Dart](https://dart.dev/)** —— 跨平台 UI 与应用框架。
- **[OpenCC](https://github.com/BYVoid/OpenCC)**（Apache-2.0）—— 离线简繁转换字符映射表；**7-Zip LZMA SDK (`7zr.exe`)**（Public Domain）—— 官方源受管运行时合规解包。
- **[uosc](https://github.com/tomasklaen/uosc) / [uosc_danmaku](https://github.com/Tony15246/uosc_danmaku) / [thumbfast](https://github.com/po5/thumbfast)** —— Stage 0 的 B 站风 UI 与经典弹幕渲染；**[mpv.net](https://github.com/stax76/mpv.net)** —— 交互参考。
- **[danmu_api](https://github.com/huangxd-/danmu_api)**（AGPL-3.0）及 **[弹弹play](https://www.dandanplay.com/)、[Bangumi](https://bgm.tv/)、[animeko](https://github.com/open-ani/animeko)** 等上游源 / API —— 弹幕与元数据聚合，在独立进程中运行。
- **参与实机测试与反馈的同学、学校环境与社区贡献者** —— 让这些问题能被看见并修掉。

致谢不替代许可。完整许可、修改清单与源码边界见 [THIRD_PARTY_LICENSES.md](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-v0106/THIRD_PARTY_LICENSES.md) 与 [UPSTREAM.md](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-v0106/UPSTREAM.md)。

</details>