# Vela 演进总蓝图（Roadmap）

> **核心愿景**：以「作品（剧集）」为中心，打破片源、弹幕与画质引擎的绑定——打造「片源无关 × 弹幕永存 × 画质越级」的 `mpv` 内核多平台看番平台。

> **当前状态（2026-12-12）**：
> - **最新已发布正式版本**：Stage 1 **v0.10.8 已发布**（tag `v0.10.8`，版本线 `0.10.8+25`，核心 471 + 桌面 1,091 门禁与 SDR 亮度热修复通过，README 已同步至 `main`）。
> - **上一正式版**：Stage 1 **v0.10.7**（tag `v0.10.7`，版本线 `0.10.7+24`；0.10.8 修复其 SDR `target-peak=250` 亮度回归）。
> - **更早正式版**：Stage 1 **v0.10.6**（tag `v0.10.6`，`0.10.6+23`）、**v0.10.5**（tag `v0.10.5`，`0.10.5+22`）、**v0.10.4**（tag `v0.10.4`，`0.10.4+21`）、**v0.10.3**（tag `v0.10.3`，`0.10.3+20`）、**v0.10.2**（tag `v0.10.2`，`0.10.2+19`）、**v0.10.1**（tag `v0.10.1`，`0.10.1+18`）、**v0.10.0**（tag `v0.10.0`，`0.10.0+17`）、M5.6 **v0.9.6**（tag `v0.9.6`，`0.9.6+16`）。
> - **合规与边界**：`OpenCC`（Apache-2.0，来源 `BYVoid/OpenCC v1.4.2` 字符映射表）文本已随包至 `LICENSES/OpenCC-APACHE-2.0.txt`；官方 Manifest 仍锁定上游 AnimeJaNai 3.12.5 且仅记录元信息，3 个组件摘要已核实（3/3），**TensorRT Runtime 与 RIFE 组件许可仍为显式 `unresolved`**，零 rehost，零新增第三方二进制。此前正式版 M5.3 **v0.9.3**（tag `v0.9.3`）、M5.2 **v0.9.2**（tag `v0.9.2`）、M5.1 **v0.9.1**（tag `v0.9.1`）、M5b **v0.9.0**（tag `v0.9.0`）、M5a **v0.8.0**（tag `v0.8.0` / `009a61e`）与 M4 **v0.7.2**（tag `v0.7.2`）均已发布；真 `.engine` 构建、builder pack 与 Stage 2（`v1.0.0+`）尚未开始。

---

## Stage 0：Vela v0.1 — 插件基石与工程化收口（已完成，历史）

**目标**：先服务好日常核心观影体验，让源码仓与实机运行沙箱彻底解耦，消除单机硬编码与更新覆盖隐患。

- **模块化仓库结构**：按职责拆分 `ui-bili-uosc`、`danmaku-engine`、`aji-bridge`、`mpv-bootstrap`、`profiles/` 与 `sidecars/`。
- **跨机可移植性与脱敏**：
  - `vela_bootstrap.lua` 运行期动态解析 `~~/cookies.txt` 与可选代理，消除盘符与代理硬编码；
  - `danmu_api` 脱离临时宿主绑定，改用便携 Node 启动器与 AGPL-3.0 隔离部署；
  - 默认零代理直连，`vela.local.conf` 承担本机覆盖层；
  - 保留 `profiles/base`、`win-rtx-tensorrt`、`win-gpu-directml`、`portable-glsl` 多硬件档位，并补入 `V3.1Sharp1` 对比槽。
- **单向安全同步**：通过 `scripts/sync-to-runtime.ps1` 支持 `Copy` / `Link`（NTFS Junction）双模式部署到实机目录。

---

## Stage 1：Vela v0.5 — Flutter 现代薄壳破局（已完成收官，最新交付 v0.10.8）

**为什么跳出 ASS/uosc？** `uosc` 在视频字幕层（`libass`）绘制界面，天然缺少现代 GPU 动画引擎、真毛玻璃、原生中文输入法（IME）和引导式多页面体验。

- **技术路线**：**兼容性优先 + AI Coding 拉满交互上限**——采用 **Flutter + 可插拔 `libmpv` 内核**。
- **核心路线已验真（ADR-001）**：Plan A（media_kit 纹理共享 + ANGLE）与 AnimeJaNai TensorRT 的 CUDA 上下文冲突；改用 **Plan B：独立原生 Win32 宿主 + `vo=gpu-next` + `gpu-api=vulkan` + `wid`**，已完成 4K / RIFE 2x 实机验证。
- **现代交互体验**：
  - 有温度的启动主页与空态引导（拖拽本地片源、粘贴 URL、最近观看续播）；
  - 160fps 阻尼控件、真毛玻璃抽屉、原生 IME 弹幕发送栏；
  - 可视化超分/补帧切换面板与实时帧时间监控。

### M2 交付（2026-11）

