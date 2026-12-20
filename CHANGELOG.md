# Changelog

本文件记录 Vela 的显著变更。格式参考 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，
版本号遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

## [Unreleased]

## [1.1.0] - 2026-12-20

### 工作台与发现

- 用 68 像素宽的侧边栏切换发现、媒体库和片源，在同一个工作台管理本地与在线内容
- 从发现页或媒体库打开影院式详情页，查看分集、选择线路或直接播放

### 订阅与播放

- 可订阅自己信任的外部规则仓库，在本机检查各条规则是否可用
- 另提供独立模板，Vela 不内置片源或订阅地址
- 扩展对 Kazumi 通用规则的兼容
- 播放失败时分三个阶段查找替代片源，最多同时检查四路，必要时搜索全部可用来源
- 播放到 80% 时提前准备下一集，缩短连播等待时间

### 弹幕

- 在线播放时同步查找本集弹幕，换源后沿用同一集的匹配结果，已缓存的弹幕可离线使用
- 遇到多季连续编号时，可按季调整集数偏移，预览对应关系后再应用

### 界面与修复

- 切换选项、加载详情和刷新弹幕时显示短动画，支持减少动态效果，空闲时停止播放动画
- 修复首次启动时弹幕服务可能无法启动、订阅更新未使用代理的问题，按剧集分开保存自己发送的弹幕，避免串集

## [1.0.1] - 2026-12-16

### 弹幕

- 自动匹配更严格地区分季度、剧场版与特别篇，同等可信的候选会比较有效弹幕量和时间覆盖
- 限制单次探测的候选数量，保留先显示主源、稀疏时再补充的加载顺序
- 小窗口按可用轨道、字号和字幕保护区调整同屏弹幕上限

### 播放与媒体库

- 双擎默认使用 V3.1 Performance 搭配 RIFE 4.26，纯超分使用 V3.1 Balanced，纯补帧使用 RIFE 4.26，保留手动绑定的模型
- 双擎持续掉帧时，可从提示中选择仅超分、仅补帧或保持当前设置
- 官方查询暂时不可用时，可用公开目录在本机匹配备用封面。可在媒体库与历史设置中关闭
- 普通续播默认回退 5 秒。可关闭、选 3 秒或 10 秒，也可自定义，五分钟内重开保留原位置
- 正片末段继续保留进度，末尾有明确片尾章节时可推荐下一集。推荐不会触发远程完播上报
- 多个可用版本默认优先延续上次选择，也可在播放设置中选择画质优先
- 扫描时对少量疑似移动的文件按需核对历史哈希，遇到冲突保留原记录

### 界面与安装

- 更新应用、任务栏和项目主页的帆影标识
- Windows 安装器换用星湖背景，保留自定义路径和可选文件关联
- 诊断摘要新增近期网络请求结果、切档与下载状态，方便排查偶发故障

### 修复

- Bangumi 封面下载失败时自动尝试其他站内地址。搜索暂时不可用时，可显示同集弹幕匹配已有的海报
- 连续切换画质时优先执行最后选择的档位。默认三档关闭保留帧复用，降低从补帧切到超分时滤镜失效的风险
- 切档期间保留有效的下一集请求。滤镜失效后同步恢复原画参数，下次选择增强时重新挂载
- 修复增强运行库安装记录写入失败仍显示完成的问题，校验托管默认超分模型
- 区分媒体服务器的认证失败和无访问权限，收到 403 时不再为封面请求重复登录

## [1.0.0] - 2026-12-16

> **v1.0.0**（版本线 `1.0.0+26`，更新渠道 `1.0.0`）把本地目录和远程片源放进同一个番剧库，支持按系列续看、跨季连播和离线弹幕。

### 番剧库与播放

- **统一管理本地目录和 WebDAV、Emby、Jellyfin 片源**：在「片源」中添加目录或连接服务器，增量扫描后即可在「番剧库」中浏览。Emby 和 Jellyfin 仅支持原片直放，不支持服务端转码或字幕烧录。
- **选集按季分组，正片可以跨季连播**：从番剧库播放时，选集面板会区分正片、特别篇和 OVA。回到首页可从「继续观看」接着播放。
- **按 Ctrl+K 查找番剧和片源**：也可以用 Tab 在工作区切换焦点，按回车或空格激活选中的按钮。
- **改进同名作品和不同季度的封面匹配**：结合文件夹、季号与片名核对 Bangumi 条目，减少把续作、剧场版或其他季度的海报用作当前封面的情况。

### 弹幕

- **重看时可离线加载已保存的弹幕**：也可以在弹幕搜索的「链接直取」页粘贴受支持的公开视频链接，手动导入弹幕。
- **减少分季、分篇和剧场版的弹幕错配**：换算连续集号时会核对前面各篇的正片集数，排除片头、片尾和特别篇。主来源覆盖不足时会尝试补充同一集的弹幕。
- **可直接在画面上屏蔽弹幕并撤销**：调整来源开关或时间偏移后，当前画面的弹幕随之更新。

### 数据与设置

- **旧版观看记录自动迁移到本地数据库**：媒体库使用 SQLite，Windows 上的远程片源凭据由当前用户账户加密保护。
- **设置备份新增工作区偏好和弹幕来源开关**：`.vela-profile` v2 不含登录凭据和离线弹幕。备份可能包含局域网服务器地址，分享前请先检查。
- **「关于 Vela」可离线查看更新日志**：还可以打开预填版本号和脱敏环境摘要的 GitHub 问题表单，检查内容后自行提交。

### 修复

- **修复刚开始扫描就点取消仍会扫完的问题**：本地或远程片源在准备阶段也能收到取消请求。取消不会撤回已写入的批次，正在进行的网络请求可能仍需等待。

### 组件与许可

- **画质增强组件按需下载，TensorRT 与 RIFE 许可待核实**：安装包和便携包不含 AI 模型或 NVIDIA 运行时。AnimeJaNai 3.12.5 清单中的 TensorRT Runtime 与 RIFE 许可仍标为 `unresolved`。

## [0.10.8] - 2026-12-12

> **v0.10.8**（版本线 `0.10.8+25`，更新渠道 `m5`）：修复 v0.10.7 的 SDR 亮度回归。

### 修复

- **SDR 亮度回归**：v0.10.7 在 8-bit / 10-bit 宽色域 SDR 上强制 `target-peak=250`，在部分显示器 / Windows ACM 下会把 SDR 白点压暗（彩条实测平均亮度 `128.9 → 84.5`，约 **-34.5%**）。v0.10.8 改回 `target-peak=auto`，保留正确的 DXGI SDR/HDR 分类与手动 `mpvTargetPeak` 覆盖；HDR 继续 auto。

## [0.10.7] - 2026-12-12

> **v0.10.7**（版本线 `0.10.7+24`，更新渠道 `m5`）

### 播放与下载

- **拖动时也能看预览**：沿着进度条来回拖动，缩略图会跟着更新。暂停时把鼠标移到进度条上，或直接点击某个位置再停住，也能看到对应画面。
- **更新和画质增强可选下载源**：控制中心的「下载源」同时适用于 Vela 更新、AnimeJaNai 超分和 RIFE 补帧。选择「自动镜像」可填入自己的镜像，镜像不可用时会回到官方源，也可以选择「官方直连」。
- **宽色域屏幕下看 HDR 视频**：修正了 Vela 在 Windows 上把部分 10 位宽色域 SDR 输出识别为 HDR 的问题。播放 HDR 视频时，Vela 会按屏幕实际的输出模式调整亮度映射。
- **开屏动画为视频让路**：启动动画还没播完就从资源管理器打开视频，Vela 收到文件后会直接转入播放。启动和开片等待时都用星芒动画提示正在加载。
- **打开失败后能接着看**：遇到损坏的文件或失效的链接，Vela 会在确认失败后退出加载，提示片名并回到主页。上一集的结束卡片会收起，原有进度和播放列表都保留，失败的文件也不会挤进最近观看。

### 校验与许可

- 软件更新与画质增强组件均在本机按官方摘要校验 SHA-256。安装包不含 AI 模型与闭源运行时，AnimeJaNai 3.12.5 清单中的 TensorRT Runtime 与 RIFE 许可仍待核实（`unresolved`）。

## [0.10.6] - 2026-12-08

> **v0.10.6 启动无抖动、高密暗码织物、影院熄灯幕布与系列级 Bangumi 修正版（版本线 `0.10.6+23`，渠道沿用 `m5`）**：将 `StartupGate` 后台 Vulkan 复核延后至主页首帧之后派发（彻底消除 `263–344 ms` 撞锁双峰，`appFirstFrameMs` 稳定落在 `25–35 ms` / Warm 中位 **`29 ms`**），新增控制中心「跳过启动动画」开关（Warm 可交互 `29.5 ms`、总墙钟 **`439.6 ms`**，较 v0.10.5 再降 **48.8%**）；消除启动预检等待页瞬闪与黄色双下划线；主页「精密微纹」升级为整行烘焙的高密连续黑曜石暗码织物 + 有机软云；彻底移除孤卡放大并落地全入口统一「影院熄灯幕布（Cinema Dissolve）」；主页海报卡新增右键菜单与系列级「修正 Bangumi 匹配 / 恢复自动匹配」闭环；独立「字幕」弹窗底部补齐快捷延迟/缩放调节，精修播放结束页并完成全 UI 剩余工程黑话最后一轮清零。
> 双包自动化门禁 1,514/1,514 通过（`vela_core` 466/466、`vela_desktop` 1,048/1,048，0 issues / 0 skip）；Qoder 真机 A–D 验收全通过。

### 性能与冷启动无抖动

- **后台 Vulkan 复核延后至首帧后**：`StartupGate` 命中 `fastPass=True` 后不再与 Flutter Impeller GL 首帧争抢 Windows Loader Lock / GPU 驱动锁，改为待主页首帧 `endOfFrame` 完成后再派发 `_verifyInBackground()`（同时监听 `openingMediaNotifier` 确保绝不晚于用户点击开播）；复核失败仍立即作废缓存并切回 `StartupErrorPage`。Release 同口径 5 轮实测 Warm 中位 `appFirstFrameMs = 29 ms`（带缓存连续 5 轮 `28/26/28/29/28 ms`，双峰彻底清零）。
- **「跳过启动动画」开关（0ms 直入主页）**：`packages/vela_core` 的 `AppRuntimePreferences` 新增 `skipStartupSplash` 与 `effectiveSkipStartupSplash`（兼容旧 JSON 与 `.vela-profile` 脱敏备份）；控制中心「基本与播放」常规区新增开关卡片；开启后实机 5 轮 Warm 中位 `splashFinishedMs = 29.5 ms`、`processWallMs = 439.6 ms`（较 v0.10.5 `858.65 ms` 降 **-48.8%**，较 v0.10.4 基线 `1,501.65 ms` 累计降 **-70.7%**）。
- **启动等待页零瞬闪 & 消除黄色双下划线**：`StartupProbeWaitingPage` 改为前 `350 ms` 纯 `#0D0D0D` `Material` 静默幕布（零字零转圈、严守 ADR-001 零桌面透视），超 `350 ms` 才轻柔淡入「正在准备播放环境…」；`StartupErrorPage` 同步包入 `Material` 根容器彻底根治黄色双下划线并清理面向用户的 `Plan B` 黑话。

