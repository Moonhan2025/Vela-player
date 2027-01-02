# Vela 历代版本导读

**截至 [v1.3.3](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.3.3)，2027-01-02。** 如果只想选片开看，请去该版发布页下载安装包；下面是为查变化保留的历史，而不是升级顺序。

## 先按你想做的事找

- **家里有 NAS，想把片子放进同一个库：** 看 [v1.0.0](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L337-L367) 的 WebDAV、Emby、Jellyfin 接入及直放限制，再看 [v1.3.0](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L36-L49) 怎样处理不完整的服务器扫描。
- **想把一季追完，别记错集：** [v1.1.1](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L254-L279) 讲在线连续播放，[v1.3.1](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L22-L35) 讲续看按钮怎样显示将要打开的集数。
- **片子能看，想调声音、字幕或画质：** [v0.9.6](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L572-L592) 看音频设备，[v0.9.5](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L593-L613) 看字幕、画质槽和 Vulkan 滤镜。普通后处理不等于 AI 补帧。
- **番表或在线来源慢：** [v1.1.8](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L132-L148) 讲元数据服务不可用时还能做什么，[v1.2.4](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L50-L62) 讲可离线浏览的随包番表；两者都不是离线下载整集。
- **维护源规则、排查回归：** [v1.1.7](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L149-L167) 与 [v1.1.8](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L132-L148) 记录规则和诊断；[v1.1.5](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L187-L194) 记录内部模块整理，不把重构写成新功能。

[查看逐版发行摘要与附件入口](RELEASES.md)

## 完整时间线

每行只挑一项你可能会用到的变化，不代替完整发布说明。**变更原文**指向固定提交的原始行，**发布页**指向当时的发行公告及附件。记录日取自仓库 CHANGELOG，发布日取 GitHub 的 published_at 并换算为北京时间（UTC+08:00）；两者不同也分别保留。

### 1.3.x｜从「接着看」到翻未来新番

