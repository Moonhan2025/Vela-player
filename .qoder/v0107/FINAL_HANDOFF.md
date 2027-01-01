# Vela v0.10.7 开发交接

继续 feat/stage1-v0107。初始接手 6510627，实机问题回传时 2011d01，本次修复构建 63a239f。文档提交自身的 SHA 请用 git rev-parse HEAD 核实。历史交接见 [前半程记录](CODEX_HANDOFF.md)，基准与测量边界见 [最终对照](BENCHMARK_FINAL.md)。实机未封板。

## 提交及验证

| 本地提交 | 交付 | core | desktop | 本机日志前缀 |
| --- | --- | ---: | ---: | --- |
| d716394 | 原始 Before 与复现脚本 | 466 | 1048 | 1 |
| 8062de0 | 下载源、峰值契约，镜像候选与验证 | 471 | 1055 | 2b |
| 6510627 | HDR 峰值、拖动预览、按需轮询 | 471 | 1063 | 3 |
| feb8ffa | 900 ms 开屏、星芒光轨、幕布状态合并 | 471 | 1067 | 4b |
| 2011d01 | 软件更新、基础增强、可选 RIFE、下载源设置和诊断 | 471 | 1076 | 5c |
| 3fb01a8 | 静止进入与点击停留预览、解码错误与真实样片回归 | 471 | 1077 | 6b |
| 63a239f | 转发收件让位、前台焦点与原生日志归属 | 471 | 1085 | 7a |

表内数字为各次提交前通过数，前 3 笔依前半程交接，后 4 笔本轮执行。各绿色门禁双包分析 0 issues，测试 0 skip，四条命令退出码均为 0。日志在本地 .qoder/v0107，前缀加 -ca.log、-ct.log、-da.log、-dt.log。命令在 packages/vela_core 依次执行 dart analyze 和 dart test -r expanded，在 apps/vela_desktop 执行 flutter analyze --no-pub 和 flutter test --no-pub -r expanded，Git Bash 调用方法沿用 [原记录](BENCHMARK_BEFORE.md)。最终文档复核沿用 8a 前缀，实际结果在提交前检查。

## 红灯与修复证据

| 风险 | 复现、原结果 | 修复与复核 |
| --- | --- | --- |
| 开屏、加载层、快速反转 | 4red 中准备阻塞后销毁仍有预算计时器，加载被遮住后仍有 ticker，持幕期间替换媒体未获独立时限。旧时长断言与 900 ms 新要求冲突 | 取消预算与监听，遮挡停转，替换开片重置显现与超时。保留完成回调一次、降级、不透明背景等边界。4b 通过 |
| 下载偏好与备份 | 5red 中默认备份未清除前缀，写入失败仍改变生效偏好 | 默认值导入显式恢复，写入成功后再发布。控制中心经同一 Store 将新偏好传给后续更新与增强任务，任务内快照不变。5c 通过 |
| 下载可信性与并发 | 5red 与 5red2 中错误版本摘要、元数据重定向、跨源残片、缓存取消、首次通知即取消、并行重复启动均有红灯 | 绑定官方发布版本，保护官方摘要获取，候选切换隔离残片，校验本地大小和 SHA-256，取消不再切源，安装启动先占用。验证镜像、官方兜底与缓存反馈。5c 通过 |
| BUG-001 | 6red 的两个真实 open 和 10 秒解码原本均通过。6routes 的两个无先行 hover 点击均找不到卡片。6enter 的两次暂停静止进入均为 open=1、decode=0。6diagred 为新增接口编译红灯 | 进入和鼠标点击也走同一预览队列，保留超时、停手、切源栅栏。服务记录来源类别和计数，worker 传回阶段及数值错误码，诊断页按需读取。6real、7native 各 13 PASS，6b、7a 完整门禁通过 |
| BUG-002 | 7red 在 300、600、900 ms 和门控前传入视频，开屏仍在。原先仅实际预热时才让位 | 收件时设置临时打开状态，保留 250 ms 合批与唯一预热，旧任务不得清除新状态。转发时不展示首页，空载荷不打断。7fix2 含时钟、初始化次数及打开前舞台断言，7a 通过 |
| RISK-001 | 7red 为源码守卫红灯。未发现前台 MA_ACTIVATEANDEAT，原代码在 WA_INACTIVE 也请求子视图焦点 | 仅前台客户区明确 MA_ACTIVATE，失焦及最小化时不重新聚焦。视频宿主保持 MA_NOACTIVATE。Windows Debug 编译通过，真实输入待验 |
| RISK-002 | 7red 发现原生 GetTempPathW 与非隔离读取，原接口不能指定独立数据根 | 复用原生实例数据根，诊断同读该根下的 vela_planb.log，保留 4 MiB 轮换和独立侧车日志。两个隔离目录测试通过，原生写入待现场核对 |

