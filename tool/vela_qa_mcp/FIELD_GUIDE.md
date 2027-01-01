# Vela DevTools 日常使用指南

在 v1.0.1 开发检出的 `tool/vela_qa_mcp` 中执行。离线命令无需注册 MCP。只运行可信输入。查看 [安装与服务](README.md)、[P0 参数](DEVTOOLS.md)、[客户端](CLIENTS.md)、[媒体和来源](LAB.md)、[实验方法](BENCH.md)。

v0.5.0 适用于开发辅助。历史两次现场 accept 总判均为 FAIL，保留弹幕侧车错误及掉帧失败记录。新版 B02 只验证了离线证据绑定，没有真机效率结论。B01 同名清单覆盖和权限诊断待改进。不要据此批准播放器发布。

**启动前先核验独立 QA。** 省略 `exePath` 时默认 runner 可能是普通播放器。禁止用默认路径试启动，禁止指向用户版。仅在获准使用桌面、GPU 且没有其他 Vela 实例时，核对 `runs/eval/build.json`、EXE 和 AOT 摘要，将 `<repo>` 换成构建所在检出的绝对路径，再向 `vela_session` 传入

```json
{"action":"start","exePath":"<repo>/tool/vela_qa_mcp/runs/q/apps/vela_desktop/build/windows/x64/runner/Release/vela_desktop.exe","isolated":true,"bridge":true}
```

启动后通过 `vela_state` 确认 Bridge 响应。结束时在同一服务调用 `vela_session` 的 `stop`，核实所属进程退出。缺少构建或收据时停止操作。

**禁止在正式用户环境运行 `vela_bench_cold_start`。** 它默认可能启动普通 Release，不隔离用户配置。即使指定 QA 路径，也只可在独立测试账户或一次性虚拟机内运行。

## 开工

Node 22.23.5 + PowerShell 7 已验证。新检出缺依赖才用 `npm ci --ignore-scripts`。若两个媒体程序不在 PATH 中，把 VELA_FFMPEG、VELA_FFPROBE 设为已安装程序绝对路径，只改本进程。使用普通终端即可。以下命令互相独立，Lab 下游使用生成出的目录。

```powershell
node dev.mjs env --brief
node dev.mjs clients --brief
node dev.mjs network --brief
node dev.mjs scenario nas.json --brief
node dev.mjs scenario replay.json frames.json --brief
node dev.mjs trace frames.json --brief
$lab = 'runs/lab-' + [Guid]::NewGuid().ToString('N')
New-Item -ItemType Directory -Path runs -Force | Out-Null
node dev.mjs lab fixtures $lab --brief
node dev.mjs library "$lab/large.db" --brief
node dev.mjs lab source $lab --brief
node --test
node arch_guard.mjs
```

`env` 显示 Git、环境路径、构建收据和原 Doctor 协议自检。PATH 命中只说明可发现，FFmpeg 能力以 Lab 解码为准。`clients` 额外启动隔离 Codex CLI 探针和只读配置标识调查。无需原生客户端时选 doctor。`--brief` 返回状态、耗时、计数和相对目录。原 P0 的 JSONL 对照用 `--ledger`，metrics 自己直接返回汇总。dev.mjs 退出码 0 为 PASS，1 为 FAIL，2 为 REVIEW、BLOCKED 或 NOT_RUN，应以 JSON 为准。用 `Get-Content "$run/report/report.md"` 先看明细，必要时再读单项 JSON。accept 的 summary 是最后归档检查前的中间报告。已有 runs 一律不提交，保留失败原件。默认简报不传图像、原始路径、日志和 token，原始 PNG、diff.json 文件名、mpv 日志、客户端配置和 QA profile 仍应视为本机私密数据。

## 能力与复用矩阵

