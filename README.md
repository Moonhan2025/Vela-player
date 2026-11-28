# Vela (`vela-player`)

> **Stage 0 (`v0.1`)**：围绕 `mpv` / `mpv-AnimeJaNai` 构建的模块化看番体验基石——包含 **B站桌面端风格 `uosc` UI**、**120Hz 高能聚合弹幕与双向发送**、**多显卡画质预设** 与 **零隐私泄露的可移植部署脚本**。
>
> 更多关于从插件演进到跨平台现代播放器的规划，请查看 [docs/ROADMAP.md](docs/ROADMAP.md)。

---

## 当前包含能力（v0.1）

- **B站桌面端风格 `uosc` 界面（`packages/ui-bili-uosc`）**
  - 底部悬浮控制栏、`above_controls` 进度条 + B站粉 `#FB7299` / B站蓝 `#00AEEC` 双色体系；
  - 原创交互元件：`TimeDisplay.lua`（左下角时长切换）、`DanmakuPill.lua`（居中弹幕发送胶囊）、`TextButton.lua`（超分档位 / 倍速滚轮菜单 / 字幕 / 选集）、`VolumeButton.lua`（悬停上滑音量条）、小电视角标暂停提示、220ms 阻尼动画与防遮挡 Tooltip；
  - 配合 `thumbfast` 紧凑缩略图与无厚灰边预览。
- **全网弹幕引擎与双向互动（`packages/danmaku-engine`）**
  - `120Hz` 平滑弹幕重绘、多源按序聚合、120 分段动态高能弹幕密度热力条与 B站风滑入 Toast 提示；
  - 本地即时上屏并持久化，播放 B站链接且携带登录态 `cookies.txt` 时支持同步回写 B站弹幕池。
- **超分与补帧桥接（`packages/aji-bridge` & `profiles/`）**
  - 实时同步当前档位至 `user-data/aji/profile`，并通过 `animejanai_rife_sync.lua` 在 RIFE 补帧档位自动切换 `video-sync=audio` + `interpolation=no` 防止掉帧；
  - 预设三档硬件配置模板：`win-rtx-tensorrt`（含 `HD Upscale + RIFE 2x`、`SVFI V2 Compact 2x` 与 `V3.1Sharp1 Balanced` 对比槽）、`win-gpu-directml`、`portable-glsl`。
- **可移植运行胶水与侧车模板（`packages/mpv-bootstrap` & `sidecars/`）**
  - `vela_bootstrap.lua`：启动期动态解析 `~~/cookies.txt` 与可选代理，彻底告别盘符与本地端口硬编码；
  - `danmu_api_autostart.lua` + `sidecars/danmu-api/`：用标准 Node.js 便携启动器替代临时宿主绑定；
  - `sidecars/mpv-handler/`：`mpv-handler://` 浏览器拉起配置模板与 `cookies.txt` 三路硬链接维护指南。

---

## 仓库目录结构

```text
vela-player/
├── docs/                        # 演进蓝图与技术规范
├── packages/
│   ├── ui-bili-uosc/            # B站风 uosc 皮肤、新增元素、字体与 uosc.conf
│   ├── danmaku-engine/          # 定制版 uosc_danmaku 与默认去代理配置
│   ├── aji-bridge/              # AnimeJaNai 档位菜单与状态桥接脚本
│   └── mpv-bootstrap/           # 动态 cookies/代理注入、thumbfast 与侧车自启胶水
├── profiles/
│   ├── base/                    # 基础 mpv.conf / mpvnet.conf / 用户键位与 local 示例
│   ├── win-rtx-tensorrt/        # RTX 显卡 TensorRT + RIFE 2x + V3.1Sharp1 预设
│   ├── win-gpu-directml/        # AMD / Intel / 老 N 卡 DirectML 轻量预设
│   └── portable-glsl/           # 无 AnimeJaNai 运行时的纯 mpv 跨机保底预设
├── sidecars/                    # 外部可选侧车（danmu_api / mpv-handler）模板与说明
├── scripts/
│   └── sync-to-runtime.ps1      # 非破坏性同步脚本（支持 Copy 与 Link/Junction 实时开发）
├── UPSTREAM.md                  # 上游基线版本与逐文件改动清单
└── THIRD_PARTY_LICENSES.md      # 第三方开源组件与外部侧车协议说明
```

---

## 快速使用（将仓库装配到已有运行时目录）

> 本仓库遵循 **Zero-Binary / Zero-Secrets** 原则，不含 `mpvnet.exe`、`libmpv`、`ziggy-*`、AI 模型或个人 `cookies.txt`。请先准备基础播放器目录（如 `mpv-AnimeJaNai`）。

### 1. 先做一次 DryRun 演练（零改动预览）

```powershell
pwsh -NoProfile -File .\scripts\sync-to-runtime.ps1 -Target "D:\Apps\mpv-AnimeJaNai" -DryRun
```

### 2. 日常部署或开发联动

- **安全快照复制模式（推荐一般用户）**：
  ```powershell
  pwsh -NoProfile -File .\scripts\sync-to-runtime.ps1 -Target "D:\Apps\mpv-AnimeJaNai" -Mode Copy -Profile win-rtx-tensorrt
  ```
- **开发者实时联动模式（推荐，利用 NTFS Junction，改仓库即实时生效）**：
  ```powershell
  pwsh -NoProfile -File .\scripts\sync-to-runtime.ps1 -Target "D:\Apps\mpv-AnimeJaNai" -Mode Link -Profile win-rtx-tensorrt
  ```
- 如需同时覆写目标目录的 `animejanai/animejanai.conf`（例如启用 `[slot_3]` `V3.1Sharp1`），请显式追加 `-SyncAnimeJaNaiConf`。

同步脚本会自动备份将被覆盖的文件到 `portable_config/.vela-backup/`，并**严格保护以下文件不被触碰**：
- `portable_config/cookies.txt`、`portable_config/vela.local.conf`
- `portable_config/user-danmaku/`、`watch_later/`、`cache/`、`*-history.json`、`settings.xml`
- `portable_config/mpv-animejanai.conf` 与 AnimeJaNai 官方托管脚本
- `portable_config/scripts/uosc/bin/`（如 `ziggy-windows.exe`）

### 3. 本机代理或私有配置（不入 Git）

如需在特定网络环境下启用 `yt-dlp` 代理或自定义参数，请参考模板：
- `profiles/base/vela.local.conf.example` → 复制到运行时 `portable_config/vela.local.conf`
- `packages/mpv-bootstrap/script-opts/vela_bootstrap.conf.example` → 复制到运行时 `portable_config/script-opts/vela_bootstrap.conf`

---

## 开源协议与声明

- Vela 原创脚本、配置模板与同步工具采用 **MIT License**（见 [LICENSE](LICENSE)）。
- 所集成或配套的第三方开源组件与外部侧车分别受其各自协议约束，详见 [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) 与 [UPSTREAM.md](UPSTREAM.md)。