- **Flutter 桌面外壳**：B 站式居中底栏、嵌入画面的透明顶栏、OSD、暂停水印、音量卡、弹幕/画质/倍速面板、原生画中画与小窗紧凑布局。
- **本地媒体**：同目录自然序连播、16MB 局部哈希媒体身份、观看历史续播、本地弹幕/字幕侧车。
- **弹幕**：多源聚合、去重、单源时间轴偏移、120Hz `queryWindow`、高能密度热力条、自发弹幕持久化；Flutter 叠层与经典 mpv 双渲染。
- **Plan B 视频**：真实客户区尺寸宿主、首帧尺寸校正、旧 Intel 驱动自动软解、Vulkan `gpu-next` 输出。
- **AnimeJaNai / RIFE**：`animejanai.conf` 槽位热切、Auto-Tuner 推荐、RifeSyncPolicy 音画同步策略。
- **分发与侧车**：AGPL `danmu_api` 独立进程、随包 Node（9321 仅回环、默认关 5321、单源 6s 超时/熔断）、免管理员 NSIS 安装器、Vulkan 预检、关窗回收侧车。

### M3 交付（v0.6.0 正式版 / 2026-11-30）

- **看番闭环**：播放队列与片尾结束状态契约、选集队列抽屉、片尾交接、无缝自动连播（开关并入播放设置）、播放结束页与搜索引导。
- **交互收口**：播放设置与诊断入口分离、选集按钮移至底栏动作区、顶栏/底栏/OSD 约 1.2×、片尾状态锁存。
- **全屏残影**：退出全屏后重新合成 DWM 表面（`380aeaa`），并按工作区重新最大化客户区（`6b42014`）。
- **启动诊断**：Vulkan / libmpv 启动预检；Vulkan 失败时提示占用 Vulkan 堆的虚拟显示适配器（Oray / Bigmax 等）。
- **弹幕**：侧车搜索总 deadline 与单源 6s 超时/连续失败熔断；仅测试超分槽位不再随观看历史自动恢复。
- **分发**：可复现打包（PlanOnly 预检、NSIS + 便携 zip + `SHA256SUMS.txt`）、轻量更新检查、由 `.env.example` 生成的 loopback 侧车配置。
- **许可**：补入 `AGPL-3.0.txt`，写明移除 ANGLE Vulkan loader 的原因，并把 AGPL 纳入打包预检具名清单。

### M3.4 学校实机验证（已完成）与后续

- **学校 Intel 机（Win10 1909 / HD530 / 26.20 驱动）实机验收已完成**：12 PASS / 0 缺陷；本机另自测通过 D3 无缝连播与 A2/G2 脱敏导出。
- **受限 Vulkan 机器**：无 Vulkan 或 Vulkan 堆被虚拟显示占用时给出明确错误与非 AJI 回退指引；回退探索必须沿 Plan B（独立原生 `wid` 宿主 + `vo=gpu-next` + `gpu-api=vulkan`）路线（如第二套 libmpv 构建），**严禁 media_kit 纹理路线**（ADR-001：Plan A 在 Windows 已永久淘汰）。
- **发布收尾**：rc.1 预发布与 0.6.0 正式版均已发布（2026-11-30），README 下载入口已切换至 v0.6.0；代码签名仍待办。
- **弹幕体验**：罗马音/别名匹配、更多可用源与部分失败时的可见性。
- **UI 候选**：进度悬停预览（播放结束页已随 0.6.0 交付）。

### M5（v0.8.x–v0.9.x）：应用中控基座、NVIDIA AJI 原生加速与自由画质工坊

**M5a 底座（v0.8.0 已发布 / tag `v0.8.0` @ `009a61e`）**

- **空载工作台 + 居中分栏「Vela 控制中心」**：整体替换旧右侧播放设置抽屉；5 个独立无壳面板（画质增强中控 / 播放与字幕 / 弹幕 / 常规与更新 / 诊断与关于）。薄外壳 + 独立面板、业务状态只进 Controller/ValueNotifier、面板以 `ConstrainedBox` 流式排版的 3 条 Stage 2 解耦护栏从 M5a 起强制执行。
- **NVIDIA AI 增强（AJI 原生加速）合规运行时底座**：
  - 官方 Manifest 锁定 upstream 3.12.5，仅记录元信息（URL / 版本 / 文件名 / 字节数 / SHA-256 / 许可），零二进制、零 rehost；无法复核的摘要显式标记 `unresolved`，不得编造。
  - 完整软硬件预检：RTX 40（sm89）为官方验证基线；RTX 20/30（sm75–sm86）放行试跑；非 NVIDIA 显卡拦截并保持原画直通；同时检查驱动、`aji*.dll` / `nvinfer_11.dll` / 模型 / `animejanai.conf` 齐备度与 BYOR 校验态。
  - BYOR（Bring Your Own Runtime）目录导入与只读校验；`vela_enhancement.json` 落 VelaDataDir 隔离存储，不写安装目录、不覆写 `%LOCALAPPDATA%\Vela\vela_runtime.json`。
  - native-first 参数固定 `backend=TensorRT` / `native=on` / `backend_auto_fallback=no`；缺件、损坏或预检失败 100% fail-open 至 S0 并给出结构化缺件清单。
