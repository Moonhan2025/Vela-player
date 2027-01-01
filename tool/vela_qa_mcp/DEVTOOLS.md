# Vela DevTools 原 P0 离线子命令

实战入口及能力边界见 [FIELD_GUIDE.md](FIELD_GUIDE.md)。以下仅说明原 P0 子命令。

从仓库根进入 `tool/vela_qa_mcp`。建议使用已验证的 Node 22.23.5、PowerShell 7，沿用已有的 MCP SDK。新检出且未安装依赖时运行 `npm ci --ignore-scripts`。SQLite 相关命令需要可直接导入 `node:sqlite` 的 Node 版本，实验性警告走 stderr。这组命令不修改 MCP 注册表，不启动播放器，不读取用户配置。

## 快速复现

在工具目录执行以下命令。将 `runs/qa-demo` 换成未使用的目录名即可重复执行。生成器只新建目录，生成的数据库、图片和账本均为本地实验数据，请勿提交。

```sh
node dev.mjs doctor
node dev.mjs scenario nas.json
node dev.mjs scenario replay.json frames.json
node dev.mjs trace frames.json
node -e "require('node:fs').mkdirSync('runs',{recursive:true})"
node fixtures.mjs runs/qa-demo
node dev.mjs library runs/qa-demo/snapshot.db
node dev.mjs visual runs/qa-demo/base runs/qa-demo/same
node dev.mjs scenario nas.json --ledger runs/qa-demo/base.jsonl
node dev.mjs scenario nas.json --ledger runs/qa-demo/current.jsonl
node dev.mjs metrics runs/qa-demo/base.jsonl runs/qa-demo/current.jsonl
node --test
node arch_guard.mjs
```

单独运行 `node dev.mjs visual runs/qa-demo/base runs/qa-demo/changed` 应退出 1。两张图中仅 player.png 有一个 RGB 通道增加 1。可用 shell 重定向将单行 JSON 报告保存到新文件。每次运行 `dev.mjs` 仅向 stdout 输出一份 JSON。PASS 退出 0，FAIL 退出 1，REVIEW 退出 2。参数数量错误时返回用法。

## Doctor 与场景

- `doctor` 检查 Node、pwsh 和内存 SQLite JSON 查询，通过 SDK 启动当前目录的 `index.mjs` 子进程，执行 initialize、tools/list、vela_mock_nas status。校验原有 10 个工具名称、顺序、序列化清单长度小于 4500 及初始停止状态。此检查覆盖本地 stdio 服务，不验证外部客户端配置、QA Bridge 在线状态、Flutter 构建或硬件。
- `scenario nas.json` 在独立 MCP 子进程中启动回环 Mock NAS。按 steps 顺序切换 WebDAV 故障并执行带测试认证的 PROPFIND。fault 支持 none、auth_401、http_500、missing_404，expect 是整数 HTTP 状态。207 还要有 multistatus 响应。首次断言失败即停止，finally 请求 stop、确认 status 并关闭传输。HTTP 超时 3 秒，单个 MCP 请求超时 10 秒。只测试模拟服务和探针，不推断播放器重试能力。
- `scenario replay.json frames.json` 离线回放已记录状态。每步指定从 0 开始的 frame、受支持的 field 和严格相等的 equals。帧索引按非递减顺序排列。字段缺失、值不符、帧越界均失败。结果含实际值和步骤位置，不回显任意预期字符串。整个计划在断言、连接或 HTTP 前预检。失败给出 phase、从零开始的 failedIndex、steps 和 skipped，预检失败跳过全部步骤。启动和清理故障不属于具体步骤，索引为 null。服务异常时检查 stopped 和 cleanupCode。场景只支持示例中的键，无法执行 shell、打开媒体或发送 QA action。

## Trace 与隐私边界

`frames.json` 是合成样本。输入为非空数组，每项含严格递增的非负整数 atMs（采样者提供的相对毫秒）和 state（对应一次 vela_state 的 structuredContent）。单独的 trace 子命令不采集实时数据，accept 的 live.mjs 可采集隔离 QA 样本。只导出 `trace.mjs` 白名单内的有限数值、布尔和固定枚举，用点分路径表示。未知字段及空值被丢弃，已知字段类型不符、无有效字段或 Bridge 错误帧均失败。原始输入文件不作改写，仍需自行按敏感数据保管。

playback.status 为 error、quality.filterFailed、danmaku.sidecarError 或 library.failed 为真均报 FAIL。只在相邻样本 playback.generation 相同且两次都有计数时检查 mpv.frameDropCount 和 decoderFrameDropCount。任一正增量报 FAIL，计数回退、缺失代次或只有空闲样本时降级 REVIEW。同进程代次倒退或由可见转隐藏却保持代次会 FAIL。若拼接已知重启的两段采样，在后一段首个帧对象附加 `"restart":true`，时间仍严格递增，重置比较并标记 REVIEW。位置回退可以是暂停后定位或循环，不单独报错。coverage 给出各规则实际检查次数，未命中异常且 playback.status 不足两次时为 REVIEW。PASS 只覆盖观察到的字段和时刻。没有逐帧时序、GPU 负载、网络请求链、真实亮度或异常根因证据。

