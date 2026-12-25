# Vela (`vela-player`) 工程规范与编码铁律（AGENTS.md）

> 本文档为 **Vela (`vela-player`) Stage 1+** 的唯一工程宪法。任何主脑、子代理或开发者在编写代码、重构架构或提交 Git 前，**必须**无条件遵守以下全部铁律。

---

## 一、仓库定位、身份锁与安全合规红线

1. **项目目标**：以「剧集身份（`MediaIdentity`）」为中心，构建「片源无关 × 弹幕永存 × 画质越级（AnimeJaNai TensorRT / RIFE）」的现代跨平台看番播放器。
2. **Git 仓库身份锁（严禁泄露个人邮箱）**：
   - 本地仓库 `user.name` 必须为 `Moonhan2025`，`user.email` 必须为 `198930414+Moonhan2025@users.noreply.github.com`。
   - 任何提交（commit / tag）前须核对 `git config --local user.email`，禁止覆盖全局邮箱或泄露真实邮箱。
3. **Zero-Binary / Zero-Secrets / Zero-Hardcoded-Paths**：
   - 严禁将 `.exe`、`.dll`、`.pdb`、`.so`、`.dylib`、`.onnx`、`.engine`、`.trt`、模型权重、大体积二进制提交入 Git。
   - 严禁提交 `cookies.txt`、`*.local.conf`、`poc_config.json`、真实代理地址/端口或包含本机盘符的绝对路径（如 `H:\`、`D:\` 仅允许出现在本地忽略配置文件或示例注释外）。
4. **版权合规与协议隔离**：
   - 本仓库自身代码默认采用 **MIT License**；第三方开源组件及协议约束以 [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) 与 [UPSTREAM.md](UPSTREAM.md) 为准。
   - `danmu_api`（AGPL-3.0）等强传染协议或重型外部服务必须作为**独立侧车进程（Sidecar）**通过 HTTP / IPC 边界隔离通信，严禁将其源码静态或动态混编进 Flutter 主体包。
   - 片源层严守合规：**严禁**在仓库中内置盗版/灰区站点抓取规则或私有逆向脚本。

---

## 二、ADR-001：Windows 渲染铁律（Plan B 强制路线）

> **历史实证结论（Stage 1 M0 / M0.5，已封板）**：
> - **Plan A（`media_kit_video` `vo=libmpv` + ANGLE `d3d11-egl` 纹理共享）在 Windows 下永久淘汰**：实测与 AnimeJaNai TensorRT CUDA 上下文冲突，切入超分槽位必然触发 `cudaError 700: an illegal memory access was encountered` 并导致 `mpv` 自动禁用 `@aji`。
> - **Plan B（独立原生 `wid` 宿主 + `vo=gpu-next` + `gpu-api=vulkan` + `hwdec=nvdec` + 透明 Flutter 叠加层）已 157 秒真 4K 实机验真通过**：`3840x2160`、`47.951758 fps`（RIFE 4.26）、`94 ms` 热切、`frame-drop-count = 2`、零 `cudaError 700`。

1. **Windows 宿主与 `mpv` 参数铁律**：
   - Windows 桌面端播放器**强制**采用 Plan B 双通道架构：`PlayerBackend` 必须通过 `NativeVideoSurfaceHost` 获取独立原生窗口句柄 `wid`。
   - 原生视频宿主窗口类名规范为独立无激活弹窗（`WS_POPUP | WS_CLIPCHILDREN`、`WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE`），由外层容器 `SetWindowPos(host, flutterHwnd, ..., SWP_NOACTIVATE | SWP_SHOWWINDOW)` 紧贴于 Flutter 窗口正后方并随 `WM_MOVE`/`WM_SIZE`/`WM_WINDOWPOSCHANGED`/`WM_ACTIVATE` 实时同步物理像素矩形。
   - Windows Plan B `libmpv` 必设基线参数：
     - `vo = gpu-next`
     - `gpu-api = vulkan`
     - `vulkan-queue-count = 3`
     - `hwdec = nvdec`（严禁退回会触发多余拷贝或冲突的路径）
     - `blend-subtitles = no`
   - 构建后注入脚本**必须**移除随 Flutter/ANGLE 携带的旧版 `vulkan-1.dll` 与 `vk_swiftshader.dll`，确保 `gpu-api=vulkan` 加载系统显卡原厂 Vulkan ICD（如 NVIDIA Vulkan）。
   - `windows/runner/flutter_window.cpp` 允许保留只读 DXGI `IDXGIOutput6`（`ComPtr` 托管）按 `HMONITOR` 查询输出色域，**严禁**改动 DWM 透明合成与 Z-order 基线。
   - SDR 与 HDR 输出默认均保持 `target-peak=auto`（仅当 `vela_runtime.json` 配置了合法 `mpvTargetPeak` 时才进行运行时覆盖）。
2. **Windows 11 窗口透明合成铁律（Build 26100 / 24H2 实证）**：
   - Flutter 宿主窗口**严禁**使用带 `WS_CAPTION` 的 `WS_OVERLAPPEDWINDOW` 样式（Win11 DWM 会把透明客户区刷成纯黑）；必须采用无边框可缩放样式（`WS_POPUP | WS_THICKFRAME | WS_MINIMIZEBOX | WS_MAXIMIZEBOX | WS_SYSMENU`）并正确处理 `WM_NCCALCSIZE`（最大化且非全屏时贴合 `mi.rcWork`）、`WM_GETMINMAXINFO` 与子视图 `WM_NCHITTEST`（边缘返回 `HTTRANSPARENT` 透传至父窗口缩放）。
   - 窗口类 `hbrBackground` **必须**设为 `GetStockObject(BLACK_BRUSH)`，且**严禁**在 `MessageHandler` 中拦截吞掉 `WM_ERASEBKGND`（必须交由 `DefWindowProc` 用 `BLACK_BRUSH` 将 DWM 重定向表面四通道清零为 `alpha=0`）。
   - 透明合成触发方式**必须**在 `ShowWindow` 与 `SetWindowPos(... SWP_FRAMECHANGED)` **之后**调用 `DwmEnableBlurBehindWindow`（`DWM_BB_ENABLE | DWM_BB_BLURREGION` + 零面积 `CreateRectRgn(0, 0, -1, -1)`），并在 `WM_DWMCOMPOSITIONCHANGED` 与全屏切换后重新应用。
   - **严禁使用**：`DwmExtendFrameIntoClientArea({-1,-1,-1,-1})` 搭配 `DWMWA_SYSTEMBACKDROP_TYPE` / `SetWindowCompositionAttribute(ACCENT_ENABLE_TRANSPARENTGRADIENT)`（Win11 24H2 无边框下会回退纯黑），亦**严禁**对含 Vulkan/ANGLE 子呈现路径的窗口启用 `WS_EX_NOREDIRECTIONBITMAP`。
3. **空态遮罩守卫（禁止空态桌面透视）**：
   - 未载入媒体（`!mediaVisible`）时，底层原生 `VideoHostWindow` 必须保持隐藏（`visible: false` / `SW_HIDE`），且 Flutter 舞台最底层**必须**绘制不透明深色占位容器（如 `#0D0D0D`）严密遮罩，防止桌面/后方应用透视。
   - 打开或切入媒体前，**必须**先将 `NativeVideoSurfaceHost.syncStageRect(..., visible: true)` 与 Flutter 舞台透明孔洞同步就绪，再调用 `open` 启动播放。