中途非绿色记录保留在本机。4a、5a、5b 未作为提交依据，分别以 4b、5c 重跑结果为准。真实 Widget 夹具首次运行在测试时钟外等待释放而悬挂，按 PID 与父命令确认后结束两次测试子进程，改为在测试时钟内有界推进并验证释放。6a 有两条新测试 lint 和一次 Windows 回滚夹具等待进程退出超时，修正导入及括号，保留回滚断言原样，6b 与 7a 重跑均通过。超时原因未独立证明。

## 实机交接和限制

- 未运行用户安装版，未替用户升级、安装增强包或操作桌面。仅构建 Windows Debug，先核对目标进程与 Junction，构建日志为 debug-fix.log，运行时 JSON 前后哈希一致。只复制独立开发运行文件到 dev-fix-63a239f，保留原 dev。新包与构建产物的 EXE、Kernel、libmpv、Flutter、文件选择插件及原生资产清单逐项核对。绝对路径与 SHA-256 在本机忽略文件 ASTRA_QA_NEXT.md。
- 显式回归使用 VELA_QA_ROOT 下 Vela-PQ-01.mkv、VelaTest-E02.mkv 与 dev/libmpv-2.dll。后者与新包同哈希。在桌面工程显式执行 flutter test --no-pub -r expanded test/native_thumbnail_integration.dart。验证两片的真实像素与开关会话、缺文件错误、参数启动、选择文件后的本地条目、拖放与转发四条路径最终 locator、播放和暂停下的卡片及状态。未操作 OS 选择器，未运行原生主播放器，不能据此确认每条实机路径。公开日志不含 locator 明文。
- 上轮实机报告在本机 qoder_qa/REAL_DEVICE_QA.md。2011d01 共 61 项，28 PASS、20 PARTIAL、3 FAIL、3 BLOCKED、7 NOT TESTED。E1–E3 的旧失败保留。实机新会话先用修复包核对真实出图和错误阶段，再从 H9 继续，复测首次点击、文件对话框与配置导入导出、晚到转发、隔离日志和连续拖动。开屏应按接收端实际收到媒体的时间判断。
- RISK-003 的 60 秒工作集增长尚待 5–10 分钟暂停采样和多轮切集回落。上轮屏幕输出 HDR，不能验证 SDR 屏幕下 PQ 自动峰值 250 与 PGS 亮度。保留 VO 重建、PGS 切源和受控下载最终来源等未验证项。参照本机 ASTRA_QA_NEXT.md 逐项落证据，不把自动化或旧版结果记为新包通过。
- 复核 R1 至 R4。未变更原生视频宿主、窗口样式、Z-order、合成、GPU 参数、弹幕源、抓取、运行配置及版本号。原生焦点变更限前台消息处理。核心纯 Dart，未新增依赖、模型、密钥或机器路径。每次提交核对本地身份，按路径暂存并检查 diff 与 cached diff。仅本地 Git 提交，无 push、tag 或发版。

## 实施前复用审计

以下桌面路径相对 apps/vela_desktop/lib/src。桌面已有 Flutter、flutter_test、crypto、http、path、collection、media_kit，核心只有 meta 和开发用 test / lints。本轮不加依赖。

- ui/vela_startup_splash.dart 已有单时间轴、目标失效淡出、准备预算。沿用 ui/vela_brand_mark.dart 的矢量与配色、ui/empty_stage_home.dart 的落点、ui/vela_shell_page.dart 的直开与预热、startup/startup_timing.dart 的时间点。app/vela_player_controller.dart 已有并发共享预热和防重入。
- 全仓没有等价星芒轨迹。ui/playback_loading_overlay.dart、ui/cinema_curtain_transition.dart、ui/startup_error_page.dart 的启动等待页用 Material 圆环。只新增 ui/vela_loading_indicator.dart 承担矢量绘制、语义和启停。保留阶段、片名和延迟的各自归属。幕布在原 State 合并互斥动画、监听和阶段切换，无并行调度器。
- Wave 2B 沿用核心 config/download_source_config.dart 的归一化、诊断及候选路由，app_runtime_preferences.dart 与 vela_profile_backup.dart 的序列化，quality/enhancement_manifest.dart 的官方尺寸和摘要。命中枚举需供不可变的 quality/enhancement_download.dart 组件进度和两处 UI 共用，将现有枚举上移到核心，桌面下载器继续导出。
- app/app_settings_store.dart 有单写入队列，config/vela_profile_backup_service.dart 有事务式合并。app/vela_player_controller.dart 的构造器为增强服务与 update/vela_self_update_controller.dart 注入同一偏好。复用 app/release_update_check.dart、quality/enhancement_downloader.dart 的代理、Range、重试、SHA-256 和取消，quality/enhancement_installer_service.dart 共用分支覆盖基础与 RIFE。扩展 ui/control_center/general_update_pane.dart 和 managed_enhancement_widgets.dart，不新建设置页。沿用现有测试夹具、HttpServer 和下载替身，测试专用客户端只把逻辑域名映射到回环服务。

