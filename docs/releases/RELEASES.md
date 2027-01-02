# Vela 历代发行记录

每版摘要摘录当时的主要交付，便于决定是否需要升级、定位某项变化或追溯问题。旧版不是现在的安装建议。这些回顾不改原 Release，不重复拼装安装包；发布页仍是该版本下载、校验、具体技术细节、许可和验收范围的来源。

[按使用场景及版本查找变化](HISTORY.md) · [完整更新日志](../../CHANGELOG.md) · [当前安装与使用说明](../GETTING_STARTED.md)

截至 v1.3.3，共 45 个公开发行记录，包含 41 个有日志的正式版、1 个发布候选及 3 个早期 M2 渠道。发行日期取 GitHub 的公开发表时刻并换算为北京时间；日志记录日不同的情况单独注明。

## v1.3.3｜守住外置弹幕与扫描恢复，补强浅色辨识度

正式发行 · 2027-01-02（北京时间）

- 自定义外置弹幕服务独立持久化至用户数据目录，升级或覆盖程序目录默认配置不再丢失并兼容迁移旧配置；同主机不同路径区分大小写。
- 修复本地移动后中断重扫失联与 WebDAV 子目录 403 阻断，保留自动防误删保护并新增用户主动「分批核对缺失」入口。
- 修复控制中心诊断快捷键重绑后旧热键误关、改进 OVA/NCOP 特殊剧集分组，并提升浅色模式下筛选按钮与详情评分/排名对比度。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.3.3) · [源码](https://github.com/Moonhan2025/Vela-player/tree/v1.3.3)

## v1.3.2｜界面做减法，日常找番和播放更清爽

正式发行 · 2027-01-02（北京时间）

- 首页、搜索、片库与历史减少重复入口；进度显示统一。
- 日历和季度选择更紧凑，发现卡片统一追番入口；详情优先显示已加载剧照。
- 环境光延续到其他页面；播放叠层更通透，修复切主题后旧通知重放。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.3.2) · [源码](https://github.com/Moonhan2025/Vela-player/tree/eab27404d7756b6c251ccf717838ee0a54b295cb)

## v1.3.1｜大番剧库更容易找片、选集和续看

正式发行 · 2027-01-02（北京时间）

- 返回历史列表时记住原来位置，续看和重温明确显示集数。
- 默认空格播放/暂停，Ctrl+K 保留命令面板；旧自定义按键不强制更改。
- 改善浅色/纯黑主题焦点，删除弹幕服务前先确认。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.3.1) · [源码](https://github.com/Moonhan2025/Vela-player/tree/3aabf8a3764b3290859fb10cb530821aa17d19c8)

## v1.3.0｜从正确剧集接着看，并保护已有来源和记录

正式发行 · 2027-01-01（北京时间） · 日志记录日 2026-12-31

- 首页可直接续看；遇到缺集停下，同一路径换版本不随便覆盖旧记录。
- 家庭服务器暂时离线或目录不全时保留来源；剧照优先显示当前可见正片。
- 默认只在 Vela 自己的 Vulkan 预检和播放进程中关闭 Overwolf，其他应用不受影响。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.3.0) · [源码](https://github.com/Moonhan2025/Vela-player/tree/c0e83d226389e7255dc21c828b7c750dd3277dcf)

## v1.2.4｜找番、换源、续播衔接更稳，网络不好也有退路

正式发行 · 2026-12-31（北京时间）

- 搜索可缩小范围，离线番表收录 2026 秋与 2027 冬 121 部 TV/网络动画。
- 改进作品匹配和选源，避免迟到的旧请求干扰当前剧集。
- 弹幕搜索逐源展示；更新与增强组件支持切换下载线路。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.2.4) · [源码](https://github.com/Moonhan2025/Vela-player/tree/574dd3fb9ef08fd29d6068b1fe55aaf5f90f7e38)

## v1.2.3｜保护观看记录，取消加载时不再卡住队列

正式发行 · 2026-12-31（北京时间）

- 减少并发保存造成的重复历史、错归属和配置被旧快照覆盖。
- 本地选集加载可异步取消；暂停状态定位失败回滚时刷新弹幕。
- 这版主要是可靠性与内部架构治理，没有新视觉功能。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.2.3) · [源码](https://github.com/Moonhan2025/Vela-player/tree/8ec5fa922b71358bb7a7bff5231b4222536bc57a)

## v1.2.2｜搜索与观看历史有独立主页面，选片与播放更稳

正式发行 · 2026-12-30（北京时间）

- 独立搜索、历史和重新排版的在线片源页，播放期间仍能用 Ctrl+K。
- 减轻自动连播与手动选片互相抢占，修复短集续播及单来源 WebDAV 重试。
- 修复暂停拖动时的弹幕同步、双字幕避让和若干反馈提示。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.2.2) · [源码](https://github.com/Moonhan2025/Vela-player/tree/1af606b99b7c636d2c3f6876ce09cf30f06c896e)

## v1.2.1｜改善大库浏览、连续切集和发现页的日常可靠性

正式发行 · 2026-12-27（北京时间）

- 历史保存、索引、封面回填、长分集列表更轻；追番支持超过 500 条后的分页读取。
- 连续切集减少弹幕限流；单源失败不牵连健康源，优化偏移与高能计算。
- 发现筛选、跨周及排行完善，修复 WebDAV 恢复与不完整扫描误判。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.2.1) · [源码](https://github.com/Moonhan2025/Vela-player/tree/6da5b2aaf281845c600410e2ab4f0617e43653c0)

## v1.2.0｜首页到播放统一主题与视觉语言

正式发行 · 2026-12-27（北京时间）

- 影院焦点/效率平铺可切换；浅、深、OLED 纯黑覆盖主要页面。
- 详情页集成选集、角色、配音、制作、关联系列与评分，滚动和转场更连续。
- 改善继续观看封面、播放器高能曲线和键盘焦点；版本不确定仍可从头或附近位置播放。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.2.0) · [源码](https://github.com/Moonhan2025/Vela-player/tree/3c9e91c869f62d445bd1eff789813bdf5e6be58b)

## v1.1.8｜Bangumi 断线时尽量保住查找、播放和已有个人数据

正式发行 · 2026-12-26（北京时间）

- 使用已装且可用来源时，资料服务故障不再强制阻塞开播；网络恢复补全空白资料而非覆盖人工记录。
- 季集身份判断、异名外挂、休眠恢复、配置回滚和片库扫描得到加固。
- 开发者可复用规则 SDK；原版所指 8 项 P1 与 3 项 P2 是当时核销范围。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.1.8) · [源码](https://github.com/Moonhan2025/Vela-player/tree/c1f12c6fea386c49fed2d569b1277dfdf9fdcbff)

## v1.1.7｜减少规则导入、选集与网络诊断误判

正式发行 · 2026-12-26（北京时间）

- 扩展 Kazumi-Plus 指定声明式规则表达能力，修正变量导致的选集错误。
- 保存失败显示实际原因，敏感凭据字段仍拒绝；正常自定义头与权限边界分开。
- 慢线路有独立诊断预算；TLS 失败走受约束的系统信任链路径，不放松证书验证。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.1.7) · [源码](https://github.com/Moonhan2025/Vela-player/tree/3d128063a3856cddd085f8e7c0b12df809b5bd07)

## v1.1.6｜减少播放黑闪、在线缓冲失败和资料查询等待

正式发行 · 2026-12-26（北京时间）

- 调整原生播放宿主尺寸策略与在线流缓冲，波动时先重试当前来源。
- 改善 Bangumi 分集请求、备用封面及自定义镜像诊断；自定义地址隔离。
- 弹幕服务可管理外置兼容端点，区分独立来源失败与缺少 WebView2。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.1.6) · [源码](https://github.com/Moonhan2025/Vela-player/tree/508a0b09155bea401c64e601bde5692ac9fcbd61)

## v1.1.5｜整理底层架构，给未来版本和维护打基础

正式发行 · 2026-12-25（北京时间）

- 本版以七域解耦及八组历史模块重构为主，原发行说明称不改变既有功能和界面视觉。
- 播放、番剧资料、规则、弹幕、壳层和工作台边界更清晰。
- 测试归并、架构门禁与历史回归是开发者侧主要变化，不是新增播放器特性。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.1.5) · [源码](https://github.com/Moonhan2025/Vela-player/tree/a699dc9708779a39b1d9fc11db003cafd0908ee0)

## v1.1.4｜打开播放与拖动窗口时少等一会儿

正式发行 · 2026-12-23（北京时间）

- 修复播放器浮层不消失、冷启动拖窗卡顿、在线规则列表和滚动条遮挡。
- Bangumi 分集迟到或超时时，允许按已有可用来源选集开播。
- 受保护安装目录更新前提示权限问题，改善特殊括号文件名识别。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.1.4) · [源码](https://github.com/Moonhan2025/Vela-player/tree/11e907f151583911ea3996d8495433611c74a210)

## v1.1.3｜扩展规则兼容，改善起播、系列搜索和弹幕匹配

正式发行 · 2026-12-23（北京时间）

- 补齐指定 Kazumi-Plus 声明式字段；持久等待失败的来源能早退，受限来源有明确的手动验证路径。
- 系列关系展开、剧照与别名搜索更准确，进出详情页更快。
- 高置信本集弹幕可正常加载和归档，不扩大为跨集无条件继承。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.1.3) · [源码](https://github.com/Moonhan2025/Vela-player/tree/8a961ece4ffb253e90873ef035852952f32ee117)

## v1.1.2｜更快挑选可用来源，减少搜索和换集时的错误

正式发行 · 2026-12-22（北京时间）

- 扩展指定 Kazumi-Plus 声明式规则能力与起播分段诊断。
- 优化选路、预热、旧赢家记忆及在线播放续播。
- 季号、剧场版、不同译名与多源弹幕的匹配与切集逻辑更完善。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.1.2) · [源码](https://github.com/Moonhan2025/Vela-player/tree/1fa2fee3ae60085fcb5df25a47b8c4639310d82a)

## v1.1.1｜连续在线追番更方便，长分集列表更轻

正式发行 · 2026-12-21（北京时间）

- 从首页续看也能衔接下一集，支持取消和换源。
- 分集列表虚拟化、剧照和番名显示修复，避免长列表拥挤与重复加载。
- 规则源可独立配置直连，增加网络诊断和更新回退；弹幕搜索与 WebView2 稳定性增强。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.1.1) · [源码](https://github.com/Moonhan2025/Vela-player/tree/e18f24c0939b0e8cf8d77e8c8a3c9ed0f28d04b1)

## v1.1.0｜从发现、规则选择到在线观看的流程正式成形

正式发行 · 2026-12-20（北京时间）

- 发现、片库、片源和影院式详情集中展示，可订阅可信外部规则仓库。
- 指定 Kazumi 规则兼容、失败换源及自动准备下一集；切换来源仍按本集弹幕匹配。
- 改善加载、刷新动画及弹幕服务启动；不代表内置任何内容来源。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.1.0) · [源码](https://github.com/Moonhan2025/Vela-player/tree/b2851d793906ae31f2e86f2182a49803152487ed)

## v1.0.1｜续播默认回看五秒，按自己的习惯调整

正式发行 · 2026-12-16（北京时间）

- 短时间重开继续原处，可自定义续播回退；按连续性或画质选择同集版本。
- 片尾建议下一集保留原位置；弹幕、封面匹配与备用来源更有保护。
- 快速切画质以最后选择为准，滤镜失败可恢复原画；安装界面与品牌也更新。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.0.1) · [源码](https://github.com/Moonhan2025/Vela-player/tree/79595f810a47e8d9249d19cd0e2121bc78d697de)

## v1.0.0｜电脑和家庭服务器的番剧进入同一个作品库

正式发行 · 2026-12-16（北京时间）

- 首页、番剧库、片源独立导航，两种首页布局及按作品选季、选集、选版本。
- 本地/WebDAV/Emby/Jellyfin 统一管理，支持单番音轨、字幕、画质与弹幕偏好。
- 离线弹幕、屏内点击和跨页搜索更方便；旧历史迁入 SQLite，详细限制见原说明。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v1.0.0) · [源码](https://github.com/Moonhan2025/Vela-player/tree/3506b180fcf50a46817f9f2ef37a9acd6b386457)

## v0.10.8｜修复 0.10.7 在部分宽色域 SDR 屏上的亮度回归

正式发行 · 2026-12-12（北京时间）

- 恢复 SDR 自动亮度目标，并保留正确 SDR/HDR 分类和手动覆盖；原文是同一彩条样本比较。
- 继承上一版的拖动预览、下载线路和打开失败保护，不算又新增一遍。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.10.8) · [源码](https://github.com/Moonhan2025/Vela-player/tree/20deeee06cef02be0452dfbe154e37045815b73e)

## v0.10.7｜拖动进度条时能连续预览，下载与开片更灵活

正式发行 · 2026-12-12（北京时间）

- 进度条拖动、悬停和点击能显示对应画面。
- 应用与画质组件共用下载源；修正部分宽色域 SDR/HDR 判定。
- 启动动画为实际视频让路，打开失败保留旧进度与队列；后续 0.10.8 有 SDR 热修，见后续版本。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.10.7) · [源码](https://github.com/Moonhan2025/Vela-player/tree/73e162eddd53e15208f2194b31bb971632e7ab5a)

## v0.10.6｜开屏、首页和进入播放时的过渡更轻

正式发行 · 2026-12-08（北京时间）

- 验证过的机器复启延后环境复核，可跳过启动动画；指定样本计时见原说明。
- 黑曜石暗码主页与影院熄灯转场，支持按整个系列修正 Bangumi 匹配。
- 字幕延迟与字号快捷调节、播放结束页等进一步统一。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.10.6) · [源码](https://github.com/Moonhan2025/Vela-player/tree/f2d8cef2fb498056608efcab1c9c7802e93c0875)

## v0.10.5｜缩短已验证机器的复启等待，整理字幕与宽屏布局

正式发行 · 2026-12-07（北京时间）

- 把非必要初始化推迟到首帧后；原说明的提速数字仅属当时同机样本。
- 独立字幕/倍速操作，宽屏最多 10 张海报；切窗和画中画细节修整。
- 修复环境光开关逻辑与控制中心的一致性。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.10.5) · [源码](https://github.com/Moonhan2025/Vela-player/tree/1a8b444189c6809f947f9f14640e3b7c852391b0)

## v0.10.4｜最近观看大海报更好找，增强组件可选择存储盘

正式发行 · 2026-12-07（北京时间）

- 响应式竖版海报墙，窗口与画中画还原更稳。
- 受目录安全护栏保护，可更改增强组件保存位置。
- 混拼、多别名、繁体番名匹配和中文用语更友好；脱敏诊断仍保留。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.10.4) · [源码](https://github.com/Moonhan2025/Vela-player/tree/1932a56e57b72c295ab1b4a28e33aad659188c78)

## v0.10.3｜原地更新与播放交互进一步收口

正式发行 · 2026-12-07（北京时间） · 日志记录日 2026-12-06

- 播放界面隐藏时可自动隐藏指针，顶栏增加截图按钮。
- 更新进度显示速率，安装版原地升级支持静默安装；失败提供后续入口。
- 合并减动画设置，修复画中画偶发冻结、弹幕与诊断显示问题。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.10.3) · [源码](https://github.com/Moonhan2025/Vela-player/tree/18ac9b4e0989ce4a48844a77b7209fec3a97879d)

## v0.10.2｜补齐耳机断开、续播队列与设置备份的常见场景

正式发行 · 2026-12-06（北京时间）

- 拔耳机、切设备或锁屏时自动暂停；正片连播默认跳过非正片。
- Ctrl+K 命令面板，配置和观看记录可脱敏导出，导入失败会回滚。
- 截图可同步复制，首页静态环境光与控制中心细节改善。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.10.2) · [源码](https://github.com/Moonhan2025/Vela-player/tree/2f74231b112513695ba229a98ff6dfd5122229fa)

## v0.10.1｜修复封面串台、更新中断和预览拖动体验

正式发行 · 2026-12-05（北京时间）

- 修复同系列前缀误配与便携升级遗漏文件，匹配失败可在后台重检。
- 拖动预览更跟手，停稳后补精确画面，退出释放缓存。
- 统一控制中心下拉菜单和卡片排布。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.10.1) · [源码](https://github.com/Moonhan2025/Vela-player/tree/4a06d7860e5f1741ac2977784a43a2c2d9e28e11)

## v0.10.0｜单实例、批量开片、换版记忆与按需弹幕后台

正式发行 · 2026-12-04（北京时间）

- 资源管理器选择多集或拖入文件夹可按顺序连播；文件关联可选。
- 同一作品确认身份后，换压制组/版本能按当时策略续接记录和偏好。
- 不需要弹幕时后台停止，低内存模式、字幕同目录发现和电源管理完善。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.10.0) · [源码](https://github.com/Moonhan2025/Vela-player/tree/e777e88aca96e84d3d71da3228d5b7ab38b553be)

## v0.9.6｜原生音频控制和弹幕屏蔽能力补齐

正式发行 · 2026-12-04（北京时间）

- 选择输出设备、均衡、夜间模式、下混、延迟等音频选项。
- 关键词、正则屏蔽与高能波峰跳转，新增睡眠定时。
- 修复 Windows 拖放、方括号文件名与纯黑片头封面。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.9.6) · [源码](https://github.com/Moonhan2025/Vela-player/tree/15c3dc28ae55971a8b4b4f9b0d268cf6d571c7c9)

## v0.9.5｜自定义画质槽和无需 RTX 的 Vulkan 后处理加入播放器

正式发行 · 2026-12-03（北京时间）

- 最多新增五个画质槽，可挂自备着色器；AI 运行链与普通后处理分开。
- 支持双字幕、同目录字体及基础大小/垂直位置调整。
- 统一字号、设置行与顶栏弹幕避让；高风险增强修改需确认。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.9.5) · [源码](https://github.com/Moonhan2025/Vela-player/tree/dd76bdcf3983a9262bcfacdf1bcba177d25c6df3)

## v0.9.4｜常用观影控制与个性化设置集中完善

正式发行 · 2026-12-03（北京时间）

- 40 项快捷键可改，鼠标操作可配，新增主题强调色、OLED 纯黑和减动画。
- 支持 MKV 章节/片头片尾、按住 C 对比原画、截图与音字幕微调。
- 改善最近观看官图和顶栏可读性；章节跳过不等于内容识别。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.9.4) · [源码](https://github.com/Moonhan2025/Vela-player/tree/cfb12eb6b99ce39ec285a45ce53f1cd2c33845f7)

## v0.9.3｜主页简化，打开文件时把部分检查放到后台

正式发行 · 2026-12-03（北京时间）

- 最近观看按系列归并，记住窗口状态，预缓存封面。
- 三个增强档位可以分别绑定链路，新增基础播放和关于页面。
- 优化缩略图、音轨字幕默认项及顶部弹幕安全边距。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.9.3) · [源码](https://github.com/Moonhan2025/Vela-player/tree/fe92321fdc385bb3850b7d67aa1a21a46397fa30)

## v0.9.2｜弹幕对齐、离线简繁、自更新与包体优化

正式发行 · 2026-12-02（北京时间）

- 按高能波形估计不同来源偏移，支持折叠刷屏与精细弹幕样式。
- 内置离线简繁转换；支持 Windows 原地自更新并先校验。
- 弹幕后台依赖和包体缩减数据为原版本发布者记录，不是现在实测。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.9.2) · [源码](https://github.com/Moonhan2025/Vela-player/tree/70e9417fadde07287ea70a46ba938ef30dd0df59)

## v0.9.1｜进度条有画面，中文输入法不再妨碍常用快捷键

正式发行 · 2026-12-02（北京时间）

- 增加 CPU 后台解码的缩略图预览，改善中文输入法与快捷键。
- 调整高刷新弹幕时钟与缓存；手动弹幕匹配记忆和番名搜索改善。
- 矢量图标、新启动过渡与多项中文交互精修。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.9.1) · [源码](https://github.com/Moonhan2025/Vela-player/tree/c66e3d4fb43746d7b2bdf9343527a08e8f143b08)

## v0.9.0｜可从控制中心按需下载画质增强组件

正式发行 · 2026-12-01（北京时间）

- 基础超分、可选 RIFE 按需安装，已校验的文件无需重复下载。
- 支持系统代理、断点续传、磁盘预检及旧版本清理。
- 组件校验后才入库，异常退回原画；适用硬件限制见原文。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.9.0) · [源码](https://github.com/Moonhan2025/Vela-player/tree/1e8f83dae633a1df85cbae830b6c953684aa144c)

## v0.8.0｜推出控制中心并可导入已有 AI 增强运行时

正式发行 · 2026-12-01（北京时间）

- 画质、播放与字幕、弹幕、更新、诊断集中设置。
- 本地 AnimeJaNai 运行时可只读导入检查，支持多个画质档位。
- 超出增强适用范围或缺组件时，安排退回原画并提示。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.8.0) · [源码](https://github.com/Moonhan2025/Vela-player/tree/009a61e93c9d3cdc39868800bef7f96c3a18130b)

## v0.7.2｜完善应用图标、弹层返回和并发保存细节

正式发行 · 2026-12-01（北京时间）

- 窗口、任务栏和安装器换上正式 Vela 图标。
- Esc 逐层关闭，打开新面板前收起原浮层。
- 修复慢速加载覆盖手选字幕轨、弹幕绑定并发写入等问题。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.7.2) · [源码](https://github.com/Moonhan2025/Vela-player/tree/ba437fbf45778f758e9d22e30977d075cc00166b)

## v0.7.1｜避免弹层关闭误触暂停，统一用户数据目录

正式发行 · 2026-12-01（北京时间）

- Esc/点击空白处可直接关闭画质等浮层。
- 安装和便携版共享用户目录；修复脱敏诊断复制格式。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.7.1) · [源码](https://github.com/Moonhan2025/Vela-player/tree/3fcb1d194d6896d9aa3b8b6d1b3b65fb44938faf)

## v0.7.0｜弹幕渐进加载、记忆和多来源去重走向完整

正式发行 · 2026-11-30（北京时间） · 日志记录日 2026-12-01

- 先出本地弹幕、再逐批补远端；提供去重档位，记住手动绑定。
- 自动补中文番名，媒体信息面板显示实测值和弹幕状态。
- 解析画质增强链，默认对增强倍速施加保护。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.7.0) · [源码](https://github.com/Moonhan2025/Vela-player/tree/7a76e0dee550872f3c35d0f188296f4fdc136bee)

## v0.6.0｜首个正式语义版本，把开片、选集到播完的闭环打通

正式发行 · 2026-11-30（北京时间）

- 同目录自然序选集与自动下一集，片尾结束页。
- 增加启动预检、脱敏诊断、较大控件及独立安装器/便携包。
- 原发布记录是在指定 Win10/Intel HD 530 低配机器通过 12 项实机验收，不能外推所有硬件。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.6.0) · [源码](https://github.com/Moonhan2025/Vela-player/tree/17f0bf3ffe710625ab0dae95e7a122024a1908ff)

## v0.6.0-rc.1｜历史候选版：用于连播与独立分发流程的实机验收

预发布候选 · 2026-11-30（北京时间）

- 选集、自动下一集、结束页和独立诊断入口。
- 加入启动环境预检及弹幕单源失败容错，改善全屏退出与窗口还原。
- 预发行测试用途，不是日常正式版。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/v0.6.0-rc.1) · [源码](https://github.com/Moonhan2025/Vela-player/tree/8ecc443ea4a9700a32433b4ecdbf911e682eb36b)

## m2-portable-r4｜历史 M2 r4：重点是第三方许可补齐与版本标记

早期渠道 · 2026-11-29（北京时间）

- 原说明运行时代码与 r2 一致；继承当时安装、回环服务和退出回收行为。
- 新增许可文本与上游源码位置说明，版本 0.5.1+2。
- 未签名、无自动更新，不能与后来的完整产品混淆。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/m2-portable-r4) · [源码](https://github.com/Moonhan2025/Vela-player/tree/c6b74f386f14e391d4d626aa14437860a8c81604)

## m2-portable-r2｜历史 M2 r2：解决首帧、弹幕后端和退出资源占用

早期渠道 · 2026-11-29（北京时间）

- 修正首帧宿主、旧 Intel 驱动回退、单实例和弹幕单源超时。
- 提供单文件安装/便携包（0.5.0+1），退出回收侧车；旧版本反馈格式见档案。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/m2-portable-r2) · [源码](https://github.com/Moonhan2025/Vela-player/tree/b377e93d2e359a91a0df30533e768c4a56262b32)

## m2-portable｜历史 Stage 1 M2 便携分发测试

早期渠道 · 2026-11-29（北京时间）

- 提供 Windows x64/Vulkan 基础播放便携包和独立弹幕侧车。
- 默认原画，不包含 AI 增强运行环境；在线弹幕依赖网络。
- 旧下载命令作为历史原件保存，不作为当下安装指引。

[原发布说明、附件、限制与许可](https://github.com/Moonhan2025/Vela-player/releases/tag/m2-portable) · [源码](https://github.com/Moonhan2025/Vela-player/tree/a9f2b82c9cb1ebb50aee7de340c05f775bac4e86)

## 仅有标签的历史对象

- [v0.1.0](https://github.com/Moonhan2025/Vela-player/tree/f1a2287818b00857da51c7f822a1a26a2b4d271f)

- [devtools-v0.5.0](https://github.com/Moonhan2025/Vela-player/tree/70e15f3669ed13d22e5752559e0f1cef03fa23be)

二者没有同名公开 Release。本页不推断历史安装包。
