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
import 'about_vela_pane.dart';
import 'appearance_settings_pane.dart';
import 'audio_settings_pane.dart';
import 'control_center_widgets.dart';
import 'danmaku_settings_pane.dart';
import 'diagnostics_pane.dart';
import 'enhancement_center_pane.dart';
import 'general_update_pane.dart';
import 'playback_settings_pane.dart';
import 'shortcuts_settings_pane.dart';

/// The left-rail destinations of the Vela control centre.
enum ControlCenterSection {
  playback,
  audio,
  shortcuts,
  danmaku,
  appearance,
  enhancement,
  updatesAndDiagnostics,
  about,
}

extension ControlCenterSectionInfo on ControlCenterSection {
  String get label => switch (this) {
    ControlCenterSection.enhancement => '画质增强',
    ControlCenterSection.playback => '基本与播放',
    ControlCenterSection.audio => '音频',
    ControlCenterSection.danmaku => '弹幕',
    ControlCenterSection.shortcuts => '操作与快捷键',
    ControlCenterSection.appearance => '外观设置',
    ControlCenterSection.updatesAndDiagnostics => '更新与诊断',
    ControlCenterSection.about => '关于',
  };

  IconData get icon => switch (this) {
    ControlCenterSection.enhancement => Icons.auto_awesome_rounded,
    ControlCenterSection.playback => Icons.play_circle_outline_rounded,
    ControlCenterSection.audio => Icons.graphic_eq_rounded,
    ControlCenterSection.danmaku => Icons.subtitles_rounded,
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
    this.onCheckUpdates,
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
  final Future<void> Function(EnhancementPreset preset)
      onSelectEnhancementPreset;
  final Future<void> Function() onRefreshPreflight;
  final ValueListenable<double>? uiFps;
  final Future<void> Function()? onCheckUpdates;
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
      _section = widget.initialSection;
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

  void _showUpdates({bool diagnostics = false}) {
    setState(() => _section = ControlCenterSection.updatesAndDiagnostics);
    if (diagnostics) _revealDiagnostics();
  }

  void _checkUpdates() {
    _showUpdates();
    final check = widget.onCheckUpdates ?? widget.controller.selfUpdate.check;
    unawaited(check());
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

  void _showChangelog() {
    unawaited(showControlCenterDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Vela 更新日志'),
        content: const Text(
          'v$kAppVersion\n'
          '新增控制中心独立音频页签（输出设备热切换、200% 音量增益、夜间动态均衡、分设备延迟记忆、'
          'WASAPI 独占、源码直通与 10 段均衡器）；新增弹幕屏蔽规则中心、剧透防火墙、高能波峰热词预览与 B 键跳转、'
          '播完本集睡眠定时，以及 Windows 文件拖放与全方括号命名识别等体验修复。\n\n'
          '完整更新日志包含其余改动与历次版本记录。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
          TextButton(
            onPressed: () => _openProjectLink(Uri.parse(
              'https://github.com/Moonhan2025/Vela-player/releases/tag/v$kAppVersion',
            )),
            child: const Text('当前版本发布说明'),
          ),
          FilledButton(
            onPressed: () => _openProjectLink(Uri.parse(
              'https://github.com/Moonhan2025/Vela-player/blob/v$kAppVersion/CHANGELOG.md',
            )),
            child: const Text('打开完整更新日志'),
          ),
        ],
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
                                setState(() => _section = section),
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
                                  child: KeyedSubtree(
                                    key: ValueKey<String>(
                                      'control-center-content-${_section.name}',
                                    ),
                                    child: _buildSectionWithMotion(tokens),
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

  Widget _buildSectionWithMotion(VelaVisualTokens tokens) {
    return VelaOverlayTransition(
      key: ValueKey<String>('control-center-section-motion-${_section.name}'),
      opacityOnly: true,
      enterDuration: const Duration(milliseconds: 150),
      exitDuration: const Duration(milliseconds: 110),
      reduceMotionDuration: const Duration(milliseconds: 80),
      child: _buildSection(),
    );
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
      ControlCenterSection.playback => PlaybackSettingsPane(
        controller: widget.controller,
      ),
      ControlCenterSection.audio => AudioSettingsPane(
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
      ControlCenterSection.about => AboutVelaPane(
        onReportIssue: _reportIssue,
        onCheckUpdates: _checkUpdates,
        onShowChangelog: _showChangelog,
        onOpenUpdateSettings: _showUpdates,
        onOpenDiagnostics: () => _showUpdates(diagnostics: true),
        onOpenLink: _openProjectLink,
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

  Widget _buildAppearance(AppearanceStore? store) => AppearanceSettingsPane(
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
  );

  void _updateTemporaryAppearance(AppearancePreferences preferences) {
    if (_temporaryAppearance.value == preferences) return;
    _hasTemporaryAppearance = true;
    _temporaryAppearance.value = preferences;
  }
}

class _ControlCenterNav extends StatelessWidget {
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
  Widget build(BuildContext context) {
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
            onPanStart: (_) => onBeginDrag(),
            onDoubleTap: onToggleMaximize,
            child: const SizedBox(
              height: 46,
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: 14),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '控制中心',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: VelaTypographyTokens.title,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
            ),
          ),
          Divider(height: 1, color: tokens.hairlineBorderColor),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  for (final item in ControlCenterSection.values)
                    _NavItem(
                      section: item,
                      compact: compact,
                      active: section == item,
                      onTap: () => onSelect(item),
                    ),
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
            padding: EdgeInsets.symmetric(horizontal: compact ? 9 : 11, vertical: 9),
            minimumSize: const Size.fromHeight(36),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            foregroundColor: accent,
            backgroundColor: active ? accent.withValues(alpha: 0.16) : Colors.transparent,
            shape: const RoundedRectangleBorder(borderRadius: VelaVisualTokensFlutterX.controlRadius),
          ).copyWith(
            animationDuration: controlCenterDuration(
              VelaAppearanceScope.of(context), const Duration(milliseconds: 120),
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
                  style: TextStyle(
                    color: active ? Colors.white : Colors.white60,
                    fontSize: compact ? 11 : 12,
                    fontWeight: active ? FontWeight.w700 : FontWeight.w500,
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
                child: Row(
                  children: <Widget>[
                    Icon(section.icon, size: 16, color: accent),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        section.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: VelaTypographyTokens.title,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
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