### 视觉与交互升级

- **主页高密连续黑曜石暗码织物**：`HomeMatrixBackground` 字符集扩展为完整 62 字符等宽字母数字流（`0-9 a-z A-Z`），收紧网格至 `fontSize=11.0 / cellW=8.8 / cellH=14.8` 并移除 `hash % 7 == 0` 挖洞；`_MatrixStaticCache.obtainPicture` 改用整行 `TextPainter` + `saveLayer` 多频有机软云 `BlendMode.dstIn` 遮罩单次烘焙进静态 `ui.Picture`，维持空态静止 `0.0 Hz / 0%` 唤醒、切封面环境光零重建、OLED 纯黑彻底隐藏与 3 槽并发波纹。
- **全入口统一「影院熄灯幕布（Cinema Dissolve）」**：彻底移除旧版 `HomeCoverTransitionOverlay` 孤卡放大，新建 `CinemaCurtainTransition` 统一承接海报卡、打开本地视频与拖放文件开播：0ms 并行 `open()`，整张主页 `~160 ms` 内轻微后退（`1.0 → 0.97`）并压暗熄灯至不透明 `#000000` 幕布（零桌面透视），待真实视频首帧就绪后 `~140 ms` 顺滑揭幕（慢盘 >450ms 才轻柔展示极克制加载态）；退出播放回主页时在不透明底衬上 `~140 ms` 柔和淡入（`0.985 → 1.0`）；减弱动画态 0ms 直切。
- **主页海报卡右键菜单与系列级 Bangumi 修正**：`VelaPosterCard` 卡片面零新增常驻按钮，新增右键菜单「修正 Bangumi 匹配 / 打开文件所在目录（`explorer.exe /select` + 缺失文件 Toast）/ 移出最近观看」；`vela_core` 新增纯 Dart `ManualBangumiSeriesBinding` 与 `ManualBangumiSeriesBindingStore`，新建轻量弹窗 `BangumiRebindDialog`（预填番名、候选封面与中/原名、一键「恢复自动匹配」、`VelaOverlayTransition` + S-01 `Esc` 阶梯）；选定后按系列持久化刷新封面与官名、保护不被后台巡检覆写，并仅失效该系列旧自动弹幕绑定缓存（保留用户手动弹幕绑定）。
- **独立「字幕」弹窗快捷延迟/大小与结束页精修**：`_TracksPopover` 底部增加紧凑「字幕延迟」（`-0.5s / -0.1s / 当前值归零 / +0.1s / +0.5s`，杜绝 `-0.0s`）与「字幕大小」（`- / 当前%还原 / +`，与滑块联动）步进条；`PlaybackEndOverlay` 全面接入 `VelaAppearanceScope` 统一强调色、圆角、暗幕透明度与按钮间距，与影院熄灯幕布视觉协调。
- **全站剩余工程黑话最后一轮清零**：清理 `danmaku_search_dialog.dart`、`media_stats_overlay.dart`、`diagnostics_pane.dart` 与 `startup_error_page.dart` / `startup_env_probe.dart` 中面向用户的 `Plan B / 侧车 / BYOR / VelaDataDir / rehost / danmu_api` 字样（剪贴板导出的脱敏诊断摘要保留完整排障字段）。

### 合规

- 零新增运行时依赖与零新增第三方二进制；`packages/vela_core` 保持纯 Dart；**`windows/runner/` 零改动**（完整保留 ADR-001 Plan B 透明合成与 Z-order 基线）；官方 Manifest 仍锁定 AnimeJaNai 3.12.5（3/3 摘要已核实），**TensorRT Runtime 与 RIFE 组件许可保持显式 `unresolved`**，零 rehost。

## [0.10.5] - 2026-12-07

> **v0.10.5 冷启动深度提速、交互精修与全屏 5×2 海报墙版（版本线 `0.10.5+22`，渠道沿用 `m5`）**：本机环境签名乐观快通 + Win32 Vulkan/GPU 异步探针 + 并发 Store + `360 ms` 轻盈启动过渡（Release 实机冷启动 Warm 中位总墙钟 `-42.8%`、门禁放行 `-89.7%`、过渡可交互 `-51.1%`）；播放底栏拆分独立「字幕」按钮、全屏 `F11`/窗口缩放底栏弹窗动态重锚定与首帧防裁切、PiP 顶栏去深黑方块与静止自动隐藏修复、全屏/最大化主页双约束自适应 **`5×2`**（最多 10 张）海报墙、封面点击无重建流畅过渡、环境光微渗色开关根治，以及控制中心对齐排版统一与简白化清扫。
> 双包自动化门禁 1,472/1,472 通过（`vela_core` 460/460、`vela_desktop` 1,012/1,012，0 issues / 0 skip）；Qoder 真机 A–D 验收与用户实机终核全部通过。

### 性能与冷启动深度提速

- **环境签名乐观快通 + 异步 Vulkan 探针**：`vela_core` 新增纯 Dart `StartupEnvFastPassPolicy` 与 `StartupEnvSignature`；Win32 runner 新增 `< 1 ms` 只读 `getStartupEnvironmentSignature` 通道，并将完整 DXGI/Vulkan 探测移至后台 `worker` 线程（`FlutterWindow::OnCreate` 发放独立生命周期 `alive_` 令牌并通过 `PostMessageW` 回 UI 线程交付）；已验证机器复启自动命中本机 `vela_startup_env_cache.json` 乐观放行并强制后台复核（坏档/篡改/失败立即作废缓存退回拦截页，缓存文件严禁写入 `.vela-profile`）。
- **并发配置加载与轻盈过渡**：`main.dart` 并发预热多 Store、历史加载单飞合并、非首屏初始化与更新检查延后至首帧之后；`VelaStartupSplash` 移除 160ms 硬延迟并收敛至 `360 ms`（封面等待上限 `250 ms`）；`HomeMatrixBackground` 将单色字符网格与底部流光彻底解耦缓存（切色零重绘字符网格，保持空态静止 `0.0 Hz`）。
- **实机 Release 同口径 5 轮实测**：无缓存首启总墙钟 `5,551.2 ms → 3,343.9 ms`（**-39.8%**）；Warm 中位数 `gateReadyMs` `97.0 ms → 10.0 ms`（**-89.7%**）、`splashFinishedMs` `1,256.5 ms → 614.0 ms`（**-51.1%**）、`processWallMs` `1,501.65 ms → 858.65 ms`（**-42.8%**）。

### 新增与体验升级

- **播放底栏独立「字幕」按钮**：将旧合集拆分为独立的「字幕」与「`1.0x`」胶囊按钮（位于画质档位与倍速之间），「字幕」承载音轨/内外挂字幕/副字幕与字号位置复位，「`1.0x`」回归纯粹倍速与紧凑睡眠定时，`1280×720` 与全屏底栏零重叠。
- **全屏/最大化 `5×2` 双约束自适应海报墙**：默认窗口 `1280×720` 保持 `4×1` 零变化；展开/全屏/最大化态升级为最多 **10 张（`5×2`）** 并在宽高双约束下平滑缩尺居中，与上方 Hero 卡片比例协调且在 `1920×1080`、`1706×960`、`1536×864` 等常见分辨率下底部零截断。
- **主页封面 → 播放器顺滑过渡**：`HomeCoverTransitionOverlay` 直接复用卡片已解码 `FileImage` 并改用 `RepaintBoundary + FadeTransition + ScaleTransition`（`200 ms`），非关键后置任务延后 1 帧避免起播掉帧。
- **控制中心布局统一与全站简白化**：「画质增强」保存位置移至主操作行最右侧并保持窄宽优雅换行与 5 条安全护栏；更新页统一三行字号层级并精简「接收实验性版本 / 配置备份 / 配置文件 / 导入本地安装包」；「系统默认应用」补套标准 `ControlCenterCard`；清扫全控制中心多余英文括号（`减弱动画`、`源码直通`、`自动连播跳过非正片`、`允许双开`、`复读爆发合并`、`NVIDIA AI 增强` 等，完整保留 GPL-2.0 与 `unresolved` 合规事实及剪贴板脱敏诊断摘要）。

### 修复

- **全屏 `F11` / 窗口缩放底栏弹窗错位裁切**：`PlaybackOsdOverlay` 新增 `LayoutBuilder` 与全屏/最大化状态监听，全部 7 个底栏弹窗在切全屏、还原或手动缩放首帧即按当前宽度实时钳位、并在布局后自动重新居中锚定到对应按钮，消除弹窗飘偏或裁出窗口右侧问题。
- **PiP 顶栏深黑方块与静止不自动隐藏**：移除顶栏激活态硬编码 `0xFF1F2430` 底块（激活仅图标强调色，悬停出浅底）；切入 PiP 自动清理滞留弹窗/悬停/输入焦点锁，鼠标移开或静止后顶栏与底栏 OSD 按期自动隐藏。
- **主页封面环境光微渗色开关正反逻辑根治**：`vela_core` 统一 `AmbientTintColor` 提取钳位与开关调色板——关开关呈极克制中性暗纹零彩色渗色，开开关呈现高辨识度封面主色流光，OLED 纯黑自动禁用归纯黑。
- **启动门禁异常兜底**：`StartupGate` 为快通缓存读取、主预检与后台复核补全 `try/catch` 兜底，异常自动 fail-closed 切至可操作错误页而非滞留等待页。

### 合规

- 零新增运行时依赖与零新增第三方二进制；`packages/vela_core` 保持纯 Dart；`windows/runner/` 仅调整启动探测后台线程化与 `alive_` 生命周期令牌，**未改动任何 DWM 透明合成、`WS_POPUP`、`WM_ERASEBKGND` 或 `VideoHostWindow` Z-order 基线**；官方 Manifest 仍锁定 AnimeJaNai 3.12.5（3/3 摘要已核实），**TensorRT Runtime 与 RIFE 组件许可保持显式 `unresolved`**，零 rehost。

