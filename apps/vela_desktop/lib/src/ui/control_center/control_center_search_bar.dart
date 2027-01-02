import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';
import '../workspace/workspace_transition.dart';
import 'control_center_widgets.dart';

/// The left-rail destinations of the Vela control centre.
enum ControlCenterSection {
  playback, startup, appearance, video, enhancement, audio, subtitles,
  danmaku, shortcuts, library, network, updatesAndDiagnostics, about,
}

extension ControlCenterSectionInfo on ControlCenterSection {
  String get label => _info.$1;
  String get keywords => _info.$2;
  IconData get icon => _info.$3;
  (String, String, IconData) get _info => switch (this) {
    ControlCenterSection.playback => ('播放', '自动续播上次位置 连播下一集 自动暂停 最小化 锁屏 断开 预览 进度条 缩略图 跳过片头 片尾 非正片', Icons.play_circle_outline_rounded),
    ControlCenterSection.startup => ('启动与窗口', '双开 启动动画 低内存 默认应用 多实例', Icons.power_settings_new_rounded),
    ControlCenterSection.appearance => ('界面与外观', '字体 主题 首页 布局 背景 强调色 黑色 OLED 动画', Icons.palette_outlined),
    ControlCenterSection.video => ('视频', '硬解 硬件解码 画面比例 截图 倍速 槽位', Icons.ondemand_video_rounded),
    ControlCenterSection.enhancement => ('画质增强', '超分 补帧 RIFE 模型 运行时 性能', Icons.auto_awesome_rounded),
    ControlCenterSection.audio => ('音频', '声音 输出 音量 声道 均衡器 音轨语言', Icons.graphic_eq_rounded),
    ControlCenterSection.subtitles => ('字幕', '字幕语言 字体 Fonts', Icons.closed_caption_outlined),
    ControlCenterSection.danmaku => ('弹幕', '弹幕源 密度 透明度 屏蔽 缓存 代理 离线', Icons.forum_outlined),
    ControlCenterSection.shortcuts => ('操作与快捷键', '鼠标 键盘 快进 快退 热键', Icons.keyboard_outlined),
    ControlCenterSection.library => ('媒体库与历史', '最近观看 记录 番剧库 封面 备用来源 隐私 重置自动匹配 Bangumi', Icons.video_library_outlined),
    ControlCenterSection.network => ('网络与数据源', '网络 代理 直连 镜像 Bangumi 缓存', Icons.public_rounded),
    ControlCenterSection.updatesAndDiagnostics => ('更新与诊断', '升级 日志 检查更新', Icons.system_update_alt_rounded),
    ControlCenterSection.about => ('关于', '版本 许可 开源', Icons.info_outline_rounded),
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
    '显示与纹理': ['表面主题', '跟随系统', '视觉画质档位', '主页背景纹理', '封面环境光'],
    '工作台': ['导航布局', '首页布局', '默认启动页', '极简模式隐藏顶栏'],
  },
  ControlCenterSection.video: {
    '解码与显示': [
      '允许增强时倍速', '硬件解码', '默认视频画面比例', '截图包含字幕', '截图同时复制到系统剪贴板',
      '允许 Overwolf 游戏叠加层',
    ],
    '当前活动槽位': ['画质方案', '超分 / 补帧', '倍速锁'],
  },
  ControlCenterSection.enhancement: {
    'NVIDIA AI 增强': ['启用 NVIDIA AI 增强'],
    '画质档位': [],
    '增强链配置': ['新建方案', '导入 JSON', '克隆内置预设'],
    '组件来源': ['官方内置组件', '本地自备目录', '清理下载缓存', '更改位置', '增量补装 RIFE 4.26', '卸载官方组件', '清理旧目录释放空间', '官方组件下载与安装进度'],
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
    '显示与排版': ['显示区域', '不透明度', '持续时间', '行高', '底部避让边距', '跟随视频倍速', '弹幕字号', '弹幕速度', '弹幕随屏幕缩放', '防挡字幕'],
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
    '运行诊断摘要': ['实时遥测', '日志尾部', '滤镜状态', '数据目录', '输出分辨率', '掉帧 render/dec', '运行时来源', 'GPU 分级', 'WebView2 运行时', '一键复制脱敏摘要'],
  },
  ControlCenterSection.about: {
    'Vela': ['更新日志', '反馈问题'],
    '项目': ['使用指南', '项目主页', '源代码', '浏览已有问题'],
    '开源与支持': ['MIT 许可证', '第三方许可', '致谢', '运行诊断摘要'],
  },
};

