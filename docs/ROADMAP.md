# Vela 演进总蓝图（Roadmap）

> **核心愿景**：以「作品（剧集）」为中心，打破片源、弹幕与画质引擎的绑定——打造「片源无关 × 弹幕永存 × 画质越级」的 `mpv` 内核多平台看番平台。

---

## Stage 0：Vela v0.1 — 插件基石与工程化收口（当前阶段）

**目标**：先服务好日常核心观影体验，让源码仓与实机运行沙箱彻底解耦，消除单机硬编码与更新覆盖隐患。

- **模块化仓库结构**：按职责拆分 `ui-bili-uosc`、`danmaku-engine`、`aji-bridge`、`mpv-bootstrap`、`profiles/` 与 `sidecars/`。
- **跨机可移植性与脱敏**：
  - `vela_bootstrap.lua` 运行期动态解析 `~~/cookies.txt` 与可选代理，消除盘符与代理硬编码；
  - `danmu_api` 脱离临时宿主绑定，改用便携 Node 启动器与 AGPL-3.0 隔离部署；
  - 默认零代理直连，`vela.local.conf` 承担本机覆盖层；
  - 保留 `profiles/base`、`win-rtx-tensorrt`、`win-gpu-directml`、`portable-glsl` 多硬件档位，并补入 `V3.1Sharp1` 对比槽。
- **单向安全同步**：通过 `scripts/sync-to-runtime.ps1` 支持 `Copy` / `Link`（NTFS Junction）双模式部署到实机目录。

---

## Stage 1：Vela v0.5 — Flutter 现代薄壳破局（解决交互与动画天花板）

**为什么跳出 ASS/uosc？** `uosc` 在视频字幕层（`libass`）绘制界面，天然缺少现代 GPU 动画引擎、真毛玻璃、原生中文输入法（IME）和引导式多页面体验。

- **技术路线**：**兼容性优先 + AI Coding 拉满交互上限**——采用 **Flutter + 可插拔 `libmpv` 内核**。
- **核心 PoC 验真**：验证 Windows 下 Flutter（`media_kit`）加载定制版 AnimeJaNai `libmpv-2.dll` + `vf_animejanai` 的直通或双通道适配方案。
- **现代交互体验**：
  - 有温度的启动主页与空态引导（拖拽本地片源、粘贴 URL、最近观看续播）；
  - 160fps 阻尼控件、真毛玻璃抽屉、原生 IME 弹幕发送栏；
  - 可视化超分/补帧切换面板与实时帧时间监控。

---

## Stage 2：Vela v1.0+ — 平台化与全端生态起飞

1. **四合一可插拔片源层**：本地目录（16MB 哈希匹配）、私有云/NAS（WebDAV / SMB / Emby / Jellyfin）、正版直链（B站 / 巴哈等）与开放式社区规则源接口（本体严守合规，不内置版权灰区站点）。
2. **统一媒体身份与深层弹幕管线**：Bangumi / TMDB / 弹弹play 元数据枢纽；多源弹幕去重融合、单源时间轴偏移记忆、`user-danmaku` 跨端同步。
3. **自适应画质调优引擎（Auto-Tuner）**：
   - 基于原生 `video-flip` 帧耗时与 `dropped_frames` 实测（为 120Hz 弹幕预留安全余量），在库中筛选适合当前设备的旗舰（超分+补帧）/ 纯超分 / 纯补帧 / 节能四档配置，同时保留只读初始保底预设，支持交互换槽。
   - 配套个人审美偏好文档与 UI 热插拔模型切换。
4. **国内免代理分发体系**：模型与能力清单解耦（`model-catalog.json` + 强制 `SHA256` 校验），主推 ModelScope 魔搭 + `hf-mirror` 双活免代理直连 + 离线包导入兜底。
5. **跨端拓展**：基于同一套 Flutter 外壳与核心协议逐步覆盖 Windows、macOS、Linux 及移动端（Android / iOS，轻量化端无缝降级为 GLSL 管线）。