- **S0–S3 与直通可观测性**：S0 原画直通 / S1 双擎（AnimeJaNai HD V3.1 Performance + RIFE 4.26） / S2 纯超分（AnimeJaNai HD V3.1 Balanced） / S3 纯 RIFE 4.26；严禁 `nc_test_only` 档。S1–S3 下片源超出 540p–1080p 或 >31fps 时自动原画直通，并在播放器、增强状态胶囊、i/T 信息页与诊断摘要同步提示「当前片源超出增强范围，已自动原画直通」。
- **倍速策略**：增强默认锁 1.0x，`allowSpeedWithEnhancement` 放开规则沿用。

**M5b 交付（v0.9.0 已发布 / tag `v0.9.0`）**

- **官方源受管运行时下载器**：基础超分包为必选项，RIFE 4.26 为可勾选组件；支持只补装缺失组件（增量补装），不重复下载已校验通过的既有文件。
- **下载韧性**：兼容 Windows 系统代理，支持 HTTP 302 跳转与断点续传（中断/重试后按已落盘字节续传，校验失败则重下该组件）。
- **合规解包**：采用方案 1A —— 仅调用 `7zr.exe` 完成解包，不引入额外解包库、不随包携带任何模型或运行时二进制；解包目标按版本化目录切换，规避 DLL 文件锁（运行中不覆盖正在被 `mpv` 加载的 `aji*.dll` / `nvinfer_11.dll`）。
- **空间预检与缓存回收**：下载前预检磁盘余量，超限即明确拒绝并给出所需空间；对陈旧版本运行时目录与下载缓存提供回收路径。
- **组件校验与更新流程**：逐组件 SHA-256 校验后再入库；许可字段未核实者保持显式 `unresolved`，版本升降与回滚共用同一校验管线。

真 `.engine` 构建与 builder pack 仍排入后续里程碑，Stage 2（`v1.0.0+`）边界不变。

**M5.1 交付（v0.9.1 已发布 / tag `v0.9.1`）**

- Windows 中文 IME 单键热键根治（零改 `windows/runner`）、160Hz 弹幕流畅度四联优化、Bangumi 系统代理中文名联动与同系列绑定顺延、纯 CPU 软解进度条缩略图预览，以及纯矢量 `VelaBrandMark` / 星芒启动动画 / 全站画质简白化等 12 项体验精修。

**M5.2 交付（v0.9.2 已发布 / tag `v0.9.2`）**

- **启动提速与品牌过渡**：空态延迟单飞预热 `libmpv`、诊断 `libmpv-2.dll` SHA-256 懒算；居中 `VelaBrandMark` 共享元素平滑落位空态主页 Hero，空态顶栏去重复 `Vela`。
- **打包瘦身与预算哨兵**：`packaging/package_windows.ps1` `danmu_api/node_modules` 深度瘦身（`19,450 → 1,607` 文件 / `106.8 → 20.9 MiB`）与体积/文件数预算哨兵。
- **Vela 自研弹幕引擎 v2**：跨源高能波形互相关自动对齐、同义复读爆发聚类（`×N`）、多维匹配置信度打分；桌面渲染分片/滑动时间窗（万条 `< 2 ms`）、`150ms` 预热与帧光栅配额、`24 MB` 显存字节上限 LRU；离线三档简繁转换（`OpenCC v1.4.2` Apache-2.0）与精细弹幕样式设置。
- **Windows 原地自更新**：应用内自动更新与本地 `.exe`/`.zip` 原地升级、Pre-release 实验版通道、强制 `SHA256SUMS.txt` 校验、安装版覆盖升级与便携版防 DLL 锁同卷原子交接回滚（100% 保护 `VelaDataDir` 与受管运行时）。

**M5.3 交付（v0.9.3 已发布 / tag `v0.9.3` · 0.9.3+13）**

