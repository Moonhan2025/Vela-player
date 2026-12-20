import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/foundation.dart' show ValueListenable;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import '../../app/app_version.dart';
import '../../app/appearance_store.dart';
import '../../app/shortcut_coordinator.dart';
import '../../app/vela_player_controller.dart';
import '../../config/vela_profile_backup_service.dart';
import '../../startup/issue_feedback_helper.dart';
import '../../startup/startup_env_probe.dart';
import '../appearance_tokens_ext.dart';
import '../danmaku_source_status_widgets.dart';
import '../vela_overlay_transition.dart';
import '../workspace/workspace_transition.dart';
import 'about_vela_pane.dart';
import 'appearance_settings_pane.dart';
import 'audio_settings_pane.dart';
import 'changelog_dialog.dart';
import 'control_center_widgets.dart';
import 'danmaku_settings_pane.dart';
import 'diagnostics_pane.dart';
import 'enhancement_center_pane.dart';
import 'general_update_pane.dart';
import 'network_settings_pane.dart';
import 'playback_settings_pane.dart';
import 'shortcuts_settings_pane.dart';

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

/// Centered split control center shell.
///
/// Responsibilities (deliberately minimal):
/// - scrim + centered split card;
/// - left rail with the available sections;
/// - close button, Escape and Ctrl+Shift+D (toggle-off prototype);
/// - mounting one shell-less pane at a time.
///
/// Enhancement state is read from the injected
/// `ValueListenable<EnhancementStatus>`, and every cross-boundary
/// action (import / remove / enable / preset / refresh / close) is an injected
/// callback. Escaping the dialog is routed through [onClose]; T4 remains the
/// owner of the global Esc ladder when this overlay is wired into the shell.
class ControlCenterOverlay extends StatefulWidget {
  const ControlCenterOverlay({
    super.key,
    required this.controller,
    required this.enhancementStatus,
    this.initialSection = ControlCenterSection.playback,
    this.onHistory,
    this.onResetMatches,
    this.initialShowDiagnostics = false,
    required this.onClose,
    required this.onImportRuntime,
    required this.onRemoveRuntime,
    required this.onSetEnhancementEnabled,
    required this.onSelectEnhancementPreset,
    required this.onRefreshPreflight,
    this.uiFps,
    this.managedRuntimeState,
    this.enhancementDownloadState,
    this.onStartManagedInstall,
    this.onInstallRifeAddon,
    this.onPauseManagedDownload,
    this.onResumeManagedDownload,
    this.onCancelManagedDownload,
    this.onSwitchRuntimeSource,
    this.onUninstallManagedRuntime,
    this.onClearDownloadCache,
    this.onSetProxyOverride,
    this.onChangeManagedRoot,
    this.onResetManagedRoot,
    this.onUninstallPreviousManagedRoot,
    this.availableChainOptions,
    this.slotBindings,
    this.onBindSlot,
    this.onOpenProjectLink,
    this.snapshotLoader,
    this.onExportProfile,
    this.onImportProfile,
    this.shortcutCoordinator,
    this.appearanceStore,
    this.danmakuProxyConfig,
    this.onApplyDanmakuProxy,
    this.offlineArchiveMaxBytes,
    this.onSetOfflineArchiveMaxBytes,
    this.onClearOfflineArchive,
    this.onRefreshOfflineArchiveStats,
    this.onSetDanmakuSourceEnabled,
    this.onResetDanmakuBreakers,
    this.onRefreshDanmakuSourceStatuses,
    this.externalDanmakuService,
  });

  final VelaPlayerController controller;
  final ValueListenable<EnhancementStatus> enhancementStatus;
  final ControlCenterSection initialSection;
  final bool initialShowDiagnostics;
  final VoidCallback onClose;
  final Future<void> Function() onImportRuntime;
  final Future<void> Function() onRemoveRuntime;
  final Future<void> Function(bool enabled) onSetEnhancementEnabled;
  final VoidCallback? onHistory;
  final VoidCallback? onResetMatches;
  final Future<void> Function(EnhancementPreset preset)
      onSelectEnhancementPreset;
  final Future<void> Function() onRefreshPreflight;
  final ValueListenable<double>? uiFps;
  final Future<void> Function(Uri)? onOpenProjectLink;
  final Future<StartupEnvironmentSnapshot> Function()? snapshotLoader;
  final Future<VelaProfileTransferResult?> Function()? onExportProfile;
  final Future<VelaProfileTransferResult?> Function()? onImportProfile;
  final ShortcutCoordinator? shortcutCoordinator;
  final AppearanceStore? appearanceStore;
  final DanmakuOutboundProxyConfig? danmakuProxyConfig;
  final Future<void> Function(DanmakuOutboundProxyConfig config)?
  onApplyDanmakuProxy;
  final int? offlineArchiveMaxBytes;
  final Future<void> Function(int maxBytes)? onSetOfflineArchiveMaxBytes;
  final Future<void> Function()? onClearOfflineArchive;
  final Future<OfflineDanmakuArchiveStats> Function()?
  onRefreshOfflineArchiveStats;
  final Future<void> Function(String sourceKey, bool enabled)?
  onSetDanmakuSourceEnabled;
  final Future<DanmakuSourceResetOutcome> Function()? onResetDanmakuBreakers;
  final Future<List<DanmakuSourceStatusSnapshot>> Function()?
  onRefreshDanmakuSourceStatuses;
  final bool? externalDanmakuService;

