# Vela DevTools v0.5.0

用于 v1.0.1 日常开发的私有 Node 工具。先看 [使用指南与能力矩阵](FIELD_GUIDE.md)。无需启动播放器即可做环境检查、离线回归及 MCP 状态查询。工具、测试数据和专用 QA 构建均禁止随播放器分发。

[离线 DevTools CLI 与合成夹具](DEVTOOLS.md) 覆盖 Doctor、场景、指标对照、媒体库审计、Trace 和批量 PNG 回归。可先运行 `node dev.mjs doctor`。

在仓库根目录执行 `cd tool/vela_qa_mcp`、`npm ci --ignore-scripts`、`npm test`。建议使用 Node 22.23.5 和 PowerShell 7。若 npm 子进程找不到 node，可在当前 PowerShell 运行 `$env:Path = (Split-Path (Get-Command node.exe).Source) + ";" + $env:Path` 后重试。测试只收集工具目录顶层的 *.test.mjs，排除历史 runs。仅本地可信客户端使用，具备启动程序、读取日志和写入截图的权限。唯一直接依赖是 MIT 的 MCP SDK，工具目录独立于 Flutter 和发布载荷。

将下方 `<repo>` 换成仓库绝对路径，使用正斜杠。客户端通过 stdio 直接启动 Node。

**Codex** 在已信任项目的本机 .codex/config.toml 中合并以下配置。不要提交绝对路径或更改信任策略。若 PATH 缺少 Node，将 command 换成本机可执行文件的绝对路径。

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