final _aliases = {
  '全局字体': '本机字体名', '允许双开': '多实例', '减弱动画': '减少动态效果',
  '续播回退': '回退秒数', '硬件解码': '硬解 hwdec 解码器',
  '表面主题': '深色 浅色 纯黑 OLED 亮色 暗色',
  '视觉画质档位': '均衡 影院 轻快',
  '强调色': VelaAccentPalette.values.map((p) => p.displayLabel).join(' '),
  '导航布局': '侧边栏 顶部栏',
  '首页布局': '影院焦点 效率平铺',
  '主页背景纹理': '精密微纹 纯净',
  '封面环境光': '首页环境色',
  '增强链配置': '超分 补帧 自定义槽位',
  '画质档位': '原画直通 AnimeJaNai RIFE',
  '组件来源': '模型 运行时 安装位置 下载代理',
  '弹幕服务与来源': '弹幕源 熔断器',
  '默认启动页': '首页 发现 番剧库 片源',
  '显示区域': '密度', '屏蔽关键词': '黑名单',
  '10 段均衡器': 'eq 频段', '源码直通': 'S/PDIF',
  '繁简转换': '简体 繁体 原文',
  '自动跳过片头 / 片尾': 'op ed',
  '发布渠道': '稳定版', 'Vela': '版本',
};

String _normalize(String value) => value.toLowerCase().replaceAll(RegExp(r'[\s/·]+'), '');

List<SettingsMatch> searchControlCenter(String query) {
  final q = _normalize(query);
  if (q.isEmpty) return [];
  final exact = <SettingsMatch>[], partial = <SettingsMatch>[], panels = <SettingsMatch>[];
  for (final section in ControlCenterSection.values) {
    final groups = _groups[section]!;
    final panel = (section: section, target: groups.keys.first, fallback: null);
    if (_normalize(section.label) == q) exact.add(panel);
    for (final group in groups.entries) {
      for (final label in [
        group.key, ...group.value,
        if (group.key == '快捷键绑定')
          for (final action in ShortcutAction.values) action.displayLabel,
      ]) {
        final fallback = label == '减弱动画' ? '低内存模式' : group.key;
        final result = (section: section, target: label, fallback: fallback);
        final name = _normalize(label);
        final aliases = _aliases[label] ?? '';
        if (name == q || aliases.split(' ').map(_normalize).contains(q)) {
          exact.add(result);
        } else if (name.contains(q) || _normalize(aliases).contains(q) ||
            _normalize(section.label + label).contains(q) ||
            _normalize(group.key + label).contains(q)) {
          partial.add(result);
        }
      }
    }
    if (_normalize('${section.label} ${section.keywords}').contains(q)) panels.add(panel);
  }
  final results = <SettingsMatch>{...exact, ...partial};
  final found = results.map((m) => m.section).toSet();
  return [...results, ...panels.where((m) => !found.contains(m.section))];
}

/// One active request per incoming panel. The host owns the serial, feedback and highlight.
class SettingsTargetLocator {
  Timer? _deadline;
  int _serial = -1;

  void cancel() {
    _deadline?.cancel();
    _deadline = null;
  }