4. **跨平台兼容隔离**：
   - 非 Windows 平台（macOS / Linux / 移动端）可通过实现 `NativeVideoSurfaceHost` 的纹理模式（`VideoSurfaceMode.texture`）接入，业务层与 UI 层不得写死 Plan B Win32 假设。

---

## 三、AnimeJaNai 超分与 RIFE 补帧铁律

1. **`vf` 路径转义铁律**：
   - `libmpv` 解析 `@aji:animejanai` 的 `key=value` 滤镜参数时以 `:` 分隔；任何 Windows 路径（`lib` / `conf` / `model-dir` / `rife-model-dir` / `stats`）必须统一为 `/` 并按 **UTF-8 字节长度前缀**格式转义：`%<utf8_byte_length>%<normalized_path>`（禁止使用字符长度 `.length`，必须使用 UTF-8 编码字节数，由 `MpvOptionCodec.escapeLengthPrefixedPath` 统一处理）。
2. **热切与自愈铁律**：
   - 槽位热切**必须**优先使用 `vf-command aji slot <slot>`，禁止每次切换都销毁重建整个播放器。
   - 监听 `mpv` 日志前缀 `vf`：一旦捕获 `Disabling filter aji because it has failed`，必须标记滤镜失效并在下次激活时先清空 `vf` 再重新挂载完整 `@aji:animejanai:...` 链。
