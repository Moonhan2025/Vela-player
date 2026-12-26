// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';
import '../workspace/workspace_transition.dart';
import 'control_center_widgets.dart';

/// The left-rail destinations of the Vela control centre.
enum ControlCenterSection {
  playback,
  startup,
  appearance,
  video,
  enhancement,
  audio,
  subtitles,
  danmaku,
  shortcuts,
  library,
  network,
  updatesAndDiagnostics,
  about,
}

extension ControlCenterSectionInfo on ControlCenterSection {
  String get label => switch (this) {
    ControlCenterSection.enhancement => '画质增强',
    ControlCenterSection.playback => '播放',
    ControlCenterSection.startup => '启动与窗口',
    ControlCenterSection.video => '视频',
    ControlCenterSection.subtitles => '字幕',
    ControlCenterSection.library => '媒体库与历史',
    ControlCenterSection.network => '网络与数据源',
    ControlCenterSection.audio => '音频',
    ControlCenterSection.danmaku => '弹幕',
    ControlCenterSection.shortcuts => '操作与快捷键',
    ControlCenterSection.appearance => '界面与外观',
    ControlCenterSection.updatesAndDiagnostics => '更新与诊断',
    ControlCenterSection.about => '关于',
  };

  String get keywords => switch (this) {
    ControlCenterSection.playback => '自动续播上次位置 连播下一集 自动暂停 最小化 锁屏 断开 预览 进度条 缩略图 跳过片头 片尾 非正片',
    ControlCenterSection.startup => '双开 启动动画 低内存 默认应用 多实例',
    ControlCenterSection.appearance => '字体 主题 首页 布局 背景 强调色 黑色 OLED 动画',
    ControlCenterSection.video => '硬解 硬件解码 画面比例 截图 倍速 槽位',
    ControlCenterSection.enhancement => '超分 补帧 RIFE 模型 运行时 性能',
    ControlCenterSection.audio => '声音 输出 音量 声道 均衡器 音轨语言',
    ControlCenterSection.subtitles => '字幕语言 字体 Fonts',
    ControlCenterSection.danmaku => '弹幕源 密度 透明度 屏蔽 缓存 代理 离线',
    ControlCenterSection.shortcuts => '鼠标 键盘 快进 快退 热键',
    ControlCenterSection.library => '最近观看 记录 番剧库 封面 备用来源 隐私 重置自动匹配 Bangumi',
    ControlCenterSection.network => '网络 代理 直连 镜像 Bangumi 缓存',
    ControlCenterSection.updatesAndDiagnostics => '升级 日志 检查更新',
    ControlCenterSection.about => '版本 许可 开源',
  };

  IconData get icon => switch (this) {
    ControlCenterSection.startup => Icons.power_settings_new_rounded,
    ControlCenterSection.video => Icons.ondemand_video_rounded,
    ControlCenterSection.library => Icons.video_library_outlined,
    ControlCenterSection.network => Icons.public_rounded,
    ControlCenterSection.subtitles => Icons.closed_caption_outlined,
    ControlCenterSection.enhancement => Icons.auto_awesome_rounded,
    ControlCenterSection.playback => Icons.play_circle_outline_rounded,
    ControlCenterSection.audio => Icons.graphic_eq_rounded,
    ControlCenterSection.danmaku => Icons.forum_outlined,
    ControlCenterSection.shortcuts => Icons.keyboard_outlined,
    ControlCenterSection.appearance => Icons.palette_outlined,
    ControlCenterSection.updatesAndDiagnostics => Icons.system_update_alt_rounded,
    ControlCenterSection.about => Icons.info_outline_rounded,
  };
}

typedef SettingsMatch = ({ControlCenterSection section, String target, String? fallback});