  final ValueListenable<ManagedRuntimeSnapshot>? managedRuntimeState;
  final ValueListenable<EnhancementDownloadTaskState>? enhancementDownloadState;
  final Future<void> Function({required bool includeRife})? onStartManagedInstall;
  final Future<void> Function()? onInstallRifeAddon;
  final Future<void> Function()? onPauseManagedDownload;
  final Future<void> Function()? onResumeManagedDownload;
  final Future<void> Function()? onCancelManagedDownload;
  final Future<void> Function(EnhancementRuntimeSource source)?
      onSwitchRuntimeSource;
  final Future<void> Function()? onUninstallManagedRuntime;
  final Future<void> Function()? onClearDownloadCache;
  final Future<void> Function(String proxy)? onSetProxyOverride;
  final Future<void> Function()? onChangeManagedRoot;
  final Future<void> Function()? onResetManagedRoot;
  final Future<void> Function()? onUninstallPreviousManagedRoot;
  final ValueListenable<List<EnhancementChainOption>>? availableChainOptions;
  final ValueListenable<EnhancementSlotBindings>? slotBindings;
  final Future<void> Function(
    EnhancementConfigurableSlot slot,
    String? optionId,
  )? onBindSlot;

  @override
  State<ControlCenterOverlay> createState() => _ControlCenterOverlayState();
}

class _ControlCenterOverlayState extends State<ControlCenterOverlay> {
  late ControlCenterSection _section = widget.initialSection;
  final _temporaryShortcuts = ValueNotifier(ShortcutConfig.defaults);
  final _temporaryAppearance = ValueNotifier(AppearancePreferences.defaults);
  bool _hasTemporaryAppearance = false;
  bool _isRecordingShortcut = false;
  int _shortcutEditorRevision = 0;
  final _diagnosticsAnchor = GlobalKey();
  final _drafts = PageStorageBucket();
  final FocusNode _overlayFocusNode = FocusNode(
    debugLabel: 'control-center-overlay',
  );

  @override
  void initState() {
    super.initState();
    if (widget.initialShowDiagnostics) _revealDiagnostics();
  }