## [0.10.4] - 2026-12-07

> **v0.10.4 用户实测反馈快修与主页竖版海报升级版（版本线 `0.10.4+21`，渠道沿用 `m5`）**：主页最近观看升级为贴边竖版大海报卡（`VelaPosterCard`）与 4 ↔ 8 响应式布局、官方 AI 增强组件支持自定义保存位置（迁出 C 盘 + 5 项安全护栏）、混拼番名 Bangumi 与弹幕多候选匹配升级、全站控制中心工程黑话人话化清扫、默认窗口尺寸设为最小窗口尺寸与画中画返回主页自动还原，以及主页精密微纹连点波纹根治。
> 双包自动化门禁 1,417/1,417 通过（`vela_core` 450/450、`vela_desktop` 967/967，0 issues / 0 skip）；真机 A–D 已完成（A1–A5、B1–B5、C1–C3、D1–D4 含真键盘热键/IME 与 B2/B5 复测全 PASS）。

### 新增与体验升级

- **主页竖版贴边大海报卡（`VelaPosterCard`）与 4 ↔ 8 响应式布局**：最近观看重构为可复用 `~3:4` 竖版贴边海报卡（移除旧卡四周死黑内边距，底部精简标题、集数与进度条，无官图时优雅居中裁切视频截帧），`HomeCoverTransitionOverlay` 对齐新卡片矩形与圆角；默认 `1280×720` 窗口舒展展示 4 张单行大海报，最大化/全屏/宽视口自动展开最多 8 张（消除全屏大黑边孤岛感）。
- **官方 AI 增强组件支持自定义保存位置（迁出 C 盘）**：控制中心「画质增强」新增「保存位置」与「更改位置 / 恢复默认」入口（下载/解压期间自动禁用）；内置 5 条安全护栏——自动隔离至 `<所选目录>\vela_enhancement_runtime`（防卸载/清缓存误删用户文件，已含受管清单则直接复用不套娃）、禁止选入程序安装目录及子目录、目标盘可写与真实剩余空间预检、目标目录已就绪直连复用或为空引导重新下载并清理旧目录，以及路径严禁写入 `.vela-profile` 且诊断摘要强制脱敏。
- **混拼番名 Bangumi 与弹幕匹配系统升级**：`vela_core` 新增脚本边界切分（Script-Boundary Splitting）与多候选检索词链，正确过滤 `【7月】`、`【xx ver.】` 等搬运/版本标签，兼容拉丁前缀与中文标题粘连（如 `NUKITASHI住在拔作岛上的我该如何是好？`、`MyGO!!!!!迷途之子`、`Frieren葬送的芙莉莲`）；`BangumiTitleMatcher` 支持拆分 `、` / `；` 复合别名与幂等繁转简回退；`DanmuApiSidecarClient` 接入 Tier 1 / Tier 2 多候选回退与 Bangumi 官方标题正向联动增益。
- **全站控制中心工程黑话人话化清扫**：全面清理面向用户界面的开发术语——「官方受管运行时（VelaDataDir）」→「官方内置组件」、「BYOR 自备目录」→「本地自备目录」、「弹幕侧车」→「弹幕服务」、「BYOR 绝对路径已剥离」→「本机路径与用户名已隐藏」；移除过时 `M5b` / `rehost` / `conf overlay` 与可见 UI 中的 `backend=TensorRT · native=on · backend_auto_fallback=no` 底层键值（剪贴板脱敏诊断报告仍保留完整排障字段并经 `StartupDiagnosticsSummary.redact()` 脱敏）。
- **默认窗口尺寸锁定为最小尺寸 + 画中画返主页自动还原**：非画中画模式下 `WM_GETMINMAXINFO` 最小尺寸提升至 `1280×720` 逻辑像素并按当前显示器可用工作区 `mi.rcWork` 做高 DPI 安全下界钳位（旧版小于新下限的持久窗口尺寸启动自动抬升），画中画保持 `640×360`；在画中画状态下返回主页或播完回空态自动退出画中画并还原正常窗口尺寸。

### 修复

- **主页精密微纹快速连点波纹消失**：移除 `home_matrix_background.dart` 中 `AnimationStatus.dismissed` 对重触发波纹的误杀，升级为 Ticker 驱动的 3 槽并发轻量波纹并在全部结束后立即停表（保持空态静止 `0.0 Hz` / 0% 唤醒）。

### 合规

- 零新增运行时依赖与零新增第三方二进制；`packages/vela_core` 保持纯 Dart；`windows/runner/` 仅调整最小窗口尺寸钳位、启动边界抬升与退出画中画同步，**未改动任何 DWM 透明合成、`WS_POPUP`、`WM_ERASEBKGND` 或 `VideoHostWindow` Z-order 基线**；官方 Manifest 仍锁定 AnimeJaNai 3.12.5（3/3 摘要已核实），**TensorRT Runtime 与 RIFE 组件许可保持显式 `unresolved`**，零 rehost。

## [0.10.3] - 2026-12-06

> **v0.10.3 交互、动效、性能与稳定性收口（版本线 `0.10.3+20`，渠道沿用 `m5`）**：播放态鼠标静止自动隐藏指针、低内存模式收纳减弱动画并兼容老配置迁移、更新速率实时展示与安装版 `/S` 真静默更新、顶栏截图按钮、主页暗码波浪背景与实验性封面放大淡出过渡，以及 Core/Desktop 热路径 2.92×–7.36× 性能实证加速与画中画冻结修复。
> 双包自动化门禁 1,358/1,358 通过（`vela_core` 426/426、`vela_desktop` 932/932，0 issues / 0 skip）；真机 A–D 已完成（A1–A6、B1–B6、C1–C4、D1–D5 全 PASS；B3 安装版 `/S` 静默更新、退出码 0 自动拉起、非 0 失败落盘与 HKCU 关联零破坏已用最终安装包实机复测通过）。

### 新增与体验升级

- **播放态鼠标静止隐藏指针**：播放中 OSD 隐藏且无弹层、控制中心、命令面板或输入框聚焦时自动隐藏指针（主动刷新 Windows 静止指针 `MouseTracker` / `SystemChannels.mouseCursor`），移动、打开弹层或退回主页即刻恢复。
- **低内存模式收纳减弱动画（Reduce Motion）与迁移**：播放设置页开启「低内存模式」后展开子开关「减弱动画」并默认勾选，支持低内存下单独关闭；旧外观配置曾开 `reduceMotion` 但未开低内存时，升级后自动迁移回完整动效且绝不擅自开启低内存模式；根级 `VelaAppearanceScope` 合并透传 `AppearancePreferences` 与 `AppRuntimePreferences`（NV-02）。
- **更新速率与安装版 `/S` 真静默更新**：下载展示 `已下载 / 总大小 MB · 实时速率 MB/s`（`< 1 MB/s` 自动切换 `KB/s`，2 秒滑动窗口平滑）；安装版 `.exe` 升级传入 `/S` 真静默参数，退出码 `0` 自动拉起新版，非 `0` 落盘 `installer.result` 并在下次启动展示「打开安装包目录」。
- **更新包校验摘要去哈希**：更新页「更新包已就绪」与无旁侧校验记录的确认弹窗不再展示完整 SHA-256，仅保留「SHA-256 校验通过」或「无法校验来源」结论，避免长哈希破坏版面。
- **播放顶栏截图按钮**：窗口态与全屏态在顶栏紧邻「画中画」新增线性相机按钮，直连 `F12` 截图管线、剪贴板复制与 Toast「打开目录」，不增加底栏触点。
- **动效与控制中心视觉收口**：主页「精密微纹」升级为静态缓存等宽暗码场 + 底部柔和流光 + `~700ms` 一次性点击波浪显影（静止 `0.0 Hz` 零唤醒，OLED 纯黑彻底隐藏）；实验性主页封面点击 `~220ms` 放大淡出过渡（0ms 同步起播，减弱动画自动跳过）；`Ctrl+K`、`i`/`T`、控制中心切页与播放结束页统一轻量 `VelaOverlayTransition`；控制中心「关于」移除冗长脚注并保持双卡等高、「运行诊断摘要」移除顶部冗余提示且「弹幕侧车」键值对齐并去除英文括号、「接收实验性版本」字号与全站统一、`ControlCenterSwitchRow` 满圆角裁剪消除左右 14px 竖直黑边。

### 性能与架构优化

- **壳层巨石文件拆解**：将 `vela_shell_page.dart` 拆出 `shell_stage_badges.dart`、`shell_command_palette_helper.dart`、`shell_shortcut_dispatcher.dart` 与 `shell_cursor_controller.dart`，单文件由 `1,794` raw / `1,615` SLOC 净减至 `1,299` raw / `1,165` SLOC（`-450 SLOC / -27.9%`；全仓 `lib` 因新增动效/暗码背景/过渡功能净增 `+2,515 SLOC`）。
- **Core / Desktop 热路径同口径微基准实测加速**：`BangumiTitleMatcher` `7.36×`（`-86.42%`）、`CommandPaletteMatcher` `3.48×`（`-71.26%`）、`DanmakuDeduplicator` `3.08×–3.12×`（`-67.51%～-67.97%`）、`DanmakuLayoutEngine`（160Hz）`2.92×`（`-65.69%`）、`CoverTintSampler` `1.32×–1.55×`。

### 修复

- **标准窗口 / 最大化切入画中画冻结与弹幕消失（NV-01）**：修正 `windows/runner/flutter_window.cpp` 中 `TogglePictureInPicture` / `ExitPipIfActive` 的视频宿主与 Flutter 窗口置顶 Z-order 顺序、强制 `SyncVideoHost(true)` 与 `RedrawWindow(..., RDW_UPDATENOW) + DwmFlush()` 立即重合成，并在 `DanmakuCanvasOverlay` 中令当前活跃弹幕优先使用光栅配额且尺寸重建首帧有界追赶（`maxCandidates: 200`）。
- **槽位热切耗时遥测缺失（NV-03）**：`EnhancementCoordinator.switchEngineSlot` 成功后记录 `lastSwitchMs`，诊断面板「热切耗时」实时显示真实毫秒数。

### 合规