// Search the labels without mounting hidden panels or reading user data.
// Each group heading also anchors options hidden by a prerequisite.
const _groups = <ControlCenterSection, Map<String, List<String>>>{
  ControlCenterSection.playback: {
    '续播与连播': ['自动续播上次位置', '续播回退', '多版本选源', '自动连播下一集', '自动连播跳过非正片', '自动跳过片头 / 片尾'],
    '自动暂停': ['窗口最小化时自动暂停', '音频设备断开时自动暂停', '锁屏或系统休眠时自动暂停'],
    '进度条': ['进度条缩略图预览'],
  },
  ControlCenterSection.startup: {
    '启动与资源占用': ['允许双开', '跳过启动动画', '低内存模式', '减弱动画', '系统默认应用', '打开 Windows 设置'],
  },
  ControlCenterSection.appearance: {
    '界面字体': ['全局字体'],
    '强调色': [],
    '显示与纹理': ['表面主题', '跟随系统', '视觉画质档位', '主页背景纹理', '主页封面环境光微渗色'],
    '工作台': ['导航布局', '首页布局', '默认启动页', '极简模式隐藏顶栏'],
  },
  ControlCenterSection.video: {
    '解码与显示': ['允许增强时倍速', '硬件解码', '默认视频画面比例', '截图包含字幕', '截图同时复制到系统剪贴板'],
    '当前活动槽位': ['画质方案', '超分 / 补帧', '倍速锁'],
  },
  ControlCenterSection.enhancement: {
    'NVIDIA AI 增强': ['启用 NVIDIA AI 增强'],
    '画质档位': [],
    '增强链配置': ['新建方案', '导入 JSON', '克隆内置预设'],
    '组件来源': [
      '官方内置组件', '本地自备目录', '清理下载缓存', '更改位置', '增量补装 RIFE 4.26',
      '卸载官方组件', '清理旧目录释放空间', '官方组件下载与安装进度',
    ],
    '本地自备目录': ['导入自备目录', '移除绑定，恢复原画', '一键重新检测'],
    '预检缺件对照表': [],
  },
  ControlCenterSection.audio: {
    '音轨选择': ['默认音轨语言'],
    '输出设备': [],
    '增益与声道': ['音量上限', '声道布局', '多声道下混补偿', '倍速音调保护'],
    '独占与直通': ['WASAPI 独占模式', '源码直通'],
    '软件音效': ['夜间动态均衡', '音频延迟', '10 段均衡器'],
  },
  ControlCenterSection.subtitles: {
    '语言与字体': ['默认字幕语言', '自动加载同目录 Fonts 字体'],
  },
  ControlCenterSection.danmaku: {
    '弹幕显示': ['显示弹幕', '繁简转换', '自动时间轴对齐', '复读爆发合并'],
    '屏内互动与显示': ['屏内直点弹幕', 'HDR 弹幕亮度自适应', '自适应强度'],
    '显示与排版': [
      '显示区域',
      '不透明度',
      '持续时间',
      '行高',
      '底部避让边距',
      '跟随视频倍速',
      '弹幕字号',
      '弹幕速度',
      '弹幕随屏幕缩放',
      '防挡字幕',
    ],
    '离线弹幕缓存': ['容量上限', '一键清理'],
    '弹幕服务与来源': ['添加外置弹幕服务', '外置服务地址', '备注名称（可选）', '添加外置服务', '测试连通性', '切换为当前'],
    '弹幕网络代理': ['代理模式', '代理地址'],
    '过滤与去重': ['滚动', '顶部', '底部', '彩色', '高级', '去重强度'],
    '字体与描边': ['纯白护眼', '描边', '描边粗细', '弹幕字体', '粗体', '重墨', '45°投影', '一键恢复默认'],
    '屏蔽规则中心': ['剧透防火墙', '添加规则', '正则', '屏蔽关键词', '屏蔽正则'],
  },
  ControlCenterSection.shortcuts: {
    '操控偏好': ['长按临时倍速', '鼠标滚轮动作', '画面双击动作'],
    '快捷键绑定': ['全部恢复默认'],
  },
  ControlCenterSection.library: {
    '最近观看': ['观看历史'],
    '番剧信息与封面': ['使用备用封面来源', '重置自动匹配'],
  },
  ControlCenterSection.network: {
    '全局网络代理': ['跟随系统代理', '全部直连', '自定义代理'],
    '流媒体规则源网络': ['规则源始终直连', '跟随全局代理'],
    '访问加速 · Bangumi 数据源': ['官方源 (api.bgm.tv)', '自定义 HTTPS 地址', '官方优先 · 超时自动切换备用镜像'],
    '封面图加速': ['跟随自定义或备用镜像'],
    '规则仓库加速': [],
    '连通性检测与缓存': ['测试 Bangumi 连通性', '发现页本地缓存', '清除发现缓存'],
  },
  ControlCenterSection.updatesAndDiagnostics: {
    '更新设置': ['当前版本', '发布渠道', '接收实验性版本', '检查更新', '导入本地安装包', '预览更新提示'],
    '配置备份': ['配置文件', '导出配置', '导入配置'],
    '下载源': ['软件更新与增强组件', '自定义 HTTPS 镜像前缀（可选）', '保存前缀'],
    '运行诊断摘要': [
      '实时遥测',
      '日志尾部',
      '滤镜状态',
      '数据目录',
      '输出分辨率',
      '掉帧 render/dec',
      '运行时来源',
      'GPU 分级',
      'WebView2 运行时',
      '一键复制脱敏摘要',
    ],
  },
  ControlCenterSection.about: {
    'Vela': ['更新日志', '反馈问题'],
    '项目': ['使用指南', '项目主页', '源代码', '浏览已有问题'],
    '开源与支持': ['MIT 许可证', '第三方许可', '致谢', '运行诊断摘要'],
  },
};