  @override
  void didUpdateWidget(ControlCenterOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialSection != widget.initialSection) {
      _selectSection(widget.initialSection);
    }
    if (widget.initialShowDiagnostics &&
        (!oldWidget.initialShowDiagnostics ||
            oldWidget.initialSection != widget.initialSection)) {
      _revealDiagnostics();
    }
  }

  void _revealDiagnostics() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final context = _diagnosticsAnchor.currentContext;
      if (!mounted || context == null) return;
      unawaited(Scrollable.ensureVisible(context));
    });
  }

  void _selectSection(ControlCenterSection section) {
    if (_section == section) return;
    if (_isRecordingShortcut) {
      _isRecordingShortcut = false;
      _shortcutEditorRevision++;
    }
    _section = section;
  }

  void _showDiagnostics() {
    setState(() => _selectSection(ControlCenterSection.updatesAndDiagnostics));
    _revealDiagnostics();
  }

  void _openProjectLink(Uri uri) {
    final open = widget.onOpenProjectLink ?? widget.controller.openProjectLink;
    unawaited(open(uri));
  }

  Future<void> _reportIssue() async {
    try {
      final snapshot = await (widget.snapshotLoader?.call() ??
          const StartupEnvironmentProbe().probe(
            runtimeConfig: widget.controller.runtimeConfig,
          ));
      final summary = await IssueFeedbackHelper.buildRedactedIssueSummary(snapshot);
      if (!mounted) return;
      await Clipboard.setData(ClipboardData(text: summary));
      if (!mounted) return;
      _openProjectLink(IssueFeedbackHelper.buildGitHubIssueUri(
        appVersion: kAppVersion,
        environmentSummary: summary,
      ));
      widget.controller.pushToast('已复制脱敏诊断摘要，请在反馈页补充复现步骤');
    } catch (_) {
      if (mounted) widget.controller.pushToast('反馈未完成，请重试');
    }
  }

  void _showChangelog(BuildContext context) {
    unawaited(showControlCenterDialog<void>(
      context: context,
      builder: (_) => ChangelogDialog(
        onOpenGitHub: () => _openProjectLink(Uri.parse(
          'https://github.com/Moonhan2025/Vela-player/blob/v$kAppVersion/CHANGELOG.md',
        )),
      ),
    ));
  }

  @override
  void dispose() {
    _temporaryShortcuts.dispose();
    _temporaryAppearance.dispose();
    _overlayFocusNode.dispose();
    super.dispose();
  }

  bool _isTextInputFocused(FocusNode? primary) {
    final primaryContext = primary?.context;
    if (primaryContext == null) return false;
    if (primaryContext.widget is EditableText) return true;
    return primaryContext.findAncestorStateOfType<EditableTextState>() != null;
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    // Only the initial key-down may close: OS key-repeat (e.g. a held
    // Ctrl+Shift+D) must not immediately re-toggle the centre.
    if (event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      // Focus sends Escape to the recorder first. An Escape arriving before
      // its focus request settles cancels the pending editor here.
      if (_section == ControlCenterSection.shortcuts && _isRecordingShortcut) {
        _overlayFocusNode.requestFocus();
        setState(() {
          _isRecordingShortcut = false;
          _shortcutEditorRevision++;
        });
        return KeyEventResult.handled;
      }
      final primary = FocusManager.instance.primaryFocus;
      if (primary != null &&
          primary != _overlayFocusNode &&
          _isTextInputFocused(primary)) {
        primary.unfocus();
        _overlayFocusNode.requestFocus();
        return KeyEventResult.handled;
      }
      widget.onClose();
      return KeyEventResult.handled;
    }
    final keys = HardwareKeyboard.instance;
    if (key == LogicalKeyboardKey.keyD &&
        keys.isControlPressed &&
        keys.isShiftPressed) {
      if (_isTextInputFocused(FocusManager.instance.primaryFocus)) {
        return KeyEventResult.handled;
      }
      // Toggle-off prototype: opening the centre stays the shell's job.
      widget.onClose();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final store = widget.appearanceStore;
    final inheritedScope =
        context.dependOnInheritedWidgetOfExactType<VelaAppearanceScope>();
    return ValueListenableBuilder<AppearancePreferences>(
      valueListenable: store?.preferencesListenable ?? _temporaryAppearance,
      child: Builder(builder: _buildPanel),
      builder: (context, preferences, child) =>
          ValueListenableBuilder<AppRuntimePreferences>(
            valueListenable: widget.controller.runtimePreferencesListenable,
            child: child,
            builder: (context, runtime, panel) {
              final effectiveReduceMotion = inheritedScope != null
                  ? (inheritedScope.tokens.reduceMotion ||
                        runtime.effectiveReduceMotion)
                  : runtime.effectiveReduceMotion;
              final tokens = store == null &&
                      !_hasTemporaryAppearance &&
                      inheritedScope != null
                  ? (effectiveReduceMotion == inheritedScope.tokens.reduceMotion
                        ? inheritedScope.tokens
                        : VelaVisualTokens.fromPreferences(
                            preferences,
                            effectiveReduceMotion: effectiveReduceMotion,
                          ))
                  : VelaVisualTokens.fromPreferences(
                      preferences,
                      effectiveReduceMotion: effectiveReduceMotion,
                    );
              return VelaAppearanceScope(
                tokens: tokens,
                child: panel!,
              );
            },
          ),
    );
  }

  Widget _buildPanel(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return Theme(
      data: controlCenterTheme(context, tokens),
      child: _buildFrame(tokens),
    );
  }

  Widget _buildFrame(VelaVisualTokens tokens) {
    return Focus(
      focusNode: _overlayFocusNode,
      autofocus: true,
      onKeyEvent: _handleKey,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final panelWidth =
              (constraints.maxWidth - 32).clamp(0.0, 1040.0).toDouble();
          final panelHeight =
              (constraints.maxHeight - 32).clamp(0.0, 720.0).toDouble();
          final narrow = constraints.maxWidth < 760;
          final navWidth = narrow ? 136.0 : 180.0;
          return Stack(
            key: const ValueKey<String>('control-center-overlay'),
            fit: StackFit.expand,
            children: <Widget>[
              GestureDetector(
                key: const ValueKey<String>('control-center-scrim'),
                behavior: HitTestBehavior.opaque,
                onTap: widget.onClose,
                child: const VelaOverlayTransition(
                  opacityOnly: true,
                  child: ColoredBox(color: Color(0x99000000)),
                ),
              ),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                height: 48,
                child: GestureDetector(
                  key: const ValueKey<String>('control-center-top-scrim-drag'),
                  behavior: HitTestBehavior.opaque,
                  onPanStart: (_) =>
                      unawaited(widget.controller.beginWindowDrag()),
                  onDoubleTap: () =>
                      unawaited(widget.controller.toggleMaximizeWindow()),
                ),
              ),
              Center(
                child: VelaOverlayTransition(
                  child: SizedBox(
                    width: panelWidth,
                    height: panelHeight,
                    child: Material(
                    color: tokens.oledPureBlack
                        ? tokens.stageMaskColor
                        : tokens.surfaceColor,
                    surfaceTintColor: Colors.transparent,
                    elevation: 24,
                    animationDuration: controlCenterDuration(
                      tokens,
                      kThemeChangeDuration,
                    ),
                    borderRadius: BorderRadius.circular(18),
                    clipBehavior: Clip.antiAlias,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(
                          color: tokens.hairlineBorderColor,
                        ),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: <Widget>[
                          _ControlCenterNav(
                            width: navWidth,
                            compact: narrow,
                            section: _section,
                            onSelect: (section) =>
                                setState(() => _selectSection(section)),
                            onBeginDrag: () =>
                                unawaited(widget.controller.beginWindowDrag()),
                            onToggleMaximize: () => unawaited(
                              widget.controller.toggleMaximizeWindow(),
                            ),
                          ),
                          VerticalDivider(
                            width: 1,
                            thickness: 1,
                            color: tokens.hairlineBorderColor,
                          ),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: <Widget>[
                                _ContentHeader(
                                  section: _section,
                                  onClose: widget.onClose,
                                  onBeginDrag: () => unawaited(
                                    widget.controller.beginWindowDrag(),
                                  ),
                                  onToggleMaximize: () => unawaited(
                                    widget.controller.toggleMaximizeWindow(),
                                  ),
                                ),
                                Divider(
                                  height: 1,
                                  thickness: 1,
                                  color: tokens.hairlineBorderColor,
                                ),
                                Expanded(
                                  child: PageStorage(
                                    key: const ValueKey('control-center-drafts'),
                                    bucket: _drafts,
                                    child: _buildSectionWithMotion(),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildSectionWithMotion() {
    return ClipRect(child: LayoutBuilder(builder: (context, constraints) =>
      WorkspaceTransition(
        identity: _section,
        index: _section.index,
        alwaysFromRight: true,
        distance: (constraints.maxWidth * .08).clamp(0.0, 72.0).toDouble(),
        exitDistance: 16,
        durationMs: 280,
        child: KeyedSubtree(
          key: ValueKey('control-center-content-${_section.name}'),
          child: KeyedSubtree(
            key: ValueKey('control-center-section-motion-${_section.name}'),
            child: _buildSection(),
          ),
        ),
      ),
    ));
  }

  Widget _buildSection() {
    return switch (_section) {
      ControlCenterSection.enhancement => ValueListenableBuilder<EnhancementStatus>(
        valueListenable: widget.enhancementStatus,
        builder: (context, status, _) =>
            ValueListenableBuilder<ManagedRuntimeSnapshot>(
          valueListenable: widget.managedRuntimeState ??
              const _ConstantValueListenable<ManagedRuntimeSnapshot>(
                ManagedRuntimeSnapshot.initial,
              ),
          builder: (context, managedRuntime, _) =>
              ValueListenableBuilder<EnhancementDownloadTaskState>(
            valueListenable: widget.enhancementDownloadState ??
                const _ConstantValueListenable<EnhancementDownloadTaskState>(
                  EnhancementDownloadTaskState.idle,
                ),
            builder: (context, downloadState, _) =>
                ValueListenableBuilder<List<EnhancementChainOption>>(
              valueListenable: widget.availableChainOptions ??
                  const _ConstantValueListenable<List<EnhancementChainOption>>(
                    <EnhancementChainOption>[],
                  ),
              builder: (context, availableChainOptions, _) =>
                  ValueListenableBuilder<EnhancementSlotBindings>(
                valueListenable: widget.slotBindings ??
                    const _ConstantValueListenable<EnhancementSlotBindings>(
                      EnhancementSlotBindings.defaults,
                    ),
                builder: (context, slotBindings, _) => EnhancementCenterPane(
                  status: status,
                  onImportRuntime: widget.onImportRuntime,
                  onRemoveRuntime: widget.onRemoveRuntime,
                  onSetEnabled: widget.onSetEnhancementEnabled,
                  onSelectPreset: widget.onSelectEnhancementPreset,
                  onRefreshPreflight: widget.onRefreshPreflight,
                  managedRuntime: managedRuntime,
                  downloadState: downloadState,
                  onStartManagedInstall: widget.onStartManagedInstall,
                  onInstallRifeAddon: widget.onInstallRifeAddon,
                  onPauseManagedDownload: widget.onPauseManagedDownload,
                  onResumeManagedDownload: widget.onResumeManagedDownload,
                  onCancelManagedDownload: widget.onCancelManagedDownload,
                  onSwitchRuntimeSource: widget.onSwitchRuntimeSource,
                  onUninstallManagedRuntime: widget.onUninstallManagedRuntime,
                  onClearDownloadCache: widget.onClearDownloadCache,
                  onSetProxyOverride: widget.onSetProxyOverride,
                  onChangeManagedRoot: widget.onChangeManagedRoot ??
                      widget.controller.pickAndChangeManagedRuntimeRoot,
                  onResetManagedRoot: widget.onResetManagedRoot ??
                      widget.controller.resetManagedRuntimeRootToDefault,
                  onUninstallPreviousManagedRoot:
                      widget.onUninstallPreviousManagedRoot ??
                      widget.controller.uninstallPreviousManagedRuntime,
                  availableChainOptions: availableChainOptions,
                  slotBindings: slotBindings,
                  onBindSlot: widget.onBindSlot,
                  workshop: widget.controller.enhancementService == null
                      ? null
                      : CustomSlotWorkshopSection(controller: widget.controller),
                ),
              ),
            ),
          ),
        ),
      ),
      ControlCenterSection.playback => _preferences(PlaybackPage.playback),
      ControlCenterSection.startup => _preferences(PlaybackPage.startup),
      ControlCenterSection.video => _preferences(PlaybackPage.video),
      ControlCenterSection.subtitles => _preferences(PlaybackPage.subtitles),
      ControlCenterSection.library => ControlCenterPanelBody(children: [
        const ControlCenterSectionTitle(title: '最近观看'),
        ControlCenterCard(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('查看打开过的剧集，包括尚未达到续播条件的记录。', style: controlCenterSecondaryText),
          const SizedBox(height: 10),
          ControlCenterActionButton(label: '观看历史', icon: Icons.history_rounded,
              onPressed: widget.onHistory),
        ])),
        const SizedBox(height: 14),
        const ControlCenterSectionTitle(title: '番剧信息与封面'),
        ValueListenableBuilder<AppRuntimePreferences>(
          valueListenable: widget.controller.runtimePreferencesListenable,
          builder: (_, prefs, _) => ControlCenterSwitchRow(
            label: '使用备用封面来源',
            description: '官方封面不可用时，可从 jsDelivr 获取 bangumi-data 目录，在本机匹配片名，'
                '或使用已匹配的弹幕海报。图片服务可见封面路径和 IP。关闭后保留本地缓存。',
            value: prefs.alternatePosters,
            switchKey: const ValueKey('library-alternate-posters'),
            onChanged: (value) async {
              try {
                await widget.controller.settingsStore.setAlternatePosters(value);
              } catch (_) {
                if (mounted) widget.controller.pushToast('封面设置仅本次生效，未能保存到磁盘');
              }
            },
          ),
        ),
        const SizedBox(height: 10),
        ControlCenterCard(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('重新匹配自动识别的番剧。手动绑定和观看进度会保留。', style: controlCenterSecondaryText),
          const SizedBox(height: 10),
          ControlCenterActionButton(label: '重置自动匹配', icon: Icons.refresh,
              onPressed: widget.onResetMatches),
        ])),
      ]),
      ControlCenterSection.network => NetworkSettingsPane(
        onToast: widget.controller.pushToast,
      ),
      ControlCenterSection.audio => AudioSettingsPane(
        languageSettings: _preferences(PlaybackPage.audio),
        coordinator: widget.controller.audioCoordinator,
      ),
      ControlCenterSection.danmaku => DanmakuSettingsPane(
        controller: widget.controller,
        offlineArchiveMaxBytes: widget.offlineArchiveMaxBytes,
        onOfflineArchiveMaxBytesChanged: widget.onSetOfflineArchiveMaxBytes,
        onClearOfflineArchive: widget.onClearOfflineArchive,
        onRefreshOfflineArchiveStats: widget.onRefreshOfflineArchiveStats,
        onSourceEnabledChanged: widget.onSetDanmakuSourceEnabled,
        onResetDanmakuBreakers: widget.onResetDanmakuBreakers,
        onRefreshSourceStatuses: widget.onRefreshDanmakuSourceStatuses,
        externalDanmakuService: widget.externalDanmakuService,
        danmakuProxyConfig: widget.danmakuProxyConfig,
        onApplyDanmakuProxy: widget.onApplyDanmakuProxy,
      ),
      ControlCenterSection.shortcuts => _buildShortcuts(
        widget.shortcutCoordinator,
      ),
      ControlCenterSection.appearance => _buildAppearance(
        widget.appearanceStore,
      ),
      ControlCenterSection.updatesAndDiagnostics => ControlCenterPanelBody(
        children: [
          GeneralUpdatePane(
            embedded: true,
            controller: widget.controller.selfUpdate,
            onExportProfile: widget.onExportProfile,
            onImportProfile: widget.onImportProfile,
          ),
          const SizedBox(height: 24),
          Align(
            // A zero-height anchor aligns the diagnostics heading with the
            // viewport even when the diagnostics pane is taller than it.
            key: _diagnosticsAnchor,
            child: const SizedBox.shrink(),
          ),
          DiagnosticsPane(
            snapshotLoader: widget.snapshotLoader,
            onOpenLink: _openProjectLink,
            embedded: true,
            controller: widget.controller,
            enhancementStatus: widget.enhancementStatus,
            uiFps: widget.uiFps,
          ),
        ],
      ),
      ControlCenterSection.about => Builder(
        builder: (context) => AboutVelaPane(
          onReportIssue: _reportIssue,
          onShowChangelog: () => _showChangelog(context),
          onOpenDiagnostics: _showDiagnostics,
          onOpenLink: _openProjectLink,
        ),
      ),
    };
  }

  Widget _buildShortcuts(ShortcutCoordinator? coordinator) =>
      ValueListenableBuilder<PlaybackPreferences>(
        valueListenable: widget.controller.playbackPreferencesNotifier,
        builder: (context, preferences, _) => ShortcutsSettingsPane(
          key: ValueKey(_shortcutEditorRevision),
          configListenable: coordinator?.configListenable ?? _temporaryShortcuts,
          holdBoostRate: preferences.holdBoostRate,
          onRebind: (action, isSecondary, chord) {
            if (coordinator != null) {
              return coordinator.rebind(
                action: action,
                isSecondary: isSecondary,
                chord: chord,
              );
            }
            final result = _temporaryShortcuts.value.rebind(
              action: action,
              isSecondary: isSecondary,
              chord: chord,
            );
            _temporaryShortcuts.value = result.config;
            return result;
          },
          onResetAction: (action) {
            if (coordinator != null) {
              unawaited(coordinator.resetAction(action));
            } else {
              _temporaryShortcuts.value =
                  _temporaryShortcuts.value.resetAction(action);
            }
          },
          onResetAll: () {
            if (coordinator != null) {
              unawaited(coordinator.resetAll());
            } else {
              _temporaryShortcuts.value = ShortcutConfig.defaults;
            }
          },
          onHoldBoostRateChanged: (rate) =>
              unawaited(widget.controller.setHoldBoostRate(rate)),
          onMouseWheelActionChanged: (action) {
            if (coordinator != null) {
              unawaited(coordinator.setMouseWheelAction(action));
            } else {
              _temporaryShortcuts.value =
                  _temporaryShortcuts.value.copyWith(mouseWheelAction: action);
            }
          },
          onMouseDoubleClickActionChanged: (action) {
            if (coordinator != null) {
              unawaited(coordinator.setMouseDoubleClickAction(action));
            } else {
              _temporaryShortcuts.value = _temporaryShortcuts.value.copyWith(
                mouseDoubleClickAction: action,
              );
            }
          },
          onRecordingStateChanged: (recording) =>
              _isRecordingShortcut = recording,
          onToast: widget.controller.pushToast,
        ),
      );

  Widget _preferences(PlaybackPage page) => PlaybackSettingsPane(
    key: ValueKey(page), controller: widget.controller, page: page,
  );

  Widget _buildAppearance(AppearanceStore? store) => AppearanceSettingsPane(
    fontSettings: _preferences(PlaybackPage.fonts),
    preferencesListenable: store?.preferencesListenable ?? _temporaryAppearance,
    onAccentChanged: (accent) {
      if (store != null) {
        unawaited(store.setAccent(accent));
      } else {
        _updateTemporaryAppearance(
          _temporaryAppearance.value.copyWith(accent: accent),
        );
      }
    },
    onOledPureBlackChanged: (enabled) {
      if (store != null) {
        unawaited(store.setOledPureBlack(enabled));
      } else {
        _updateTemporaryAppearance(
          _temporaryAppearance.value.copyWith(oledPureBlack: enabled),
        );
      }
    },
    onBackgroundTextureChanged: (texture) {
      if (store != null) {
        unawaited(store.setBackgroundTexture(texture));
      } else {
        _updateTemporaryAppearance(
          _temporaryAppearance.value.copyWith(backgroundTexture: texture),
        );
      }
    },
    onReduceMotionChanged: (enabled) {
      if (store != null) {
        unawaited(store.setReduceMotion(enabled));
      } else {
        _updateTemporaryAppearance(
          _temporaryAppearance.value.copyWith(reduceMotion: enabled),
        );
      }
    },
    onHomeAmbientTintChanged: (enabled) {
      if (store != null) {
        unawaited(store.setHomeAmbientTintEnabled(enabled));
      } else {
        _updateTemporaryAppearance(
          _temporaryAppearance.value.copyWith(homeAmbientTintEnabled: enabled),
        );
      }
    },
    onHomeLayoutModeChanged: (mode) {
      if (store != null) {
        unawaited(store.setHomeLayoutMode(mode));
      } else {
        _updateTemporaryAppearance(
          _temporaryAppearance.value.copyWith(homeLayoutMode: mode),
        );
      }
    },
    onDefaultStartTabChanged: (tab) {
      if (store != null) {
        unawaited(store.setDefaultStartTab(tab));
      } else {
        _updateTemporaryAppearance(
          _temporaryAppearance.value.copyWith(defaultStartTab: tab),
        );
      }
    },
    onMinimalHideTopBarChanged: (enabled) {
      if (store != null) {
        unawaited(store.setMinimalHideTopBar(enabled));
      } else {
        _updateTemporaryAppearance(
          _temporaryAppearance.value.copyWith(minimalHideTopBar: enabled),
        );
      }
    },
    onNavLayoutChanged: (layout) {
      if (store != null) {
        unawaited(store.setNavLayout(layout));
      } else {
        _updateTemporaryAppearance(
          _temporaryAppearance.value.copyWith(navLayout: layout),
        );
      }
    },
  );

  void _updateTemporaryAppearance(AppearancePreferences preferences) {
    if (_temporaryAppearance.value == preferences) return;
    _hasTemporaryAppearance = true;
    _temporaryAppearance.value = preferences;
  }
}

class _ControlCenterNav extends StatefulWidget {
  const _ControlCenterNav({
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
  final ValueChanged<ControlCenterSection> onSelect;
  final VoidCallback onBeginDrag;
  final VoidCallback onToggleMaximize;

  @override
  State<_ControlCenterNav> createState() => _ControlCenterNavState();
}

class _ControlCenterNavState extends State<_ControlCenterNav> {
  String? _query;

  @override
  Widget build(BuildContext context) {
    final width = widget.width;
    final compact = widget.compact;
    final section = widget.section;
    final q = _query?.trim().toLowerCase() ?? '';
    final matches = ControlCenterSection.values.where((s) =>
        '${s.label} ${s.keywords}'.toLowerCase().contains(q));
    final tokens = VelaAppearanceScope.of(context);
    return Container(
      width: width,
      color: tokens.insetSurfaceColor,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          GestureDetector(
            key: const ValueKey<String>('control-center-nav-header-drag'),
            behavior: HitTestBehavior.opaque,
            onPanStart: (_) => widget.onBeginDrag(),
            onDoubleTap: widget.onToggleMaximize,
            child: SizedBox(height: 46, child: Row(children: [
              const SizedBox(width: 12),
              Expanded(child: _query == null
                  ? Text('控制中心', style: Theme.of(context).textTheme.titleMedium?.copyWith(color: Colors.white))
                  : TextField(autofocus: true, style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: Colors.white),
                      decoration: InputDecoration(hintText: '搜索设置',
                          hintStyle: Theme.of(context).textTheme.bodyMedium?.copyWith(color: Colors.white60), border: InputBorder.none),
                      onChanged: (value) => setState(() => _query = value),
                      onSubmitted: (_) {
                        if (matches.isNotEmpty) {
                          widget.onSelect(matches.first);
                          setState(() => _query = null);
                        }
                      })),
              IconButton(tooltip: _query == null ? '搜索设置' : '结束搜索',
                  icon: Icon(_query == null ? Icons.search : Icons.close,
                      size: 18, color: Colors.white70),
                  onPressed: () => setState(() => _query = _query == null ? '' : null)),
            ])),
          ),
          Divider(height: 1, color: tokens.hairlineBorderColor),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  if (matches.isEmpty)
                    const Padding(padding: EdgeInsets.all(12),
                        child: Text('没有匹配的设置', style: controlCenterSecondaryText)),
                  for (final item in matches) ...[
                    if (q.isEmpty && (item == ControlCenterSection.video ||
                        item == ControlCenterSection.shortcuts))
                      Divider(indent: 14, endIndent: 14, color: tokens.hairlineBorderColor),
                    _NavItem(
                      section: item,
                      compact: compact,
                      active: section == item,
                      onTap: () {
                        widget.onSelect(item);
                        if (_query != null) setState(() => _query = null);
                      },
                    ),
                  ],
                ],
              ),
            ),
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
    final accent = VelaAppearanceScope.of(context).accentColor;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: Semantics(
        key: ValueKey<String>('control-center-nav-${section.name}'),
        selected: active,
        child: OutlinedButton(
          onPressed: onTap,
          style: OutlinedButton.styleFrom(
            alignment: AlignmentDirectional.centerStart,
            padding: EdgeInsets.symmetric(horizontal: compact ? 9 : 11, vertical: 6),
            visualDensity: VisualDensity.standard,
            minimumSize: const Size.fromHeight(30),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            foregroundColor: accent,
            backgroundColor: active ? accent.withValues(alpha: 0.16) : Colors.transparent,
            shape: const RoundedRectangleBorder(borderRadius: VelaVisualTokensFlutterX.controlRadius),
          ).copyWith(
            animationDuration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : controlCenterDuration(
              VelaAppearanceScope.of(context), const Duration(milliseconds: 160),
            ),
            side: WidgetStateProperty.resolveWith((states) {
              if (states.contains(WidgetState.focused)) return BorderSide(color: accent, width: 2);
              return BorderSide(color: active ? accent.withValues(alpha: 0.55) : Colors.transparent);
            }),
          ),
          child: Row(
            children: [
              Icon(section.icon, size: 16, color: active ? accent : Colors.white54),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  section.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: active ? Colors.white : Colors.white60,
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

class _ContentHeader extends StatelessWidget {
  const _ContentHeader({
    required this.section,
    required this.onClose,
    required this.onBeginDrag,
    required this.onToggleMaximize,
  });

  final ControlCenterSection section;
  final VoidCallback onClose;
  final VoidCallback onBeginDrag;
  final VoidCallback onToggleMaximize;

  @override
  Widget build(BuildContext context) {
    final accent = VelaAppearanceScope.of(context).accentColor;
    return SizedBox(
      height: 46,
      child: Row(
        children: <Widget>[
          Expanded(
            child: GestureDetector(
              key: const ValueKey<String>('control-center-header-drag'),
              behavior: HitTestBehavior.opaque,
              onPanStart: (_) => onBeginDrag(),
              onDoubleTap: onToggleMaximize,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(18, 0, 8, 0),
                child: ClipRect(child: WorkspaceTransition(
                  identity: section,
                  index: section.index,
                  alwaysFromRight: true,
                  distance: 8,
                  durationMs: 180,
                  child: Row(
                    children: <Widget>[
                      Icon(section.icon, size: 16, color: accent),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          section.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleLarge
                              ?.copyWith(color: Colors.white),
                        ),
                      ),
                    ],
                  ),
                )),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: IconButton(
              tooltip: '关闭 (Esc)',
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
              style: IconButton.styleFrom(
                shape: const RoundedRectangleBorder(
                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                ),
              ),
              onPressed: onClose,
              icon: const Icon(
                Icons.close_rounded,
                size: 17,
                color: Colors.white54,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ConstantValueListenable<T> implements ValueListenable<T> {
  const _ConstantValueListenable(this._value);

  final T _value;

  @override
  T get value => _value;

  @override
  void addListener(VoidCallback listener) {}

  @override
  void removeListener(VoidCallback listener) {}
}