- 零新增运行时依赖与零新增第三方二进制；`packages/vela_core` 保持纯 Dart；`windows/runner/` 仅对 `flutter_window.cpp` 的画中画 Z-order/DWM 重合成做最小修复（未改动窗口样式与透明合成核心铁律）；官方 Manifest 仍锁定 AnimeJaNai 3.12.5（3/3 摘要已核实），**TensorRT Runtime 与 RIFE 组件许可保持显式 `unresolved`**，零 rehost。

## [0.10.2] - 2026-12-06

> **v0.10.2 Stage 1 本地播放器毕业收官（版本线 `0.10.2+19`，渠道沿用 `m5`）**：核心架构深度瘦身（`VelaPlayerController` 4,827 → 2,907 行，净削 1,920 行）与本地播放器毕业体验闭环（耳机断开与 `Win+L` 锁屏自动暂停、非正片连播过滤、`F12` 截图剪贴板与目录直达、`.vela-profile` 脱敏漫游备份、`Ctrl+K` 快捷命令面板、主页封面静态微渗色）。
> 双包自动化门禁 1,304/1,304 通过（`vela_core` 412/412、`vela_desktop` 892/892，0 issues / 0 skip）；真机 A–D 20/20 PASS（含 4K/RIFE 47.676 fps 零掉帧、91–180 ms 热切、WASAPI 独占/直通断连安全回落、真 `Win+L` 锁屏与真实中文 IME）。

### 架构优化

- **Controller 深度领域拆解与零泄漏治理**：将 `vela_player_controller.dart` 从 4,827 行压降至 2,907 行（零 `part` 假拆），拆出 `PlaybackQueueCoordinator`、`DisplayInfoCoordinator`、`SystemWatchAidsCoordinator`、`DanmakuSessionCoordinator` 四个独立协作者及独立 `ValueNotifier`。
- **消除全树重绘与句柄泄漏**：普通 `mpv` 日志改走 `logsRevisionListenable`、Toast 仅写 `toastListenable`、Bangumi 晚到回填移除顶层 `notifyListeners()`；补齐封面解码队列销毁取消、回空态/更新退出唤醒锁与计时器即时释放及壳层控制器切换监听迁移。

### 新增

- **耳机断开与 `Win+L` 锁屏自动暂停**：播放中检测默认音频端点切换、显式设备消失或 `ao/wasapi` 设备失联立即自动暂停并轻 Toast 提示（WASAPI 独占/S/PDIF 直通同步安全回落不卡死不哑巴）；锁屏或休眠唤醒自动暂停且解锁不强行续播；空态与暂停态 0 定时唤醒。
- **同目录连播非正片过滤**：`vela_core` 新增中英文非正片分类规则（`NCOP / NCED / PV / CM / Menu / Preview / SP / 特典 / 预告 / 番外` 等，防番名误杀）；自动连播默认跳过非正片，选集抽屉清晰区隔「正片」与「特典 / 非正片」，手动点选非正片仍可正常播放。
- **`F12` 截图抛光**：支持「截图同时复制到系统剪贴板」（Win32 `CF_DIB` Fail-Open，零新增二进制）及截图成功 Toast「打开目录」一键选中落盘文件。
- **`.vela-profile` 一键脱敏配置漫游备份 / 恢复**：覆盖快捷键、外观、播放/运行偏好、5 扩展画质槽、音频配置与 EQ、弹幕偏好/屏蔽词/绑定与便携观看记录；严格剥离盘符路径、BYOR 路径、代理凭据与 WASAPI GUID，强校验 `schemaVersion` 与敏感路径扫描，写盘走 `VersionedFileStore` 原子替换并在中途失败时 100% 字节回滚，导入后热刷新内存并保留本机 BYOR 与窗口几何。
- **`Ctrl+K` 全局快捷命令面板与主页封面静态微渗色**：`Ctrl+K` 挂于 S-01 `Esc` 阶梯顶层，支持模糊检索续播、切换内置/扩展画质槽与直达控制中心任一子页；主页封面支持低饱和静态环境光微渗色（静止态 0% 动画唤醒、播放态卸载、OLED 纯黑自动强制禁用守 `0xFF000000`）。

### 体验打磨

- **控制中心一致性**：下拉框关闭与展开态统一 `w700` 加粗与字距；默认音轨/字幕语言输入框垂直居中对齐；减弱动画（Reduce Motion）模式改用无动画静态 M3 胶囊开关与 `ListTile`，消除开关样式与卡片高度跳变。

### 合规

- 零新增运行时依赖与零新增第三方二进制；`packages/vela_core` 保持纯 Dart（仅 `meta`）；`windows/runner/` 零改动；官方 Manifest 仍锁定 AnimeJaNai 3.12.5（3/3 摘要已核实），**TensorRT Runtime 与 RIFE 组件许可保持显式 `unresolved`**，零 rehost。

## [0.10.1] - 2026-12-05

> **v0.10.1 体验收口（版本线 `0.10.1+18`，渠道沿用 `m5`）**：Bangumi 串台与空中文名匹配根治、进度条缩略图精确帧与章节名打磨、控制中心视觉一致性收口、应用内自更新失败可见化与便携交接修复。
> 双包自动化门禁 1,162/1,162 通过（`vela_core` 338/338、`vela_desktop` 824/824，0 issues / 0 skip）；真机 A / B1 / B2 / B3 / B4 已完成（B3 缩略图预览的合成指针部分为 PARTIAL，真实鼠标已列人工确认项）。

### 新增

- **控制中心共享下拉组件**：统一高度、圆角、悬浮/焦点态与动画策略；弹出菜单锚定在触发框正下方并按最长选项自适应宽度（上限 560px、超高滚动），长设备名不再截断。
- **安装失败摘要可见化**：应用内 `.exe` 升级失败后持久化脱敏摘要与安装包目录，下次启动在「更新与诊断」显示失败卡片与「打开安装包目录」入口。

### 修复

- **Bangumi 302 / 合并条目串台根治**：失效 ID 与 `//` 合并条目强制拒收并清旧绑定；同系列前缀剥离与符号归一化后重新检索。
- **真实 API 空 `name_cn` 匹配**：真实 Bangumi 条目的 `name_cn` 常为空（如 `428735` / `454684`），此前被打分与命中判定直接判 0；现回退原名/别名打分并以原名展示，审计要求的 MyGO / Ave Mujica 自动重绑恢复。
- **空态主页静默巡检与退避**：串行巡检（单条 500ms、单次最多 5 条），失败持久化 `failureReason` 与 `1h → 6h → 24h` 指数退避，断网不阻塞主页交互。
- **便携版原地更新预检失败**：打包剔除 `NVIDIA Corporation` 驱动日志目录，交接白名单纳入 Flutter `native_assets.json`；正式产物应用内便携升级恢复可用。
- **自更新与缩略图清场顺序**：`apply()` 前经 `beforeShutdown` 等待缩略图 worker 释放本地文件句柄，再关闭播放器与侧车，避免 DLL 锁与句柄残留。

### 体验打磨

- **进度条缩略图**：精确帧 seek、latest-wins 单槽队列、快速拖动 2 秒桶与停稳 150ms 补发 1 秒精确桶；本集会话常驻并在切集、退空态、关开关、退出/更新四时机强制释放；章节气泡仅对 OP/ED 显示名称，正片段落仅显示时间码。
- **控制中心排版**：音频增益/声道、诊断摘要、增强链三卡槽拉开行距与卡片内距；「文字与时间轴」分段选中加粗；下拉触发与菜单统一 12px / w600，选中仅保留强调色区分。

### 合规

- 零新增运行时依赖与零新增第三方二进制；`packages/vela_core` 保持纯 Dart；官方 Manifest 仍锁定 AnimeJaNai 3.12.5，**TensorRT Runtime 与 RIFE 组件许可保持显式 `unresolved`**，零 rehost。

## [0.10.0] - 2026-12-04

> **v0.10.0 正式发布（2026-12-04）**：单实例与多开、启动队列聚合、洗版精确继承与历史无损迁移、主页封面有界缓存、防息屏、弹幕侧车生命周期与低内存模式、系统默认应用组件（版本线 `0.10.0+17`，tag `v0.10.0`，渠道沿用 `m5`）。
> 双包自动化门禁 1,110/1,110 通过（`vela_core` 332/332、`vela_desktop` 778/778，0 issues / 0 skip）；真机 A–D、管理员 `powercfg` 防息屏与安装/卸载文件关联均 PASS。

### 新增

- **单实例与多开**：Windows runner 在 Flutter 启动前以数据目录 + 会话互斥拦截第二实例，经回环 TCP（256 位随机 token）转发启动参数并激活原窗口，活锁、端点或 ACK 异常 1.8 秒内 Fail-Open。控制中心「允许双开（多实例）」持久化并镜像原生启动标记，下次启动即时生效。
- **启动批次聚合与目录拖放**：并发启动批次经 250 ms 聚合复用既有播放队列，按来件顺序去重追加；目录由后台 Isolate 流式展开（根目录下两层、单次最多 500 个视频、自然序），支持跨目录队列选集继续播放。
- **洗版精确继承与历史无损迁移**：`LocalWatchHistoryStore` 升级为 schema 2 版本化信封（临时文件原子替换、按路径串行写入、坏档 `.corrupt.bak`），v0.9.6 无信封旧档无损读入并自动平滑升版；历史与弹幕绑定按「16 MiB 哈希 → (bangumiId, 集号) → (seriesKey, 集号)」三级精确匹配，BDrip 洗版、挪目录、换组无缝继承进度；跨季、SP/OVA、同键冲突与多命中均拒绝猜测。
- **主页封面有界缓存与主页槽位**：封面缓存改为条数与总字节（默认 ≤32 MiB）双维 LRU，命中刷新访问序、文件名白名单防目录穿越、超过 720px 降采样、坏图自动清理；主页装配抽为可替换槽位接口，本版保持现有视觉不变。
- **防息屏**：播放期间经 `SetThreadExecutionState` 保持屏幕与系统唤醒，暂停、播完或退出即恢复；平台失败 Fail-Open，且在 Flutter 主 Isolate 调用。
- **字幕发现**：在 `sub-auto=fuzzy` 之外补设 `sub-file-paths`（Windows 为 `Subs;Subtitles;字幕`），未改动 `Fonts/` 与外挂字幕逻辑。
- **弹幕侧车生命周期与低内存模式**：侧车发布未尝试 `idle`、启动中 `starting`、运行中 `running`、已停止 `stopped`、外部服务 `external` 五态；默认模式开播按需单飞启动、切集屏蔽迟到绑定、回主页 / 关闭弹幕 / 空闲 5 分钟回收本实例子进程；低内存模式开播不自动联网匹配，仅手动搜索按需启停，空闲 60 秒回收。控制中心新增「低内存模式」开关与五态诊断行，脱敏诊断摘要只输出侧车状态名。
- **系统默认应用（NSIS 可选组件）**：安装器新增默认不勾选的「系统默认应用」组件，安装与卸载对称注册 8 种视频扩展名及 `Vela.Video` 能力项，并刷新 Shell 缓存。

