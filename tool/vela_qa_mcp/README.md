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
- `vela_state` 在 QA 进程就绪后查询。未启用桥或还在启动时返回 bridge_unavailable。
- `vela_action` 使用 action 和对应字段。open_media 传本地绝对 path，seek_ms 传 ms，set_quality_slot 传 slot，set_rate 传 rate。close_media、play_pause、toggle_fullscreen、poll_telemetry 无附加参数。等待示例 `{"action":"wait_until","field":"mediaVisible","equals":true,"timeoutMs":10000}`。
