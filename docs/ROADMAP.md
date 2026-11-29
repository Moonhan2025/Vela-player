# Vela 演进总蓝图（Roadmap）

> **核心愿景**：以「作品（剧集）」为中心，打破片源、弹幕与画质引擎的绑定——打造「片源无关 × 弹幕永存 × 画质越级」的 `mpv` 内核多平台看番平台。

> **当前状态（2026-11-29）**：Stage 1 · M2（v0.5.1+2）已交付并发布 [m2-portable-r4](https://github.com/Moonhan2025/Vela-player/releases/tag/m2-portable-r4)，同学 r2 复测 A–F 全部通过，学校 Intel 机待复测；Stage 2 尚未开始。

---

## Stage 0：Vela v0.1 — 插件基石与工程化收口（已完成，历史）

**目标**：先服务好日常核心观影体验，让源码仓与实机运行沙箱彻底解耦，消除单机硬编码与更新覆盖隐患。

- **模块化仓库结构**：按职责拆分 `ui-bili-uosc`、`danmaku-engine`、`aji-bridge`、`mpv-bootstrap`、`profiles/` 与 `sidecars/`。
- **跨机可移植性与脱敏**：
  - `vela_bootstrap.lua` 运行期动态解析 `~~/cookies.txt` 与可选代理，消除盘符与代理硬编码；
  - `danmu_api` 脱离临时宿主绑定，改用便携 Node 启动器与 AGPL-3.0 隔离部署；
  - 默认零代理直连，`vela.local.conf` 承担本机覆盖层；
  - 保留 `profiles/base`、`win-rtx-tensorrt`、`win-gpu-directml`、`portable-glsl` 多硬件档位，并补入 `V3.1Sharp1` 对比槽。
- **单向安全同步**：通过 `scripts/sync-to-runtime.ps1` 支持 `Copy` / `Link`（NTFS Junction）双模式部署到实机目录。

---

## Stage 1：Vela v0.5 — Flutter 现代薄壳破局（当前阶段；M2 已交付）

**为什么跳出 ASS/uosc？** `uosc` 在视频字幕层（`libass`）绘制界面，天然缺少现代 GPU 动画引擎、真毛玻璃、原生中文输入法（IME）和引导式多页面体验。

- **技术路线**：**兼容性优先 + AI Coding 拉满交互上限**——采用 **Flutter + 可插拔 `libmpv` 内核**。
- **核心路线已验真（ADR-001）**：Plan A（media_kit 纹理共享 + ANGLE）与 AnimeJaNai TensorRT 的 CUDA 上下文冲突；改用 **Plan B：独立原生 Win32 宿主 + `vo=gpu-next` + `gpu-api=vulkan` + `wid`**，已完成 4K / RIFE 2x 实机验证。
- **现代交互体验**：
  - 有温度的启动主页与空态引导（拖拽本地片源、粘贴 URL、最近观看续播）；
  - 160fps 阻尼控件、真毛玻璃抽屉、原生 IME 弹幕发送栏；
  - 可视化超分/补帧切换面板与实时帧时间监控。

### M2 交付（2026-11）

- **Flutter 桌面外壳**：B 站式居中底栏、嵌入画面的透明顶栏、OSD、暂停水印、音量卡、弹幕/画质/倍速面板、原生画中画与小窗紧凑布局。
- **本地媒体**：同目录自然序连播、16MB 局部哈希媒体身份、观看历史续播、本地弹幕/字幕侧车。
- **弹幕**：多源聚合、去重、单源时间轴偏移、120Hz `queryWindow`、高能密度热力条、自发弹幕持久化；Flutter 叠层与经典 mpv 双渲染。
- **Plan B 视频**：真实客户区尺寸宿主、首帧尺寸校正、旧 Intel 驱动自动软解、Vulkan `gpu-next` 输出。
- **AnimeJaNai / RIFE**：`animejanai.conf` 槽位热切、Auto-Tuner 推荐、RifeSyncPolicy 音画同步策略。
- **分发与侧车**：AGPL `danmu_api` 独立进程、随包 Node（9321 仅回环、默认关 5321、单源 6s 超时/熔断）、免管理员 NSIS 安装器、Vulkan 预检、关窗回收侧车。

### 下一轮候选（M3）

- 学校/同学实机反馈：Plan B 首帧残留、老 Intel 驱动、Vulkan 初始化异常的证据收集与最小修复。
- 无 Vulkan 机器的明确启动错误与非 AJI 回退路径（第二套 libmpv 构建或 media_kit 纹理路径）。
- 客户端搜索多服务器并行 + 总 deadline；弹幕源可用性/罗马音与匹配体验。
- 打包与版本：可复现打包脚本、版本号策略、更新/升级流程；代码签名视分发需求而定。
- 功能候选：片尾自动下一集、播放列表/选集 UI、进度悬停预览、播放结束页。

---

## Stage 2：Vela v1.0+ — 平台化与全端生态起飞

1. **四合一可插拔片源层**：本地目录（16MB 哈希匹配）、私有云/NAS（WebDAV / SMB / Emby / Jellyfin）、正版直链（B站 / 巴哈等）与开放式社区规则源接口（本体严守合规，不内置版权灰区站点）。
2. **统一媒体身份与深层弹幕管线**：Bangumi / TMDB / 弹弹play 元数据枢纽；多源弹幕去重融合、单源时间轴偏移记忆、`user-danmaku` 跨端同步。
3. **自适应画质调优引擎（Auto-Tuner）**：
   - 基于原生 `video-flip` 帧耗时与 `dropped_frames` 实测（为 120Hz 弹幕预留安全余量），在库中筛选适合当前设备的旗舰（超分+补帧）/ 纯超分 / 纯补帧 / 节能四档配置，同时保留只读初始保底预设，支持交互换槽。
   - 配套个人审美偏好文档与 UI 热插拔模型切换。
4. **国内免代理分发体系**：模型与能力清单解耦（`model-catalog.json` + 强制 `SHA256` 校验），主推 ModelScope 魔搭 + `hf-mirror` 双活免代理直连 + 离线包导入兜底。
5. **跨端拓展**：基于同一套 Flutter 外壳与核心协议逐步覆盖 Windows、macOS、Linux 及移动端（Android / iOS，轻量化端无缝降级为 GLSL 管线）。
