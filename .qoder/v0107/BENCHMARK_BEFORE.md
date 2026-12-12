# v0.10.7 Before · 405c18d

在仓库根目录用 Git Bash 执行。脚本原文见同目录 [bench.cjs](bench.cjs)，依赖 Node、Flutter 和已解析的桌面包。仅生成带标记的临时副本，复用 shell_osd_v091_wiring_test.dart 的假后端、解码器和挂载逻辑。

```bash
dart_cmd() { cmd //c "$(cygpath -w "$(which dart).bat")" "$@"; }
flutter_cmd() { cmd //c "$(cygpath -w "$(which flutter).bat")" "$@"; }
cd apps/vela_desktop
node ../../.qoder/v0107/bench.cjs prepare || exit 1
flutter_cmd test --no-pub -r expanded test/v0107_probe_test.dart
result=$?
node ../../.qoder/v0107/bench.cjs clean
exit $result
```

## 实跑输出

```text
SLOC 816
status=PlaybackStatus.idle ticks=0 reads=26
status=PlaybackStatus.paused ticks=160 reads=26
moving paints=0 decoded=9 wall=289ms
settled paint t=330ms wall=324ms
settled paint t=480ms wall=441ms
00:01 +1: All tests passed!
```

- 30 次拖动，每 10 ms 向右 12 逻辑像素，固定 32 ms 模拟 CPU 解码。真实 DefaultThumbnailPreviewService、像素转换与预览卡，从手势开始到首次在 RawImage 看到新图耗时 330 ms 测试时钟，墙钟 324 ms。移动期上屏率 0/9。去重按图像对象，每步另给引擎 5 ms 墙钟调度时间。墙钟含测试开销，不能推断真实视频解码或物理屏幕延迟。
- cinema_curtain_transition.dart 去块注释、空行与整行 // 后为 816 行，含括号和声明。
- 空态、暂停各注入 160 次 6250 µs 帧间隔，计数真实 shell _onTick 入口。后端副本复用生产 Timer 和 pollTelemetry，将 _readProp 替换为计数桩，排除初始化单次采样和经典弹幕脚本。各 2 轮 × 13 次属性读请求，不计 FFI 墙钟或系统唤醒。

## 实施前复用审计

- packages/vela_core/lib/src/config/app_runtime_preferences.dart 已处理运行偏好，vela_profile_backup.dart 已做白名单。缺候选路由，仅新增同目录 download_source_config.dart 承担校验、序列化和候选排序。播放策略扩展 src/playback/player_backend.dart。核心已有 meta、test，保持纯 Dart。
- apps/vela_desktop/lib/src/quality/enhancement_downloader.dart 已有 HttpClient、代理、Range、取消及 crypto 摘要校验。扩展候选重试，复用 app/app_settings_store.dart 的 runtime 持久化。桌面已有 crypto、path、collection、http、media_kit、flutter_test，无需新增依赖。
- 复用 playback/thumbnail_preview_service.dart 单槽、RGBA 缓存、prewarm 与 libmpv_thumbnail_worker.dart 的 CPU 路径，ui/osd/osd_seek_chapter_bar.dart 承担图像生命周期。ui/vela_shell_page.dart 已管理预热和帧时钟。沿用 Plan B 宿主通道、libmpv_plan_b_player_backend.dart 和 quality/animejanai_quality_engine.dart，避免第二套播放状态或网络栈。