  void reveal(BuildContext page, SettingsMatch match, {
    required int serial,
    required bool Function() isCurrent,
    required void Function(Rect? mark, String? reason) onComplete,
  }) {
    if (serial <= _serial) return;
    cancel();
    _serial = serial;
    final binding = WidgetsBinding.instance;
    final name = match.target;
    final parent = match.fallback;

    void attempt({bool expired = false}) {
      if (_serial != serial || _deadline == null) return;
      if (!page.mounted || !isCurrent() || !TickerMode.valuesOf(page).enabled) {
        cancel();
        return;
      }
      if (parent == null || name.isEmpty) {
        cancel();
        onComplete(null, null);
        return;
      }
      final result = _find(page, match);
      final hint = _conditions[name];
      final hidden = result.target == null;
      final fallback = hidden || result.disabled;
      if (hidden && !expired && !result.disabled && (result.parent == null || hint == null ||
          name == '系统默认应用' || name == '打开 Windows 设置')) {
        // A FutureBuilder or layout change will produce the next frame. Never spin.
        binding.addPostFrameCallback((_) => attempt());
        return;
      }
      final anchor = fallback ? result.parent : result.target;
      Rect? rect;
      if (anchor != null) {
        unawaited(Scrollable.ensureVisible(anchor, alignment: .4));
        final box = anchor.findRenderObject();
        final frame = page.findRenderObject();
        if (box is RenderBox && frame is RenderBox && box.hasSize && frame.hasSize) {
          final bounds = box.localToGlobal(Offset.zero, ancestor: frame) & box.size;
          if (!bounds.isEmpty && (Offset.zero & frame.size).contains(bounds.center)) {
            rect = bounds.inflate(5);
          }
        }
        if (rect == null && !expired) {
          binding.addPostFrameCallback((_) => attempt());
          return;
        }
      }
      if (_serial != serial || _deadline == null || !page.mounted || !isCurrent()) return;
      cancel();
      final why = result.disabled ? switch (name) {
        '封面环境光' => '在纯黑主题下不可用',
        '10 段均衡器' || '夜间动态均衡' => '在源码直通时不可用',
        '添加规则' => '需填写有效规则并等待保存完成',
        '新建方案' || '导入 JSON' || '克隆内置预设' => '需有空闲方案槽位且增强服务空闲',
        _ => '当前不可用，请先检查上级设置或等待操作结束',
      } : hidden ? hint ?? '未找到该设置' : '未能在可见区域定位';
      final where = rect == null ? match.section.label : parent;
      onComplete(rect, fallback || rect == null ? '「$name」$why，已返回「$where」' : null);
    }

    _deadline = Timer(const Duration(seconds: 2), () => attempt(expired: true));
    binding.addPostFrameCallback((_) => attempt());
    binding.ensureVisualUpdate();
  }

  static const _conditions = {
    '续播回退': '需先开启自动续播上次位置', '自动连播跳过非正片': '需先开启自动连播下一集',
    '减弱动画': '需先开启低内存模式', '预览更新提示': '仅工作区构建可用',
    '系统默认应用': '仅检测为安装版时可用', '打开 Windows 设置': '仅检测为安装版时可用',
    '新建方案': '需要可用的增强服务', '导入 JSON': '需要可用的增强服务', '克隆内置预设': '需要可用的增强服务',
    '官方组件下载与安装进度': '仅有下载或安装任务记录时显示',
    '清理旧目录释放空间': '需要原保存位置仍有已安装组件',
    '增量补装 RIFE 4.26': '需要已安装且支持补装的官方组件',
    '卸载官方组件': '仅已安装或损坏的官方组件可卸载',
    '代理地址': '需将弹幕网络代理设为自定义', '描边粗细': '需先开启描边',
    '屏蔽正则': '需先选中正则', '屏蔽关键词': '需先取消正则',
    '切换为当前': '需要其他可切换的弹幕服务',
    '保存前缀': '需选择自动镜像', '自定义 HTTPS 镜像前缀（可选）': '需选择自动镜像',
    '配置备份': '需要配置导入或导出能力', '配置文件': '需要配置导入或导出能力',
    '导入配置': '需要配置导入能力', '导出配置': '需要配置导出能力',
  };