- **主页极简、启动与封面零闪现**：16MB 局部 MD5 与 BYOR 预检探测/哈希下沉后台 Isolate；0ms 秒进播放舞台叠加非阻塞 `PlaybackLoadingOverlay`；窗口坐标与最大化状态持久化及跨显示器安全边界回退（`WindowRectBounds` / `vela_settings.json`）；空态主页去工程胶囊与只读画质栏，按系列归并最近观看并预加载有界封面缓存（`RecentThumbCache`），弹幕默认滚动时长调至 `12s`，顶部弹幕下调避让 `48px` 顶栏。
- **可控三卡槽增强（`双擎 / 超分 / 补帧`）与语义化**：`EnhancementConfigurableSlot` / `EnhancementSlotBindings` / `QualityTierLabels` 全站统一语义命名（清理 `超分+补帧` 残余）；`EnhancementConfOverlay` 独立覆写三卡槽并按签名重建 `@aji`；控制中心三卡槽通过 `ValueListenableBuilder` 局部刷新接入 `EnhancementService`，跨语义绑链后 OSD 保持语义档位、RIFE 同步遵循实际链能力；预设路径超边界自动旁路三处状态单源同步。
- **控制中心「基本与播放」重构**：新增自动续播、最小化自动暂停、缩略图预览开关与 13–36ms 实时跟手 `168×94` 预览、硬件解码模式（N 卡自动 `nvdec` + AI 增强 R1 强锁防撞）、默认画面比例（联动 OSD 快捷切换）、默认音轨勾选修复与同系列记轨、全局字体预设/自定义安全中文回退。
- **控制中心「关于 Vela」与版本对齐**：新增 `AboutVelaPane`（版本、检查更新、更新日志、项目/许可/致谢与诊断入口）并对齐 `0.9.3+13`；官方 Manifest 仍锁定 AnimeJaNai 3.12.5（TensorRT Runtime 与 RIFE 许可保持显式 `unresolved`），已完成双包 732/732 门禁与真机 A–D 验收。

**M5.4 交付（v0.9.4 已发布 / tag v0.9.4 · 0.9.4+14）**

- **可定制快捷键与鼠控**：40 项物理键快捷键支持中文 IME 和无扫描码回退，录键时 `Esc` 优先取消，播放交互支持 S-01 逐层退出，滚轮和双击可自定义。
- **七栏控制中心与外观个性化**：5 套主题强调色、不透明 `#000000` OLED 纯黑与减弱动画。配置统一由 `VersionedFileStore` 版本化、串行原子写入，损坏时备份并回退。
- **章节导航与播放工具**：MKV 章节刻度及悬停章节名、顶栏 OP/ED 跳过及自动跳过片尾、按住 `C` 对比原画及失焦恢复 RIFE 同步策略。支持 `F12` 原生视频帧截图、音轨与字幕延迟微调、外挂音轨和字幕拖放，以及 `0–240 px` 弹幕底部安全边距。
- **主页封面与播放顶栏**：Bangumi `infobox` 别名和英文名结合季数后缀归一化，逐张回填匹配的近期系列官图。播放顶栏使用连续 `72px` 暗幕渐变，底部 `24px` 点击穿透，提亮副标题投影，提升顶排弹幕经过时的文字可读性。
- **门禁与合规**：双包 838/838 通过（`vela_core` 246/246、`vela_desktop` 592/592，0 issues / 0 skip）。延续 `m5` 渠道、零 Rehost、零新增第三方二进制及 ADR-001 透明合成基线。官方 Manifest 锁定 AnimeJaNai 3.12.5，3/3 组件 SHA-256 已核实，**TensorRT Runtime 与 RIFE 许可字段仍为显式 `unresolved`**。

**M5.5 交付（v0.9.5 已发布 / tag `v0.9.5` · `0.9.5+15`）**

- **自由画质工坊**。兼容旧版配置并保留默认四档，最多新增 5 个支持排序、克隆和脱敏导入导出的自定义槽。提供纯 Vulkan/GLSL 后处理、进阶 AI 链和二次确认保护。默认用 `5–9` 切换扩展槽。
- **播放界面与交互**。拆分 OSD 和画质协调器，统一字号与设置行，收紧控制中心和底栏画质选单，改善播放顶栏展开时的弹幕过渡。
- **E3 字幕增强**。支持双字幕同屏、字号和垂直位置调节，默认自动加载视频同目录 `Fonts/` 字体。
- **分发**。延续 `m5` 渠道、零 Rehost 与 ADR-001 Plan B。AnimeJaNai 3.12.5 官方 Manifest 的 3/3 组件校验值已核实，TensorRT Runtime 与 RIFE 许可字段仍为 `unresolved`。

**v0.9.6 交付（已发布 / tag `v0.9.6` · `0.9.6+16`）**

- **音频系统与控制中心「音频」页**：垂直切出 `AudioCoordinator`；支持输出设备热切换、`100/150/200%` 增益与削波提示、夜间动态均衡、分设备延迟记忆、倍速音调保护、WASAPI 独占（二次确认 + Fail-Open）、源码直通（二次确认 + 互斥旁路 + 倍速 PCM 回退）及 4 预设 + 10 段均衡器。
- **弹幕进阶与观影辅助**：屏蔽规则中心（关键词/正则/剧透防火墙与原子持久化）、进度条波峰热词预览、`B` 键跳转下一高能波峰及播完本集睡眠定时。
- **桌面体验专项修复**：原生 OLE `IDropTarget` + UIPI 拖放修复、空态全屏退出/关闭窗控、全方括号命名语义解析、黑片头封面亮度检测重抽、空态精密微暗纹与全壳层强调色统一。
- **门禁与合规**：双包 1,020/1,020 通过（`vela_core` 322/322、`vela_desktop` 698/698，0 issues / 0 skip）。延续零 Rehost、零新增第三方二进制与 ADR-001 Plan B 基线；TensorRT Runtime 与 RIFE 许可字段仍保持显式 `unresolved`。