final _aliases = {
  '全局字体': '本机字体名',
  '允许双开': '多实例',
  '减弱动画': '减少动态效果',
  '续播回退': '回退秒数',
  '硬件解码': '硬解 hwdec 解码器',
  '表面主题': '深色 浅色 纯黑 OLED 亮色 暗色',
  '视觉画质档位': '均衡 影院 轻快',
  '强调色': VelaAccentPalette.values.map((p) => p.displayLabel).join(' '),
  '导航布局': '侧边栏 顶部栏',
  '首页布局': '影院焦点 效率平铺',
  '主页背景纹理': '精密微纹 纯净',
  '主页封面环境光微渗色': '首页环境色',
  '增强链配置': '超分 补帧 自定义槽位',
  '画质档位': '原画直通 AnimeJaNai RIFE',
  '组件来源': '模型 运行时 安装位置 下载代理',
  '弹幕服务与来源': '弹幕源 熔断器',
  '默认启动页': '首页 发现 番剧库 片源',
  '显示区域': '密度',
  '屏蔽关键词': '黑名单',
  '10 段均衡器': 'eq 频段',
  '源码直通': 'S/PDIF',
  '繁简转换': '简体 繁体 原文',
  '自动跳过片头 / 片尾': 'op ed',
  '发布渠道': '稳定版',
  'Vela': '版本',
};

String _normalize(String value) => value.toLowerCase().replaceAll(RegExp(r'[\s/·]+'), '');

List<SettingsMatch> searchControlCenter(String query) {
  final q = _normalize(query);
  if (q.isEmpty) return [];
  final exact = <SettingsMatch>[];
  final partial = <SettingsMatch>[];
  final panels = <SettingsMatch>[];
  for (final section in ControlCenterSection.values) {
    final groups = _groups[section]!;
    final seen = <String>{};
    final panel = (section: section, target: groups.keys.first, fallback: null);
    if (_normalize(section.label) == q) exact.add(panel);
    for (final group in groups.entries) {
      for (final label in [
        group.key,
        ...group.value,
        if (group.key == '快捷键绑定')
          for (final action in ShortcutAction.values) action.displayLabel,
      ]) {
        if (!seen.add(label)) continue;
        final fallback = label == '减弱动画' ? '低内存模式' : group.key;
        final result = (section: section, target: label, fallback: fallback);
        final name = _normalize(label);
        final aliases = (_aliases[label] ?? '').toLowerCase();
        if (name == q || aliases.split(' ').contains(q)) {
          exact.add(result);
        } else if (name.contains(q) ||
            _normalize(aliases).contains(q) ||
            _normalize(section.label + label).contains(q)) {
          partial.add(result);
        }
      }
    }
    if (_normalize('${section.label} ${section.keywords}').contains(q)) {
      panels.add(panel);
    }
  }
  final results = <SettingsMatch>[];
  final unique = <(ControlCenterSection, String)>{};
  for (final result in [...exact, ...partial]) {
    if (unique.add((result.section, result.target))) results.add(result);
  }
  final found = results.map((m) => m.section).toSet();
  return [...results, ...panels.where((m) => !found.contains(m.section))];
}