- 修复前审计沿用 playback/libmpv_thumbnail_worker.dart 的独立 CPU FFI、_WorkerResponse 与 playback/thumbnail_preview_service.dart 单槽缓存，ui/osd/osd_seek_chapter_bar.dart 仍独占图像。只在既有对象附加阶段码、计数与脱敏快照，复用 controller.formatDiagnosticsReport。新增显式原生测试入口仅接收环境指定的隔离夹具，复用 shell_osd_v091_wiring_test.dart 的非视频依赖、真实 LocalFileMediaSourceProvider 与真实解码器，不加替身解码或第三方依赖。
- 复用 startup/local_startup_service.dart 的 250 ms 合批、startup/startup_timing.dart 的启动计时和 controller 的共享预热。原生侧复用 runner/main.cpp 现有 ResolveVelaDataDir 和 Dart VelaDataDir，同时保留原有日志轮换。仅审查前台窗口消息，原生视频宿主的无激活约束保持。

## 各提交变更路径

### d71639427d288edb9b3becbe4415707100338fb9

- `.qoder/v0107/BENCHMARK_BEFORE.md`
- `.qoder/v0107/bench.cjs`

### 8062de035e30448d24777f823bc961911334fce3

- `apps/vela_desktop/lib/src/app/app_settings_store.dart`
- `apps/vela_desktop/lib/src/app/vela_player_controller.dart`
- `apps/vela_desktop/lib/src/quality/enhancement_downloader.dart`
- `apps/vela_desktop/test/app_settings_store_test.dart`
- `apps/vela_desktop/test/enhancement_downloader_test.dart`
- `apps/vela_desktop/test/v0103_w2a_system_test.dart`
- `apps/vela_desktop/test/vela_self_update_test.dart`
- `packages/vela_core/lib/src/config/app_runtime_preferences.dart`
- `packages/vela_core/lib/src/config/download_source_config.dart`
- `packages/vela_core/lib/src/config/vela_profile_backup.dart`
- `packages/vela_core/lib/src/playback/player_backend.dart`
- `packages/vela_core/lib/vela_core.dart`
- `packages/vela_core/test/download_source_test.dart`

### 6510627b6ce0ff2fdd86555aef947935f0228041

- `.qoder/v0107/BENCHMARK_BEFORE_AFTER.md`
- `.qoder/v0107/CODEX_HANDOFF.md`
- `.qoder/v0107/bench.cjs`
- `apps/vela_desktop/lib/src/app/enhancement_coordinator.dart`
- `apps/vela_desktop/lib/src/app/vela_player_controller.dart`
- `apps/vela_desktop/lib/src/config/vela_runtime_config.dart`
- `apps/vela_desktop/lib/src/playback/libmpv_plan_b_player_backend.dart`
- `apps/vela_desktop/lib/src/playback/thumbnail_preview_service.dart`
- `apps/vela_desktop/lib/src/playback/win32_plan_b_surface_host.dart`
- `apps/vela_desktop/lib/src/quality/animejanai_quality_engine.dart`
- `apps/vela_desktop/lib/src/ui/appearance_tokens_ext.dart`
- `apps/vela_desktop/lib/src/ui/bangumi_rebind_dialog.dart`
- `apps/vela_desktop/lib/src/ui/control_center/diagnostics_pane.dart`
- `apps/vela_desktop/lib/src/ui/danmaku_search_dialog.dart`
- `apps/vela_desktop/lib/src/ui/osd/osd_quality_popover.dart`
- `apps/vela_desktop/lib/src/ui/osd/osd_seek_chapter_bar.dart`
- `apps/vela_desktop/lib/src/ui/playback_osd_overlay.dart`
- `apps/vela_desktop/lib/src/ui/vela_shell_page.dart`
- `apps/vela_desktop/lib/src/ui/vela_toast.dart`
- `apps/vela_desktop/test/adapters_test.dart`
- `apps/vela_desktop/test/e3_subtitle_backend_test.dart`
- `apps/vela_desktop/test/shell_osd_v091_wiring_test.dart`
- `apps/vela_desktop/test/thumbnail_preview_test.dart`
- `apps/vela_desktop/test/v0105_w2a_osd_pip_test.dart`
- `apps/vela_desktop/test/v0107_output_test.dart`
- `apps/vela_desktop/windows/runner/flutter_window.cpp`
- `packages/vela_core/lib/src/playback/player_backend.dart`
- `packages/vela_core/lib/src/playback/surface_host.dart`

