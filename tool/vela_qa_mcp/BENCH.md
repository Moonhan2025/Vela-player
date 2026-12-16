# 冷进程 A/B 流程基准

在工具目录用 Node 22.23.5、PowerShell 7、现有 SDK 依赖及含原始提交 7d43dec 的 Git 检出执行。开发测试用 `node --test bench.test.mjs`。命令不会更改 Git 索引或业务文件。

```sh
node bench.mjs --tasks B01,B03,B04,B05,B06,B07
node bench.mjs --tasks B03 --rounds 5
# Only with a prior local run containing three successful B02 pairs
node bench.mjs --tasks B06 --screens bench-<local-run-id>
```

默认 5 轮，支持 3 轮或 1 轮冒烟。每项相邻轮次轮换 AB、BA 顺序。省略任务列表时包含 B02，未显式提供 QA 许可参数会为 B02 记录 BLOCKED，其余任务照常进行。只有独立 QA 构建、构建收据及合成视频均就绪且使用者允许短时占用前台桌面时，才执行以下全量命令。此例读取已知的离线 Bridge 记录。去掉 `--frames` 使用纯合成序列。

```powershell
$qa = Get-Content -Raw runs/eval/build.json | ConvertFrom-Json
node bench.mjs --frames runs/eval/live1/frames.json --media runs/lab-media/one.mp4 --exe-sha $qa.target.sha256 --aot-sha $qa.target.aot
```

B02 只接受工具目录 runs/q 中指定的 Bridge 构建及 runs/lab-media/one.mp4，要求 EXE、AOT 与构建收据一致。播放器已占用或前一次试验启动、进度、前台、无遮挡截图、停止验证失败会阻断后续 B02，避免失控重试。不要用普通 Release、活跃实例或私人素材替换输入。仅在同机串行执行，勿在运行期间移动窗口、切换前台、修改源码或输入。

## 配对与复用依据

`bench.mjs` 在 runs/bench-时间戳 下准备两组相同输入，以只读 git show 取得原提交的 index、checks、mock_nas、session、window、arch_guard。每个样本新启相同的 bench_worker 进程。A 是可复查的直接脚本 `bench_a.mjs`，B 直接调用当前工具的模块 API。两组均避免额外 CLI 解析和轮次间复用 Node 模块缓存。OS 文件、驱动与运行库缓存共享，不测试首次安装。Flutter 端 pubspec 中的 sqlite3 不跨语言加载。两组都使用 Node 内置 SQLite，不新增依赖。

`metrics.mjs` 的 JSONL 对照功能面向单条 CLI，缺少原提交提取、交替执行和逐轮 CSV。`bench_score.mjs` 独立执行双方共用的断言，避免任一组自行宣布通过。原有冷启动工具以播放器性能为目标，不用于代替本试验。

| 任务 | A 的直接流程 | B 的复用入口 | 同一验收目标 |
|---|---|---|---|
| B01 | pwsh、SQLite、原 SDK stdio | scenario.doctor | 依赖、握手、清单及工具实调。限定原 P0 范围 |
| B02 | 原 SDK 的 session、state、action、capture | live.smoke | 同一 QA，独立配置、初始化、打开、同代播放推进至少 300 ms、gpu-next、非黑截图、退出。共同评分还要求 testsrc2 六色带特征与当次采集绑定。历史无清单 B02 计时只作描述。两组共用仅作用于本轮 QA 的 place 窗口定位 |
| B03 | 独立 SQL 检查 | audit.library | 实际 v3 DDL 的千集正常库与异常小库。总数、完整性、关联、重复、未绑定等 28 个断言 |
| B04 | 原 Mock NAS 经 SDK 与 HTTP 直接探测 | scenario.scenario | WebDAV 实测 207、401、500、207，认证、多状态内容、关闭状态。仅比较服务器探针 |
| B05 | 直接解析受控帧 | trace.trace | 对同一预处理序列保留时间线，检测六类事件和跨代反例。仅尾部三帧为已知标签，输入前缀只比较双方一致性 |
| B06 | 原 checks.pixelDiff 直接循环 | audit.visual | 六对 RGB 图，320×180，三张不变、三张单像素单通道 ±1。不能推断真人桌面观感 |
| B07 | fs 逐项写 JSON 和 Markdown | evidence.archive | 合成五种状态、五件归档文件、明细与总状态 |