**v0.10.0 交付（已发布 / tag `v0.10.0` · `0.10.0+17`）**

- **单实例、多选聚合与文件关联**：Windows runner 在 Flutter 启动前完成互斥与回环转发，支持控制中心按需开启「允许双开」；资源管理器多选并发打开聚合入队，文件夹后台限深展开；安装器可选用户级 `HKCU` 文件关联并完整卸载清理。
- **洗版精确继承与历史无损迁移**：`LocalWatchHistoryStore` 升级为 schema 2 版本化信封，v0.9.6 无信封旧档无损升级；16 MiB 哈希未命中时按 `(bangumiId, 集号)` 与季作用域 `(seriesKey, 集号)` 精确继承进度、画质档位与弹幕绑定，拒绝跨季/SP 误猜。
- **弹幕侧车生命周期与低内存模式**：空态冷启零拉起，开播按需静默启动、切集保活、退空态/关弹幕/空闲回收且不误杀外部侧车；新增「低内存模式」（开播不自动匹配，手动搜索时启动侧车）。
- **主页封面有界缓存与 Stage 2 槽位**：封面后台降采样、条数/总字节双维 LRU 与坏图清理，`HomeShelfCoordinator` / `HomeLandingSlot` 为 Stage 2 预留边界。
- **看番细节**：播放态 `SetThreadExecutionState` 防息屏、`Subs/`/`Subtitles/`/`字幕/` 子目录字幕自动发现；控制中心两条运行时开关说明收紧为单行无句末标点。
- **门禁与合规**：双包 **1,110/1,110**（`vela_core` 332/332、`vela_desktop` 778/778，0 issues / 0 skip）；真机 A–D、管理员 `powercfg` 防息屏与安装/卸载关联均 PASS。延续零 Rehost、零新增第三方二进制与 ADR-001 Plan B；TensorRT Runtime 与 RIFE 许可字段仍保持显式 `unresolved`。

**v0.10.1 交付（已发布 / tag `v0.10.1` · `0.10.1+18`）**

- **Bangumi 串台与空中文名根治**：302 异 ID 与 `//` 合并条目拒收清旧绑定；真实 API `name_cn` 为空时回退原名/别名打分并展示原名，MyGO `428735` / Ave Mujica `454684` 自动重绑恢复；空态主页串行巡检（500ms 间隔、单次 5 条）与 `1h → 6h → 24h` 指数退避。
- **进度条缩略图与章节名**：精确帧 seek、latest-wins 单槽、快速拖动 2 秒桶 + 停稳补发 1 秒精确桶；本集会话常驻并在切集、退空态、关闭开关、退出/更新四时机强制释放文件句柄；章节气泡仅 OP/ED 显示名称。
- **控制中心一致性**：共享下拉锚定触发框下方并自适应宽度（≤560px、超高滚动）；音频/诊断/增强链卡片拉开行距与内距；分段选中加粗；触发框与菜单统一 12px / w600，选中仅用强调色。
- **自更新健壮性**：安装失败持久化脱敏摘要与安装包目录并在下次启动展示；便携版交接白名单纳入 `native_assets.json`、打包剔除 NVIDIA 驱动日志目录；`beforeShutdown` 先释放缩略图 worker 再关闭播放器/侧车。
- **门禁与合规**：双包 **1,162/1,162**（`vela_core` 338/338、`vela_desktop` 824/824，0 issues / 0 skip）；真机 A / B1 / B2 / B3 / B4 实测（B3 预览的合成指针部分列为人工确认项）。延续零 Rehost、零新增第三方二进制与 ADR-001 Plan B；TensorRT Runtime 与 RIFE 许可字段仍保持显式 `unresolved`。

**v0.10.2 交付（已发布 / tag `v0.10.2` · `0.10.2+19` · Stage 1 毕业收官）**

- **核心架构深度瘦身与零泄漏治理**：`vela_player_controller.dart` 从 4,827 行压降至 2,907 行（零 `part` 假拆），拆出 `PlaybackQueueCoordinator`、`DisplayInfoCoordinator`、`SystemWatchAidsCoordinator`、`DanmakuSessionCoordinator` 四个独立协作者与独立 `ValueNotifier`；消除日志/Toast/Bangumi 回填引发的全树重绘，补齐封面解码队列、唤醒锁与计时器零泄漏释放。
- **系统级体面感与连播过滤**：播放中耳机/蓝牙断开自动暂停（含 WASAPI 独占与 S/PDIF 直通安全回落）与 `Win+L` 锁屏/休眠暂停（解锁不自动续播、空态/暂停态 0 定时唤醒）；同目录连播过滤 `NCOP/NCED/PV/CM/Menu/Preview/SP/特典` 等非正片，选集抽屉分区展示且手动点选非正片仍可正常播放。
- **毕业体验闭环**：`F12` 截图支持 Win32 剪贴板复制（Fail-Open）与 Toast「打开目录」；一键脱敏 `.vela-profile` 备份与原子回滚热刷新恢复；`Ctrl+K` 全局快捷命令面板（挂 S-01 `Esc` 阶梯顶层）；主页封面低饱和静态环境光微渗色（OLED 纯黑自动禁用、0% 静止唤醒）；控制中心下拉加粗、语言输入框居中与减弱动画静态胶囊开关等高对齐。
- **门禁与合规**：双包 **1,304/1,304**（`vela_core` 412/412、`vela_desktop` 892/892，0 issues / 0 skip）；真机 A–D 20/20 全通过。延续零 Rehost、零新增第三方二进制与 ADR-001 Plan B（`windows/runner/` 零改动）；TensorRT Runtime 与 RIFE 许可字段仍保持显式 `unresolved`。