3. **RIFE 音画同步强耦合铁律**：
   - 凡当前槽位启用了 RIFE 补帧（由 `animejanai.conf` 中的 `chain_*_rife=yes` 声明）：**强制**设置 `video-sync=audio`、`interpolation=no`。
   - 非 RIFE 槽位（直通或纯超分）：**必须**还原 `video-sync=display-resample`、`interpolation=yes`、`tscale=oversample`。
4. **性能红线**：
   - 4K 输出（`3840x2160`）+ RIFE 2x（~47.95 fps）稳帧期间掉帧率须接近零（实测 157s `frame-drop-count <= 2`, `decoder-frame-drop-count = 0`）；
   - 槽位热切耗时目标 `< 200 ms`（实测 `94 ms`）；
   - 透明 Flutter 弹幕/HUD 叠加层刷新率保持显示器高刷（实测 `>= 120 FPS`）。

---

## 四、模块分层与 `packages/vela_core` 契约铁律

```text
  UI / App Shell (Flutter Widgets, Theme, Titlebar, HUD)
                 │  仅依赖 vela_core 接口与不可变模型
                 ▼
  packages/vela_core (纯 Dart 领域契约与纯逻辑工具，零外部运行时依赖)
        ▲                 ▲                 ▲                 ▲
        │                 │                 │                 │
  PlayerBackend     QualityEngine    DanmakuPipeline    MediaSources
 (Win32 Plan B     (AnimeJaNai /     (120Hz 窗口查询    (本地/NAS/正版/
  + libmpv)         Auto-Tuner)       + 侧车聚合)        社区规则扩展)
```

1. **纯净依赖边界（强制执行）**：
   - `packages/vela_core` 是纯 Dart 核心包，**严禁**导入 `package:flutter/*`、`package:media_kit*`、`dart:ffi` 或任何平台/UI 插件。
   - UI 层与业务编排层**只能**通过 `vela_core` 导出的 4 大核心契约及 `NativeVideoSurfaceHost` 交互，严禁在 Widget 或 State 中直接硬编码 `MethodChannel`、`HWND`、原始 `mpv` 属性字符串或 Win32 常量。