  static ({Element? target, Element? parent, bool disabled}) _find(
      BuildContext page, SettingsMatch match) {
    Element? target, parent;
    var disabled = false;
    final name = match.target;
    final group = match.fallback;
    final field = const {'屏蔽正则', '屏蔽关键词', '外置服务地址', '备注名称（可选）',
        '代理地址', '自定义 HTTPS 镜像前缀（可选）'}.contains(name);
    final source = group == '组件来源' && (name == '本地自备目录' || name == '官方内置组件');

    final busyKey = const {
      '一键清理': 'danmaku-offline-archive-clear', '添加外置服务': 'danmaku-external-add-button',
      '测试 Bangumi 连通性': 'network-test-connectivity', '清除发现缓存': 'network-clear-cache',
      '一键复制脱敏摘要': 'diagnostics-copy-summary',
    }[name];

    void visit(Element element) {
      final w = element.widget;
      if (w is Offstage && w.offstage || w is Visibility && !w.visible) return;
      if (w is ControlCenterSectionTitle) {
        if (w.title == group) parent ??= element;
        if (w.title == name && (group == name || name == '官方组件下载与安装进度')) {
          target ??= element;
        }
        if (w.trailing == null) return;
      }
      if (w is ControlCenterActionButton && w.onPressed == null &&
          (busyKey != null && w.buttonKey == ValueKey(busyKey) ||
              name == '测试连通性' && w.label == '测试中…')) {
        disabled = true;
      }
      // User names, device descriptions and block patterns are not navigation anchors.
      if (w is VelaSettingRow && match.section == ControlCenterSection.enhancement ||
          w is ControlCenterDropdown<Object?> && name != '克隆内置预设' ||
          w is ControlCenterSwitchRow && w.key != null && group == '屏蔽规则中心') {
        return;
      }
      if (w is TextField) {
        if (field && w.decoration?.labelText == name) {
          target = element;
          disabled = w.enabled == false || w.readOnly;
        }
        return;
      }
      if (w is Text && w.data == group && (group == '低内存模式' || group == 'Vela')) {
        parent ??= element;
      }
      if (w is Text && w.data == name && !field &&
          (group != name || name == 'Vela') && target == null) {
        if (!source) target = element;
        element.visitAncestorElements((ancestor) {
          final widget = ancestor.widget;
          // The source choice is an action inside the group, never the bare heading.
          if (source) {
            if (ancestor == page || widget is Scrollable) return false;
            if (widget is ButtonStyleButton) {
              target = ancestor;
              disabled = !widget.enabled;
              return false;
            }
            if (widget is GestureDetector && target == null) {
              target = ancestor;
              disabled = widget.onTap == null;
            }
            return true;
          }
          disabled = switch (widget) {
            ControlCenterSwitchRow row => !row.enabled || row.onChanged == null,
            ControlCenterActionButton button => button.onPressed == null,
            ButtonStyleButton button => !button.enabled,
            FilterChip chip => chip.onSelected == null,
            _ => false,
          };
          return !disabled && ancestor != page;
        });
      }
      if (target == null || disabled && parent == null) element.visitChildren(visit);
    }

    page.visitChildElements(visit);
    return (target: target, parent: parent, disabled: disabled);
  }
}

