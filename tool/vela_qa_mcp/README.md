# Vela QA MCP

在仓库根目录执行 `cd tool/vela_qa_mcp`、`npm ci --ignore-scripts`、`npm test`。使用 Node 22+ 和 PowerShell 7。仅本地可信客户端使用，具备启动程序、读取日志和写入截图的权限。唯一直接依赖是 MIT 的 MCP SDK，工具目录独立于 Flutter 和发布载荷。

将下方 `<repo>` 换成仓库绝对路径，使用正斜杠。客户端通过 stdio 直接启动 Node。

**Codex** 在 config.toml 添加

```toml
[mcp_servers.vela_qa]
command = "node"
args = ["<repo>/tool/vela_qa_mcp/index.mjs"]
```

**Qoder** 在 MCP 配置中合并

```json
{"mcpServers":{"vela_qa":{"command":"node","args":["<repo>/tool/vela_qa_mcp/index.mjs"]}}}
```

**Antigravity** 在 MCP Servers 的原始 JSON 中合并

```json
{"mcpServers":{"vela_qa":{"command":"node","args":["<repo>/tool/vela_qa_mcp/index.mjs"]}}}
```

## 使用

普通 Release 可直接用前六项。仅 QA 构建支持后两项。在独立检出目录的 apps/vela_desktop 下确认目标进程退出，再执行

```sh
pwsh -NoProfile -File scripts/link_plugins.ps1
flutter build windows --release --dart-define=VELA_TEST_BRIDGE=true
```

沿用本地运行库注入流程。QA 构建禁止分发。正式构建省略 define。不要把 token 写入客户端配置。

- `vela_session` 传 `{"action":"start","isolated":true,"bridge":true}`，可指定 exePath，默认 x64 Release。仅管理当前服务启动的子进程。先退出其他实例以免启动被转发。status 仅表示进程存活。结束时调用 stop，先请求关闭，必要时强制退出。隔离目录保留供检查，重定向 LOCALAPPDATA、APPDATA、TEMP、TMP，不隔离 BYOR 或 exe 旁的配置。mpvLogFile 通过 VELA_MPV_LOG_FILE 传入，已有 JSON 配置优先。
- `vela_capture` 要求前台、单屏、无遮挡。outputPath 使用新文件，region 模式附 `"region":[x,y,width,height]`，相对窗口左上角，单位为物理像素。截屏前后检查窗口，采样瞬间仍应避免切窗和通知。
- `vela_mpv_log` 传 logPath，可用 tailLines=0 省略尾部。命中行和尾部可能含本地信息，仅使用隔离日志。
- `vela_bench_cold_start` 在播放器退出后运行，可传 runs、exePath、extraArgs，例如 `["-Warmup","-MediaPath","<sample>","-TimeoutSeconds","30"]`。沿用脚本剔除首轮后的 P95，缺样本返回 null。
- `vela_sentinels` 给出相同 paths，依次 snapshot 和 verify。默认每个 MCP 进程一个临时快照，跨进程请传相同 snapshotPath。只创建新文件。
- `vela_package_audit` 扫描 targetDir（默认 Release），不跟随链接，发现链接也报 FAIL。runGates 另跑仓库 SQLite 与 uosc 门禁，脚本自带夹具及默认路径。
- `vela_state` 在 QA 进程就绪后查询。未启用桥或还在启动时返回 bridge_unavailable。除 Stage 1 字段外，增量返回只读有限原语节点 `workspace`（`activeTab`、`homeLayoutMode`、`minimalHideTopBar`、`seriesDrawerOpen`、`endpointCount`、`remoteEndpointCount`、`seriesCount`、`scanning`）与 `sourcePlayback`（`hasActiveSession`、`protocol`、`candidateCount`、`failedSourceCount`、`watchedMs`、`eligible`），严禁暴露 URI、路径、凭据或标题。
- `vela_action` 使用 action 和对应字段。open_media 传本地绝对 path，seek_ms 传 ms，set_quality_slot 传 slot，set_rate 传 rate。close_media、play_pause、toggle_fullscreen、poll_telemetry 无附加参数。等待示例 `{"action":"wait_until","field":"mediaVisible","equals":true,"timeoutMs":10000}`。
- `vela_mock_nas` 仅监听 `127.0.0.1:0` 动态空闲端口，提供离线 WebDAV（`/webdav`）、Emby（`/emby`）、Jellyfin（`/jellyfin`）测试靶场及热切换故障注入。常用 action：`start`（可选 `mediaRoot` 映射本地目录或 `sampleVideoPath` 指定样片，同步供 Emby/Jellyfin 真实样片流式播放与 `MediaSources[0].Size` 匹配）、`stop`、`status`、`reset_state`（清空 Scrobble 与播放进度）、`set_fault`（支持 `fault`: `none|auth_401|http_500|missing_404|redirect_302|slow_bytes|timeout|drop_connection`，`scope`: `all|webdav|emby|jellyfin`，`delayMs`: `0..30000`）。测试凭据固定为 `vela` / `test-pass`。

### 架构守卫

