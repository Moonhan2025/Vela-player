<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/wordmark-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/wordmark-light.svg">
  <img alt="Vela" src="docs/assets/wordmark-dark.svg" width="100%">
</picture>

以剧集为中心的 Windows 看番播放器。原生 mpv 渲染，进度与弹幕跟着这一集走，而不是跟着文件名。

**[安装器](https://github.com/Moonhan2025/Vela-player/releases/download/v0.9.6/Vela-Setup-m5.exe)** &nbsp;·&nbsp; **[便携包](https://github.com/Moonhan2025/Vela-player/releases/download/v0.9.6/Vela-m5-portable.zip)** &nbsp;·&nbsp; [Release v0.9.6.0](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.9.6) &nbsp;·&nbsp; [License](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-v096/LICENSE)

<sub>v0.9.6 &nbsp;·&nbsp; Windows 10 / 11 x64 &nbsp;·&nbsp; 需要 Vulkan 显卡驱动 &nbsp;·&nbsp; 免管理员安装</sub>

</div>

<p align="center">
  <img src="docs/assets/playback.jpg" alt="Vela 播放界面：满屏弹幕、B 站式底栏、透明顶栏与高能进度条" width="100%">
</p>

<br>

## 核心体验

**认剧集，不认文件名。**
Vela 取文件前 16 MiB 计算内容哈希（与弹弹play 同方案），作为这一集的身份。改名、换目录、换盘符之后，进度、弹幕绑定与观看历史都还在：

```text
[VCB-Studio] Bakemonogatari [12][Ma10p_1080p].mkv
        ↓  改名、挪进新文件夹
化物語/化物語_12.mkv                 进度与弹幕照旧
```

不同压制组或重新编码的片源字节不同，会被视为另一个版本，需要重新匹配一次。顶栏与选集会异步补上 Bangumi 中文名。

**弹幕永存。**
本地弹幕先出，远端多个源在后台分批补充。精确、近似、跨源三层去重，强度可在关闭 / 标准 / 强力之间切换；你自己发的弹幕永远不会被合并掉。每一集的弹幕绑定都会缓存，手动绑定优先，再次打开同一集直接加载。

**原画直通，按需越级。**
默认不做任何增强，原画直出。如果你有 NVIDIA RTX 显卡并自备 AnimeJaNai 运行时，可以在控制中心「画质增强中控」导入 BYOR 运行时，按 S0–S3 热切超分 / 补帧槽位；启用 RIFE 时音画同步策略自动切换。RTX 40 为官方验证基线，RTX 20/30 可尝试运行，非 NVIDIA 显卡保持原画直通；超界制片源会自动退回 S0。增强生效期间默认锁定 1.0x 倍速，可在设置中放开。

**完整的看番闭环。**
同目录的其余集数自动排成连播队列：选集抽屉、片尾无缝接下一集、播放结束页。B 站式底栏、透明顶栏、高能进度条与原生画中画都在；媒体信息面板把文件声称的参数和 mpv 实测值并排列出，便于排查画面问题。

## 设计取舍

- **不内置片源站点抓取规则。** 当前版本面向你自己的本地文件；将来的规则源接口也不会内置灰区站点。
- **不随包分发模型。** AnimeJaNai / RIFE 模型与 TensorRT / CUDA 运行库都不在安装包里，默认原画直通——体积可控，行为可预期。
- **视频走独立原生窗口 + Vulkan（Plan B）。** Flutter 纹理共享路线与 TensorRT 的 CUDA 上下文冲突，因此放弃；代价是显卡驱动必须支持 Vulkan。
- **弹幕聚合放在独立进程里。** `danmu_api`（AGPL-3.0）作为侧车运行，只通过本机 HTTP 通信，不混编进主程序。
- **目前只有 Windows，安装器尚未代码签名。**

## 演进路线

**Stage 1 · v0.x（当前 v0.9.6）** —— 把本地播放器的基本功打透：原生渲染、剧集身份、弹幕管线与画质引擎。M3 版本已在低配核显机（Win10 1909 / Intel HD 530）通过 12 项实机验收；v0.8.0 补齐居中分栏控制中心、空载工作台与 BYOR 底座；v0.9.0 新增官方源受管运行时下载器、断点续传、`7zr.exe` 合规解包与版本化防 DLL 锁切换；v0.9.1 根治中文 IME 单键热键并升级 160Hz 弹幕流畅度、Bangumi 中文名与系列顺延匹配、纯 CPU 软解进度条缩略图预览及全站视觉精修；v0.9.2 带来空态冷启提速与居中图标共享元素平移、自研弹幕引擎 v2（互相关对齐 / 复读聚类 `×N` / 万条 `< 2 ms` 分片窗 / `24 MB` 显存 LRU / 离线三档简繁）、Windows 原地自更新与本地包升级，以及 `danmu_api` 打包瘦身（`-92%` 文件 / `-80%` 体积）；v0.9.3 带来主页极简与零闪现微封面、控制中心默认首屏「基本与播放」（硬件解码与 N 卡自动 `nvdec`/R1 防炸护栏、画面比例、全局字体、13–36ms 实时缩略图与开关、默认音轨勾选修复与同系列记轨）与独立「关于 Vela」页、全站四档统一 `原画 / 超分 / 补帧 / 双擎` 与三语义卡槽自由装模，以及起播/拖窗 Isolate 化与窗口位置尺寸记忆；v0.9.4 加入可定制物理键与鼠控、七栏控制中心与外观个性化、MKV 章节与 OP/ED 跳过、按住对比原画、原生截图与音轨和字幕延迟微调，并完善 Bangumi 官图匹配与播放顶栏；v0.9.5 交付自由画质工坊、播放界面打磨与 E3 字幕增强；v0.9.6 带来控制中心独立「音频」页签（设备热切换、200% 增益、夜间均衡、分设备延迟、WASAPI 独占、源码直通与 10 段 EQ）、弹幕屏蔽规则与波峰热词跳转、播完睡眠定时及拖放与全方括号识别修复。

**Stage 2 · v1.0+（尚未开始）** —— 在同一底座上扩展片源层（私有云 / NAS：WebDAV、SMB、Emby、Jellyfin；正版直链；开放的社区规则源）、Bangumi / TMDB / 弹弹play 元数据枢纽与跨端弹幕同步、自适应画质调优，并逐步覆盖 macOS、Linux 与移动端。

完整蓝图见 [docs/ROADMAP.md](docs/ROADMAP.md)。

## 下载与上手

| 文件 | 大小 | 说明 |
| :--- | ---: | :--- |
| [`Vela-Setup-m5.exe`](https://github.com/Moonhan2025/Vela-player/releases/download/v0.9.6/Vela-Setup-m5.exe) | 68.4 MB | 推荐。免管理员，装到当前用户 |
| [`Vela-m5-portable.zip`](https://github.com/Moonhan2025/Vela-player/releases/download/v0.9.6/Vela-m5-portable.zip) | 101.3 MB | 便携版，解压即用，不写注册表 |

| 系统要求 | |
| :--- | :--- |
| 系统 | Windows 10 / 11 x64 |
| 显卡驱动 | 支持 Vulkan 的 NVIDIA / AMD / Intel 原厂驱动（安装器会预检） |
| 画质增强（可选） | AI 超分 / 补帧需 NVIDIA RTX + 自备 AnimeJaNai / TensorRT 运行时；RTX 40 官方基线，RTX 20/30 可尝试。支持 Vulkan 的显卡可使用纯 Vulkan/GLSL 后处理 |

1. **安装**：运行安装器，或解压便携包后运行 `vela_desktop.exe`。
2. **打开一集**：把视频文件拖进窗口，或点首页「打开本地视频」；同目录的其余集数会自动排成连播队列。
3. **弹幕**：自动匹配当前片源；匹配不到时会弹出「搜索并绑定弹幕」，手动选番即可。也可以直接拖入本地 `.xml` / `.json` 弹幕文件。
4. **续播**：进度、画质档位与本地弹幕自动记忆，下次从「最近观看」接着看。

<details>
<summary><b>校验、安装细节与已知限制</b></summary>

<br>

**SHA256**

```text
352eedfa85ffe255363d277f83fdbee357ea8edab9d900b245db7e453679410e  Vela-Setup-m5.exe     71,679,735 bytes
6b6f8fc3601e984fdd986ba9d2e11381d551a02e877b3aec0439bad26df72bd6  Vela-m5-portable.zip  106,234,846 bytes
```

可用 `Get-FileHash .\Vela-Setup-m5.exe -Algorithm SHA256` 校验，或对照 Release 附带的 `SHA256SUMS.txt`。

**安装**

- 安装器未签名，SmartScreen 会提示“未知发布者”：选择“更多信息 → 仍要运行”即可。
- 默认安装到 `%LOCALAPPDATA%\Programs\Vela`，创建桌面 / 开始菜单快捷方式，卸载入口在系统“应用”列表。
- 观看记录、弹幕绑定与自己发的弹幕保存在 `%LOCALAPPDATA%\Vela`；便携版同样使用此目录，卸载时不会删除。

**已知限制**

- 仅有 Microsoft Basic Display 的虚拟机或老机器没有 Vulkan，无法播放。
- 弹幕源可用性取决于网络；自动匹配只保证命中集号，不保证弹幕数量。
- 文件无法读取时，身份识别退回按路径匹配，此时改名或移动会丢失进度绑定。
- 内置应用内自更新与本地 `.exe`/`.zip` 原地升级（强制 `SHA256SUMS.txt` 校验，便携版采用独立脚本同卷原子替换并支持失败回滚），另可选开启实验版（Pre-release）通道。
- 弹幕输入框或中文 IME 仍聚焦时，`i`/`T` 会进入输入法/输入框，不触发播放器 i/T 面板；按 `Esc` 让输入框失焦后恢复（文本输入焦点保护）。

</details>

**问题反馈**：在 [Issues](https://github.com/Moonhan2025/Vela-player/issues) 中附上 Windows 版本、CPU / 显卡 / 驱动版本、截图，以及退出后的两份日志 `%TEMP%\vela_planb.log` 与 `%TEMP%\vela_danmu_api.log`。

---

## 开发者

Stage 1 源码位于 **`feat/stage1-m5`** 分支，本页链接均指向该分支。`main` 仍保留 Stage 0 的 uosc / Lua 插件栈，作为历史与运行参考。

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
| 桌面外壳 | `apps/vela_desktop`：居中底栏、透明顶栏、OSD、暂停水印、音量卡、弹幕 / 画质 / 倍速面板、原生画中画与小窗布局；诊断入口在播放设置内（<kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>D</kbd>）。 |
| 视频宿主 | 独立 Win32 窗口承接 `libmpv`（`vo=gpu-next`、`gpu-api=vulkan`、`hwdec=nvdec`），Flutter 只绘制透明叠层。路线依据见 [ADR-001 / AGENTS.md](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m5/AGENTS.md)。 |
| 画质引擎 | `animejanai.conf` 全链解析与槽位热切、未知 / 失效槽位安全回落、Auto-Tuner 档位推荐；RIFE 槽位自动 `video-sync=audio` / `interpolation=no`。 |
| 弹幕管线 | 本地先出（2.5s 预算）+ 远端分批流式补充（5.5s 总预算）、三层去重、(作品, 集) 绑定缓存、单源时间轴偏移、120Hz 时间窗口查询、高能密度热力条；Flutter 叠层与经典 mpv `uosc_danmaku` 双渲染。 |
| 媒体身份 | 前 16 MiB MD5（不足取全文），读取失败回退按路径；自然序同目录连播、观看历史续播、本地弹幕 / 字幕侧车文件、Bangumi 中文名回填。 |
| 侧车与分发 | `danmu_api` 独立 Node 进程，仅监听 `127.0.0.1`、默认不启用 5321 转发代理；单文件 NSIS 免管理员安装器、Vulkan 预检、启动诊断与脱敏摘要导出。 |

`packages/vela_core` 是纯 Dart 领域契约，不依赖 Flutter、libmpv 或 FFI。

</details>

<details>
<summary><b>仓库结构与构建</b></summary>

<br>

```text
apps/vela_desktop/     Flutter 桌面壳、Plan B 宿主桥接与 UI
packages/vela_core/    纯 Dart 契约：播放 / 画质 / 弹幕 / 媒体源
packaging/             NSIS 免管理员安装器与打包脚本
sidecars/danmu-api/    AGPL 侧车启动器与便携加固脚本
docs/                  Roadmap、架构契约、验收记录与品牌资产
```

需要 Flutter Windows 桌面工具链、Visual Studio C++ 桌面负载，以及本机的 `libmpv-2.dll` / AnimeJaNai 运行时。二进制、模型与本机配置均不进入 Git。

```powershell
# 构建（Config 可选 Debug / Release）
pwsh -NoProfile -File apps/vela_desktop/scripts/build_windows.ps1 -Config Debug -Offline -FlutterBin <flutter.bat>

# 门禁：两个包均需 0 error / 0 warning、测试全绿
cd packages/vela_core
dart analyze && dart test
cd ../../apps/vela_desktop
flutter analyze && flutter test
```

- `vela_runtime.json`（gitignored）描述本机的 `libmpv`、AnimeJaNai 路径与侧车启动器；字段说明见代码与 [AGENTS.md](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m5/AGENTS.md)。
- 安装器脚本：[`packaging/vela_installer.nsi`](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m5/packaging/vela_installer.nsi)。Git Bash 下调用 `makensis` 需设置 `MSYS2_ARG_CONV_EXCL='*'`，否则 `/S`、`/D=` 会被路径转换。

</details>

## 许可

Vela 主仓库代码以 **MIT** 授权。`danmu_api` 以 **AGPL-3.0** 独立侧车进程运行，通过本机 HTTP 通信，不与主程序链接。随包 `libmpv-2.dll` / `node.exe` 的许可与对应源码说明见 [`LICENSES/`](https://github.com/Moonhan2025/Vela-player/tree/feat/stage1-m5/LICENSES)。项目不内置盗版或灰区站点抓取规则。

<details>
<summary><b>文档索引与许可文件</b></summary>

<br>

| 类别 | 链接 |
| :--- | :--- |
| 设计文档 | [Roadmap](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m5/docs/ROADMAP.md) · [Stage 1 M1 契约](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m5/docs/architecture/stage1-m1-contracts.md) · [Changelog](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m5/CHANGELOG.md) |
| 第三方许可 | [Third-Party Licenses](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m5/THIRD_PARTY_LICENSES.md) · [Upstream](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m5/UPSTREAM.md) |
| 随包许可 | [Bundled Licenses](https://github.com/Moonhan2025/Vela-player/tree/feat/stage1-m5/LICENSES) · [libmpv / FFmpeg notice](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m5b/LICENSES/libmpv-FFmpeg-NOTICE.txt) |
| libmpv 源码 | [the-database/mpv @41868e175](https://github.com/the-database/mpv/tree/41868e1757bea768b07b0e020aa11b9654772c22) · [mpv-winbuild 构建脚本](https://github.com/the-database/mpv-winbuild) |

Flutter 构建产物中的 `data/flutter_assets/NOTICES.Z` 汇总了 Dart 依赖许可。

</details>

<details>
<summary><b>致谢</b></summary>

<br>

- **[mpv](https://github.com/mpv-player/mpv) / libmpv / [libplacebo](https://github.com/haasn/libplacebo) / [FFmpeg](https://ffmpeg.org/)** —— 播放与渲染内核；AnimeJaNai 运行时在此基础上提供超分与补帧。
- **[AnimeJaNai](https://github.com/the-database/mpv-AnimeJaNai) / [RIFE](https://github.com/hzwer/ECCV2022-RIFE) / NVIDIA [TensorRT](https://developer.nvidia.com/tensorrt) & [CUDA](https://developer.nvidia.com/cuda-toolkit)** —— 超分与补帧能力（外部运行时，不随仓库分发）。
- **[media_kit](https://github.com/media-kit/media-kit)** —— Flutter 的 libmpv 绑定；**[Flutter](https://flutter.dev/) / [Dart](https://dart.dev/)** —— 跨平台 UI 与应用框架。
- **[uosc](https://github.com/tomasklaen/uosc) / [uosc_danmaku](https://github.com/Tony15246/uosc_danmaku) / [thumbfast](https://github.com/po5/thumbfast)** —— Stage 0 的 B 站风 UI 与经典弹幕渲染；**[mpv.net](https://github.com/stax76/mpv.net)** —— 交互参考。
- **[danmu_api](https://github.com/huangxd-/danmu_api)（AGPL-3.0）及 [弹弹play](https://www.dandanplay.com/)、[Bangumi](https://bgm.tv/)、[animeko](https://github.com/open-ani/animeko) 等上游源 / API** —— 弹幕与元数据聚合；它们在独立侧车中运行。
- **参与实机测试与反馈的同学、学校环境与社区贡献者** —— 让这些问题能被看见并修掉。

致谢不替代许可。完整许可、修改清单与源码边界见 [THIRD_PARTY_LICENSES.md](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m5/THIRD_PARTY_LICENSES.md) 与 [UPSTREAM.md](https://github.com/Moonhan2025/Vela-player/blob/feat/stage1-m5/UPSTREAM.md)。

</details>