CLI 列省略 `node dev.mjs`。组合表示通过所列命令使用该能力的子集。MCP 原名由 `node index.mjs` 提供，参数见 README。B/W/G 分别代表 Bridge、可见窗口、播放 GPU，0 不要求，1 要求，* 取决于场景。离线列描述断言，现场列为历史样本，需在当前构建重验。所有流程均在工具侧调用，未接入正式应用或强制 CI。

|能力|源码|CLI|MCP|B/W/G|离线覆盖|现场证据、接线与限制|
|---|---|---|---|---|---|---|
|Doctor|scenario.mjs、accept.mjs|doctor、env|调用原服务|000|握手、缺依赖、计数|SDK、Codex 临时配置，不能证明所有桌面客户端|
|Scenario|scenario.mjs、accept.mjs、live.mjs|scenario、accept、recheck|组合|***|NAS、失败清理、帧回放|实机走 accept 的固定流程，任意脚本不执行|
|Library Audit|audit.mjs、snapshot.mjs|library、crosscheck|无|000|v3 DDL、WAL、错误库|退役千集副本，语义需复核|
|Playback Trace|trace.mjs、live.mjs|trace、accept|复用 state/action|000 或 111|稀疏/错误/跨代|59 帧样本，不能排除间隙回写|
|Visual Regression|audit.mjs、difference.mjs|visual、diff|复用 pixelDiff 函数|000|缺图、损坏、尺寸、单通道|同机静帧与动态变化，采集需 GUI|
|Dev Metrics|metrics.mjs、evidence.mjs、bench*.mjs|metrics、node bench.mjs|无|000 或 111|同工作量分组、失败账本|五轮实测，B02 需真机，Token 未计|
|vela_session|session.mjs、watch.ps1|组合 accept|有|*1*|状态、缺实例|QA 启停和路径，监护仅覆盖指定 QA|
|vela_capture|session.mjs、window.ps1|组合 accept|有|010|InspectPath、统计|遮挡和越屏拒绝，需前台|
|vela_mpv_log|checks.mjs|组合 accept|有|000|严重级别、CUDA、滤镜|实机日志同一解析器，无模型成效结论|
|vela_bench_cold_start|index.mjs、应用 scripts/bench_cold_start.ps1|原 ps1|有|01*|缺样本解析|本轮 NOT_RUN，不能从 B02 推算 P95|
|vela_sentinels|checks.mjs|组合 accept|有|000|篡改、丢失、防覆盖|独立文件六项，未读取生产库|
|vela_package_audit|index.mjs、checks.mjs|无单独 CLI|有|000|命中项、链接与守卫|未制作或审计正式包|
|vela_state|session.mjs proxy|组合 accept|有|11*|不可用与清单|真机状态采样，非内部事件流|
|vela_action|session.mjs proxy|组合 accept|有|11*|入参和不可用|开关媒体、暂停、定位、全屏、遥测|
|vela_mock_nas|mock_nas.mjs|network、scenario|有|000|Range、鉴权、竞态、复位|三协议本机 HTTP，播放器远端未验|
|vela_pixel_diff|checks.mjs|组合 visual、diff|有|000|PNG、ROI 和边界|截图 RGB，无法测 HDR 实际亮度|
|arch_guard|arch_guard.mjs|node arch_guard.mjs|package_audit 开关|000|越界夹具和注释|本工作树 PASS，不能取代编译|
|Fixture Lab|lab_fixtures.mjs、fixtures.mjs|lab fixtures DIR|无|000|空库、异常和大库|本机 CPU 生成媒体，跨编码器不保证字节一致|
|Source Lab|lab_source.mjs、lab.mjs|lab source DIR|复用 NAS 内部生命周期|000|来源响应和故障|FFmpeg 读 HTTP/HLS/DASH，未接正式业务|