**v0.10.3 交付（已发布 / tag `v0.10.3` · `0.10.3+20`）**

- **系统与更新**：播放态鼠标静止自动隐藏指针（含 Win32 静止指针 `MouseTracker` 刷新）；下载速率实时展示（2 秒滑动窗口、`MB/s` 与 `< 1 MB/s` 自动切换 `KB/s`）、安装版 `/S` 真静默更新及失败 `installer.result` 可见化，与更新包校验摘要去哈希。
- **交互、动效与视觉收口**：低内存模式收纳「减弱动画」并自动迁移旧 `reduceMotion` 配置（根级 `VelaAppearanceScope` 双源透传）；主页精密暗码流光与 `~700ms` 一次性点击波浪（静止 `0.0 Hz`）、实验性封面 `~220ms` 放大淡出过渡（0ms 同步起播）、顶栏相机截图按钮、轻量 `VelaOverlayTransition` 及控制中心「关于 / 诊断 / 外观 / 开关圆角」一致性抛光。
- **性能实证与稳定性修复**：`vela_shell_page.dart` 拆出 4 个 shell 模块后净减 `-450 SLOC`（`-27.9%`；全仓 `lib` 因新增动效与过渡净增 `+2,515 SLOC`）；Core/Desktop 核心热路径同口径微基准加速 `1.32×–7.36×`；修复画中画切入 Z-order/DWM 冻结（NV-01）与 `switchEngineSlot` 热切耗时遥测缺失（NV-03）。
- **门禁与合规**：双包 **1,358/1,358**（`vela_core` 426/426、`vela_desktop` 932/932，0 issues / 0 skip）；真机 A–D（含 B3 安装版 `/S` 静默更新实机补测）全 PASS。零新增运行时依赖与第三方二进制，`windows/runner/` 仅含 `flutter_window.cpp` PiP 最小修复；TensorRT Runtime 与 RIFE 许可字段保持显式 `unresolved`，零 Rehost。

**v0.10.4 交付（已发布 / tag `v0.10.4` · `0.10.4+21`）**

- **主页竖版海报与响应式网格**：抽取可复用 `~3:4` 竖版贴边大海报卡 `VelaPosterCard` 并对齐 `HomeCoverTransitionOverlay` 过渡；默认 `1280×720` 展示 4 张单行大海报，最大化/全屏/宽视口自动展开最多 8 张。
- **官方 AI 增强组件支持自定义目录（迁出 C 盘）**：复用 `ManagedRuntimeStore` 支持自由更改保存位置与恢复默认，严格落实 5 条安全护栏（`<X>\vela_enhancement_runtime` 隔离子目录、禁止安装目录、目标盘可写与空间预检、已装直连复用/空目录引导清理旧盘，以及排除出 `.vela-profile` 与诊断脱敏）。
- **混拼番名 Bangumi & 弹幕升级**：`vela_core` 新增脚本边界切分与多候选检索词链、`、` / `；` 复合别名拆分与幂等繁转简回退，`DanmuApiSidecarClient` 接入 Tier 1 / Tier 2 多候选回退与 Bangumi 官方标题正向增益，根治拉丁前缀与中文粘连番名漏配。
- **体验与窗口精修**：全站控制中心清扫「VelaDataDir / BYOR / 弹幕侧车 / M5b / rehost / backend=...」等工程黑话（剪贴板诊断保留完整脱敏排障字段）；修复主页精密微纹连点波纹自杀并升级 3 槽并发波纹（静止 `0.0 Hz`）；非 PiP 最小窗口尺寸锁定 `1280×720`（按 `mi.rcWork` 高 DPI 钳位）且 PiP 返回主页自动还原正常尺寸。
- **门禁与合规**：双包 **1,417/1,417**（`vela_core` 450/450、`vela_desktop` 967/967，0 issues / 0 skip）；真机 A–D 全 PASS。零新增运行时依赖与第三方二进制，`windows/runner/` 未改动 DWM 透明合成与 Z-order 基线；TensorRT Runtime 与 RIFE 许可字段保持显式 `unresolved`，零 Rehost。

