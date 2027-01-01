# v0.10.7 Wave 2C · Before / After

基线 405c18d，优化版为本文件所在提交。按 [Before](BENCHMARK_BEFORE.md) 中 Git Bash 命令执行 [bench.cjs](bench.cjs)。同一组输入，After 增加了移动结束后的观测启停断言。实测环境 Windows x64、Dart 3.14.0、Flutter widget test。

| 指标 | Before | After |
| --- | ---: | ---: |
| 手势开始至预览卡首次显示新 RawImage，测试时钟 | 330 ms | 60 ms |
| 同一首帧，含测试调度的墙钟 | 324 ms | 78 ms |
| 300 ms 移动窗口内不同图像数 / 解码完成数 | 0/9 | 8/9 (88.9%) |
| 移动窗口墙钟（含测试调度） | 289 ms | 321 ms |
| 空态 / 暂停态每秒 _onTick 回调 | 0 / 160 | 0 / 0 |
| 空态 / 暂停态每秒遥测属性读取请求 | 26 / 26 | 0 / 0 |
| cinema_curtain_transition.dart 非空非注释 SLOC | 816 | 816 |

```text
SLOC 816
status=PlaybackStatus.idle ticks=0 reads=0
status=PlaybackStatus.paused ticks=0 reads=0
paint t=60ms wall=78ms
paint t=90ms wall=113ms
paint t=120ms wall=144ms
paint t=150ms wall=174ms
paint t=180ms wall=202ms
paint t=220ms wall=243ms
paint t=250ms wall=271ms
paint t=280ms wall=301ms
moving paints=8 decoded=9 wall=321ms
settled paint t=310ms wall=331ms
settled paint t=340ms wall=354ms
settled paint t=520ms wall=484ms
playing / observed / paused / resumed / closed reads=0 / 39 / 39 / 52 / 52
00:01 +1: All tests passed!
```

测量边界

- 同一 30 次指针输入，默认 168×94 RGBA，固定模拟解码 32 ms，真实排队、ui.Image 转换、Flutter widget 树。移动期终点与异步图像转换有交叠，310 ms 的图不计入移动期。停手 180 ms 后才请求精确帧，最后一次新图观测在 520 ms。墙钟只记录这次运行，包含额外的图像处理与测试开销。
- 每个状态 pump 160 帧，每帧 6250 µs。独立后端副本将 _readProp 替换为计数桩，统计生产 pollTelemetry 的读取请求。额外测试在播放中无面板 1 秒、打开即采一次并持续 1 秒、暂停 1 秒、恢复 0.5 秒、关闭 1 秒后检查累计计数。13 个基础字段每轮并发请求。
- 结果不代表物理显示器刷新、真实文件 seek 延迟、GPU 占用或整体功耗。未运行真实 HDR 视频或测光，未测量 PGS 亮度。Windows 只读查询字段为 advancedColorEnabled，查询失败或克隆屏状态冲突返回未知。
