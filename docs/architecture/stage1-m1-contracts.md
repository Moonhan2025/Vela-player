# Stage 1 M1 架构与核心 Dart 接口契约（定稿）

> 本文档说明 Stage 1 M1 引入的纯 Dart 核心契约包 [packages/vela_core](../../packages/vela_core/) 的设计边界、Plan B 原生宿主抽象（ADR-001）与四大核心接口职责。所有工程铁律详见根目录 [AGENTS.md](../../AGENTS.md)。

---

## 1. 模块分层与依赖方向

```text
+-------------------------------------------------------------------+
|  Flutter App / UI Shell (后续 M2+: Stage, OSD, 120Hz Danmaku UI)   |
|  - 空态不透明遮罩 (#0D0D0D) / 播放态 alpha=0 舞台孔洞              |
+---------------------------------+---------------------------------+
                                  | 仅依赖抽象契约
                                  v
+-------------------------------------------------------------------+
|  packages/vela_core  (纯 Dart，零 Flutter / media_kit / FFI 依赖) |
|  ├── playback/surface_host.dart       NativeVideoSurfaceHost      |
|  ├── playback/player_backend.dart     PlayerBackend               |
|  ├── quality/quality_profile_engine.dart QualityProfileEngine     |
|  ├── danmaku/danmaku_pipeline.dart    DanmakuPipeline             |
|  └── media/media_source.dart          MediaSourceProvider/Resolver|
+--------+-----------------+-----------------+-----------------+----+
         ^                 ^                 ^                 ^
         |                 |                 |                 |
   [Plan B Adapter]  [AnimeJaNaiImpl]  [DanmakuApiSidecar] [SourcePlugins]
   Win32 wid +       vf-command +      HTTP/IPC 隔离       Local/WebDAV/
   libmpv Vulkan     RifeSyncPolicy    (AGPL-3.0 边界)     Emby/Bili/Ext
```

---

## 2. 宿主抽象与四大核心契约映射

### 2.0 Plan B 原生视频宿主抽象 — [surface_host.dart](../../packages/vela_core/lib/src/playback/surface_host.dart)
- **核心类型**：`VideoSurfaceMode`（`nativeWindowHost` / `texture`）、`SurfaceRect`、`PhysicalSurfaceRect`、`WindowStateSnapshot`、`NativeVideoSurfaceHost`。
- **关键设计**：
  - 将 M0.5 验证通过的 `VELA_PLAN_B_VIDEO_HOST` `wid` 绑定、逻辑像素→物理像素 DPR 换算（`toPhysical()`）、显隐控制（`visible` 守卫空态防桌面透视）与无边框窗口动作（`beginWindowDrag`、`minimizeWindow`、`toggleMaximizeWindow`、`toggleFullscreen`、`closeWindow`）收敛为统一接口。
  - `PlayerBackend` 直接通过 `NativeVideoSurfaceHost get surfaceHost` 组合该能力，使上层播放器 UI 无需接触 `MethodChannel("vela/plan_b_surface")` 或 Win32 `HWND`。

### 2.1 契约 1：播放内核抽象 — [player_backend.dart](../../packages/vela_core/lib/src/playback/player_backend.dart)
- **核心类型**：`PlayerBackend`、`PlayerBackendConfig`（内置 `PlayerBackendConfig.windowsPlanB()` 工厂预设）、`MediaOpenRequest`、`PlaybackState`、`PlaybackTelemetry`、`TrackInfo`、`BackendLogEntry`。
- **关键设计**：
  - 统一播放生命周期（`initialize` / `open` / `play` / `pause` / `seek` / `setRate` / `setVolume` / `selectTrack` / `dispose`）。
  - 通过 `telemetryStream`（`vo`、`currentVo`、`gpuApi`、`hwdecCurrent`、`estimatedVfFps`、`frameDropCount`、`decoderFrameDropCount`、`outputWidth`/`outputHeight`）与 `logStream` 为 HUD、Auto-Tuner 与 `@aji` 失效自愈提供实时可观测数据。

### 2.2 契约 2：画质与超分/补帧引擎 — [quality_profile_engine.dart](../../packages/vela_core/lib/src/quality/quality_profile_engine.dart)
- **核心类型**：`QualityProfileEngine`、`QualitySlotSpec`、`QualityRuntimeConfig`、`QualitySwitchResult`、`AutoTuneRecommendation`、`MpvOptionCodec`、`RifeSyncPolicy`。
- **关键设计**：
  - 封装 `animejanai.conf` 槽位解析、热切（`switchSlot` 走 `vf-command aji slot <N>`）、故障重建（`rebuildFilterChain` 应对 `Disabling filter aji because it has failed`）及 Stage 2 Auto-Tuner 档位推荐接口。
  - **共享纯 Dart 工具**：
    - `MpvOptionCodec.escapeLengthPrefixedPath(path)`：保证 Windows 路径的 UTF-8 字节长度前缀 `%<bytes>%<path>` 转义与 `mpv` `vf` 语法严格一致；
    - `RifeSyncPolicy.propertiesFor(isRifeEnabled)`：统一 RIFE 与非 RIFE 槽位的 `video-sync`、`interpolation`、`tscale` 绑定策略。

### 2.3 契约 3：弹幕聚合与 120Hz 渲染供数 — [danmaku_pipeline.dart](../../packages/vela_core/lib/src/danmaku/danmaku_pipeline.dart)
- **核心类型**：`DanmakuPipeline`、`DanmakuComment`、`DanmakuSourceInfo`、`DanmakuDensityBucket`、`DanmakuFilterConfig`、`DanmakuLoadResult`、`DanmakuSendRequest`、`DanmakuSendResult`。
- **关键设计**：
  - 支持多弹幕源聚合、去重、单源时间轴偏移调节（`setSourceOffset`）及 120 分段高能密度热力条输出；
  - `queryWindow(position, lookbehind, lookahead)` 为 Flutter 120Hz 弹幕 Ticker 提供零分配/低开销的排序时间窗查询；
  - `sendComment` 支持本地即时回显与联网弹幕池双向回写。

### 2.4 契约 4：四合一可插拔片源与统一媒体身份 — [media_source.dart](../../packages/vela_core/lib/src/media/media_source.dart)
- **核心类型**：`MediaSourceProvider`、`MediaIdentityResolver`、`MediaSourceKind`（`localFile`、`privateCloud`、`officialStream`、`communityExtension`）、`MediaIdentity`、`MediaEpisodeIdentity`、`MediaItem`、`MediaCatalogPage`。
- **关键设计**：
  - 将播放资源抽象为可解析的 `MediaItem` 与 `MediaOpenRequest`，同时以 `MediaIdentity`（Bangumi / TMDB / 弹弹play ID + 16MB 局部文件哈希）作为跨片源记忆播放进度、弹幕绑定与 `user-danmaku` 同步的唯一主键。