在工具目录运行 `node dev.mjs doctor`。新客户端先核对 10 个工具，再用 `vela_mock_nas` 和 `vela_session` 的 `{"action":"status"}` 检查服务。只有 `vela_state` 和 `vela_action` 要求 QA Bridge。独立构建见 [真机与失败恢复](FIELD_GUIDE.md#真机与失败恢复)。

**启动前先核验独立 QA。** 省略 `exePath` 时默认 runner 可能是普通播放器。禁止用默认路径试启动，禁止指向用户版。仅在获准使用桌面、GPU 且没有其他 Vela 实例时，核对 `runs/eval/build.json`、EXE 和 AOT 摘要，将 `<repo>` 换成构建所在检出的绝对路径，再向 `vela_session` 传入

```json
{"action":"start","exePath":"<repo>/tool/vela_qa_mcp/runs/q/apps/vela_desktop/build/windows/x64/runner/Release/vela_desktop.exe","isolated":true,"bridge":true}
```

启动后通过 `vela_state` 确认 Bridge 响应。结束时在同一服务调用 `vela_session` 的 `stop`，核实所属进程退出。缺少构建或收据时停止操作。

**禁止在正式用户环境运行 `vela_bench_cold_start`。** 它默认可能启动普通 Release，不隔离用户配置。即使指定 QA 路径，也只可在独立测试账户或一次性虚拟机内运行。

- `vela_session` 仅管理当前服务启动的子进程。若有其他实例，等待空闲，避免启动转发。status 仅表示进程存活。结束时调用 stop，先请求关闭，必要时强制退出。隔离目录保留供检查，重定向 LOCALAPPDATA、APPDATA、TEMP、TMP、USERPROFILE，不隔离 BYOR 或 exe 旁的配置。mpvLogFile 通过 VELA_MPV_LOG_FILE 传入，已有 JSON 配置优先。
- `vela_capture` 要求前台、单屏、无遮挡。outputPath 使用新文件，region 模式附 `"region":[x,y,width,height]`，相对窗口左上角，单位为物理像素。截屏前后检查窗口，采样瞬间仍应避免切窗和通知。
- `vela_mpv_log` 传 logPath，可用 tailLines=0 省略尾部。命中行和尾部可能含本地信息，仅使用隔离日志。
- `vela_bench_cold_start` 仅限上述专用测试环境，须显式传入测试 exePath，可传 runs 和 extraArgs，例如 `["-Warmup","-MediaPath","<sample>","-TimeoutSeconds","30"]`。沿用脚本剔除首轮后的 P95，缺样本返回 null。
- `vela_sentinels` 给出相同 paths，依次 snapshot 和 verify。默认每个 MCP 进程一个临时快照，跨进程请传相同 snapshotPath。只创建新文件。
- `vela_package_audit` 默认核对 targetDir（默认 Release）的普通构建身份、文件集和禁用项。显式 `scanOnly:true` 仅查禁用项，releaseStatus 为 NOT_RUN。两种模式均拒绝链接。缺可信普通构建收据不能证明关桥，由可信流水线在包外提供 VELA_RELEASE_RECEIPT 绝对路径及独立固定的 VELA_RELEASE_RECEIPT_SHA256。收据 JSON 要求 schema=1、build=windows-release、define=VELA_TEST_BRIDGE=false，files 将每个相对路径（正斜杠）映射到文件 SHA-256。不可从待审包自签收据。runGates 另跑仓库 SQLite 与 uosc 门禁，脚本自带夹具及默认路径。
- `vela_state` 在 QA 进程就绪后查询。未启用桥或还在启动时返回 bridge_unavailable。除 Stage 1 字段外，增量返回只读有限原语节点 `workspace`（`activeTab`、`homeLayoutMode`、`minimalHideTopBar`、`seriesDrawerOpen`、`endpointCount`、`remoteEndpointCount`、`seriesCount`、`scanning`）与 `sourcePlayback`（`hasActiveSession`、`protocol`、`candidateCount`、`failedSourceCount`、`watchedMs`、`eligible`），严禁暴露 URI、路径、凭据或标题。
- `vela_action` 使用 action 和对应字段。open_media 传本地绝对 path，seek_ms 传 ms，set_quality_slot 传 slot，set_rate 传 rate。close_media、play_pause、toggle_fullscreen、poll_telemetry 无附加参数。等待示例 `{"action":"wait_until","field":"mediaVisible","equals":true,"timeoutMs":10000}`。
- `vela_mock_nas` 仅监听 `127.0.0.1:0` 动态空闲端口，提供离线 WebDAV（`/webdav`）、Emby（`/emby`）、Jellyfin（`/jellyfin`）测试靶场及热切换故障注入。常用 action：`start`（可选 `mediaRoot` 映射本地目录或 `sampleVideoPath` 指定样片，同步供 Emby/Jellyfin 真实样片流式播放与 `MediaSources[0].Size` 匹配）、`stop`、`status`、`reset_state`（清空 Scrobble 与播放进度）、`set_fault`（支持 `fault`: `none|auth_401|http_500|missing_404|redirect_302|slow_bytes|timeout|drop_connection`，`scope`: `all|webdav|emby|jellyfin`，`delayMs`: `0..30000`）。测试凭据固定为 `vela` / `test-pass`。

### 架构守卫

主壳冻结检查需要 Node 22 及项目兼容的 Dart SDK（当前为 3.14.x）。首次使用、切换工作树或更新 Core 锁文件后，在**工具所在工作树**的 `packages/vela_core` 运行 `dart pub get --enforce-lockfile`。本机缓存齐全时可完全离线准备。

```sh
(cd packages/vela_core && dart pub get --offline --enforce-lockfile)
node tool/vela_qa_mcp/arch_guard.mjs
```

- Core 的开发依赖 `test` 间接提供锁定的 Analyzer 14.3.0。升级后需重跑 `node --test tool/vela_qa_mcp/arch_guard.test.mjs` 验证公共 AST API 和保护范围。
- 脚本从自身目录定位 Dart 入口和 Core 的 `.dart_tool/package_config.json`。`repoRoot` 仅指定被检源码、预算和 Git 仓库。桌面包配置无法替代 Core 配置。
- 检查全程离线，不自动运行 pub get。若 `frozenPathLock` 报解析器不可用，检查 Core 配置、Analyzer 缓存以及 `DART_SDK`、`FLUTTER_ROOT` 或 PATH 中的原生 SDK。缺失、启动失败、超时和协议错误均使检查失败。
- 无主壳检查时不会启动 Dart。同步调用首次按需启动解析进程，后续复用。启动、解析和关闭分别限时 30、5 和 2 秒。CLI 主动关闭，父进程退出后解析器也会随标准输入关闭而退出。
- 守卫按原始文本和 token 比较成员归属、闭包、调用参数、局部写入、可达性和返回消费路径。检查仅覆盖局部语义，不执行类型解析或跨函数等价性证明。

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
