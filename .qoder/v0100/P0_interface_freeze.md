# Vela v0.10.0 P0 契约冻结

基线为 `v0.9.6` 的提交 `15c3dc2`，集成分支为 `feat/stage1-v0100`。四个 worktree 从第 1 拍提交分出，在闸口 1 通过后开始。桌面版本为 `0.10.0+17`，发布产物渠道沿用 `m5`。

## 复用审计

| 关注点 | 已有实现 | P0 最小改动及原因 |
| --- | --- | --- |
| 启动与队列 | `apps/vela_desktop/lib/src/app/vela_player_controller.dart` 的 `initialize`、`handleDroppedPaths`、`_localPlaylist`；`packages/vela_core/lib/src/media/playback_queue.dart` 的不可变队列快照 | 扩展 `PlaybackQueue` 的本地追加纯逻辑，继续使用既有播放队列。新增 `startup/single_instance_startup.dart` 只定义启动参数的不可变快照和分发接口，桌面层用原接收回调透传。 |
| 身份与历史 | `packages/vela_core/lib/src/media/media_source.dart` 的剧集模型、`recent_watch_dedup.dart` 的主页去重，以及 `apps/vela_desktop/lib/src/media/local_file_media_source_provider.dart` 的 16 MiB MD5、观看进度和历史 Store | 扩展既有身份模型，在同一文件实现精确匹配。主页去重允许展示别名归并，身份回退需要保留季、篇章及标点，因此单独定义更保守的键归一化。 |
| 设置与侧车 | `apps/vela_desktop/lib/src/app/app_settings_store.dart` 的单写入器、`lib/src/config/versioned_file_store.dart` 的原子落盘、`lib/src/danmaku/danmu_api_sidecar_client.dart` 的探测、单飞启动与释放 | 两项布尔值进入现有设置文件，核心 `config/app_runtime_preferences.dart` 只负责默认值及编解码。`danmaku/sidecar_lifecycle.dart` 定义现有客户端实现的接口，复用既有进程与 HTTP 路径。 |
| 主页 | `LocalWatchHistoryStore.seriesEntries`、`apps/vela_desktop/lib/src/media/recent_thumb_cache.dart`、`lib/src/ui/empty_stage_home.dart` 与 Shell 内已有封面作业 | 核心 `media/home_shelf_coordinator.dart` 冻结主页读写边界，桌面协调器透传历史和恢复播放。将原封面作业移到 `ui/home_shelf_cover_coordinator.dart`，将现有首页接入 `ui/home_landing_slot.dart`。 |

核心已有运行时依赖 `meta`，开发依赖 `lints`、`test`。桌面已有 Flutter、`collection`、`crypto`、`cupertino_icons`、`file_selector`、`http`、`media_kit`、`path`、`vela_core`、`xml`，开发依赖 `flutter_test`、`flutter_lints`。沿用 `crypto` 的现有哈希、`path` 的桌面路径处理、`http` 的侧车客户端和 Flutter 的封面缓存。无新增依赖。


## 冻结的公开契约

### 启动与本地队列

- `SingleInstanceLaunchPayload(Iterable<String> arguments)` 对传入序列做不可变快照，保留顺序、重复项及原始拼写。路径清理、文件类型识别和外挂资源归属沿用桌面拖放入口。
- `SingleInstanceStartupService.dispatch(SingleInstanceLaunchPayload payload) → Future<void>` 接收已抵达 Dart 的载荷。`LocalStartupService` 默认透传 `VelaPlayerController.handleDroppedPaths`，`initialize` 仍单飞处理首批启动参数。多视频输入在第 1 拍仍只打开首个视频。
- `PlaybackQueue.mergeLocalFiles(incoming, pathKey: …) → PlaybackQueue` 保留现有条目、元数据、顺序与 `currentIndex`，按来件顺序追加首个有效本地路径。调用方提供路径等价键。忽略缺少或空白 `localPath`、空键和非本地条目。重复追加幂等。空队列保持未选中，由调用方决定何时播放。
- 现行 Windows runner 在 Dart 启动前拦截第二实例并激活原窗口，第二次启动的载荷到不了该 Dart 接口。本拍仅接通已进入 Dart 的载荷。`allowMultiInstance` 的原生入口生效与跨进程转发须在闸口确认允许的启动入口后接线。

### 剧集身份精确回退

`matchExactMediaEpisode(query, candidates)` 返回 `({MediaEpisodeIdentity episode, MediaEpisodeMatchTier tier})?`。候选集须覆盖同一匹配域，调用方应传入不同记录各一次；匹配器利用整组记录检查同键冲突。

1. `partialHash16Mb`。采用既有文件头部最多 16 MiB 的 MD5，接受 32 位十六进制，忽略首尾空白和大小写。
2. `bangumiEpisode`。按确知的正整数 `(series.bangumiId, episodeNumber)` 精确匹配。集号必须对应这个条目内的编号。
3. `seriesEpisode`。按明确限定在一季或一部作品内的 `(series.seriesKey, episodeNumber)` 精确匹配。键仅折叠全角 ASCII、大小写和空白，保留标点以及季、篇章标记。一组键下出现不同的有效 Bangumi ID 时，整组回退被拒绝，即使冲突记录的集号不同。