class ControlCenterSearchBar extends StatefulWidget {
  const ControlCenterSearchBar({
    super.key,
    required this.width,
    required this.compact,
    required this.section,
    required this.onSelect,
    required this.onBeginDrag,
    required this.onToggleMaximize,
  });

  final double width;
  final bool compact;
  final ControlCenterSection section;
  final void Function(ControlCenterSection, SettingsMatch?) onSelect;
  final VoidCallback onBeginDrag;
  final VoidCallback onToggleMaximize;

  @override
  State<ControlCenterSearchBar> createState() => ControlCenterSearchBarState();
}

class ControlCenterSearchBarState extends State<ControlCenterSearchBar> {
  final _controller = TextEditingController();
  final _focus = FocusNode(debugLabel: 'control-center-search');
  final _rail = ScrollController();
  bool _expanded = false;

  bool get composing {
    final range = _controller.value.composing;
    return _focus.hasFocus && range.isValid && !range.isCollapsed;
  }

  bool submit() {
    if (!_expanded || !_focus.hasFocus || composing) return false;
    final first = searchControlCenter(_controller.text).firstOrNull;
    if (first != null) _select(first.section, first);
    return true;
  }

  bool collapse() {
    if (!_expanded && !_focus.hasFocus && _controller.text.isEmpty) return false;
    _focus.unfocus();
    _controller.clear();
    setState(() => _expanded = false);
    return true;
  }