## Dev Metrics

除 metrics 本身外，本页五个原 P0 命令自动返回 metrics。显式传入 `--ledger 文件.jsonl` 才追加一行。追加按账本旁的 .lock 互斥，等待上限 5 秒。异常退出遗留锁时保留原件，另开新账本。比较前先等写入结束。已有内容会先验证。记录版本、完成时间、命令、工作量摘要、状态、耗时和分类计数，不存放路径、原始输入、截图名或场景正文。写账本失败时总状态为 FAIL，result 保留本次工具结果。

- ms 以进程内单调时钟计时，从参数解析后到命令返回，包括动态加载、读入、请求和清理，不含 Node 自身启动、写账本和打印报告。
- calls 为 counts 各项之和。按命令分别统计 MCP 初始化、列举和工具请求、HTTP 探针、回放帧与断言、审计标量查询或 pixelDiff 调用。这些计数不代表模型调用次数、token、人工耗时或费用。
- 按命令和 SHA-256 摘要分组。场景与 Trace 纳入去 BOM 的 JSON 文本，空白变化也会分组。可用 `--label ID` 区分条件。library 和 visual 写账本时必须指定标签，例如 `--label fixture-v1`。这两项 v2 记录还包含 input 摘要，前后核对数据库字节或按两侧、文件名及内容排序的 PNG 清单。摘要计算在 ms 内。v1 仅标签记录保留供阅读，不能自动比较这两项。
- 对比时保持设备、输入、标签与环境一致，分别重复记录基线和候选。各侧仅用 PASS 样本描述中位数。只在同组两侧全 PASS 且输入已绑定时计算 delta，取候选减基线。缺可比样本时返回 null。候选有失败则 FAIL，缺组、基线失败或有 REVIEW 则 REVIEW。无性能阈值，PASS 不表示加速。快速复现中两次相同场景仅演示流程。

## Library Audit 与 Visual Regression

`library` 仅用于可信、静止、已独立导出的 SQLite 副本。禁止指向活动库或仅复制仍在写入的 WAL 主文件。拒绝原库文件名 vela.db、最终路径为链接、多硬链接和相邻 -wal、-shm、-journal。用只读、immutable、query_only 打开，不迁移、不修复。无法凭路径证明副本来源或发现导出前已遗漏的事务。

依据 `apps/vela_desktop/lib/src/storage/vela_sqlite_schema.dart` 中版本 1 至 3 的应用 DDL 对照预期表的 STRICT、列顺序与类型、NOT NULL、默认值和主键，以及每个版本全部必要表的外键。按复合键分组核对父表、顺序、逐列映射、更新和删除动作。identity_overrides.sequence 必须具有非部分的单列唯一约束或等价唯一索引。应用 v2 和 v3 均要求 source_item_facts 的复合级联外键。历史迁移测试的简化 v2 夹具缺这条外键，仍可读取统计，最高 REVIEW 并禁止送入基准。完整 v2 正常检查。辅助性能索引、CHECK、额外表及写入语义未作保证。夹具采用该文件的实际 v3 DDL。仅返回汇总。quick_check、外键、孤立剧集与端点关联、非字符串映射的 external_ids、localFile 端点缺少 file:/ 前缀属于错误。缺封面、重复的非空 Bangumi ID 组、未绑定来源、找不到剧集的绑定、缺直接来源和空库交人工复核。多来源指向同一集可能合法，历史记录可以保留已移除端点。各检查可重叠，不要直接相加当作损坏记录数。

`visual` 取两个目录顶层 PNG 文件名的并集，按完整名称区分大小写，按名称排序逐对调用 `checks.mjs` 的 pixelDiff。目录和文件末级链接不跟随。空集、缺图、解码失败、尺寸不同或任一 RGB 差异均 FAIL，单张失败继续处理其余文件。要求解压后长度精确匹配。每边最多 32768、总像素不超过 33554432，编码文件上限 160 MiB。沿用全图 8 位 RGB 规则，忽略 Alpha，无自动对齐或容差。报告包含文件名，请使用不含身份信息的名称。工具不截屏，不更新基准图，不做 HDR 或肉眼验收。

## 复用与验证

`scenario.mjs` 复用 qa.test.mjs 的 SDK 连接方式与现有 mock_nas.mjs 服务。`audit.mjs` 复用 pixelDiff，数据库检查采用 Node 内置 SQLite，与桌面端 pubspec 中的 Dart sqlite3 隔离。`trace.mjs` 只取 vela_test_bridge.dart 现有字段。`metrics.mjs` 负责账本与分组对照。`dev.mjs` 只做 CLI 分发、计时和输出。`fixtures.mjs` 复用原 PNG 测试生成函数，`dev.test.mjs` 通过独立 Node 进程验证实际 CLI、退出码及失败清理。未增加依赖或更改发布载荷。

仅复跑原用例可执行 `node --test qa.test.mjs`，仅验证 CLI 可执行 `node --test dev.test.mjs`。无 Release 的工作树里，原用例可能打印 default audit FAIL hits 1，对应默认产物缺失；源码架构检查另看 arch_guard.mjs 的结果。