强级无候选才降级，某一级有多个命中则立即返回 `null`。连同默认值为第 1 集的 `episodeIndex`、展示标题、旧 `canonicalId` 以及文件名猜测，均不可代替经确认的 `episodeNumber` 或 `seriesKey`。旧模型构造仍可省略这两个新字段。第 2 拍由历史与绑定适配层提供有依据的键和集号。

### 设置与侧车

- `AppRuntimePreferences` 独立持有 `allowMultiInstance`、`lowMemoryMode`，默认为 `false`，只接受 JSON 布尔值。`AppSettingsStore.runtimePreferences`、两个同名 getter 及 `setAllowMultiInstance(bool)`、`setLowMemoryMode(bool)` 共享现有 settings 单写入器。持久化位置为顶层 `runtime.allowMultiInstance` 和 `runtime.lowMemoryMode`，仍使用无信封的 schema 1，`windowBounds` 保持顶层。两项设置本拍仅做读写。
- `SidecarLifecycle` 提供 `state`、`lastError`、`sidecarLogPath` 和 `ensureSidecarAvailable() → Future<bool>`。状态依次可表示未尝试 `idle`、探测或启动中 `starting`、自有进程已应答 `running`、无可用服务或客户端已销毁 `stopped`、无本应用持有的进程句柄但端点可达 `external`。遗留 detached 启动器也按 `external` 记录。
- `DanmuApiSidecarClient` 是唯一进程/HTTP 所有者。控制器和管线提供可空的 `sidecarLifecycle` 查询。延续已有按需探测、单飞启动和 dispose 释放时机，外部端点保留由其所有者管理。

### 主页与 Stage 2 视图槽位

- `HomeShelfCoordinator<T>` 提供 `List<T> get entries`、`Future<void> open(T entry)`、`Future<void> remove(String locator)`。桌面 `LocalHomeShelfCoordinator` 复用 `LocalWatchHistoryStore.seriesEntries`、现有恢复播放入口及删除后通知。
- `HomeLandingSlot` 是桌面 Flutter 视图接口，接收 `controller`、可监听的 `appearance` 和 `thumbnails`、`brandMarkKey`、`hideBrandMark`、`onOpenControlCenter`。Shell 在无媒体时挂载该插槽，现有 `EmptyStageHome` 继续负责不透明底板、交互与视觉。本版只挂现有极简本地主页，Stage 2 可在此替换着陆视图。
- `HomeShelfCoverCoordinator` 持有原有的封面预取、后台回填和退场截图作业，复用 `RecentThumbCache`。Shell 仍决定启动动画、可见性以及播放器初始化时序。

## 第 2 拍文件白名单

以下清单中的路径均相对于 `apps/vela_desktop/`，每个文件只有一个写入方。未来文件也用完整文件名列出。其他 worktree 可以读这些文件和导入公开契约。核心导出、设置 schema、Shell 装配、版本文件和 `windows/runner/**` 不分派给任何 worktree。需要调整共享接线时，由集成席在各分支提交后处理。

### W1 · 启动与本地队列

- `lib/main.dart`
- `lib/src/startup/local_startup_service.dart`
- `lib/src/app/vela_player_controller.dart`
- `lib/src/ui/episode_queue_drawer.dart`
- `test/stage1_v0100_startup_queue_test.dart`

### W2 · 剧集身份、观看历史与绑定迁移

- `lib/src/media/local_file_media_source_provider.dart`
- `lib/src/danmaku/danmaku_binding_store.dart`
- `test/stage1_v0100_identity_persistence_test.dart`

### W3a · 本地主页与封面

- `lib/src/app/home_shelf_coordinator.dart`
- `lib/src/media/recent_thumb_cache.dart`
- `lib/src/ui/empty_stage_home.dart`
- `lib/src/ui/home_landing_slot.dart`
- `lib/src/ui/home_shelf_cover_coordinator.dart`
- `test/stage1_v0100_home_shelf_test.dart`

### W3b · 侧车生命周期、低内存策略与诊断

- `lib/src/danmaku/danmu_api_sidecar_client.dart`
- `lib/src/danmaku/vela_danmaku_pipeline.dart`
- `lib/src/ui/control_center/playback_settings_pane.dart`
- `lib/src/ui/control_center/diagnostics_pane.dart`
- `test/stage1_v0100_sidecar_lifecycle_test.dart`

第 1 拍冻结的 `AppSettingsStore` 可供 W1、W3b 共用。W1 只改控制器内启动与队列入口，控制器内其他工作线的接线由集成席处理。所有工作线沿用 Windows Plan B 与核心纯 Dart 依赖边界。第 1 拍通过后等闸口 1 决定第 2 拍启动。