复用审计依据如下。原 `index.mjs` 保留 10 名称和既有参数，新增可选 scanOnly。包审计默认核对来源，旧扫描用法需显式设置该参数。桌面 pubspec 的 http、sqlite3、flutter_test 用于 Dart，独立 Node 侧沿用 MCP SDK、node:sqlite、node:http 及现有系统程序。无新增包。network.mjs 只负责观察真实 HTTP，clients*.mjs 补原生 RPC，lab_source.mjs 给同一个 NAS 注入仅本机夹具路由，未新增远程协议。既有 PNG、mpv、哨兵、桥、PowerShell 和建库逻辑均由上表复用。仅两处有意保留独立验证实现，即 snapshot 的集合统计与基准 A 的直接脚本。evidence 负责一次运行归档，metrics 保留跨次账本。place.ps1 只移动所属窗口。日常无需临时脚本，gallery 需人工切页，GPU 模型准备和旧 M4 汇总比对仍需本机人工步骤。

## 真机与失败恢复

独立 QA 已存在时不要重建。新工作树只有开发依赖且离线 Flutter 缓存齐全时，可执行 `pwsh -NoProfile -File ./build_qa.ps1 -RuntimeRoot $runtime`，其中 runtime 为含可信 libmpv-2.dll 的只读目录。脚本只把独立树应用及 core 的受跟踪文件复制到 runs/q，然后离线获取锁定依赖、项目 Junction、带 VELA_TEST_BRIDGE=true 的 Windows Release 构建和运行库注入，拒绝覆盖。禁止分发，禁止直接调用会停止其他实例的通用构建脚本。版本与散列见 runs/eval/build.json。

仅在桌面、GPU、Vela 空闲时串行操作。若已有实例，停止本项，保留其他进程和配置。不要让客户端自行重试。专用入口核验真实路径、EXE/AOT、Bridge 和 PID。历史采集使用 2560×1480 物理窗口，需要足够工作区。HUD、通知、切窗、越屏均可能导致捕获失败。重新选空闲桌面，禁用遮挡判断会使证据失效。

```powershell
node dev.mjs accept $lab
node dev.mjs accept $lab $clone
node dev.mjs recheck runs/eval/live3 $lab $clone
node recovery.mjs
```

第二条需自行提供已退役的独立 QA 数据库副本，缺少时用第一条。回放命令示例需要本地录制原件。recheck 可读 runs/eval、runs/rework 和 runs/accept-<UUID>/live 下的录制，绝不重启 QA。旧版无现场清单的 R02 和 R03 最高 REVIEW，当前 Bridge 不升级为已确认。新录制核对 capture.json、EXE、AOT、三段媒体、截图色带、日志、帧及动作次序。仅对本套 testsrc2 夹具有效。recovery 在独立测试内专门注入所属进程和服务意外退出，不能对用户进程使用。watch.ps1 核对父子关系及 QA 路径后持有进程句柄。可用 `node gallery.mjs runs/eval/ui-new` 对 runs/lab-media/one.mp4 做交互采集，等待 Ready 后只在所属窗口切到目标页，再用终端传入 library、drawer、settings、player 或 quit，采集瞬间须保持 QA 前台。检查 views.json 和实际画面，名称本身不证明页面正确。`node dev.mjs diff runs/eval/ui-new/baseline runs/eval/ui-new/candidate runs/eval/ui-new/diff --brief` 输出红色差异图及分区计数。动态区不被自动忽略。

`node dev.mjs crosscheck $clone --brief` 只接受已知来源且已停止使用的 QA 副本。源文件与 WAL 校验前后哈希，私有副本重建索引，用 SQLite 恢复边界与物理帧比对。仅在该副本 checkpoint，backup 后只读审计。非空 WAL 无可信配对，最高 REVIEW，不能进入自动基准。路径和哈希都不能证明它从未遗漏 WAL，严禁指向用户库或活跃目录。仅有独立封存文件时选择 library。SQL 与 JS 交叉比较作品、剧集、来源、重复组、孤儿、未解析、缺直接来源和外键。无 Bangumi 绑定会转 REVIEW。多季语义、同名作品、真实文件存在性需额外证据。