### 修复与体验打磨

- 选集抽屉复用跨目录队列并显示对应数据文案；历史与绑定存储的坏档恢复不再误判正常旧档，仅截断或非法 JSON 才备份并 Fail-Open。
- 控制中心「允许双开（多实例）」与「低内存模式」说明收紧为单行、句末不带标点，避免窄窗口折行破坏排版。
- 打包清理补充 `*.exp`、`*.lib` 链接器中间产物，安装器与便携包不再携带构建符号副产物。

### 合规

- 零新增运行时依赖（复用既有 `crypto` / `path` / `http`）与零新增第三方二进制；`windows/runner/` 变更仅 `main.cpp`。AGPL-3.0 `danmu_api` 继续作为独立侧车进程经 HTTP 边界隔离，未混编入 Flutter 主体。

## [0.9.6] - 2026-12-04

> **音频系统升级、弹幕规则与高能辅助、桌面拖放与全方括号识别修复**（tag `v0.9.6`，版本线 `0.9.6+16`，产物 `Vela-Setup-m5.exe`、`Vela-m5-portable.zip`）。
> 双包自动化门禁 1,020/1,020 通过（`vela_core` 322/322、`vela_desktop` 698/698，0 issues / 0 skip）。

### 新增

- **独立音频控制与输出管理**：控制中心新增「音频」页签，支持输出设备热切换（不修改系统默认设备）、`100% / 150% / 200%` 音量增益上限与超限削波提示、夜间动态均衡、多声道下混补偿、倍速音调保护、声道布局及按设备记忆音频延迟（最多 64 台设备）。音量悬浮卡片同步提供增益动态上限、夜间均衡开关与设备快捷选择。
- **独占输出、源码直通与 10 段均衡器**：支持 WASAPI 独占模式（启用前二次确认，失败自动回退共享模式）与源码直通（启用前二次确认，自动旁路软件均衡并在非 `1.0x` 倍速下临时退回 PCM、恢复 `1.0x` 后还原）；提供原声 / 清晰人声 / 低音增强 / 影院 4 档预设及可展开的 10 段均衡器。
- **弹幕屏蔽规则中心与高能跳转**：支持关键词与正则表达式屏蔽、非法正则即时提示、一键「剧透防火墙」及原子持久化；进度条高能波峰悬停可预览最多 3 条热词胶囊，支持 `B` 键（可自定义重绑）跳转至下一高能波峰。
- **观影辅助与外观纹理**：播放轨道/倍速弹层新增「睡眠定时」（播完本集退出应用 / 系统休眠，开启后自动压制连播下一集并在结束前优雅保存进度与释放侧车资源）；外观设置新增主页背景「精密微纹 / 纯净」切换（OLED 纯黑模式保持纯黑）。

### 修复与体验打磨

- **Windows 拖放与空态全屏**：采用原生 OLE `IDropTarget` 结合 UIPI 消息放行修复资源管理器拖放加载，并支持悬停高亮反馈；空态全屏右上角补全「退出全屏」与关闭窗口按钮。
- **全方括号命名、黑屏封面兜底与视觉统一**：升级文件名语义解析器，准确提取 `[字幕组][番名 S2][集数]...` 结构消除重复匹配失败；封面抽帧加入亮度采样检测，纯黑片头自动顺延重抽；弹幕默认基准字号 `+2px`、默认行高调至 `1.35×`，清理全壳层残留硬编码旧蓝并统一跟随主题强调色。

### 合规

- 延续零 Rehost、零新增第三方二进制及原生透明合成基线。官方 Manifest 锁定 AnimeJaNai 3.12.5，3/3 组件 SHA-256 已核实，**TensorRT Runtime 与 RIFE 许可证字段仍为显式 `unresolved`**。

## [0.9.5] - 2026-12-03

> **M5.5 自由画质工坊、播放界面拆分与视觉打磨、E3 字幕增强**（tag `v0.9.5`，版本线 `0.9.5+15`，渠道 `m5`，产物 `Vela-Setup-m5.exe`、`Vela-m5-portable.zip`）。
> 双包门禁 914/914 通过（`vela_core` 276/276、`vela_desktop` 638/638，0 issues / 0 skip）。

### 新增

- **自由画质工坊**。`EnhancementPreferences` 升级至 schema v3，兼容 v1/v2 与原有三卡槽，默认保留「原画 / 超分 / 补帧 / 双擎」。最多可新增 5 个扩展槽，支持排序、克隆和脱敏 JSON 导入导出。删除当前槽后自动回到原画。默认 `5–9` 直达自定义槽，`0/1` 的紧急原画请求会排队执行。
- **纯 Vulkan 后处理**。无需 NVIDIA/TensorRT 即可使用去色带、锐化、缩放、色彩微调、HDR 色调映射与自备 `.glsl`。着色器缺失或编译异常时保持播放。`MpvPostProcessManager` 用基线快照还原播放器设置，在切回 S0、按住 `C` 对比或 R4 回落时清空着色器。
- **AI 槽进阶配置**。支持 `chain_1..3` 多条件链、一至三级模型串联、RIFE 调校、分辨率和帧率门槛及实验标记。解除范围保护、输入预缩放（按 AnimeJaNai 3.12.5 的百分比换算）、三级模型串联、重建滤镜链的 `[global]` 参数和带实时校验的 `[slot_N]` Raw INI 编辑均需二次确认。禁用裸 `mpv` `vf` 注入。
- **E3 字幕增强**。音字幕弹层支持双字幕同屏（`secondary-sid`）、字幕字号（`sub-scale`）和垂直位置（`sub-pos`）。默认从视频同目录的 `Fonts/` 加载字体（`sub-fonts-dir`），切离视频时清空并恢复默认行为，可在控制中心关闭。

### 修复与体验打磨

- **播放界面拆分**。`playback_osd_overlay.dart` 从 3,530 行缩至约 540 行，6 个子组件移至 `ui/osd/`。`EnhancementCoordinator` 通过独立 `ValueNotifier` 更新切槽、提示和忙碌状态，避免重建播放舞台与弹幕树。
- **界面统一**。统一 18/14/13/12/11 五级字号和 `VelaSettingRow`，修复滑块浮标截断、强调色和窄列折行，简化弹幕设置、控制中心和首页。底栏画质改为单行选项，超过 5 项时使用细滚动条，底栏右侧留出更多空间。播放顶栏展开时顶部弹幕平滑淡出，更新弹窗统一显示带 `v` 的版本号。

### 合规

- 延续零 Rehost、零新增第三方二进制及 ADR-001 Plan B 透明合成基线。发布包排除 AnimeJaNai、CUDA、TensorRT、RIFE 运行时、模型及 `.glsl`。官方 Manifest 锁定 AnimeJaNai 3.12.5，3/3 组件 SHA-256 已核实，**TensorRT Runtime 与 RIFE 许可证字段仍为显式 `unresolved`**。

## [0.9.4] - 2026-12-03

> **M5.4 可定制物理键与鼠控、外观个性化、MKV 章节与 OP/ED 跳过、按住对比原画、原生截图与延迟微调，以及 Bangumi 官图和播放顶栏打磨版**（tag `v0.9.4`，版本线 `0.9.4+14`，渠道沿用 `m5`，产物名 `Vela-Setup-m5.exe`、`Vela-m5-portable.zip`）。
> 双包自动化门禁实测通过（`vela_core` 246/246、`vela_desktop` 592/592，合计 838/838，0 issues / 0 skip）。

### 新增

- **物理键快捷键与鼠控**：40 项可配置快捷键，中文 IME 下优先按物理键识别，无硬件扫描码时使用安全回退映射。录键时优先用 `Esc` 取消，播放交互按 S-01 逐层退出。鼠标滚轮与双击动作可自定义。
- **七栏控制中心与外观个性化**：提供 5 套主题强调色、OLED 纯黑和减弱动画（Reduce Motion）。纯黑使用不透明 `#000000`，防止底层透出。统一使用 `VersionedFileStore` 保存版本化配置，串行写入并经 `.tmp` 原子替换，损坏配置备份为 `.corrupt.bak` 后回退。
- **章节、片头片尾与原画对比**：进度条以 `1px` 刻度标出 MKV 章节，悬停显示章节名。顶栏独立轻胶囊可跳过 OP/ED，支持自动跳过片尾，底栏零新增触点。按住 `C` 临时切到原画 S0，应用 150ms 防抖，失焦或切到后台时自动恢复原档位及其 RIFE 同步策略。
- **播放工具与弹幕避让**：`F12` 调用原生 `mpv` 截取视频帧。支持音轨和字幕延迟微调、拖放加载外挂音轨或字幕，以及 `0–240 px` 的弹幕底部安全边距。

### 修复与体验打磨

- **Bangumi 官图匹配**：从 `raw['infobox']` 提取别名和英文名，对季数后缀做归一化以精确匹配条目。遍历主页展示的全部近期系列并逐张回填匹配到的官方封面，未匹配项沿用视频帧。
- **播放态顶栏**：`CustomTitleBar` 使用连续 `72px` 影院暗幕渐变，底部 `24px` 点击可穿透到舞台。提亮副标题投影，提升顶排紧凑弹幕经过时的文字可读性。

### 合规

- 继续严守零 Rehost、零新增第三方二进制与 ADR-001 透明合成基线。官方 Manifest 仍锁定 AnimeJaNai 3.12.5，3/3 组件 SHA-256 已核实，**TensorRT Runtime 与 RIFE 许可证字段仍保持显式 `unresolved`**。

## [0.9.3] - 2026-12-03

> **M5.3 主页极简与零闪现封面、可控三卡槽增强（`双擎 / 超分 / 补帧`）、控制中心「基本与播放」重构与「关于 Vela」、起播/拖窗性能治理版**（tag `v0.9.3`，版本线 `0.9.3+13`，渠道沿用 `m5`，产物名 `Vela-Setup-m5.exe`、`Vela-m5-portable.zip`）。
> 已通过双包自动化门禁（`vela_core` 210/210、`vela_desktop` 522/522，0 issues / 0 skip）与真机 A–D 全项验收。