2. **4 大核心 Dart 接口契约（与 `NativeVideoSurfaceHost` 配套）**：
   - **Plan B 宿主抽象**（[surface_host.dart](packages/vela_core/lib/src/playback/surface_host.dart)）：`NativeVideoSurfaceHost`，统一封装 `acquireNativeHandle`、`syncStageRect`、`toggleFullscreen`、`beginWindowDrag`、`minimizeWindow`、`toggleMaximizeWindow`、`closeWindow` 与 `windowStateStream`；配套可选只读扩展 `DisplayColorHost`（`queryHdrEnabled`、`displayChanges`）。
   - **契约 1 — 播放内核**（[player_backend.dart](packages/vela_core/lib/src/playback/player_backend.dart)）：`PlayerBackend`，组合 `surfaceHost`，管理生命周期、音轨/字幕轨道、遥测流与日志流；配套可选按需轮询扩展 `PlaybackTelemetryControl`（`setTelemetryObserved`、`pollTelemetry`）。
   - **契约 2 — 画质与超分/补帧引擎**（[quality_profile_engine.dart](packages/vela_core/lib/src/quality/quality_profile_engine.dart)）：`QualityProfileEngine`，统筹 `animejanai.conf` 解析、热切、失效自愈、RIFE 同步策略与 Auto-Tuner 档位推荐，内置 `MpvOptionCodec` 与 `RifeSyncPolicy`。
   - **契约 3 — 弹幕聚合与 120Hz 渲染供数**（[danmaku_pipeline.dart](packages/vela_core/lib/src/danmaku/danmaku_pipeline.dart)）：`DanmakuPipeline`，支持多源加载、去重、单源时间轴偏移、高能密度热力条分桶、双向发送及面向 120Hz Ticker 的快速时间窗口查询 `queryWindow`。
   - **契约 4 — 四合一可插拔片源与媒体身份**（[media_source.dart](packages/vela_core/lib/src/media/media_source.dart)）：`MediaSourceProvider` 与 `MediaIdentityResolver`，统一本地文件（含 16MB 局部哈希）、私有云/NAS、正版直链与开放社区规则源。

---

## 五、Windows 本地构建、环境兼容性与提交流程

1. **无开发者模式兼容**：Windows 构建插件前必须先执行 NTFS Junction 链接脚本（参考 `apps/vela_desktop/scripts/link_plugins.ps1`），禁止要求开发者提权或破坏性修改系统注册表。
2. **防文件锁 (`LNK1168`)**：执行 `flutter build windows` 前须确认目标可执行进程已完全退出。
3. **工作区隔离**：`experiments/poc_aji_flutter/` 为 M0/M0.5 历史验证孤岛（归档在 `poc/flutter-aji-spike`）；Stage 1 正式产品代码位于 `feat/stage1-v0107`（已封箱 `v0.10.8`），`main` 仅保留 Stage 0 历史栈并同步最新 `README.md`，所有正式产品代码禁止回流引用 `experiments/` 下任何文件。
4. **提交门禁**：每次提交前必须在对应包/工程执行 `analyze` 与 `test`，确保双包常规门禁与原生集成门禁均达到 0 issues / 0 skip 且全部通过。

---

## 六、Windows Shell 执行铁律（Git Bash 优先，PowerShell 必用 `pwsh`）

> 背景：命令里的 `powershell` 命中的永远是系统自带的 Windows PowerShell 5.1（`powershell.exe`）；安装 PowerShell 7 只新增 `pwsh`，不会替换它。在 Git Bash 中再套一层 `powershell -Command "..."` 会形成双层 shell：`$?` / `$LASTEXITCODE` 先被 Bash 展开、引号被吞、PS 5.1 的中文输出按 GBK 解码成乱码，最终表现为命令莫名失败并反复重试。

1. **Git Bash 优先**：Agent 的 Bash 工具运行于 Git Bash；文件操作、Git、Flutter/Dart 与进程查看一律先用 Bash 原生命令，禁止无必要地外包给 PowerShell（执行 `.ps1` 脚本统一使用 `pwsh -NoProfile -File <script.ps1>`）。
2. **调用 `.bat`**：使用 `cmd //c "<script>.bat" <args>`（Git Bash 下 `/c` 必须写成 `//c` 防止路径转换），禁止 `powershell -Command "& '<script>.bat'"`。
3. **必须使用 PowerShell 时**：
   - 一律使用 `pwsh -NoProfile`（PowerShell 7），禁止裸 `powershell`（5.1）；
   - 整个脚本用**单引号**包裹（`pwsh -NoProfile -Command '...'`），防止 Bash 预先展开 `$?`、`$LASTEXITCODE`、`$_` 等变量；
   - 执行 `.ps1` 脚本用 `pwsh -NoProfile -File <script.ps1> <args>`，禁止把整段脚本内联进命令行；
   - 不得依赖 PS 5.1 的 profile 修编码（`-NoProfile` 会绕过）。
