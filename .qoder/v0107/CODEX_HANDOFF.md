# Vela v0.10.7 · Codex → Antigravity Neon

## 本地历史与文件

从干净的 feat/stage1-v0106（405c18d）新建 feat/stage1-v0107。仅做以下三个本地提交。第三笔包含本交接文件，用创建该文件的提交定位，避免自引用哈希。取完整 ID 和路径可逐条运行

```bash
git log --reverse --format='%h %s' --name-only 405c18d..feat/stage1-v0107
git log --diff-filter=A --format='%H %s' -- .qoder/v0107/CODEX_HANDOFF.md
```

### d716394 · test: record reproducible v0.10.7 seek and idle baseline

```text
.qoder/v0107/BENCHMARK_BEFORE.md
.qoder/v0107/bench.cjs
```

### 8062de0 · feat: freeze download and target peak preferences with verified mirror fallback

```text
apps/vela_desktop/lib/src/app/app_settings_store.dart
apps/vela_desktop/lib/src/app/vela_player_controller.dart
apps/vela_desktop/lib/src/quality/enhancement_downloader.dart
apps/vela_desktop/test/app_settings_store_test.dart
apps/vela_desktop/test/enhancement_downloader_test.dart
apps/vela_desktop/test/v0103_w2a_system_test.dart
apps/vela_desktop/test/vela_self_update_test.dart
packages/vela_core/lib/src/config/app_runtime_preferences.dart
packages/vela_core/lib/src/config/download_source_config.dart
packages/vela_core/lib/src/config/vela_profile_backup.dart
packages/vela_core/lib/src/playback/player_backend.dart
packages/vela_core/lib/vela_core.dart
packages/vela_core/test/download_source_test.dart
```

### 第三笔（8062de0 的直接子提交） · perf: gate Plan B polling, reapply display peak and refine seek previews

```text
.qoder/v0107/BENCHMARK_BEFORE_AFTER.md
.qoder/v0107/CODEX_HANDOFF.md
.qoder/v0107/bench.cjs
apps/vela_desktop/lib/src/app/enhancement_coordinator.dart
apps/vela_desktop/lib/src/app/vela_player_controller.dart
apps/vela_desktop/lib/src/config/vela_runtime_config.dart
apps/vela_desktop/lib/src/playback/libmpv_plan_b_player_backend.dart
apps/vela_desktop/lib/src/playback/thumbnail_preview_service.dart
apps/vela_desktop/lib/src/playback/win32_plan_b_surface_host.dart
apps/vela_desktop/lib/src/quality/animejanai_quality_engine.dart
apps/vela_desktop/lib/src/ui/appearance_tokens_ext.dart
apps/vela_desktop/lib/src/ui/bangumi_rebind_dialog.dart
apps/vela_desktop/lib/src/ui/control_center/diagnostics_pane.dart
apps/vela_desktop/lib/src/ui/danmaku_search_dialog.dart
apps/vela_desktop/lib/src/ui/osd/osd_quality_popover.dart
apps/vela_desktop/lib/src/ui/osd/osd_seek_chapter_bar.dart
apps/vela_desktop/lib/src/ui/playback_osd_overlay.dart
apps/vela_desktop/lib/src/ui/vela_shell_page.dart
apps/vela_desktop/lib/src/ui/vela_toast.dart
apps/vela_desktop/test/adapters_test.dart
apps/vela_desktop/test/e3_subtitle_backend_test.dart
apps/vela_desktop/test/shell_osd_v091_wiring_test.dart
apps/vela_desktop/test/thumbnail_preview_test.dart
apps/vela_desktop/test/v0105_w2a_osd_pip_test.dart
apps/vela_desktop/test/v0107_output_test.dart
apps/vela_desktop/windows/runner/flutter_window.cpp
packages/vela_core/lib/src/playback/player_backend.dart
packages/vela_core/lib/src/playback/surface_host.dart
```

## 实跑门禁

| 版本 | core analyze | core test | desktop analyze | desktop test | 跳过 |
| --- | --- | ---: | --- | ---: | ---: |
| d716394 | No issues found! | +466 | No issues found! | +1048 | 0 |
| 8062de0 | No issues found! | +471 | No issues found! | +1055 | 0 |
| Wave 2C | No issues found! | +471 | No issues found! | +1063 | 0 |

全部 test 末行均为 All tests passed!。在各包目录运行，Git Bash 函数定义见 [基线](BENCHMARK_BEFORE.md)。本机忽略日志前缀分别为 1、2b、3，后缀为 ca、ct、da、dt。