### 新增

- **支柱一 · 启动、加载与主页封面预加载提速**：
  - 16MB 局部 MD5 计算与 BYOR 运行时预检探测/哈希下沉后台 Isolate（`Isolate.run`），消除开片与预检时的 UI 线程阻塞；
  - 新增 `PlaybackLoadingOverlay` 非阻塞加载指示器与 `0ms` 舞台直进机制，叠加于原生视频孔洞上方展示当前打开阶段与标题；
  - Windows 窗口坐标、尺寸与最大化状态持久化及跨显示器安全边界回退（`WindowRectBounds`、`vela_settings.json`），支持居中启动；
  - 简化空态主页，新增按系列归并最近观看记录（`recent_watch_dedup.dart`）与离屏 `libmpv` 封面缩略图预加载缓存（`RecentThumbCache`）；弹幕默认滚动时长调整为 `12s` 并支持 OSD 弹幕控件即时联动。
- **支柱二 · 可控三卡槽增强（`双擎 / 超分 / 补帧`）与语义化**：
  - `vela_core` 新增 `EnhancementConfigurableSlot`（`upscale` / `interpolate` / `dualEngine`）、`EnhancementChainOption`、`EnhancementSlotBindings` 与 `QualityTierLabels`（全站统一为 `原画 / 超分 / 补帧 / 双擎`，清理 UI 与测试断言中的 `超分+补帧` 残余）；
  - `EnhancementRuntimeInspector` 与 `AnimeJaNaiQualityEngine` 扫描受管/BYOR 运行时可用链并校验引用模型文件；`EnhancementConfOverlay` 按三卡槽绑定生成独立 `vela_enhancement.conf` 覆写层，并比对挂载签名按需重建 `@aji` 滤镜链；
  - 控制中心「画质增强」接入三卡槽绑定卡片，经 `VelaPlayerController` → `VelaShellPage` → `ControlCenterOverlay` → `EnhancementCenterPane` 通过 `ValueListenableBuilder` 局部刷新，不触发播放舞台或弹幕整树重建；跨语义绑链后 OSD 维持语义档位显示，RIFE 音画同步仍取实际挂载链的 `usesRife` 能力。
- **支柱三 · 控制中心「基本与播放」重构与全局字体/画面比例/解码策略**：
  - `vela_core` 新增 `PlaybackPreferences`、`PlanBHwdecMode`、`ResolvedHwdecPolicy`、`VideoAspectPreset`、`AppFontPreset` 与 `AppFontConfig`，由 `AppSettingsStore` 原子持久化；
  - 控制中心「基本与播放」新增自动续播、最小化自动暂停、进度条缩略图预览开关、硬件解码开关与解码器选择（AI 增强激活时自动锁定 `nvdec` 防显存冲突，切回原画后自动恢复）、默认画面比例（同步接入 OSD 画面比例切换卡）及全局字体预设/自定义字体实时生效。
- **支柱四 · 控制中心「关于 Vela」与版本对齐**：
  - 新增 `AboutVelaPane`（展示 `VelaBrandMark`、版本号 `0.9.3`、检查更新、更新日志弹窗，以及项目主页/源代码/问题反馈/MIT 许可/第三方许可/致谢链接与诊断摘要直达入口）；
  - `app_version.dart` 与 `pubspec.yaml` 版本线对齐至 `0.9.3+13`（打包渠道常量保持 `m5`）。

### 修复与体验打磨

- **默认音轨未勾选修复**：`LibmpvPlanBPlayerBackend` 读取 mpv 实际 `aid` 与 `current-tracks/audio/id` 并加切集代次围栏，彻底根除默认音轨空心圆问题，同时支持同系列手选音轨/字幕记忆。
- **进度条缩略图预览提速与视觉收紧**：修复 `open()` 失败毒化状态机与 HEVC 10-bit 渲染事件漏报，启用 FFmpeg 快解参数并将 `renderWatch` 压降至 `50ms`，单帧解码提速 7.8×–17.7×（13–36ms）；卡片收敛至精致 `168×94` 并贴近底栏上方，拖动期间不闪白。
- **顶部弹幕防贴顶栏**：`DanmakuCanvasOverlay` 告别硬编码 `topPadding: 0`，改为非全屏 `54px` / 全屏 `24px` 顶部安全边距，顶部滚动与固定弹幕不再与顶栏齐平。
- **NVIDIA Plan B 解码与 D2 预设旁路同步**：N 卡下「自动推荐」直接对齐 ADR-001 走 `nvdec`，显式非 `nvdec` 切增强时等待解码器重协商防 `@aji` 撞帧，开新片清理过期 `_filterFailed`；预设路径超边界片源自动旁路 `原画` 并保证 OSD 胶囊、控制中心状态卡与引擎槽位三处一致。

### 合规

- 继续严守零 Rehost、零新增第三方二进制与透明合成基线；官方 Manifest 仍锁定 AnimeJaNai 3.12.5（3/3 组件 SHA-256 已核实，**TensorRT Runtime 与 RIFE 许可证字段仍保持显式 `unresolved`**）。

## [0.9.2] - 2026-12-02

> **M5.2 启动提速、Vela 自研弹幕引擎 v2、离线简繁与进阶样式、原地自更新与打包瘦身版**（tag `v0.9.2`）：空态冷启提速与居中 `VelaBrandMark` 共享元素平移、弹幕引擎 v2（互相关对齐 / 复读爆发聚类 / 万条 `< 2 ms` 分片窗 / `24 MB` 显存 LRU / 离线三档简繁）、Windows 应用内与本地 `.exe`/`.zip` 原地自更新、`danmu_api/node_modules` 瘦身（`-92%` 文件 / `-80%` 体积）与预算哨兵。
> 版本线 `0.9.2+12`，渠道沿用 `m5`（产物名 `Vela-Setup-m5.exe`、`Vela-m5-portable.zip`）。

### 新增

- **Vela 自研弹幕引擎 v2（智能对齐、聚类与高刷渲染）**：
  - `vela_core` 新增跨源高能波形互相关自动对齐、同义复读爆发聚类（`×N` 合并展示）与多维匹配置信度打分；
  - 桌面端渲染升级为分片与滑动时间窗查询（万条弹幕 `< 2 ms`）、`150ms` 预热与帧光栅配额控制，以及 `24 MB` 显存字节上限 LRU 精灵缓存。
- **离线三档简繁转换与弹幕设置深度打磨**：
  - 基于 `BYVoid/OpenCC v1.4.2` 字符映射表实现纯离线三档简繁转换（`转为简体（默认）` / `保持原文` / `转为繁体`），切换即时生效、零网络重拉；
  - 弹幕控制中心与浮层新增/细化弹幕区域、持续时间、行高、倍速跟随、三类轨道开关（滚动/顶部/底部）、描边与粗细、纯白护眼、字号/字重/不透明度调节与一键恢复默认。
- **Windows 原地自更新与实验版通道**：
  - 支持应用内自动更新检查与本地 `.exe`/`.zip` 原地升级，新增 Pre-release 实验版通道开关；
  - 全链路强制 `SHA256SUMS.txt` 校验；安装版支持覆盖升级，便携版采用防 DLL 锁同卷原子交接与失败回滚机制，100% 保护 `VelaDataDir` 与受管运行时目录。
- **打包体积与文件数预算哨兵**：
  - `packaging/package_windows.ps1` 增加便携/安装负载体积与文件数预算哨兵，超限即阻断打包。

### 变更

- **启动提速与品牌共享元素过渡**：
  - 空态主页延迟单飞预热 `libmpv`，诊断页 `libmpv-2.dll` SHA-256 改为懒算，降低冷启动阻塞；
  - 居中 `VelaBrandMark` 启动动画支持共享元素平滑落位空态主页 Hero，并移除空态顶栏重复 `Vela` 字样。
- **打包载荷深度瘦身**：
  - `packaging/package_windows.ps1` 对 `danmu_api/node_modules` 实施深度裁剪（`19,450 → 1,607` 文件 / `106.8 → 20.9 MiB`）。

### 合规

- 新增 `OpenCC`（**Apache-2.0**）字符映射数据登记（来源 `BYVoid/OpenCC v1.4.2` `STCharacters.txt` / `TSCharacters.txt`，许可文本位于 `packages/vela_core/LICENSE-OpenCC`，已在 `THIRD_PARTY_LICENSES.md` 登记）。
- 诊断一键复制脱敏摘要（`StartupDiagnosticsSummary` 单源输出）同步包含官方增强清单的动态 `unresolved` 许可计数。
- 继续严守零 Rehost、零新增第三方二进制与 `windows/runner` 透明合成零改动；官方 Manifest 仍锁定 AnimeJaNai 3.12.5（3/3 组件 SHA-256 已核实，TensorRT Runtime 与 RIFE 许可证字段仍为显式 `unresolved`）。

## [0.9.1] - 2026-12-02

> **M5.1 体验精修、弹幕引擎升级与缩略图预览版**（tag `v0.9.1`）：中文 IME 单键热键根治、弹幕 160Hz 丝滑度四联优化、弹幕自动匹配升级、独立纯 CPU 软解进度条缩略图预览与 12 项 UI/视觉打磨。
> 版本线 `0.9.1+11`，渠道沿用 `m5`（产物名 `Vela-Setup-m5.exe`、`Vela-m5-portable.zip`）。

### 新增