4. **中文与编码**：禁止把中文文本直接拼进 PowerShell 命令行；需要中文输出时先 `chcp 65001` 或写入 UTF-8 文件后再读取，禁止解析 PS 5.1 的中文标准输出。
5. **禁止套娃与伪装**：禁止 `powershell` → `bash -c` → `pwsh` 多层嵌套；禁止通过 PATH 别名或垫片把 `powershell` 指向 `pwsh` 来绕过本规则。

---

## 七、复用审计与防重复造轮子铁律

> 背景：仓库已有 `_localPlaylist`、`RecentWatchEntry.progress`、`LocalWatchHistoryStore`、`DanmuApiSidecarClient` 等成熟实现。AI 若不先查仓内，容易重复新建队列、进度 Store、HTTP 客户端或解析器，造成状态分裂与双份维护。

1. **新建前必须先做复用审计**：任何新建工具类、解析器、Store、队列、管理器、服务或适配器之前，必须在任务说明/PR 描述中列出：
   - 仓库内已有相似模块（文件路径 + 现有能力）；
   - `pubspec.yaml` 中已可用的依赖；
   - 为何不能复用或扩展现有实现；
   - 若仍需新建，说明新增文件的最小职责边界。
   未提供复用审计的任务，总设计师有权退回，不得进入编码阶段。
2. **实现优先级**：复用现有模块 → 扩展现有模块 → 使用现有依赖 → 新增依赖 → 自写新实现。新增依赖必须说明必要性、许可证与隔离边界。
3. **第三方轮子只进适配层**：`pub_semver`、`danmu_api`、未来的 Emby/WebDAV 客户端等外部实现，必须封装在 `apps/vela_desktop` 的适配层；第三方模型/类型不得渗透进 `packages/vela_core`，以便未来整块替换。
4. **典型禁止项**：已有同目录队列/观看进度时另建队列或进度 Store；已有侧车 HTTP 客户端时另起一套请求/解析工具；为几十行逻辑引入新依赖；把第三方模型直接写进 `vela_core`。
5. **派发模板**：所有子智能体任务必须包含“复用审计”字段；总设计师在合并门禁中复核，未通过不得合入。
6. 已获授权的 Vela 子代理任务默认使用 `medium`。自主推进时，子代理直接交接复现步骤、产物与证据，主代理按未通过项安排返修和独立复验。进度汇报后继续，遇到无法自行解除的阻塞或需要最终发布授权时再请用户介入。

---

## 八、模块边界、迭代改动预算与多 Agent 工程纪律

> 本章正式废止历史 `v1.0.1` 口径断层，固化 `v1.1.5` 架构收敛与模块分割后的长期工程纪律；所有静态门禁配置以 [arch_guard_budget.json](tool/vela_qa_mcp/arch_guard_budget.json) 与 [arch_guard.mjs](tool/vela_qa_mcp/arch_guard.mjs) 为唯一事实来源。

1. **7 域单向 DAG 与 Barrel 约束**：
   - 桌面端源码按逻辑域映射划分为 7 个单向依赖域：`core_playback_host`（只读冻结）、`persistence_config`、`catalog_metadata`、`stream_engine`、`danmaku_engine`、`playback_orchestrator` 与 `workspace_ui`，具体归属规则、允许依赖边、冻结路径锁、文件行数上限与零增长棘轮统一受 [arch_guard_budget.json](tool/vela_qa_mcp/arch_guard_budget.json) 约束并由 CI 静态门禁强制校验。
   - 凡已在 `arch_guard_budget.json` 启用 `barrelEnforced: true` 的域，跨域消费必须通过登记的对外 Barrel 入口（如 `index.dart`、`management_index.dart`、`search_index.dart`），严禁绕过门面直导内部子文件或由 `workspace_ui` 直导底层存储/嗅探/侧车实现（`uiLeakAllowlist` 永久保持 `[]`）。
   - 禁止通过新增 `part` / `part of` 拆行或创建无单一内聚职责的 `*_helpers.dart` / `*_utils.dart` / `*_misc.dart` 垃圾桶文件规避行数上限；新增测试必须按业务域组织在 `test/domains/<domain>/` 等语义路径下，禁止新增版本号或轮次前缀碎片测试。