在仓库根目录运行 `node tool/vela_qa_mcp/arch_guard.mjs`。stdout 输出单行 JSON，含 `status`、`checks` 和 `violations`。通过退出 0，违规退出 1。每条违规提供规则、仓库相对路径、从 1 开始的行号和片段。邮箱和盘符命中仅显示类别。

`vela_package_audit` 传 `{"runArchGuard":true}` 时，`archGuard` 返回同一份源码检查，任一失败会使总状态为 FAIL。源码根目录由脚本位置确定，`targetDir` 只影响产物扫描。缺少默认 Release 时仍返回源码结果并报告产物缺失。只检查源码可直接用 CLI。单测可调用 `runArchGuard({repoRoot})` 注入仓库副本。

- `corePurity` 检查核心包 Dart 导入、导出、条件分支和 pubspec 运行时依赖，运行时仅允许 meta。
- `noBackdropFilter` 检查 UI 代码。 `noUiJargon` 检查 UI 字符串，排除注释、常用内部键、诊断面板和脱敏诊断导出。扫描器按词法和上下文判断，不能推断运行时拼接的最终文案。
- `noHardcodedSecretsOrDrives` 检查核心包、桌面端 lib 和 packaging 中的邮箱及绝对盘符，排除 noreply、注释、正则字符类和系统目录环境变量的标准兜底。
- `controllerLineGuard` 返回物理行数和两个阈值。超过 1200 行应复核，超过 1350 行从第 1351 行起报错。

### 截图亮度与 RGB

`vela_capture` 默认省略统计。可在同一画面、同一窗口尺寸下固定物理像素区域，对比 SDR 与 HDR 的弹幕白点。例如截取窗口左上区域，输出路径须尚未存在。

```json
{"outputPath":"sample.png","mode":"region","region":[32,64,640,120],"sampleStats":true}
```

返回的 `stats` 来自保存前的同一位图。已有 PNG 可从仓库根目录只读复测，无需播放器或前台窗口。

```sh
pwsh -NoProfile -File tool/vela_qa_mcp/window.ps1 -InspectPath sample.png
```

两条路径均逐行批读 RGB，忽略 Alpha。按 8 位通道值计算 `0.2126R + 0.7152G + 0.0722B`。亮度和均值保留两位小数，`p50Luma`、`p95Luma` 取升序第 `ceil(p × 像素数)` 个值。`meanRgb`、`maxRgb` 均按红、绿、蓝排列。

- `meanLuma` 反映区域平均亮度。对准字形检查 `maxLuma >= 240`，避免其他亮点干扰。截图记录桌面合成后的像素值，无法由此推算显示器实际尼特数。
- `nonBlackRatio` 为未舍入亮度严格大于 8 的像素占比，保留四位小数。接近 0 时结合 `maxLuma <= 8` 判断全暗，避免极少亮点因比例舍入而被忽略。
- 统计耗时只包含内存位图的锁定、计算和解锁。端到端调用另有 PowerShell 启动、类型编译、截图或 PNG 读写开销。

### 逐像素 PNG 差异

`vela_pixel_diff` 只读解码两张 8-bit PNG 并逐像素比较，不修改输入文件、不降采样、不做有损压缩。支持 ColorType 2 RGB、6 RGBA、0 Gray、4 Gray+Alpha 以及 None/Sub/Up/Average/Paeth 五种行过滤器；Alpha 通道不参与差异统计，Gray 按等值 RGB 处理。两图尺寸不一致或 ROI 越界时直接报错。

```json
{
  "baselinePath":"baseline.png",
  "candidatePath":"candidate.png",
  "roi":{"x":0,"y":0,"width":640,"height":120}
}
```

- `baselinePath`、`candidatePath` 必填；`roi` 可选，缺省为整图，四项均为非负整数且 `width`、`height` 必须大于 0，且不得超出图像范围。
- 返回 `width`、`height`（整图尺寸）、`roi`（实际比较区域）、`totalPixels`、`changedPixelCount`（任一 RGB 通道有差异的像素数）、`maxAbsDiff`（RGB 通道绝对差最大值）、`meanAbsDiff`（ROI 内所有 RGB 通道绝对差均值）。
- 亮度指标按 `0.2126R + 0.7152G + 0.0722B` 计算：`baselineMeanLuma` / `candidateMeanLuma`、`baselineP95Luma` / `candidateP95Luma`（升序第 `ceil(0.95 × 像素数)` 个值）、`baselineMaxLuma` / `candidateMaxLuma`。
- 错误码：`invalid_png`（格式或校验失败）、`invalid_roi`、`roi_out_of_bounds`、`size_mismatch`；MCP 工具层统一包装为 `{"error":"operation_failed","code":"..."}`。


### 独立 CLI 启动 Fake NAS

```sh
node tool/vela_qa_mcp/mock_nas.mjs
# 可选映射本地目录：
node tool/vela_qa_mcp/mock_nas.mjs --media-root /path/to/media
```

启动后将在 stdout 输出包含 `port`、`webdavUrl`、`embyUrl`、`jellyfinUrl` 与 `credentials` 的单行 JSON，收到 `SIGINT`/`SIGTERM` 时优雅清理退出。