- **进度条悬停缩略图预览（零新增二进制 / 零干扰 CUDA）**：复用随包 `libmpv-2.dll` 在独立后台 Isolate 运行纯 CPU 软解离屏关键帧取帧器（`vo=libmpv` + `MPV_RENDER_API_TYPE_SW`、`hwdec=no`、`ao=null`、`sid=no`、`hr-seek=no`），配合 60–80ms 防抖、桶化内存 LRU、切集/关片自动取消释放与 `224×126` 16:9 贴边预览气泡，取帧中或不支持流 100% Fail-Open 回退时间气泡。
- **纯矢量品牌徽标与「星芒·极简扫光」启动动画**：基于 `docs/assets/icon.svg` 实现纯 Flutter `CustomPainter` `VelaBrandMark` 并统一应用于空态主页、控制中心与诊断/关于页；新增 `VelaStartupSplash` 纯矢量启动扫光（铺于不透明 `#0D0D0D` 底、窗口首帧可见后播放、并行初始化不拖慢冷启、带片源参数直开自动跳过、播完即销毁 `AnimationController`）。
- **Windows 非编辑态中文 IME 保护（零改 `windows/runner`）**：新增零依赖 `dart:ffi` `Win32ImeGuard`（`imm32.dll` `ImmAssociateContextEx`），由 `VelaShellPage` 监听全局 `FocusManager` 与应用恢复生命周期，在非编辑态自动取消残留组字并解绑 IME、进入任意 `TextField` 即时恢复中文输入，叠加 `PhysicalKeyboardKey` 与全单键 `!_isTextInputFocused()` 门卫，彻底解决微软拼音/搜狗拼音下按 `i`/`T`/`F`/`K`/`D`/`Space` 失效并弹候选框的问题。
- **弹幕系列级绑定与 Bangumi 联动自动匹配**：新增 `DanmakuSeriesBinding`（向后兼容持久化于 `vela_danmaku_bindings.json`），手动绑定同目录任意一集后切集自动复用 `bangumiId` 按集号拉取弹幕；`HttpBangumiSearchClient` 复用 `WindowsProxyResolver` 支持系统代理，Bangumi 命中回填中文名/原名/别名后静默补跑一轮匹配；后台远端总预算放宽至 12s，并加固 `MediaTitleSanitizer.parseEpisodeNumberFromLabel` 对 `S02E06`、`1x06`、`2-6`、全角与中文数字及合并集/特典的解析。

### 变更

- **弹幕流畅度四联优化**：`vela_core` 新增单调锁相时钟 `PlaybackClockPll`（`Stopwatch` 驱动，正常前向播放绝不回跳）；`DanmakuCanvasOverlay` 改为真 LRU 精灵淘汰（绝不误清在屏弹幕）、移除 `saveLayer` 并切 `FilterQuality.low`、按实际生命周期动态裁剪回看窗；`VelaPlayerController` 将高频进度与遥测拆至独立 `ValueNotifier`，消除播放期间顶层整树 Rebuild。
- **全站画质简白化与 R4 超边界一致性**：扩展 `slot_labels.dart` 单源输出 `原画` / `超分` / `补帧` / `超分+补帧`（覆盖底栏、画质卡、空态主页与控制中心「播放与字幕」页，底栏 Tooltip 精简为「画质增强」，画质卡新增「画质增强中控」直达入口）；移除播放舞台右上角冗余状态胶囊，由左侧警告 Toast + 底栏微角标 + 画质卡顶部紧凑提示条 + `i/T` + 诊断摘要一致承接；`switchQualitySlot` 统一接入 `EnhancementRangePolicy` 并在超边界时拒绝假成功、自动收敛 S0。
- **UI 布局与交互打磨**：底栏弹幕发送框宽窗绝对居中、窄窗平滑回退无溢出，「弹幕开关」与「弹幕样式设置」紧贴移至发送框左侧；选集抽屉改为顶栏下方悬浮圆角面板并同步隐藏底栏 OSD 与暂停水印；暂停 TV 水印去 Tooltip 并右移至 `right: 25`；空态顶栏常驻且隐藏返回/画中画按钮；播放态返回按钮左缘贴齐；控制中心顶部空白与顶部遮罩支持拖窗与双击最大化；`danmakuScaleWithScreen` 默认改为 `true` 且基准字号 +2px；全站中文字体统一 `Microsoft YaHei UI`（等宽区补中文回退）。
- **版本线**：`0.9.0+10` → `0.9.1+11`；打包渠道常量仍为 `m5`。

### 合规

- 继续严守零 Rehost、零新增第三方二进制（不引入 `ffmpeg.exe` 等外部工具）与 `windows/runner` 透明合成零改动；官方 Manifest 仍锁定 AnimeJaNai 3.12.5（3/3 组件 SHA-256 已核实，TensorRT Runtime 与 RIFE 许可证字段仍为显式 `unresolved`）。

## [0.9.0] - 2026-12-01

> **M5b 正式版**（tag `v0.9.0`）：官方源受管运行时下载器、断点续传、`7z` 合规解包与组件校验。
> 版本线 `0.9.0+10`，渠道沿用 `m5`（产物名 `Vela-Setup-m5.exe`、`Vela-m5-portable.zip`）。

### 新增

- **官方源受管运行时下载器**：基础超分包（S2 就绪）必选、RIFE 4.26（S1/S3 补帧）可勾选，支持增量补装缺失组件、不重复下载既有文件；`vela_core` 新增下载与发布契约（`enhancement_download.dart`：组件进度、任务状态、`ManagedRuntimeReleaseRecord` / `ManagedRuntimeIndex`、`EnhancementDownloadPolicy.selectComponents` 与磁盘预估）。
- **下载韧性**：`WindowsProxyResolver` 读取 Windows 系统代理（注册表 + 绕过列表）并在无代理时直连；支持 HTTP 302 跳转与 `Range` 断点续传——中断/重试后按已落盘字节续传，校验失败则整件重下。
- **空间预检与缓存回收**：`DiskSpaceProbe` 下载前预检目标磁盘余量，不足即明确拒绝并给出所需空间；`ManagedRuntimeStore` 提供陈旧版本运行时目录清扫（`sweepSupersededReleases`）、下载缓存清理与总占用统计。
- **受管增强面板**：控制中心「画质增强中控」新增受管运行时面板（组件勾选、下载/取消、进度、失败重试、缓存回收），与既有 BYOR 导入并列；面板仍走 Controller / `ValueNotifier` 单源状态。

### 变更

- **统一安装管线（方案 1A）**：`EnhancementInstallerService` 串起「预检 → 下载 → 逐组件 SHA-256 校验 → `7zr.exe` 解包 → 版本化目录入库」，BYOR 导入与官方源下载共用同一校验与 fail-open 口径；`SevenZipArchiveExtractor` 仅调用 `tools/7zr.exe`，不引入额外解压依赖，解包目标按版本化目录切换以规避运行中 `aji*.dll` / `nvinfer_11.dll` 的 DLL 文件锁。
- **下载器接线**：`EnhancementDownloader` 负责落盘、校验与续传，播放器 Controller 暴露下载/取消/重试入口，诊断摘要补齐受管运行时状态。
- **打包脚本**：`packaging/package_windows.ps1` 新增 `-SevenZrExe` / `VELA_7ZR_BIN`，`tools/7zr.exe` 必须同时通过 SHA-256 与字节数锁定才入包（`-PlanOnly` 输出 verified / mismatch / missing，mismatch 直接预检失败）；payload 卫生新增阻断 `*.7z`、`aji*.dll`、`nvinfer_*.dll`。
- **版本线**：`0.8.0+9` → `0.9.0+10`；安装器 `APP_VERSION` / `VIProductVersion` 为 `0.9.0` / `0.9.0.0`；打包渠道常量仍为 `m5`。

### 合规

- 随包新增 `tools/7zr.exe`（`7-Zip (r) 26.06 (x64)`，**Public Domain / LZMA SDK**）：通知见 `LICENSES/7zr-LZMA-SDK.NOTICE.txt`，`THIRD_PARTY_LICENSES.md` 第 3 节登记版本、来源与固定 SHA-256（`fe66e92b…8a4e`，`931328` 字节）；仓库本体仍不提交任何二进制。
- 官方 Manifest 仍锁定上游 AnimeJaNai 3.12.5 且仅记录元信息；组件逐项 SHA-256 校验通过后才入库，版本升降与回滚共用同一校验管线。
- TensorRT Runtime 与 RIFE 组件的许可证字段仍为显式 `unresolved`，继续**零 rehost**：官方 `.7z` 包在运行时按需下载，不进入仓库、安装器或便携包。

## [0.8.0] - 2026-12-01

> **M5a 正式版**（tag `v0.8.0` @ `009a61e`）：应用中控基座 + NVIDIA AI 增强（AJI 原生加速）合规运行时管理。
> 版本线 `0.8.0+9`，渠道 `m5`（产物名 `Vela-Setup-m5.exe`、`Vela-m5-portable.zip`）。

### 新增

- **Vela 控制中心**：居中分栏薄壳 + 左栏 5 个独立无壳面板（画质增强中控 / 播放与字幕 / 弹幕 / 常规与更新 / 诊断与关于），整体替换旧右侧设置抽屉与诊断抽屉；`Ctrl+Shift+D` 直达「诊断与关于」，`Esc` 沿「OSD 浮层 → 选集抽屉 → 控制中心 → `i/T` → 全屏」阶梯关闭，控制中心打开时播放快捷键与 `Ctrl+D` 搜索不再误触。
- **空载工作台**：拖放/打开视频、最近观看续播、增强状态胶囊与控制中心入口。
- **NVIDIA AI 增强（AJI 原生加速）**：`vela_enhancement.json` 隔离存储（`.tmp` 原子写 + 串行写 + 损坏恢复），BYOR 自备运行时只读预检（`aji*.dll` / `nvinfer_11.dll` / 模型 / conf），S0–S3 档位解析与 native-first 参数（TensorRT / native / 关闭自动回退），预检缺件或损坏时 100% fail-open 回 S0 并列出缺件。
- **超边界自动直通**：S1/S2/S3 下片源超出 540p–1080p 或 >31fps 时自动原画直通，并在播放器、增强胶囊、`i/T` 信息页与诊断摘要显式提示。

### 变更

- 诊断内容并入控制中心「诊断与关于」页，继续使用 `StartupDiagnosticsSummary` 单源脱敏与一键复制；旧 `settings_drawer.dart` / `diagnostics_drawer.dart` 下线，不保留双入口。
- 应用图标、安装器与卸载器保持一致；`vela_runtime.json` 的零盘符与 `danmu_api` 相对启动契约不变。
- 版本线 `0.7.2+8` → `0.8.0+9`；安装器 `APP_VERSION` / `VIProductVersion` 为 `0.8.0` / `0.8.0.0`。

### 合规

- 官方 Manifest 锁定上游 AnimeJaNai 3.12.5，仅记录元信息；3 个组件的文件名、字节数与 SHA-256 均已核实（3/3）。
- TensorRT Runtime 与 RIFE 组件的许可证字段仍为显式 `unresolved`（许可待核），不随包携带任何二进制/模型（零 rehost）。

## [0.7.2] - 2026-12-01

> **M4 补丁版**：修验收遗留的 OSD / 抽屉 `Esc` 交互、`i/T` 标题口径与异步回写竞态，换用正式应用图标；
> 渠道仍为 `m4`（产物名 `Vela-Setup-m4.exe`、`Vela-m4-portable.zip`）。

### 修复