class ControlCenterSearchBar extends StatefulWidget {
  const ControlCenterSearchBar({
    super.key, required this.width, required this.compact, required this.section,
    required this.onSelect, required this.onBeginDrag, required this.onToggleMaximize,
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
  final _anchors = {for (final item in ControlCenterSection.values) item: GlobalKey()};
  bool _expanded = false;
  bool _scheduled = false;

  bool get composing => _focus.hasFocus && _hasComposition;

  bool get _hasComposition {
    final range = _controller.value.composing;
    return range.isValid && !range.isCollapsed;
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
    _revealActive();
    return true;
  }

  void _select(ControlCenterSection section, [SettingsMatch? result]) {
    if (_hasComposition) return;
    collapse();
    widget.onSelect(section, result);
  }

  @override
  void initState() {
    super.initState();
    _revealActive();
  }

  @override
  void didUpdateWidget(ControlCenterSearchBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.section != oldWidget.section && !_expanded) _revealActive();
  }

  void _revealActive() {
    if (_scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (!mounted || !_rail.hasClients) return;
      final item = _anchors[widget.section]?.currentContext;
      if (item == null) return;
      final position = _rail.position;
      for (final policy in [ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
          ScrollPositionAlignmentPolicy.keepVisibleAtStart]) {
        unawaited(position.ensureVisible(item.findRenderObject()!, alignmentPolicy: policy));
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

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final text = Theme.of(context).textTheme;
    final query = _controller.text;
    final title = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onPanStart: (_) => widget.onBeginDrag(),
      onDoubleTap: widget.onToggleMaximize,
      child: Align(alignment: Alignment.centerLeft,
        child: Text('控制中心', style: text.titleMedium?.copyWith(color: tokens.textPrimaryColor))),
    );
    return Container(
      width: widget.width,
      color: tokens.isLight ? tokens.surfaceColor : tokens.sidebarSurfaceColor,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        SizedBox(
          key: const ValueKey('control-center-nav-header-drag'), height: 46,
          child: Row(children: [
            const SizedBox(width: 12),
            Expanded(child: !_expanded ? title : TextField(
              key: const ValueKey('control-center-search'),
              controller: _controller, focusNode: _focus, autofocus: true,
              style: text.bodyMedium?.copyWith(color: tokens.textPrimaryColor),
              decoration: InputDecoration(
                hintText: '搜索设置', border: InputBorder.none,
                hintStyle: text.bodyMedium?.copyWith(color: tokens.textMutedColor),
              ),
              textInputAction: TextInputAction.search,
              onChanged: (_) => setState(() {}),
              onEditingComplete: () {},
              onSubmitted: (_) => submit(),
            )),
            IconButton(
              icon: Icon(!_expanded ? Icons.search : Icons.close,
                  size: 18, color: tokens.iconSecondaryColor,
                  semanticLabel: !_expanded ? '搜索设置' : '结束搜索'),
              onPressed: () {
                if (!collapse()) setState(() => _expanded = true);
              },
            ),
          ]),
        ),
        Divider(height: 1, color: tokens.hairlineBorderColor),
        Expanded(child: query.trim().isNotEmpty
            ? TextFieldTapRegion(child: _results(searchControlCenter(query), tokens))
            : SingleChildScrollView(
                controller: _rail, padding: const EdgeInsets.symmetric(vertical: 8),
                child: _navigation(tokens))),
      ]),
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
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        for (final match in matches)
          TextButton(
            key: seen.add(match.section) ? ValueKey('control-center-nav-${match.section.name}') : null,
            onPressed: () => _select(match.section, match),
            style: TextButton.styleFrom(
              alignment: Alignment.centerLeft,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            ),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(match.fallback == null ? match.section.label : match.target,
                  style: TextStyle(color: tokens.textPrimaryColor)),
              Text(match.fallback == null ? '打开分区' : '${match.section.label} · ${match.fallback}',
                  style: TextStyle(color: tokens.textSecondaryColor)),
            ]),
          ),
      ]),
    );
  }

  Widget _navigation(VelaVisualTokens tokens) {
    const items = ControlCenterSection.values;
    const height = 36.0; // Existing pill geometry only. Scrolling uses laid-out anchors.
    return SizedBox(
      height: height * items.length,
      child: Stack(fit: StackFit.expand, children: [
        WorkspacePill(
          index: widget.section.index, count: items.length, vertical: true,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          decoration: BoxDecoration(color: tokens.controlActiveFillColor,
              borderRadius: VelaVisualTokensFlutterX.controlRadius),
        ),
        for (final first in const [
          ControlCenterSection.video, ControlCenterSection.shortcuts,
          ControlCenterSection.updatesAndDiagnostics,
        ])
          Positioned(
            top: first.index * height - .5, left: 14, right: 14,
            child: Divider(height: 1, thickness: 1, color: tokens.subtleDividerColor),
          ),
        Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          for (final item in items)
            Expanded(key: _anchors[item], child: _navItem(item, tokens)),
        ]),
      ]),
    );
  }

  Widget _navItem(ControlCenterSection section, VelaVisualTokens tokens) {
    final active = widget.section == section;
    final accent = tokens.isLight ? tokens.focusRingColor : tokens.accentColor;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: Semantics(
        key: ValueKey<String>('control-center-nav-${section.name}'), selected: active,
        child: OutlinedButton(
          onPressed: () => _select(section),
          style: OutlinedButton.styleFrom(
            alignment: AlignmentDirectional.centerStart,
            padding: EdgeInsets.symmetric(horizontal: widget.compact ? 9 : 11, vertical: 4),
            visualDensity: VisualDensity.standard,
            minimumSize: const Size.fromHeight(30),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            foregroundColor: accent, backgroundColor: tokens.controlFillColor.withValues(alpha: 0),
            shape: const RoundedRectangleBorder(borderRadius: VelaVisualTokensFlutterX.controlRadius),
          ).copyWith(
            animationDuration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero : controlCenterDuration(tokens, const Duration(milliseconds: 160)),
            side: WidgetStateProperty.resolveWith((states) => states.contains(WidgetState.focused)
                ? BorderSide(color: tokens.focusRingColor, width: 2) : BorderSide.none),
          ),
          child: Row(children: [
            Icon(section.icon, size: 16, color: active ? accent : tokens.iconMutedColor),
            const SizedBox(width: 8),
            Expanded(child: Text(
              section.label, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: active ? tokens.textPrimaryColor : tokens.textSecondaryColor,
                fontWeight: active ? FontWeight.w600 : FontWeight.w400,
              ),
            )),
          ]),
        ),
      ),
    );
  }
}