2. **数据驱动优先于代码分支**：
   - 新番别名、括号标题、跨年偏移、站点字段变体等规则扩展，一律优先修改纯数据词典或声明式策略表并配套表驱动测试，禁止往核心协调器中不断堆叠 `if/else` 特判分支。
3. **单一信任边界（防过度防御，兼顾桌面韧性）**：
   - 仅在 4 类外部边界集中执行输入校验、清洗与兜底：**① 外部网络/规则站点响应、② 磁盘持久化/配置读取、③ 用户输入/命令行、④ Win32/IPC/WebView2 原生边界**。跨过边界归一化为强类型不可变契约后，域内与域间新增代码互信契约，禁止层层重复判空与无理由静默 `catch (_) {}`；异步竞态优先在入口使用单一 `generationId` 或取消令牌直接丢弃陈旧回调。
   - **显式豁免（严禁误杀）**：Flutter 异步生命周期守卫（`mounted` / `_disposed` / 晚到回调丢弃）与非核心子系统 Fail-Open 降级（弹幕、封面、Bangumi 等异常不得拖垮主播放链路）属于合法韧性保护，不属于过度防御；**纯重构版本（如 `v1.1.5`）严禁以“去过度防御”为名擅自删除既有判空或防御分支**。
4. **状态增减一对一与范围克制（防过度设计）**：
   - 新增任何可见中间态、降级态、缓存或并发池，必须成对声明触发条件、全量退出路径、超时取消清理与唯一真相源；跨模块共享异步态数量 `>2` 时，必须先完成 `xhigh` 评审方可实施。
   - **Rule of Two（第二次复用再抽象）**：单一实现禁止提前抽取抽象接口或透传工厂；禁止顺手添加未要求的配置项、兼容开关或修改白名单外文件。
   - **范围预算红线**：常规任务卡最多声明 **1 个主修改域** + 精确文件白名单 + `Non-Goals`；单个 Bug 需要改动 `>=3` 个业务域时必须升级为契约变更评审；改动越出白名单文件须**立即暂停报批**；常规功能/修复版本净增行数超过预算 **50%** 须报批（纯文件拆分波次按「单文件达标 + 总拆分净增 ≤15% 样板开销」控制）。
5. **反敷衍交付与红队止损纪律**：
   - 严禁通过删除旧用例、放宽断言/超时、添加 `skip` 或静默吞错换取测试变绿；确因契约演进需调整既有测试断言时，必须在 Diff 说明中逐条列明理由。
   - 每个波次交付强制附带固定三栏自检回执：**① 本轮未实际验证的盲区；② 主动简化或妥协的处理点（无则明确写「无」，严禁编造或用妥协掩盖待修 P1）；③ 最可能产生回归的 1 个位置**。
   - 红队审计坚持**零发现即满分**（明确允许直接输出 `PASS（0 P0 / 0 P1）`，严禁升格凑数）、现实触发定级（需 `>2` 个独立异常精确撞车的理论竞态一律降级为 `P2-Backlog`，不阻断封板）；`R2+` 复审严格仅审上一轮返修 Diff 及其 1 跳直接调用方影响面，禁止发散重扫未改动老代码。
6. **定期减法窗口**：
   - 每 2–3 个功能小版本必须预留 1 个轻量收敛窗口，集中清理失效兼容分支、过期测试碎片与低价值开关，防止复杂度重新膨胀。
