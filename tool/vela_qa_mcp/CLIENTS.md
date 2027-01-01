# Vela QA 客户端与网络实测指南

工作目录为仓库的 `tool/vela_qa_mcp`。本页仅适用于本机可信的测试工作树。工具权限包含启动子进程、读取本地文件和保存截图。无需将凭据、媒体路径或 Bridge token 写入客户端配置。

## 开工顺序

1. 运行 `node dev.mjs doctor`。它检查本地依赖和原始 stdio 通路。若缺少 SDK，只在独立工具目录按 README 使用锁文件安装。CLI 有独立入口，不要求注册用户级 MCP。
2. 运行 `node clients.mjs`。它只读检查候选配置中是否出现标准 `vela_qa` 标识，使用空 PATH 与正常 PATH 分别创建自有 MCP 服务，验证工具清单、带中文和空格的工作目录与相对日志路径、参数异常、不可用 Bridge、缺失日志，并中断首个自有服务，检查回环端口释放和再次启动。启动命令使用当前 Node 绝对路径。空 PATH 结果只覆盖纯 Node 子集，不能据此认定 pwsh、Flutter、Dart 可在该环境使用。
3. 同一命令会尝试在临时目录用新建的独立 CODEX_HOME 运行本机 `codex app-server`。它通过临时只读线程执行 `mcpServerStatus/list` 和 `mcpServer/tool/call`，检查 10 个工具名及 `vela_mock_nas status` 的实际返回，然后退订、关闭、清理。无模型回合，无用户登录配置。仅在允许启动本地 CLI 时运行。若只需 SDK 和回环测试，运行 `node --test network.test.mjs`，该测试不启动任何 AI 客户端。
4. 运行 `node network.mjs` 获取完整 R06 JSON。推荐在单独创建的运行目录重定向 stdout，或使用统一证据入口。查看 status、stopped 和 checks 中非 PASS 的项目即可。不要把服务端返回的模拟凭据写入共享报告。

命令 `node clients.mjs` 的 REVIEW 对应退出 2，表示仍有客户端未验。FAIL 对应退出 1。客户端原生探测仅支持本机 Codex app-server 的相应 RPC，未来版本可能改变。Antigravity 和 Qoder 的原生验证需要客户端提供可隔离的入口。此工具不会启动桌面应用、改变现有会话、写全局配置或冒充其他客户端。

## 四类证据

| 检查 | 判定依据 | 证据边界 |
|---|---|---|
| 服务协议 | SDK 初始化、工具清单、真实工具调用及服务重启 | PASS，含空 PATH 和中文路径 |
| 用户配置 | 用户主目录下候选配置文件标准名称匹配 | 不含项目级覆盖，必须从目标目录启动新客户端核验 |
| 客户端加载 | 原生注册表返回 10 个工具名 | 历史隔离 Codex CLI PASS，桌面会话需单验 |
| 客户端实际调用 | 原生调用 `vela_mock_nas` 返回 running 为 false | 隔离 Codex PASS，另外两端 NOT_RUN |

Antigravity 与 Qoder 需独立验证加载和调用。路径检测反映探测进程，不推测已打开客户端的 PATH。在 SDK 里切换客户端名称或使用相同 JSON 格式都不能证明原生客户端已接入。

候选文件为用户主目录下的 `.codex/config.toml`、`.gemini/config/mcp_config.json`、`.qoder/settings.json` 与 `.qoder-cn/settings.json`。Codex 仅检查标准 TOML 节标识，JSON 检查顶层 mcpServers 的标准键。命中条目仍需确认是否启用、是否指向正确工作树及客户端能否加载。探测器不会执行已有配置里的命令。

## 生成本机片段

在工具目录用 PowerShell 7 执行以下只读命令，输出可供本人使用的片段。路径仅供本地使用，禁止将实际输出提交仓库。若客户端启动环境缺少 pwsh，请先用 `Get-Command pwsh` 检查，确保启动环境的 PATH 覆盖 PowerShell 7。

```powershell
$node = (Get-Command node -CommandType Application | Select-Object -First 1).Source.Replace('\','/')
$entry = (Resolve-Path -LiteralPath index.mjs).Path.Replace('\','/')
$server = @{ command = $node; args = @($entry) }
# Codex TOML
'[mcp_servers.vela_qa]'
'command = ' + ($node | ConvertTo-Json -Compress)
'args = ' + (ConvertTo-Json -InputObject @($entry) -Compress)
# Antigravity / Qoder JSON
@{mcpServers = @{vela_qa = $server}} | ConvertTo-Json -Depth 5
```

上述 JSON 采用仓库 README 的格式。本轮未在 Antigravity 或 Qoder 桌面导入。经用户授权后可在各客户端 MCP 编辑器合并单个服务，保留已有条目。验证时先确认服务目录与本地 Node 路径，查看工具列表，随后实际调用 `vela_mock_nas`，参数为 `{"action":"status"}`，检查新服务 `running=false`。不要在现有会话执行 stop。若调用失败，分别记录清单是否加载、工具错误码和客户端版本，避免粘贴带配置的完整返回体。

## 网络矩阵与限制

`network.mjs` 通过现有 `scenario.mjs` 的 withServer 和 `index.mjs` 调用 `vela_mock_nas`，复用 `mock_nas.mjs` 的回环端口、认证、故障与清理。Node 内置 HTTP 仅负责观察故障，不引入桌面端 Dart http 或其他运行依赖。`clients.mjs` 复用同一连接及端口探针，`clients-codex.mjs` 仅适配 Codex 原生 RPC。

- WebDAV 使用带合成认证的 PROPFIND，恢复要求 207 与 DAV 目录响应。Emby 与 Jellyfin 使用 System/Info/Public，恢复要求 200 和协议对应的模拟服务身份。
- 每种协议分别注入 401、500、404、302、慢速字节、超时与断开。逐一验证另两种协议保持健康，清除故障后复查目标。302 先检查同一回环 origin 与预期路径，再跟随一次。慢速检查要求预设载荷、首包和总耗时下界以及多个响应片段。超时由探针在 180 ms 主动取消，服务端延迟设为 3 秒。断开要求已建立新连接并观察 ECONNRESET。停止后独立检查端口拒绝连接。
- 网络结果只证明模拟服务端与 HTTP 探针。未检查播放器重试、真实 NAS、第三方登录、实际媒体渲染。若耗时检查失败，先保留报告，再排除主机调度拥塞并复测，不可单纯放宽阈值。遇到 `network_matrix_interrupted` 先看最后成功的检查及 doctor，随后重跑。遇到 `bridge_unavailable`，只在独立 QA 构建就绪后验证，普通 Release 不暴露此接口。