  void _select(ControlCenterSection section, [SettingsMatch? result]) {
    collapse();
    widget.onSelect(section, result);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_rail.hasClients) return;
      final position = _rail.position;
      final top = section.index * _stride + 8;
      if (top < position.pixels ||
          top + _stride > position.pixels + position.viewportDimension) {
        _rail.jumpTo(
          (top - position.viewportDimension / 2).clamp(0.0, position.maxScrollExtent),
        );
      }
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    _controller.dispose();
    _rail.dispose();
    super.dispose();
  }

  static const _stride = 36.0;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final text = Theme.of(context).textTheme;
    final matches = searchControlCenter(_controller.text);
    final filtering = _controller.text.trim().isNotEmpty;
    return Container(
      width: widget.width,
      color: tokens.sidebarSurfaceColor,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            key: const ValueKey('control-center-nav-header-drag'),
            height: 46,
            child: Row(
              children: [
                const SizedBox(width: 12),
                Expanded(
                  child: !_expanded
                      ? GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onPanStart: (_) => widget.onBeginDrag(),
                          onDoubleTap: widget.onToggleMaximize,
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: Text(
                              '控制中心',
                              style: text.titleMedium?.copyWith(
                                color: tokens.textPrimaryColor,
                              ),
                            ),
                          ),
                        )
                      : TextField(
                          key: const ValueKey('control-center-search'),
                          controller: _controller,
                          focusNode: _focus,
                          autofocus: true,
                          style: text.bodyMedium?.copyWith(color: tokens.textPrimaryColor),
                          decoration: InputDecoration(
                            hintText: '搜索设置',
                            hintStyle: text.bodyMedium?.copyWith(color: tokens.textMutedColor),
                            border: InputBorder.none,
                          ),
                          textInputAction: TextInputAction.search,
                          onChanged: (_) => setState(() {}),
                          onEditingComplete: () {},
                          onSubmitted: (_) => submit(),
                        ),
                ),
                IconButton(
                  tooltip: !_expanded ? '搜索设置' : '结束搜索',
                  icon: Icon(
                    !_expanded ? Icons.search : Icons.close,
                    size: 18,
                    color: tokens.iconSecondaryColor,
                  ),
                  onPressed: () {
                    if (!collapse()) setState(() => _expanded = true);
                  },
                ),
              ],
            ),
          ),
          Divider(height: 1, color: tokens.hairlineBorderColor),
          Expanded(
            child: filtering
                ? _results(matches, tokens)
                : SingleChildScrollView(
                    controller: _rail,
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: _navigation(tokens),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _results(List<SettingsMatch> matches, VelaVisualTokens tokens) {
    if (matches.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(12),
        child: Text('没有匹配的设置', style: Theme.of(context).textTheme.bodySmall),
      );
    }
    final seen = <ControlCenterSection>{};
    return SingleChildScrollView(
      key: ValueKey(_controller.text),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final match in matches)
            TextButton(
              key: seen.add(match.section)
                  ? ValueKey('control-center-nav-${match.section.name}')
                  : null,
              onPressed: () => _select(match.section, match),
              style: TextButton.styleFrom(
                alignment: Alignment.centerLeft,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(match.target, style: TextStyle(color: tokens.textPrimaryColor)),
                  Text(
                    match.section.label,
                    style: TextStyle(color: tokens.textSecondaryColor),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _navigation(VelaVisualTokens tokens) {
    const items = ControlCenterSection.values;
    return SizedBox(
      height: _stride * items.length,
      child: Stack(
        fit: StackFit.expand,
        children: [
          WorkspacePill(
            index: widget.section.index,
            count: items.length,
            vertical: true,
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: BoxDecoration(
              color: tokens.controlActiveFillColor,
              borderRadius: VelaVisualTokensFlutterX.controlRadius,
            ),
          ),
          // The three hairlines sit in the row gaps to keep a uniform pill stride.
          for (final first in const [
            ControlCenterSection.video,
            ControlCenterSection.shortcuts,
            ControlCenterSection.updatesAndDiagnostics,
          ])
            Positioned(
              top: first.index * _stride - .5,
              left: 14,
              right: 14,
              child: Divider(height: 1, thickness: 1, color: tokens.subtleDividerColor),
            ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final item in items)
                Expanded(
                  child: _NavItem(
                    section: item,
                    compact: widget.compact,
                    active: widget.section == item,
                    onTap: () => _select(item),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _NavItem extends StatelessWidget {
  const _NavItem({
    required this.section,
    required this.compact,
    required this.active,
    required this.onTap,
  });

  final ControlCenterSection section;
  final bool compact;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final accent = tokens.isLight ? tokens.focusRingColor : tokens.accentColor;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: Semantics(
        key: ValueKey<String>('control-center-nav-${section.name}'),
        selected: active,
        child: OutlinedButton(
          onPressed: onTap,
          style:
              OutlinedButton.styleFrom(
                alignment: AlignmentDirectional.centerStart,
                padding: EdgeInsets.symmetric(horizontal: compact ? 9 : 11, vertical: 4),
                visualDensity: VisualDensity.standard,
                minimumSize: const Size.fromHeight(30),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                foregroundColor: accent,
                backgroundColor: tokens.controlFillColor.withValues(alpha: 0),
                shape: const RoundedRectangleBorder(
                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                ),
              ).copyWith(
                animationDuration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : controlCenterDuration(
                        VelaAppearanceScope.of(context),
                        const Duration(milliseconds: 160),
                      ),
                side: WidgetStateProperty.resolveWith((states) {
                  if (states.contains(WidgetState.focused)) {
                    return BorderSide(color: tokens.focusRingColor, width: 2);
                  }
                  return BorderSide.none;
                }),
              ),
          child: Row(
            children: [
              Icon(section.icon, size: 16, color: active ? accent : tokens.iconMutedColor),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  section.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: active ? tokens.textPrimaryColor : tokens.textSecondaryColor,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