- **OSD 浮层与设置抽屉交互**：播放设置抽屉支持 `Esc` 关闭，并接入 S-01 关闭阶梯（浮层 → 输入框失焦 → 抽屉 → `i/T` 面板 → 全屏）；按 `Ctrl+Shift+D` 拉起诊断抽屉或 `Ctrl+D` 拉起弹幕搜索前，自动收起已展开的 OSD 浮层。
- **`i/T` 媒体信息第 3 页显示（Minor #4）**：主标题与一键复制报告去除尾部视频扩展名（如 `.mkv`），与顶栏口径一致；原始文件名与 `MediaIdentity` 身份保持不变。
- **字幕异步回写守卫**：慢速 `sid` 读取不再覆盖用户已点选的字幕轨；外挂字幕文件框返回时若弹层已关闭，则安全放弃回写。
- **弹幕绑定缓存与诊断摘要加固**：绑定文件损坏恢复时保留冷启动期间的并发写入；启动 `.tmp` 清扫跳过正在进行的写入；脱敏「数据目录」行内置进 `StartupDiagnosticsSummary` 本体（启动错误页与诊断抽屉共享单一来源，不重复拼接）。

### 变更

- **应用图标**：`docs/assets/icon.svg` 导出 16/24/32/48/64/128/256 多尺寸 ICO，替换 Flutter 默认模板图标；运行窗口、任务栏/Alt+Tab、安装器与卸载器统一使用。
- **安装器图标**：`packaging/vela_installer.nsi` 增加 `MUI_ICON` / `MUI_UNICON` 与 `ICON_FILE` 定义，由 `packaging/package_windows.ps1` 传入绝对路径；图标缺失时打包直接失败。
- **渠道对齐**：`kAppReleaseChannel` 与打包渠道统一为 `m4`。

### 文档

- 新增 `docs/testing/v0.7.2-retest.md`：S-01 / S-06 回归、快捷键与设置抽屉 `Esc` 修复项、图标与版本核验、E2 / F1 / D3 真机记录位。
- Minor #6 正式接受（不修改，理由入档）；Minor #7 关闭（真键盘 S-03 已验证通过，按自动化/IME 伪影归档）。

### 工程

- 版本线 `0.7.1+7` → `0.7.2+8`；安装器 `VIProductVersion` 保持四段数字 `0.7.2.0`。

## [0.7.1] - 2026-12-01

> **M4 补丁版**：只修 v0.7.0 校园验收暴露的两项问题与验收文档，不含新功能。
> 渠道保持 `m4`（产物名 `Vela-Setup-m4.exe`、`Vela-m4-portable.zip`）。

### 修复

- **S-01 OSD 弹层关闭**：画质/倍速/弹幕样式等弹层支持 `Esc` 与点击外部关闭；关闭动作不再误触播放/暂停；`Esc` 顺序为「弹层 → 选集抽屉 → i/T 面板 → 退全屏」。
- **S-06 数据目录统一**：`vela_state.json`、`vela_danmaku_bindings.json`、`user-danmaku/`、`vela_settings.json` 共用 `LOCALAPPDATA → USERPROFILE\AppData\Local → TEMP` 解析；常规启动路径不变；诊断摘要/抽屉显示脱敏「数据目录」；启动时清扫孤立 `.tmp`。
- 修复『复制启动诊断摘要』误输出 `Instance of 'Future<String>'`，摘要本体恢复且 `数据目录:` 行独立成行。

### 文档

- 修正 v0.7.0 校园验收 B2（PiP 在标题栏、双击画面切全屏）、弹幕源配置路径与真键盘前置；新增 `docs/testing/v0.7.1-retest.md` 定向复测清单。

### 工程

- 版本线 `0.7.0+6` → `0.7.1+7`；双包 analyze 零告警，desktop 243 测试 / vela_core 50 测试，0 skip；`vela_core` 保持纯 Dart 零 Flutter/FFI。

## [0.7.0] - 2026-12-01

> **M4 正式版**：弹幕 C2 渐进加载、三层去重与绑定缓存落地；Bangumi 中文名回填；
> i/T 媒体信息三页面板与诊断入口收敛；增强槽位多链解析与增强时倍速锁定。
> 渠道 `m3` → `m4`（产物名 `Vela-Setup-m4.exe`、`Vela-m4-portable.zip`）。

### 新增

- **弹幕 C2 渐进加载**：本地弹幕先出（2.5s 预算），远端后台补充（5.5s 总预算）；多源并行分批流式返回；切集 generation 防串扰；侧车不可用不再自动弹搜索框。
- **弹幕绑定缓存**：(作品, 集) 维度缓存 `vela_danmaku_bindings.json`，手动绑定优先，原子落盘；二次打开同集秒加载。
- **三层弹幕去重**：精确/近似/跨源合并，自发弹幕永不合并；去重强度三档（关闭/标准/强力）。
- **流式搜索弹窗**：首源秒出、慢源折叠追加不跳顶、快速二次搜索丢弃旧批。
- **Bangumi 中文名**：顶栏/选集异步回填 `name_cn`；同文件夹系列缓存、SP/OVA 回退、手动改名持久化。
- **i/T 媒体信息面板**：文件声称 vs mpv 实测 / Plan B 渲染性能 / 标题识别·弹幕三页，一键复制；位深优先显示硬件像素格式。
- **增强与倍速**：`animejanai.conf` 全链解析；未知/失效槽位安全回落 S0；「允许增强时倍速」持久开关（默认关）——增强激活锁 1.0x、轻提示直达设置、会话级一次掉帧警告；槽位标签显示真实配置名。

### 变更

- 诊断入口由顶栏图标收敛至播放设置（含 `Ctrl+Shift+D`）。
- 本地文件名解析支持「标题 + 空格 + 末尾集号」（含年份/纯数字/续作防误伤）。

### 修复

- 首播中文名键漂移、远端弹幕重复合入、手动绑定竞态与冷启动覆写。
- 主页槽位芯片在抽屉展开时被裁切；字幕菜单回显当前 mpv 字幕轨。

### 工程

- 双包 analyze 零告警；desktop 218 测试 0 skip；vela_core 保持纯 Dart 零 Flutter/FFI。

- 版本线 `0.6.0+5` → `0.7.0+6`；渠道 `m3` → `m4`。

## [0.6.0] - 2026-11-30

> **M3 正式版**：在 rc.1 基础上完成学校 Intel 机 M3.4 验收（12 PASS / 0 缺陷）与本机自测
> （D3 无缝连播、A2/G2 脱敏导出）后发布。版本线与渠道切换为 `0.6.0` / `m3`
> （产物名 `Vela-Setup-m3.exe`、`Vela-m3-portable.zip`）；无预发布后缀，稳定版更新检查
> 不再跳过本版本。

### 交付概述

- **看番闭环**：选集队列抽屉、片尾无缝自动下一集、播放结束页与搜索引导。
- **启动诊断与脱敏摘要**：Vulkan / libmpv 启动预检、诊断报告脱敏导出。
- **设置与诊断分离**：播放设置与诊断面板独立入口。
- **OSD / 顶栏缩放**：顶栏、底栏与 OSD 按 B 站参考放大到约 1.2×。
- **许可合规**：AGPL-3.0 `danmu_api` 保持独立侧车进程 HTTP 隔离，随包附完整 AGPL 文本与修改清单。
- **验收**：学校机（Win10 1909 / HD530）M3.4 验收 12 PASS / 0 缺陷；本机 D3 / A2 / G2 自测通过。

### 变更

- 版本号 `0.6.0-rc.1+4` → `0.6.0+5`；发布渠道 `m3-rc1` → `m3`。
- 诊断报告抬头由陈旧的 “Stage 1 M2” 更正为 “Stage 1 M3”。
- README / Roadmap 版本状态与下载入口同步至 v0.6.0。

## [0.6.0-rc.1] - 2026-11-30

> **预发布（已于 2026-11-30 发布，tag `v0.6.0-rc.1`）**：M3 首个发布候选，
> 供学校机与本机验收；基线为 0.5.1+2（`m2-portable-r4`）。

### 新增

- **M3 看番闭环**：播放队列与片尾结束状态契约、选集队列抽屉、片尾交接 UI、无缝自动连播
  （下一集即时切换，开关并入播放设置）。
- **设置/诊断分离**：播放设置与诊断面板拆成两个入口，诊断改为从设置显式打开，
  不再与常用开关混排。
- **启动诊断**：启动前执行 Vulkan / libmpv 预检；Vulkan 初始化失败时提示可能占用
  Vulkan 堆的虚拟显示适配器（Oray / Bigmax 等）。
- **分发**：可复现的 Windows 打包流水线（NSIS 安装器 + 便携 zip + `SHA256SUMS.txt`），
  轻量更新检查（对照 GitHub Release 版本）。
- **弹幕**：侧车搜索加入总 deadline 与单源超时/熔断，避免单个慢源拖死整次搜索。

### 变更

- 顶栏、底栏与 OSD 按 B 站参考放大到约 **1.2×**；选集入口移至底栏动作区。
- 仅测试（experimental）超分槽位不再随观看历史自动恢复，回退时给出可见提示。
- 打包不再收录本机 `danmu_api/config/.env`，改为从上游 `.env.example` 生成
  仅回环的默认配置；PlanOnly 预检在构建前校验 notices、`LICENSES/`、
  侧车启动器、Node.js >= 20 与 runner 产物，并打印 libmpv 源文件 SHA256。
- 版本线与渠道切换为 `0.6.0-rc.1` / `m3-rc1`（产物名 `Vela-Setup-m3-rc1.exe`、
  `Vela-m3-rc1-portable.zip`）。

### 修复

- 全屏退出后 DWM 合成面未重新合成，导致画面残影/黑块（`380aeaa`）。
- 全屏退出后窗口未重新最大化，客户区未回到工作区（`6b42014`）。
- 片尾 UI 未锁存播放完成状态，结束提示会随遥测抖动闪回。
- 修复打包预检只在 staging 之后才发现静态输入缺失的问题（改为 PlanOnly 即失败）。

### 许可与合规

- 仓库补入 `LICENSES/AGPL-3.0.txt`（完整 AGPL-3.0 文本），并在 `LICENSES/README.md`
  说明随包移除 ANGLE `vulkan-1.dll` / `vk_swiftshader.dll` 的原因（ADR-001：必须加载
  显卡原厂 Vulkan ICD）。
- 打包预检的 `LICENSES/` 具名清单加入 `AGPL-3.0.txt`，缺失即阻断构建。
- `sidecars/danmu-api/README.md` 去掉本机盘符路径，统一用 `<RUNTIME_DIR>` 占位符。