**v0.10.5 交付（已发布 / tag `v0.10.5` · `0.10.5+22`）**

- **冷启动深度提速与实机实证**：`vela_core` 落盘 `StartupEnvFastPassPolicy` 纯策略，Win32 runner 新增 `< 1 ms` `getStartupEnvironmentSignature` 与后台 `worker` 线程异步 Vulkan/GPU 探测（`FlutterWindow::OnCreate` 独立 `alive_` 令牌）；配合并发 Store、`360 ms` 轻盈启动过渡与解耦 `HomeMatrixBackground` 缓存，Release 同口径 5 轮实测无缓存首启墙钟 `-39.8%`，Warm 中位门禁放行 `97→10 ms`（`-89.7%`）、可交互 `1,256.5→614 ms`（`-51.1%`）、总墙钟 `1,501.65→858.65 ms`（`-42.8%`）。
- **播放交互与全屏体验精修**：底栏拆分独立「字幕」与纯「`1.0x`」胶囊按钮；修复全屏 `F11`/窗口缩放时全部 7 个底栏弹窗错位裁切（首帧实时钳位 + 布局后重锚定）；消除 PiP 顶栏深黑方块并修复静止自动隐藏 OSD/顶栏。
- **主页 `5×2` 海报墙、过渡与环境光根治**：默认 `1280×720` `4×1` 零变化，展开/全屏/最大化态升级为最多 10 张 **`5×2`** 双约束居中自适应（底部零截断）；封面点击过渡复用已解码 `FileImage` 并走 GPU 合成层（`200 ms`）；`AmbientTintColor` 统一根治封面环境光开关正反渗色（关中性暗纹、开清晰流光、OLED 纯黑禁用）。
- **控制中心对齐排版与简白化**：AI 增强保存位置移至主操作行最右侧对齐并守 5 条护栏；更新页统一三行字号；「系统默认应用」补套标准卡片；全控制中心去除多余英文括号，完整保留 GPL-2.0 与 `unresolved` 合规声明。
- **门禁与合规**：双包 **1,472/1,472**（`vela_core` 460/460、`vela_desktop` 1,012/1,012，0 issues / 0 skip）；真机 A–D 验收与用户实机终核全通过。零新增运行时依赖与第三方二进制，`windows/runner/` 未改动 DWM 透明合成与 Z-order 基线；TensorRT Runtime 与 RIFE 许可字段保持显式 `unresolved`，零 Rehost。

**v0.10.6 交付（已发布 / tag `v0.10.6` · `0.10.6+23`）**

- **启动无抖动与极限冷启**：`StartupGate` 后台 Vulkan 复核延后至主页首帧 `endOfFrame` 后派发（且绝不晚于用户开播），彻底消除 `263–344 ms` 撞锁双峰（Warm `appFirstFrameMs = 29 ms`，带缓存连续 5 轮 `26–29 ms`）；新增「跳过启动动画」开关（`AppRuntimePreferences.skipStartupSplash` + `.vela-profile` 兼容），开启后 Warm `splashFinishedMs = 29.5 ms`、`processWallMs = 439.6 ms`（较 v0.10.5 再降 **48.8%**）；`StartupProbeWaitingPage` 前 `350 ms` 纯 `#0D0D0D` `Material` 静默幕布与 `StartupErrorPage` `Material` 根容器彻底消除启动瞬闪与黄色双下划线。
- **高密黑曜石暗码织物 & 影院熄灯幕布**：`HomeMatrixBackground` 升级为 62 字符连续等宽暗码流 + 整行 `TextPainter` & `saveLayer` 多频有机软云 `BlendMode.dstIn` 静态 `ui.Picture` 烘焙（保持空态 `0.0 Hz`、OLED 纯黑隐藏与 3 槽波纹）；删除旧版 `HomeCoverTransitionOverlay` 并落地全入口统一 `CinemaCurtainTransition`（160ms 主页后退熄灯 → 等待真实首帧 / >450ms 克制加载态 → 140ms 揭幕 → 140ms 不透明底衬回主页，减弱动画 0ms 直切）。
- **海报卡右键菜单（系列级 Bangumi 修正）、字幕快捷调节与黑话清零**：`VelaPosterCard` 表面零新增常驻按钮，新增右键菜单（修正 Bangumi 匹配 / `explorer.exe /select` 打开目录 / 移出最近观看）与 `BangumiRebindDialog` + `ManualBangumiSeriesBinding` 系列级持久化、封面刷新与旧自动弹幕绑定失效；独立「字幕」弹窗底部新增快捷延迟（`-0.5s/-0.1s/归零/+0.1s/+0.5s`）与缩放（`-/还原/+`）；`PlaybackEndOverlay` 接入 `VelaAppearanceScope` 视觉收口；全 UI 面向用户工程黑话最后一轮清零。
- **门禁与合规**：双包 **1,514/1,514**（`vela_core` 466/466、`vela_desktop` 1,048/1,048，0 issues / 0 skip）；真机 A–D 验收全通过。零新增运行时依赖与第三方二进制，**`windows/runner/` 零改动**；TensorRT Runtime 与 RIFE 许可字段保持显式 `unresolved`，零 Rehost。