```bash
(cd packages/vela_core; dart_cmd analyze)
(cd packages/vela_core; dart_cmd test -r expanded)
(cd apps/vela_desktop; flutter_cmd analyze --no-pub)
(cd apps/vela_desktop; flutter_cmd test --no-pub -r expanded)
```

MSVC 14.29.30133、SDK 10.0.19041.0 对 flutter_window.cpp 的 /Zs /std:c++17 /W4 /WX /wd4100 语法检查通过。仅新增查询、通道和 WM_DISPLAYCHANGE 广播，未调整窗口合成或 Z-order。未构建或发布安装包，未打 tag，未 push。无新依赖、二进制、模型或运行配置改写。

## 反向死角与证据

| 死角 | 复现 | 红灯 | 修复及绿灯 |
| --- | --- | --- | --- |
| 无下载源、峰值偏好契约 | download_source_test.dart、app_settings_store_test.dart | 缺少偏好、路由和存储 API，编译失败 | 仅 HTTPS，公开发布路径与资产域名白名单，带查询串直连，偏好备份和诊断脱敏。覆盖 100 / 1000、越界、未知输出 |
| 镜像不命中或发送篡改字节 | enhancement_downloader_test.dart 的 6 个 mirror 用例 | 仅见 /official，缺少 /mirror，6 项失败 | 短连接和读超时，错误及同长错摘要清残片后回退，取消不切源，命中回调区分缓存、直连、镜像 |
| 移动期解码被取消 | thumbnail_preview_test.dart、bench.cjs | 期望 2 得 null，移动期 0/9 | 保留同会话移动帧，排队只留最新，实测 8/9 |
| 迟到粗帧、预热及显存持有 | shell_osd_v091_wiring_test.dart | 拖动 exact 期望 false 得 true，低内存和未稳播已 open | 180 ms 精修，32 张纹理 LRU。新增迟到帧、LRU 淘汰、切集 / 关闭 / 回首页 / 销毁释放回归。1.5 秒稳定播放才预热，沿用原退出与更新等待 |
| 暂停和空态空转 | bench.cjs、shell_osd_v091_wiring_test.dart | 暂停每秒 160 tick，空态和暂停均 26 次读请求 | 按播放和观测状态开关，暂停和空态均为 0。打开观测后每秒两轮，切槽单采，关闭停表 |
| 重复 RIFE 写入 | adapters_test.dart | 同槽期望累计 6 次，实际 8 次 | 成功后缓存同步策略，重开和故障失效。DLL 检测按配置缓存，移动测试替身后同会话复用 |
| 字体目录全扫描 | v0107_output_test.dart、e3_subtitle_backend_test.dart | listSync 静态守卫为 true | Windows 异步直探、校验物理路径，混合大小写 fOnTs 临时目录及切集清空通过。虚拟时钟无法等待真实文件 I/O，debug FLUTTER_TEST 默认关闭探测，文件集成测试显式启用 |
| 独立视频窗的无效模糊 | v0105_w2a_osd_pip_test.dart | 4 项找到 BackdropFilter | 5 处改用统一半透明深色或 OLED 黑表面和 1 px 高光边框，保留缩放定位断言 |
| HDR 切换缺少目标峰值 | v0107_output_test.dart | 缺少 runtime 字段和 VO 绑定 API，编译失败 | 模拟通道覆盖 SDR 250、HDR / 异常 auto、VO 重建及旧查询晚到。初始化加固后、open、VO 观察、显示变更和既有窗口几何稳定事件重查 |

测量与限制见 [同口径对比](BENCHMARK_BEFORE_AFTER.md)。基准用固定延迟解码器、真实预览卡及属性读取计数桩。未验证公网镜像长期可用性、真实 libmpv 设备上的色调映射、PGS 亮度或硬件功耗。建议实机对同一 HDR 片源切换 SDR / HDR 并重建 VO，检查 target-peak 和字幕亮度。

## 后续接力

- **Wave 2A 未实施**。900 ms 仪式感开屏、星芒光轨加载、CinemaCurtain 瘦身。当前有效 SLOC 816，动画文件原样保留。
- **Wave 2B 未实施**。软件更新和增强下载接线、控制中心下载源设置 UI。用 AppSettingsStore.downloadSourcePreferences 生成 DownloadMirrorRouter.buildCandidateUris，向原下载器传官方 uri、candidateUris 及 onSourceResolved。保留来自可信官方清单的 SHA-256 与尺寸，禁止从同一镜像获取信任依据。自定义前缀只保存于偏好和配置备份，诊断只记模式与是否设置。
- 未改弹幕源或侧车抓取，未改 portable_runtime.json。v0.10.7 是分支工作目标，未改发版版本号。