| 版本 · 记录日 | 这一版能做什么 | 发布日 · 入口 |
|---|---|---|
| [v1.3.3](https://github.com/Moonhan2025/Vela-player/blob/v1.3.3/CHANGELOG.md#L12-L28) · 2027-01-02 | 升级或覆盖安装不再丢失自定义外置弹幕服务；修复本地移动重扫失联、WebDAV 403 与多缺项核验、诊断热键重绑及浅色模式下筛选与评分对比度。 | [2027-01-02](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.3.3) |
| [v1.3.2](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L8-L21) · 2027-01-02 | 查季度新番时可以向后翻到未来季度，按卡片上的爱心追番；播放时顶部弹幕不再被控制栏截掉。 | [2027-01-02](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.3.2) |
| [v1.3.1](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L22-L35) · 2027-01-02 | 从观看历史点进详情再返回，列表还停在刚才的位置；点「续看」或「重温」前，也能看清将要播放哪一集。 | [2027-01-02](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.3.1) |
| [v1.3.0](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L36-L49) · 2026-12-31 | 首页卡片把「看详情」和「接着看」分开了。即使同一路径换过影片版本，也会分别保护已有观看记录。 | [2027-01-01](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.3.0) |

### 1.2.x｜主题、发现、历史与搜索

| 版本 · 记录日 | 这一版能做什么 | 发布日 · 入口 |
|---|---|---|
| [v1.2.4](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L50-L62) · 2026-12-31 | 网络不通时可以翻随包的离线番表；搜索弹幕时，先返回的来源先显示，不必等最慢的那个。 | [2026-12-31](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.2.4) |
| [v1.2.3](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L63-L76) · 2026-12-31 | 同时保存观看进度时，不容易把同一条历史拆成两条；暂停后定位失败退回原处，弹幕也会跟着画面恢复。 | [2026-12-31](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.2.3) |
| [v1.2.2](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L77-L90) · 2026-12-30 | 「搜索」和「观看历史」有了自己的页面；正在播放时，Ctrl+K 仍打开轻量命令面板，不会把你带离画面。 | [2026-12-30](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.2.2) |
| [v1.2.1](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L91-L110) · 2026-12-27 | 片库里海报陆续加载时，列表不再为每张图重新排序；只有一个 WebDAV 来源时，服务恢复后也能在原窗口重试播放。 | [2026-12-27](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.2.1) |
| [v1.2.0](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L111-L131) · 2026-12-27 | 首页可以在大海报与网格之间切换；选集时，在同一详情页就能查角色、配音和关联系列。 | [2026-12-27](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.2.0) |

### 1.1.x｜在线追番、来源与弱网体验

| 版本 · 记录日 | 这一版能做什么 | 发布日 · 入口 |
|---|---|---|
| [v1.1.8](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L132-L148) · 2026-12-26 | Bangumi 连不上、也没有缓存时，仍可进入已安装的片源搜片选集；恢复联网后补简介和封面，不覆盖观看进度和手动绑定。 | [2026-12-26](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.1.8) |
| [v1.1.7](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L149-L167) · 2026-12-26 | 更多 Kazumi-Plus 规则能读出分集和播放地址；规则保存失败时，会说明真正的原因，不再一律提示刷新。 | [2026-12-26](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.1.7) |
| [v1.1.6](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L168-L186) · 2026-12-26 | 在线播放遇到短暂的网络波动，会先重试当前线路；窗口播放时也减少了画面闪黑。 | [2026-12-26](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.1.6) |
| [v1.1.5](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L187-L194) · 2026-12-25 | 这是一次内部整理：把首页续播和详情点播接到同一个播放入口，拆开难维护的大模块，不是新增一种播放方式。 | [2026-12-25](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.1.5) |
| [v1.1.4](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L195-L213) · 2026-12-23 | 已知总集数时，详情页不用等 Bangumi 返回整份分集表才能选集；刚启动就拖动窗口，也减少了卡顿。 | [2026-12-23](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.1.4) |
| [v1.1.3](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L214-L232) · 2026-12-23 | 搜索长系列时，先看首屏结果，关联作品随后补齐；遇到明显失效的播放线路会提前尝试其他线路。 | [2026-12-23](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.1.3) |
| [v1.1.2](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L233-L253) · 2026-12-22 | 部分规则可直接用接口返回的播放地址起播，省去等待内嵌网页的步骤；新规则支持不包括自定义脚本。 | [2026-12-22](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.1.2) |
| [v1.1.1](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L254-L279) · 2026-12-21 | 从首页接着看在线番剧后，下一集仍在队列里；手动切集优先沿用当前能播的线路。 | [2026-12-21](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.1.1) |
| [v1.1.0](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L280-L304) · 2026-12-20 | 「发现」「媒体库」「片源」移到同一工作台，从番剧详情可以选集、选线路，再开始播放。 | [2026-12-20](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.1.0) |

### 1.0.x｜本地和家庭服务器的番剧库

| 版本 · 记录日 | 这一版能做什么 | 发布日 · 入口 |
|---|---|---|
| [v1.0.1](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L305-L336) · 2026-12-16 | 续播默认往回 5 秒，五分钟内重开则保留原位置；找弹幕时，会区分正片季度、剧场版和特别篇。 | [2026-12-16](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.0.1) |
| [v1.0.0](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L337-L367) · 2026-12-16 | 本地目录、WebDAV、Emby 和 Jellyfin 可以放进同一个番剧库，按季选集、跨季连播；Emby/Jellyfin 此版只支持原片直放。 | [2026-12-16](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.0.0) |

### 0.10.x｜启动、文件队列与播放器手感

| 版本 · 记录日 | 这一版能做什么 | 发布日 · 入口 |
|---|---|---|
| [v0.10.8](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L368-L375) · 2026-12-12 | 如果更新上一版后觉得 SDR 画面变暗，这一版恢复了自动亮度映射。 | [2026-12-12](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.10.8) |
| [v0.10.7](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L376-L391) · 2026-12-12 | 拖进度条或暂停时可以对着缩略图找画面；更新与画质组件既可走官方源，也可选自设镜像。 | [2026-12-12](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.10.7) |
| [v0.10.6](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L392-L414) · 2026-12-08 | 想尽快进入主页，可以跳过启动动画；后台显卡复核推迟到首帧之后，减少开场时的停顿。 | [2026-12-08](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.10.6) |
| [v0.10.5](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L415-L443) · 2026-12-07 | 启动时先识别既有环境，把部分复查放到后台；配置并行加载，不用让下一步总等前一步做完。 | [2026-12-07](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.10.5) |
| [v0.10.4](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L444-L464) · 2026-12-07 | 「最近观看」换成竖版海报，封面和进度更好辨认；可选画质增强组件能改装到其他盘，不必挤占系统盘。 | [2026-12-07](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.10.4) |
| [v0.10.3](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L465-L492) · 2026-12-06 | 播放时鼠标不动，指针会随控制栏隐藏；低内存模式下，可以自己决定要不要减弱动画。 | [2026-12-07](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.10.3) |
| [v0.10.2](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L493-L518) · 2026-12-06 | 拔下耳机或锁屏时可以自动暂停；用配置备份迁移设置时，不必在新环境逐项重调。 | [2026-12-06](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.10.2) |
| [v0.10.1](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L519-L545) · 2026-12-05 | 长音频设备名在下拉菜单里不容易被截断；应用内安装更新失败后，下次打开能看到失败摘要并找到安装包。 | [2026-12-05](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.10.1) |
| [v0.10.0](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L546-L571) · 2026-12-04 | 把文件夹拖进播放器就能建立按自然顺序排列的队列；再次打开视频时，默认交给已有窗口，也可选择允许多开。 | [2026-12-04](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.10.0) |

### 0.9.x｜调画质、看弹幕、选音频

| 版本 · 记录日 | 这一版能做什么 | 发布日 · 入口 |
|---|---|---|
| [v0.9.6](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L572-L592) · 2026-12-04 | 在播放器里切耳机或扬声器，不必改 Windows 默认设备；不同设备的音频延迟可以各自记住。 | [2026-12-04](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.9.6) |
| [v0.9.5](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L593-L613) · 2026-12-03 | 不装 NVIDIA 的 AI 运行时，也能用 Vulkan 做锐化、去色带等后处理；这些滤镜不是 AI 补帧。 | [2026-12-03](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.9.5) |
| [v0.9.4](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L614-L634) · 2026-12-03 | 可按习惯重设 40 项快捷键，以及滚轮和双击的动作；开启中文输入法时也优先识别按下的物理键。 | [2026-12-03](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.9.4) |
| [v0.9.3](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L635-L668) · 2026-12-03 | 超分、补帧和两者同时开启有了各自的槽位；调整播放时的字体、画面比例和解码方式也有了集中入口。 | [2026-12-03](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.9.3) |
| [v0.9.2](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L669-L701) · 2026-12-02 | 来自不同来源的弹幕可以对齐、归并，并在本地转换简繁；Windows 安装版开始支持原地更新。 | [2026-12-02](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.9.2) |
| [v0.9.1](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L702-L724) · 2026-12-02 | 鼠标停在进度条上就能预览那一刻的画面；同一系列也可以复用弹幕绑定，减少重复匹配。 | [2026-12-02](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.9.1) |
| [v0.9.0](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L725-L749) · 2026-12-01 | 想用画质增强时，可以从控制中心按需下载运行时；下载中断后可以续传，已装组件不用全部重下。 | [2026-12-01](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.9.0) |

### 0.8.x｜控制中心与可选增强

| 版本 · 记录日 | 这一版能做什么 | 发布日 · 入口 |
|---|---|---|
| [v0.8.0](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L750-L772) · 2026-12-01 | 画质、字幕、弹幕和诊断统一放进控制中心；自备的 NVIDIA 增强组件不完整时，会回到原画并提示缺什么。 | [2026-12-01](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.8.0) |

### 0.7.x｜弹幕与操作细节

| 版本 · 记录日 | 这一版能做什么 | 发布日 · 入口 |
|---|---|---|
| [v0.7.2](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L773-L799) · 2026-12-01 | 按 Esc 能关掉播放设置；切换字幕时，较早返回的读取结果不再把刚选好的字幕改回去。 | [2026-12-01](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.7.2) |
| [v0.7.1](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L800-L818) · 2026-12-01 | 按 Esc 或点空白处可以收起播放浮层，不会顺手把视频暂停；观看记录、弹幕绑定和设置统一使用同一个数据目录。 | [2026-12-01](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.7.1) |
| [v0.7.0](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L819-L850) · 2026-12-01 | 本地弹幕先显示，远端来源再逐步补上；手动为一集选好的弹幕，下次打开同一集还能接着用。 | [2026-11-30](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.7.0) |

### 0.6.x｜选集、连播与首个候选版

| 版本 · 记录日 | 这一版能做什么 | 发布日 · 入口 |
|---|---|---|
| [v0.6.0](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L851-L872) · 2026-11-30 | 选集、片尾自动接下一集和播放结束页进入正式版；遇到启动问题时，可以单独打开诊断并导出脱敏摘要。 | [2026-11-30](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.6.0) |
| [v0.6.0-rc.1](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md#L873-L913) · 2026-11-30 | 这是发布候选版：先把队列选集、片尾连播、设置与启动诊断串起来，供当时的实机验收使用。 | [2026-11-30](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.6.0-rc.1) |

## 时间线之外的早期记录

以下三项是 GitHub 上实际存在的 **M2 渠道发布**。固定提交里的 CHANGELOG 没有这三段，所以不往原文件里补造版本或日期。

| 渠道 | 北京时间发布日 | 当时提供了什么 |
|---|---|---|
| [m2-portable-r4](https://github.com/Moonhan2025/Vela-player/releases/tag/m2-portable-r4) | 2026-11-29 | 0.5.1+2。更新随包许可与对应源码说明；公告明确运行时代码与 r2 一致。 |
| [m2-portable-r2](https://github.com/Moonhan2025/Vela-player/releases/tag/m2-portable-r2) | 2026-11-29 | 0.5.0+1。提供未签名安装器和便携包，支持 Vulkan 的 Windows x64 设备。 |
| [m2-portable](https://github.com/Moonhan2025/Vela-player/releases/tag/m2-portable) | 2026-11-29 | 早期 Windows x64 + Vulkan 便携包，随包带独立弹幕服务，不含 AnimeJaNai/RIFE 模型。 |

另有两个 **只有 tag、没有同名 GitHub Release 或本表版本段** 的对象：[v0.1.0](https://github.com/Moonhan2025/Vela-player/tree/f1a2287818b00857da51c7f822a1a26a2b4d271f)、[devtools-v0.5.0](https://github.com/Moonhan2025/Vela-player/tree/70e15f3669ed13d22e5752559e0f1cef03fa23be)。后者是工具标签，不作为播放器发版。

## 给维护者

此版基线共 **41 个具名 CHANGELOG 版本**（含 1 个 RC，不含空白 Unreleased），另有 3 个早期渠道 Release；两种口径分别是 41 和 44。以上发布链接按 [GitHub Releases](https://github.com/Moonhan2025/Vela-player/releases) 核对，版本与日期保留 [固定提交的 CHANGELOG](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/CHANGELOG.md) 口径。

[维护者发版模板](WRITING.md) · [本版完整日志](../../CHANGELOG.md) · [许可清单](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/THIRD_PARTY_LICENSES.md) · [上游来源与修改说明](https://github.com/Moonhan2025/Vela-player/blob/eab27404d7756b6c251ccf717838ee0a54b295cb/UPSTREAM.md)
