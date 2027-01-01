# Fixture Lab 与 Source Lab

在 `tool/vela_qa_mcp` 下运行。工具使用 Node 的内置 SQLite 及本机已有的 FFmpeg、FFprobe，不安装依赖。生成时要求 FFmpeg 支持 lavfi、libx264、AAC、HLS、DASH。CPU 自检还使用 framemd5。仅使用当前可信工作树和自己生成的夹具。

## 最短复现

把下面两个环境变量设置为已安装的可执行文件绝对路径，作用域限当前终端。如果命令已在 PATH 中，可直接用 `(Get-Command ffmpeg).Source` 和 `(Get-Command ffprobe).Source`。独立 CLI 默认查 PATH，Node 测试中实际媒体生成与 HTTP 解码一项要求显式设置两个变量。

```powershell
$env:VELA_FFMPEG = (Get-Command ffmpeg).Source
$env:VELA_FFPROBE = (Get-Command ffprobe).Source
New-Item -ItemType Directory -Force runs | Out-Null
$dir = 'runs/lab-' + [Guid]::NewGuid().ToString('N')
node lab.mjs fixtures $dir
node lab.mjs source $dir
node dev.mjs library "$dir/large.db"
node --test lab.test.mjs
```

`fixtures` 要求目录不存在，生成失败时保留中间产物供诊断。重试需换新目录。单个 FFmpeg 或 FFprobe 子进程超时 45 秒。`ffmpeg_missing` 和 `ffprobe_missing` 需确认路径，`ffmpeg_failed` 需检查上述编解码能力。两条自检命令向 stdout 输出单行 JSON，PASS 退出 0，失败退出 1。可使用 `> runs/lab-check.json` 保存报告。不要把生成目录、数据库、视频或本机路径提交到 Git。

## 夹具及真值

`truth.json` 记录版本、每个生成文件的 SHA-256、媒体预期值和审计预期。数据库真值中的 errors 和 review 只列非零项。程序内 `metadata(dir)` 可单独生成数据库，不需要 FFmpeg。生成时用固定序列和单线程 H.264 编码；跨版本、平台和编码器不保证字节一致。

| 文件 | 输入类型 | 预期 |
| --- | --- | --- |
| empty.db | 空库 | REVIEW，emptyCatalog 为 1 |
| large.db | 常规元数据 | PASS，100 部 × 12 集，1200 条来源，1 个端点 |
| cases.db | 边界元数据 | FAIL，2 部、6 集、9 条来源。1 个孤立来源同时触发 1 个外键错误，另有 1 个未解析绑定和 1 组重复 Bangumi ID |
| one.mp4 | 可解码 H.264 与静音 AAC | 30 秒 360 帧，章节 0–15 和 15–30 秒 |
| two.mp4 与 three.mp4 | 同一合成图样的延迟版本 | 前置黑屏 2 秒和 4 秒，32 秒 384 帧、34 秒 408 帧 |
| vod.m3u8 与 vod.mpd | 仅视频的 HLS VOD 和静态 DASH | 各 15 个 2 秒片段，均应还原 one.mp4 的全部 360 帧 |

cases.db 含同一作品两季的第 1 集、SP、OVA、NCOP、NCED，两组发行版本分别使用 WEB 和 BD，含中文、日文、emoji 和超过 260 字符的逻辑文件名。数据库 locator 均为合成元数据，不创建对应磁盘文件，不能当作 Windows 实体长路径测试或可播放文件。`one.mp4` 等为真实可解码测试输入，非占位文件。可将其绝对路径作为已有 `vela_mock_nas` 的 sampleVideoPath，或在隔离 QA 实例里用于 `vela_action open_media`。后两个版本的前 2 或 4 秒按设计全黑，检查运动画面应选择 5 秒之后。

## 来源探针

`node lab.mjs source DIR` 启动并自动回收独立的本地回环服务。先核对媒体哈希，再请求搜索、详情、剧集与 5 条线路。验证 Range、异常及恢复后，FFmpeg 实际逐一解码，核对帧数、变化帧和有序逐帧 MD5 列表的 SHA-256。两种分片格式必须与原 MP4 视频帧匹配。输入只接受本工具生成的固定命名与清单结构。哈希用于发现意外改动，不能鉴别第三方来源。此探针不验证 Vela 在线业务、用户登录、字幕、音频同步、DRM 或真实网络表现。

交互检查运行 `node lab.mjs serve DIR`，从第一行 JSON 取得动态 url。监听限定 127.0.0.1，按 Ctrl+C 停止。下面均为相对路径，支持 GET 和 HEAD，协议限内部实验使用。

| 路径 | 响应 |
| --- | --- |
| /search?q=pattern | 测试作品；改成 q=missing 返回空列表 |
| /show/lab | 单一作品详情 |
| /show/lab/episodes | 第 1 集和各线路路径及 offsetMs；附 ?fault=wrong 返回错误的第 99 集 |
| /media/one.mp4 | 直接媒体，支持 Range。另有 two.mp4、three.mp4、vod.m3u8 和 vod.mpd |
| /stats | 总请求数、Range 请求数、按状态码和故障分类的计数、中止数。无请求正文、凭据和查询值 |

查询参数按单次请求注入故障。down 返回 503，expired 返回 410，timeout 延迟 1500 毫秒后返回 504（探针在 200 毫秒主动放弃）。媒体的 first 将首包延迟 160 毫秒。slow 和 cut 分别在发送一半后暂停 160 毫秒再继续或断开，仅适用于不带 Range 的 GET。去掉故障参数恢复正常请求。诊断时先确认 `checks` 中断言，再查看 `decoded` 和 `stats`。一次请求成功不代表完整解码。

## 复用与边界

复用 `fixtures.mjs` 的 Dart v3 DDL 导入、`audit.mjs` 的读库断言、`mock_nas.mjs` 的回环监听、动态端口、Range、故障计时和清理。桌面端 pubspec 已依赖 sqlite3 和 http，Node CLI 使用内置实现，未添加 npm 包。`lab_fixtures.mjs` 负责扩展数据和媒体，`lab_source.mjs` 负责内存路由及自检，`lab.mjs` 提供独立 CLI 和 runLab 接口，`lab.test.mjs` 覆盖 CLI 与隔离回归。Source 与 NAS 单进程互斥，不改动 MCP 工具表。同进程 NAS 停止时清空播放上报记录，同时启动请求按顺序处理，失败启动不保留目录映射。