**v0.10.7 交付（已发布 / tag `v0.10.7` · `0.10.7+24`）**

- **拖动实时预览与下载源切换**：进度条来回拖动、暂停悬停与点击停留均实时更新缩略图预览；控制中心「下载源」统一覆盖 Vela 更新、AnimeJaNai 超分与 RIFE 补帧，支持「自动镜像（自定义镜像 → 内置镜像 → 官方回退）」与「官方直连」，所有组件强制在本机按官方摘要校验 SHA-256。
- **宽色域 SDR / HDR 输出分类修复**：Windows 原生侧改用 `IDXGIOutput6` 按窗口 `HMONITOR` 精准识别输出色域，修正 10-bit 宽色域 SDR 被误判为 HDR 的问题（克隆/异常拓扑 Fail-Open 为 `auto`），并保留 `vela_runtime.json` 的手动 `mpvTargetPeak` 运行时覆盖入口。
- **开屏让路与失败恢复闭环**：启动动画未播完时收到资源管理器打开请求立即转入播放，启动与开片加载统一星芒动效；遇到损坏文件或失效链接在确认失败后退出加载、提示片名并退回主页，自动收起上一集结束卡片、保留原进度与播放列表且不污染最近观看。
- **门禁与合规**：双包常规门禁 **1,562/1,562**（`vela_core` 471、`vela_desktop` 1,091）+ 原生集成 **22/22**（合计 **1,584** PASS，0 issues / 0 skip）；`windows/runner/` 仅增只读 DXGI 查询（`ComPtr` 托管，未改动 DWM 透明合成与 Z-order 基线）；零新增第三方二进制与零 Rehost，TensorRT Runtime 与 RIFE 许可字段保持显式 `unresolved`。

**v0.10.8 交付（已发布 / tag `v0.10.8` · `0.10.8+25` · SDR 亮度热修复）**

- **SDR 亮度回归修复**：修复 `v0.10.7` 在 8-bit / 10-bit 宽色域 SDR 上强制 `target-peak=250` 导致部分显示器与 Windows ACM 下白点压暗的问题（彩条实测平均亮度 `128.9 → 84.5`，约 **-34.5%**）；SDR 默认策略改回 `target-peak=auto`，完整保留正确的 DXGI SDR/HDR 分类、诊断摘要与手动 `mpvTargetPeak` 覆盖（HDR 维持 `auto`）。
- **门禁与合规**：核心 `471` + 桌面 `1,091` 自动化门禁与 SDR 亮度热修复验收通过，README 同步至 `main`；延续零 Rehost、零新增第三方二进制、ADR-001 Plan B 基线与 TensorRT Runtime / RIFE `unresolved` 许可披露。

**M5a 非目标**：不 rehost / 随包携带任何 `aji*.dll`、`nvinfer_11.dll`、`.onnx`、`.engine`；不做非 NVIDIA 增强（GLSL / DirectML / NCNN）、真 engine 构建、builder pack、下载器 / 7z、自适应降档、常驻侧边栏多页壳、Win32 HWND 切页、媒体库 / 海报墙与第三方扩源；不改 `docs/assets/*.svg` 与 README 整体版式。

---

## Stage 2：Vela v1.0+ — 平台化与全端生态起飞

1. **四合一可插拔片源层**：本地目录（16MB 哈希匹配）、私有云/NAS（WebDAV / SMB / Emby / Jellyfin）、正版直链（B站 / 巴哈等）与开放式社区规则源接口（本体严守合规，不内置版权灰区站点）。
2. **统一媒体身份与深层弹幕管线**：Bangumi / TMDB / 弹弹play 元数据枢纽；多源弹幕去重融合、单源时间轴偏移记忆、`user-danmaku` 跨端同步。
3. **自适应画质调优引擎（Auto-Tuner）**：
   - 基于原生 `video-flip` 帧耗时与 `dropped_frames` 实测（为 120Hz 弹幕预留安全余量），在库中筛选适合当前设备的旗舰（超分+补帧）/ 纯超分 / 纯补帧 / 节能四档配置，同时保留只读初始保底预设，支持交互换槽。
   - 配套个人审美偏好文档与 UI 热插拔模型切换。
4. **国内免代理分发体系**：模型与能力清单解耦（`model-catalog.json` + 强制 `SHA256` 校验），主推 ModelScope 魔搭 + `hf-mirror` 双活免代理直连 + 离线包导入兜底。
5. **跨端拓展**：基于同一套 Flutter 外壳与核心协议逐步覆盖 Windows、macOS、Linux 及移动端（Android / iOS，轻量化端无缝降级为 GLSL 管线）。