B02 两臂在截图返回后、停止之前计算 SHA-256。各自的 `B02-轮次-臂/capture.json` 独占写入，绑定 runId、轮次、臂、EXE、AOT、媒体、图片和完整 worker JSON。评分对照运行清单和证据位置，保存收据摘要至 checks 与账本 binding。汇总逐轮重新读取两臂并对照首评摘要，有缺件、错配或变化即取消可比性。不同采集允许得到相同字节。保留原 bench-时间戳 目录名和完整材料，不能为历史图补制收据。收据用于发现证据错配，不能防止有写权限者同时改动所有材料。

默认图像为合成图。可用 `--screens` 指定工具内已有的基准运行名，取该运行 B02 两组前三轮共六张 player.png 的 3×2 网格不同区域各 320×180 像素作为输入。manifest 中保存源图哈希与裁片位置。同一裁片先作为基线，再对其中三张注入可控差异，没有逐次比较不同播放帧，也不代表全屏吞吐量。将示例中的运行名整体换成本机已有目录名。历史截图、账本和媒体原件均不随源码提供。

### 退役库补测

仅对已知冻结的 QA 副本使用。先运行 `node dev.mjs crosscheck $clone --brief`，令 `$ref` 指向该次 runs 下的 result.json 或 accept 下的 R05.json。然后执行 `node bench.mjs --tasks B03 --retired $clone --expected $ref`。按 snapshot.mjs 校验来源集合和完整性，复核先前的聚合结果与封存 SHA。计时开始前把同一份封存库交给两组，仍保留异常小库。退出时销毁临时封存库。manifest 中 logical large.db 的哈希指向封存输入，目录下同名合成文件不参与此模式的计时。真实库的预期值复用先前审计，交叉检查只覆盖有独立算法的字段，不能据此推算缺陷召回率。任何未通过的后验 SHA 校验均使整次结果无效。

## 结果口径

- `manifest.json` 记录原提交、HEAD、脏状态、机器与源码指纹、输入 SHA-256 和真值。原始 QA 截图与配置仅留在本地。不要提交 runs 目录。
- 每个样本结束立即追加并刷盘 `ledger.csv`，evidence 指向样本 JSON，配套 .checks.json 含断言。B02 和 B07 另有同名前缀子目录。summary 列为被测任务自身输出，因此预置损坏样本的 FAIL 可对应基准断言 PASS。
- ms 是父进程启动 worker 前至 worker 完全退出的总耗时，包括读入输入、加载被测模块、运行和序列化证据。输入生成、Git 提取、环境预检、评分与账本写入在计时区外。initMs 是进程内 Node 时间原点至 worker 首行计时的时长，jobMs 包含动态模块初始化与业务操作。二者合计不含 OS 创建进程和退出等成本。
- calls 计一次工作进程调用，加 SDK 初始化、枚举、工具请求、HTTP 探针以及 B01 版本查询或 B02 定位命令。内部间接派生的进程不重复计数。steps 计实际请求、查询、帧处理、图片比较、归档文件等内部动作。两项不可合并，相同调用数也不代表相同开发心智成本。
- 两组均预写为脚本，运行不另造临时代码。tempScripts、tempLOC、manual、retry 为运行期实际发生数量。脚本预写成本未计入，无法据此声称减少了脚本编写、人工操作、模型调用或费用。Agent 回合和 Token 均为 N/A。
- tp、fp、fn 仅覆盖预设检查项或注入事件，不是独立用户故障样本。关联错误与外键错误可来自同一条数据。coverage 为通过断言数/总断言数。存在缺失证据、运行失败、样本不足、双方结果不一致或输入变化时不报告提效比例。
- `summary.json` 保留样本数、总和、极值、中位数及判定。除 B02 比较同样的播放、截图和关闭断言外，另核对两组报告内容一致性。B07 的文件由共同断言分别读取，报告时间戳允许不同。比例为 (A 中位数 − B 中位数) / A 中位数。负值反映本轮较慢，少量样本无法证明统计显著性。B02 还包含播放器等待与窗口定位，不将差值归因于播放器性能变化。不汇总跨任务百分比。

v0.5.0 更新了会话和冷启动的安全提示，工具清单字符数可能与原始提交不同。保留 B01 原有一致性判据，暂不用于速度结论。历史计时不能代表本版。