### feb8ffa0ad68bad7970f84ea6723203546bb6abd

- `apps/vela_desktop/lib/src/app/vela_player_controller.dart`
- `apps/vela_desktop/lib/src/ui/cinema_curtain_transition.dart`
- `apps/vela_desktop/lib/src/ui/playback_loading_overlay.dart`
- `apps/vela_desktop/lib/src/ui/startup_error_page.dart`
- `apps/vela_desktop/lib/src/ui/vela_loading_indicator.dart`
- `apps/vela_desktop/lib/src/ui/vela_startup_splash.dart`
- `apps/vela_desktop/test/shell_osd_v091_wiring_test.dart`
- `apps/vela_desktop/test/ui_polish_v091_test.dart`
- `apps/vela_desktop/test/v0105_w1_boot_test.dart`
- `apps/vela_desktop/test/v0106_w1_boot_core_test.dart`
- `apps/vela_desktop/test/v0106_w2a_home_cinema_test.dart`
- `apps/vela_desktop/test/w1a_performance_window_test.dart`
- `apps/vela_desktop/test/w3_v093_integration_test.dart`

### 2011d014752b4a6442509acb06c5af887e501efe

- `apps/vela_desktop/lib/src/app/app_settings_store.dart`
- `apps/vela_desktop/lib/src/app/release_update_check.dart`
- `apps/vela_desktop/lib/src/app/vela_player_controller.dart`
- `apps/vela_desktop/lib/src/config/vela_profile_backup_service.dart`
- `apps/vela_desktop/lib/src/quality/enhancement_downloader.dart`
- `apps/vela_desktop/lib/src/quality/enhancement_installer_service.dart`
- `apps/vela_desktop/lib/src/ui/control_center/control_center_widgets.dart`
- `apps/vela_desktop/lib/src/ui/control_center/general_update_pane.dart`
- `apps/vela_desktop/lib/src/ui/control_center/managed_enhancement_widgets.dart`
- `apps/vela_desktop/lib/src/update/vela_self_update_controller.dart`
- `apps/vela_desktop/test/app_settings_store_test.dart`
- `apps/vela_desktop/test/control_center_shell_test.dart`
- `apps/vela_desktop/test/enhancement_downloader_test.dart`
- `apps/vela_desktop/test/loopback_download_client.dart`
- `apps/vela_desktop/test/managed_runtime_installer_test.dart`
- `apps/vela_desktop/test/update_check_test.dart`
- `apps/vela_desktop/test/v0103_w2b_ui_motion_test.dart`
- `apps/vela_desktop/test/vela_profile_backup_service_test.dart`
- `apps/vela_desktop/test/vela_self_update_test.dart`
- `packages/vela_core/lib/src/config/download_source_config.dart`
- `packages/vela_core/lib/src/quality/enhancement_download.dart`
- `packages/vela_core/lib/src/update/update_progress.dart`

### 3fb01a8e8612851b83eec204d701bff214828a21

- `apps/vela_desktop/lib/src/app/vela_player_controller.dart`
- `apps/vela_desktop/lib/src/playback/libmpv_thumbnail_worker.dart`
- `apps/vela_desktop/lib/src/playback/thumbnail_preview_service.dart`
- `apps/vela_desktop/lib/src/ui/control_center/diagnostics_pane.dart`
- `apps/vela_desktop/lib/src/ui/osd/osd_seek_chapter_bar.dart`
- `apps/vela_desktop/lib/src/ui/vela_shell_page.dart`
- `apps/vela_desktop/test/native_thumbnail_integration.dart`
- `apps/vela_desktop/test/shell_osd_v091_wiring_test.dart`
- `apps/vela_desktop/test/thumbnail_preview_test.dart`

### 63a239f64cf4c3ec72c60f4466bb489f959297ba

- `apps/vela_desktop/lib/src/app/vela_player_controller.dart`
- `apps/vela_desktop/lib/src/startup/startup_env_probe.dart`
- `apps/vela_desktop/lib/src/startup/startup_timing.dart`
- `apps/vela_desktop/lib/src/ui/vela_shell_page.dart`
- `apps/vela_desktop/test/shell_osd_v091_wiring_test.dart`
- `apps/vela_desktop/test/windows_activation_and_log_test.dart`
- `apps/vela_desktop/windows/runner/main.cpp`
- `apps/vela_desktop/windows/runner/utils.cpp`
- `apps/vela_desktop/windows/runner/utils.h`
- `apps/vela_desktop/windows/runner/win32_window.cpp`
