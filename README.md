<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/wordmark-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/wordmark-light.svg">
  <img alt="Vela" src="docs/assets/wordmark-dark.svg" width="100%">
</picture>

在 Windows 上按系列整理本地和远程番剧，接着上次的进度看。视频由 mpv / Vulkan 播放，弹幕和画质偏好按集保存。

**[安装器](https://github.com/Moonhan2025/Vela-player/releases/download/v1.3.3/Vela-Setup-1.3.3.exe)** &nbsp;·&nbsp; **[便携包](https://github.com/Moonhan2025/Vela-player/releases/download/v1.3.3/Vela-1.3.3-portable.zip)** &nbsp;·&nbsp; [Release v1.3.3](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.3.3) &nbsp;·&nbsp; [Changelog](CHANGELOG.md) &nbsp;·&nbsp; [License](LICENSE)

<sub>v1.3.3 &nbsp;·&nbsp; Windows 10 / 11 x64 &nbsp;·&nbsp; 需要 Vulkan 显卡驱动 &nbsp;·&nbsp; 免管理员安装</sub>

</div>

<p align="center">
  <img src="docs/assets/playback.jpg" alt="Vela 播放界面：满屏弹幕、居中底栏、透明顶栏与高能进度条" width="100%">
</p>

<br>

## 核心体验

**把自己的片源放进同一个番剧库。**
在「片源」中添加本地目录或连接 WebDAV、Emby、Jellyfin，再执行增量扫描。用 Ctrl+K 搜索番剧和片源，按季选集，或在首页「继续观看」。Emby、Jellyfin 需要原片直放，暂不支持服务端转码或烧录字幕。

Vela 会结合本地文件前 16 MiB 的内容哈希、已确认的 Bangumi 条目、系列和集号来判断进度能否继承。

中英混拼、别名繁杂的番名也能对上 Bangumi 中文名与官方封面；万一认错，在主页海报上右键，即可按整个系列修正。

**弹幕永存，满屏也有秩序。**
Vela 优先加载已保存的弹幕。自动匹配会核对篇章和集号，主来源稀疏时尝试从另一个来源补齐同一集。按 Ctrl+D 可手动选番或通过支持的视频链接导入。弹幕源的编号与 Bangumi 条目分别保存。

**离线番表**　离线番表选编自 [bangumi-data 0.3.242](https://github.com/bangumi-data/bangumi-data/tree/719e1f51a25cfea3f440e170eeac5389ada4c5b3)，由 bangumi-data 贡献者按 [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) 授权。Vela 筛选了 121 部作品，保留条目编号、类型、开播时间和标题，合并重复译名，未收录图片和站点链接。

**备用封面与隐私**　可在「控制中心 → 媒体库与历史 → 使用备用封面来源」关闭。默认开启。官方查询不可用时，Vela 可通过 jsDelivr 获取固定版本的 [bangumi-data](https://github.com/bangumi-data/bangumi-data) 公开目录（[CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)），在本机按标题查找条目。目录请求不含片名、文件名、路径、哈希或凭据。核对条目时 Bangumi 可见作品编号。取图时 Bangumi 或已匹配弹幕的图片服务 assets.anixplayer.net 可见相应图片路径。各服务可见网络连接的 IP。备用海报仅用于展示，不修改手动绑定。关闭后保留既有缓存，官方查询及独立的弹幕匹配仍按原设置运行。

**原画直通，按需越级。**
默认原画直出，不强加任何滤镜。支持 Vulkan 的兼容显卡可开启去色带、锐化、色彩微调与 HDR 色调映射，或挂载自备 `.glsl` 着色器。NVIDIA RTX 用户可从官方源按需安装 AnimeJaNai 超分与 RIFE 补帧，组件可存放在任意磁盘；在「原画 / 超分 / 补帧 / 双擎」之外还能自由扩展画质槽，开启补帧时自动匹配音画同步。按住 <kbd>C</kbd> 随时对比原画，片源超出范围或组件缺失时自动退回原画。

**开得快，看得静。**
首页以海报展示最近添加与继续观看的番剧。选集时可以分开查看正片、特别篇和 OVA。画面、音频、字幕和弹幕都能在控制中心调整。

## 设计取舍

- **不内置片源站点抓取规则。** 可以使用自己的本地目录和媒体服务器，也可订阅可信的外部规则仓库。初始列表为空，导入时会检查敏感字段。请仅使用已获授权的内容。参阅[仓库规范与独立模板](docs/rule-repository-spec.md)。
- **不随包分发 AI 模型与闭源运行时。** AnimeJaNai / RIFE 模型与 TensorRT / CUDA 运行库不进安装包，默认原画直通——体积可控，行为可预期。
- **视频走独立原生窗口 + Vulkan。** Flutter 纹理共享在 Windows 下与 TensorRT 的 CUDA 上下文冲突，因此由独立原生窗口承接 `libmpv`，界面作为透明层叠在上方；代价是显卡驱动必须支持 Vulkan。
- **弹幕聚合隔离在独立进程。** `danmu_api`（AGPL-3.0）作为独立进程运行，仅经本机 HTTP 通信，不与主程序混编，空闲或退回主页后自动关闭。
- **目前只有 Windows，安装器尚未代码签名。**

## 演进路线

v1.3.3 将自定义外置弹幕服务独立持久化至用户数据目录以避免升级丢失，修复本地文件移动中断重扫失联、WebDAV 局部 403 阻断、多缺项分批核验、外置弹幕路径大小写区分、诊断快捷键重绑、特殊命名剧集分组及浅色模式筛选与评分对比度。想了解每次变化，见 [历代版本导读](docs/releases/HISTORY.md) 与 [发行记录](docs/releases/RELEASES.md)；尚未交付的方向见 [路线图](docs/ROADMAP.md)。

## 下载与上手

| 文件 | 大小 | 说明 |
| :--- | ---: | :--- |
| [`Vela-Setup-1.3.3.exe`](https://github.com/Moonhan2025/Vela-player/releases/download/v1.3.3/Vela-Setup-1.3.3.exe) | 72.99 MiB | 推荐。免管理员，支持可选文件关联与原地更新 |
| [`Vela-1.3.3-portable.zip`](https://github.com/Moonhan2025/Vela-player/releases/download/v1.3.3/Vela-1.3.3-portable.zip) | 106.48 MiB | 便携版，解压即用，不写注册表 |

| 系统要求 | |
| :--- | :--- |
| 系统 | Windows 10 / 11 x64 |
| 显卡驱动 | 支持 Vulkan 的 NVIDIA / AMD / Intel 原厂驱动（安装器会预检） |
| 画面增强（可选） | 纯 Vulkan / `.glsl` 后处理无需 RTX；AI 超分 / 补帧需 NVIDIA RTX（RTX 40 已完整验证，RTX 20/30 可试跑） |

[第一次使用 Vela：从下载校验到打开第一集](docs/GETTING_STARTED.md)

1. **安装**：先[校验所下载的文件](docs/GETTING_STARTED.md#校验下载文件)，再运行安装器（可选文件关联），或完整解压便携包后运行 `vela_desktop.exe`。
2. **打开一集**：首次首页提供「打开本地视频」「添加本地番剧目录」「连接 NAS / 媒体库」。只想看片，可直接拖入视频；把目录添加到片库时，保存片源后还需点「增量扫描」。NAS 或媒体服务器先保存、测试连接，再扫描。在线规则不在首次首页的三张卡片里：从「片源 → 打开在线来源」进入管理。
3. **弹幕与字幕**：默认尝试自动匹配弹幕；没匹配时可手动选番；也支持拖入本地 `.xml` / `.json` 弹幕、外挂字幕或音轨。
4. **续播与增强**：进度、画质档位与弹幕绑定自动记忆，确认是同一集同一版本时可继承进度，身份不明时保留原记录；需要画面增强时在控制中心按需开启。

<details>
<summary><b>校验、安装细节与已知限制</b></summary>

<br>

**SHA256**

```text
c304682e48ce9af11b7ab82558ee659af3ee41c751c3a4ea75890280bf86bcb9  Vela-Setup-1.3.3.exe  76,540,197 bytes
0b94f6254c5706cfdf2a9d29b8ba7c9fa56c58fcb6a72139a4cdbd95f2df3499  Vela-1.3.3-portable.zip  111,648,865 bytes
```

可用 `Get-FileHash .\Vela-Setup-1.3.3.exe -Algorithm SHA256` 校验，对照 [本版 SHA256SUMS.txt](https://github.com/Moonhan2025/Vela-player/releases/download/v1.3.3/SHA256SUMS.txt) 中同名文件的摘要。不一致就不要运行；哈希一致不能代替数字签名。

**安装与更新**

- 安装器尚未代码签名。下载后请核对来源和文件摘要。
- 默认安装到 `%LOCALAPPDATA%\Programs\Vela`，使用当前用户级 `HKCU` 注册表项。原版安装器在干净 Windows 环境下的安装、升级、文件关联和卸载流程尚未完整实测。
- 观看记录、弹幕绑定与自发弹幕保存在 `%LOCALAPPDATA%\Vela`；便携版同样使用此目录，卸载与原地更新设计为保留这些数据；建议升级前完全退出并备份。
- 支持应用内检查更新与原地升级（含实验版通道），升级前强制校验 `SHA256SUMS.txt`。

**已知限制**

- 为降低首次播放异常的风险，Vela 默认在自己的 Vulkan 预检和播放进程中关闭 Overwolf 游戏叠加层。可在「控制中心 → 视频」中允许，下次启动生效。若遇异常，选择「恢复默认并重试」。
- 部分网页需要 WebView2 运行时。规则可用性检查只反映当前首页响应，不能保证每集都可播放。
- 便携版原地升级后首次启动可能短暂无响应，请稍候。
- 旧版安装目录里可能保留旧弹幕脚本及历史，新版默认不会加载这些脚本。若旧记录的海报有误，可在番剧卡片上手动修正。
- 仅有 Microsoft Basic Display 的虚拟机或无 Vulkan 驱动的老机器无法播放。
- 弹幕源可用性取决于网络；开启「低内存模式」后开播不自动匹配弹幕，手动搜索时才启动后台服务。
- AI 超分 / 补帧依赖外部 AnimeJaNai 运行时，需在控制中心按需下载官方包或导入本地目录。

</details>

## 常见问题

<details>
<summary>Vela 免费吗？打开后为什么没有片源？</summary>

Vela 可以免费下载使用。发现页的番表只有作品信息，不含视频；Vela 也不附带站点规则或订阅地址。

</details>

<details>
<summary>我有本地视频或 NAS，怎么开始看？</summary>

可以直接拖入自己的视频。要长期整理本地目录或服务器片源，保存后还要进行「增量扫描」；NAS 先测试连接。Emby 与 Jellyfin 目前需要能直放原文件，不支持服务端转码或烧录字幕。

</details>

<details>
<summary>可以自己加在线来源吗？</summary>

在「片源 → 打开在线来源」导入你信任且有权使用的规则文件或仓库。规则能导入不等于每一集都能播；某一集打不开时，先试一段本地视频，区分是片源问题还是电脑上的播放问题。

</details>

<details>
<summary>我的电脑能用吗？有没有手机版？</summary>

v1.3.3 发布的是 Windows 10 / 11 x64 版，播放需要支持 Vulkan 的显卡原厂驱动。这个版本没有 macOS、Linux、Android 或 iOS 安装包。

</details>

<details>
<summary>Windows 提示「未知发布者」，还能装吗？</summary>

v1.3.3 的安装器和播放器尚未代码签名。先确认来自项目的正式发布页，再按[校验步骤](docs/GETTING_STARTED.md#校验下载文件)比对同版本、同名文件的 SHA‑256；不一致就不要运行。哈希一致也不能代替数字签名或证明文件安全。

</details>

<details>
<summary>用便携版，进度也会跟着 U 盘走吗？</summary>

不会。便携版只是不需要安装，观看记录、弹幕绑定和自己发的弹幕仍保存在这台电脑的 `%LOCALAPPDATA%\Vela`，不是解压目录。

</details>

<details>
<summary>弹幕没出现，或者配到了别集，怎么办？</summary>

播放时按 `Ctrl+D`，按番名和集号手动选，也可以把自己的 XML 或 JSON 弹幕拖进窗口。开启低内存模式后，需要手动搜索。

</details>

<details>
<summary>没有 RTX，能看原画或开滤镜吗？</summary>

原画播放和锐化、去色带等 Vulkan 滤镜都不要求 RTX。AnimeJaNai 超分、RIFE 补帧才需要兼容的 NVIDIA RTX 和另装的组件，详见[画质增强说明](docs/GETTING_STARTED.md#画质增强需要什么)。

</details>

<details>
<summary>更新前要备份什么？</summary>

完全退出 Vela，备份 `%LOCALAPPDATA%\Vela`；其中可能含有个人信息，请妥善保管。升级后核对观看进度与常用配置。原地升级和卸载设计为保留数据，但本版尚未完整验证成品安装、升级和卸载的全过程。

</details>

<details>
<summary>反馈问题时，需要发视频或原始日志吗？</summary>

不需要。按 `Ctrl+Shift+D` 打开诊断页，再点复制脱敏摘要，写清操作步骤和实际现象；发出前再遮掉用户名、私人路径、服务器地址和令牌；不要公开原始日志或私人媒体。

</details>

[查看完整 FAQ：播放排查、封面和隐私说明](docs/FAQ.md)

**问题反馈**：按 <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>D</kbd> 打开诊断页复制脱敏摘要，检查并遮挡私人内容后，连同复现步骤提交到 [Issues](https://github.com/Moonhan2025/Vela-player/issues)。原始日志只在排查确有必要且充分脱敏时另行提供。

---

## 开发者

本页的源码和文档链接随当前分支或标签切换。查看正式发布版请选 `v1.3.3`，参与开发请先阅读 [贡献指南](CONTRIBUTING.md)。历史版本可按标签查看。

<details>
<summary><b>技术架构</b></summary>

<br>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/architecture-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/architecture-light.svg">
  <img alt="Vela 架构：Flutter 透明 UI 叠层 → vela_core 纯 Dart 契约 → Win32 原生 libmpv 宿主 + 经本机 HTTP 隔离的独立弹幕进程" src="docs/assets/architecture-dark.svg" width="100%">
</picture>

| 模块 | 实现 |
| :--- | :--- |
| 桌面外壳 | `apps/vela_desktop`：居中底栏、透明顶栏、分栏控制中心与番剧库工作区；`ShortcutCoordinator` / `EnhancementCoordinator` / `AudioCoordinator` / `HomeShelfCoordinator` 独立 `ValueNotifier` 局部刷新；诊断入口 <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>D</kbd>。 |
| 视频宿主与平台 | 独立 Win32 `wid` 窗口承接 `libmpv`（`vo=gpu-next`、`gpu-api=vulkan`、`hwdec=nvdec`），Flutter 只绘制透明叠层；`main.cpp` 单实例 `CreateMutexW` + UTF-8 回环转发、主线程 `SetThreadExecutionState` 防息屏与 `Win32ImeGuard`。见 [ADR-001 / AGENTS.md](AGENTS.md)。 |
| 画质引擎 | 默认四档 + 最多 5 个自定义扩展槽；纯 Vulkan / `.glsl` 后处理带基线快照还原；AnimeJaNai 3.12.5 官方源增量下载与本地自备运行时只读预检、RIFE 音画同步自动切换，异常安全回落原画。 |
| 音频与字幕 | 原生 `libmpv` / WASAPI 音频管线（设备延迟记忆、10 段 EQ、夜间均衡、独占与源码直通互斥）；双字幕、`Fonts/` 字体目录与 Windows 分号分隔 `sub-file-paths` 自动扫描。 |
| 弹幕与弹幕服务 | 本地先出 + 远端分批流式补充、跨源波形互相关对齐、三层去重、复读聚类、离线 OpenCC 简繁、屏蔽与高能波峰；`danmu_api` 独立 Node 进程仅监听 `127.0.0.1`，按需启动与空闲自动回收，不误关外部自行运行的实例。 |
| 媒体身份与存储 | 16 MiB MD5 → `(bangumiId, episode)` → 无冲突 `(seriesKey, episodeNumber)` 三级精确继承；`VersionedFileStore` 串行原子写（`.tmp` 替换）与 `.corrupt.bak` 坏档恢复；封面后台降采样 LRU 磁盘缓存。 |

`packages/vela_core` 是纯 Dart 领域契约（仅依赖 `meta`），不依赖 Flutter、libmpv 或 FFI。

</details>

<details>
<summary><b>仓库结构与构建</b></summary>

<br>

```text
apps/vela_desktop/   Flutter 桌面壳、原生视频窗口桥接与 UI
packages/vela_core/  纯 Dart 契约：播放 / 音频 / 画质 / 弹幕 / 媒体身份
packaging/           NSIS 免管理员安装器（含可选 HKCU 关联）与打包脚本
sidecars/danmu-api/  AGPL 弹幕服务启动器与便携加固脚本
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
cd ../..
pwsh -NoProfile -File packaging/package_windows.ps1 -PlanOnly
```

- `vela_runtime.json`（gitignored）描述本机 `libmpv`、AnimeJaNai 路径与弹幕服务启动器；字段说明见 [AGENTS.md](AGENTS.md)。
- Git Bash 下调用 `makensis` 需设置 `MSYS2_ARG_CONV_EXCL='*'`，防止 `/S`、`/D=` 被路径转换。

</details>

## 许可

Vela 主仓库代码以 **MIT** 授权。`danmu_api` 以 **AGPL-3.0** 作为独立进程运行，通过本机 HTTP 通信，不与主程序链接；离线简繁映射表来自 `OpenCC v1.4.2`（**Apache-2.0**），离线站点后缀表来自 Mozilla `Public Suffix List`（**MPL-2.0**）；随包 `libmpv-2.dll`、`node.exe`、`7zr.exe` 的许可与对应源码说明见 [`LICENSES/`](LICENSES)。项目不内置盗版或灰区站点抓取规则。

<details>
<summary><b>文档索引与许可文件</b></summary>

<br>

| 类别 | 链接 |
| :--- | :--- |
| 设计文档 | [Roadmap](docs/ROADMAP.md) · [Stage 1 核心契约](docs/architecture/stage1-m1-contracts.md) · [Changelog](CHANGELOG.md) |
| 第三方许可 | [Third-Party Licenses](THIRD_PARTY_LICENSES.md) · [Upstream](UPSTREAM.md) |
| 随包许可 | [Bundled Licenses](LICENSES) · [libmpv / FFmpeg notice](LICENSES/libmpv-FFmpeg-NOTICE.txt) · [7zr LZMA SDK notice](LICENSES/7zr-LZMA-SDK.NOTICE.txt) · [OpenCC License](LICENSES/OpenCC-APACHE-2.0.txt) |
| libmpv 源码 | [the-database/mpv @41868e175](https://github.com/the-database/mpv/tree/41868e1757bea768b07b0e020aa11b9654772c22) · [mpv-winbuild 构建脚本](https://github.com/the-database/mpv-winbuild) |

官方画质增强清单锁定上游 AnimeJaNai 3.12.5，且只记录元信息：3/3 组件 SHA-256 已核实，**TensorRT Runtime 与 RIFE 的许可仍待核实**（清单中显式标记为 `unresolved`）；Vela 不转载托管任何模型或运行时，均在用户本机从官方源按需获取。Flutter 构建产物中的 `data/flutter_assets/NOTICES.Z` 汇总了 Dart 依赖许可。

</details>

## 贡献者

<p>
  <a href="https://github.com/Moonhan2025"><img src="docs/assets/contributors/moonhan2025.svg" width="64" height="64" alt="Moonhan2025" title="Moonhan2025 · 开发与维护"></a>
  <a href="https://gemini.google.com/"><img src="docs/assets/contributors/gemini.svg" width="64" height="64" alt="Gemini" title="Google Gemini · AI 协作"></a>
  <a href="https://chatgpt.com/"><img src="docs/assets/contributors/chatgpt.svg" width="64" height="64" alt="ChatGPT" title="OpenAI ChatGPT · AI 协作"></a>
</p>

Vela 由 **[Moonhan2025](https://github.com/Moonhan2025)** 开发和维护，**[Gemini](https://gemini.google.com/)**（Google）与 **[ChatGPT](https://chatgpt.com/)**（OpenAI）协助开发和代码审查。感谢每一位参与实机测试、提交问题和贡献代码的朋友！

## 致谢

感谢提供测试环境的学校和参与试用的同学，也感谢以下开源项目及其维护者。

<details>
<summary><b>开源项目与技术致谢</b></summary>

<br>

- **[mpv](https://github.com/mpv-player/mpv) / libmpv / [libplacebo](https://github.com/haasn/libplacebo) / [FFmpeg](https://ffmpeg.org/)** —— 播放与渲染内核；AnimeJaNai 运行时在此基础上提供超分与补帧。
- **[AnimeJaNai](https://github.com/the-database/mpv-AnimeJaNai) / [RIFE](https://github.com/hzwer/ECCV2022-RIFE) / NVIDIA [TensorRT](https://developer.nvidia.com/tensorrt) & [CUDA](https://developer.nvidia.com/cuda-toolkit)** —— 超分与补帧能力（外部运行时，不随仓库分发）。
- **[media_kit](https://github.com/media-kit/media-kit)** —— Flutter 的 libmpv 绑定；**[Flutter](https://flutter.dev/) / [Dart](https://dart.dev/)** —— 跨平台 UI 与应用框架。
- **[OpenCC](https://github.com/BYVoid/OpenCC)**（Apache-2.0）—— 离线简繁转换字符映射表；**7-Zip LZMA SDK (`7zr.exe`)**（Public Domain）—— 官方源组件的合规解包。
- **[uosc](https://github.com/tomasklaen/uosc) / [uosc_danmaku](https://github.com/Tony15246/uosc_danmaku) / [thumbfast](https://github.com/po5/thumbfast)** —— Stage 0 的 B 站风 UI 与经典弹幕渲染；**[mpv.net](https://github.com/stax76/mpv.net)** —— 交互参考。
- **[danmu_api](https://github.com/huangxd-/danmu_api)**（AGPL-3.0）及 **[弹弹play](https://www.dandanplay.com/)、[Bangumi](https://bgm.tv/)、[animeko](https://github.com/open-ani/animeko)** 等上游源 / API —— 弹幕与元数据聚合，在独立进程中运行。

致谢不替代许可。完整许可、修改清单与源码边界见 [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) 与 [UPSTREAM.md](UPSTREAM.md)。

</details>
