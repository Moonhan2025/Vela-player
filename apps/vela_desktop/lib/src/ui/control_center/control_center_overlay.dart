import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/foundation.dart' show ValueListenable;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import '../../config/index.dart'
    show
        kAppVersion,
        AppearanceStore,
        ShortcutCoordinator,
        resolveShortcutUsbHidUsage,
        IssueFeedbackHelper,
        StartupEnvironmentSnapshot,
        StartupEnvironmentProbe,
        VelaProfileTransferResult;
import '../../app/playback_orchestrator/index.dart';
import '../appearance_tokens_ext.dart';
import '../danmaku_source_status_widgets.dart';
import '../motion/vela_smooth_wheel_scroll.dart';
import '../vela_overlay_transition.dart';
import '../workspace/workspace_transition.dart';
import 'about_vela_pane.dart';
import 'appearance_settings_pane.dart';
import 'audio_settings_pane.dart';
import 'changelog_dialog.dart';
import 'control_center_search_bar.dart';
import 'control_center_widgets.dart';
import 'danmaku_settings_pane.dart';
import 'diagnostics_pane.dart';
import 'enhancement_center_pane.dart';
import 'general_update_pane.dart';
import 'network_settings_pane.dart';
import 'playback_settings_pane.dart';
import 'shortcuts_settings_pane.dart';

export 'control_center_search_bar.dart' show ControlCenterSection, ControlCenterSectionInfo;

/// One split settings overlay. Global navigation owns opening and restoring
/// focus on close. This shell arbitrates local and external location requests.
class ControlCenterOverlay extends StatefulWidget {
  const ControlCenterOverlay({
    super.key,
    required this.controller,
    required this.enhancementStatus,
    this.initialSection = ControlCenterSection.playback,
    this.settingsRequest,
    this.onSettingsConsumed,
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
  final ({SettingsMatch match, int serial})? settingsRequest;
  final ValueChanged<int>? onSettingsConsumed;
  final VoidCallback onClose;
  final Future<void> Function() onImportRuntime;
  final Future<void> Function() onRemoveRuntime;
  final Future<void> Function(bool enabled) onSetEnhancementEnabled;
  final VoidCallback? onHistory;
  final VoidCallback? onResetMatches;
  final Future<void> Function(EnhancementPreset preset) onSelectEnhancementPreset;
  final Future<void> Function() onRefreshPreflight;
  final ValueListenable<double>? uiFps;
  final Future<void> Function(Uri)? onOpenProjectLink;
  final Future<StartupEnvironmentSnapshot> Function()? snapshotLoader;
  final Future<VelaProfileTransferResult?> Function()? onExportProfile;
  final Future<VelaProfileTransferResult?> Function()? onImportProfile;
  final ShortcutCoordinator? shortcutCoordinator;
  final AppearanceStore? appearanceStore;
  final DanmakuOutboundProxyConfig? danmakuProxyConfig;
  final Future<void> Function(DanmakuOutboundProxyConfig config)? onApplyDanmakuProxy;
  final int? offlineArchiveMaxBytes;
  final Future<void> Function(int maxBytes)? onSetOfflineArchiveMaxBytes;
  final Future<void> Function()? onClearOfflineArchive;
  final Future<OfflineDanmakuArchiveStats> Function()? onRefreshOfflineArchiveStats;
  final Future<void> Function(String sourceKey, bool enabled)? onSetDanmakuSourceEnabled;
  final Future<DanmakuSourceResetOutcome> Function()? onResetDanmakuBreakers;
  final Future<List<DanmakuSourceStatusSnapshot>> Function()? onRefreshDanmakuSourceStatuses;
  final bool? externalDanmakuService;

  final ValueListenable<ManagedRuntimeSnapshot>? managedRuntimeState;
  final ValueListenable<EnhancementDownloadTaskState>? enhancementDownloadState;
  final Future<void> Function({required bool includeRife})? onStartManagedInstall;
  final Future<void> Function()? onInstallRifeAddon;
  final Future<void> Function()? onPauseManagedDownload;
  final Future<void> Function()? onResumeManagedDownload;
  final Future<void> Function()? onCancelManagedDownload;
  final Future<void> Function(EnhancementRuntimeSource source)? onSwitchRuntimeSource;
  final Future<void> Function()? onUninstallManagedRuntime;
  final Future<void> Function()? onClearDownloadCache;
  final Future<void> Function(String proxy)? onSetProxyOverride;
  final Future<void> Function()? onChangeManagedRoot;
  final Future<void> Function()? onResetManagedRoot;
  final Future<void> Function()? onUninstallPreviousManagedRoot;
  final ValueListenable<List<EnhancementChainOption>>? availableChainOptions;
  final ValueListenable<EnhancementSlotBindings>? slotBindings;
  final Future<void> Function(EnhancementConfigurableSlot slot, String? optionId)? onBindSlot;

  @override
  State<ControlCenterOverlay> createState() => _ControlCenterOverlayState();
}

class _ControlCenterOverlayState extends State<ControlCenterOverlay> {
  late ControlCenterSection _section = widget.initialSection;
  final _temporaryShortcuts = ValueNotifier(ShortcutConfig.defaults);
  final _temporaryAppearance = ValueNotifier(AppearancePreferences.defaults);
  bool _hasTemporaryAppearance = false;
  final _search = GlobalKey<ControlCenterSearchBarState>();
  SettingsMatch? _match;
  int _searchRevision = 0;
  int _lastSerial = -1;
  int? _pendingSerial;
  bool _isRecordingShortcut = false;
  int _shortcutEditorRevision = 0;
  final _diagnosticsAnchor = GlobalKey();
  final _drafts = PageStorageBucket();
  final FocusNode _overlayFocusNode = FocusNode(debugLabel: 'control-center-overlay');

  @override
  void initState() {
    super.initState();
    _bind(null);
  }

  @override
  void didUpdateWidget(ControlCenterOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    _bind(oldWidget);
  }

  void _bind(ControlCenterOverlay? old) {
    final request = widget.settingsRequest;
    if (request != null && request.serial > _lastSerial) {
      _lastSerial = request.serial;
      _selectSection(request.match.section, request.match, request.serial);
      return;
    }
    final changed = old?.initialSection != widget.initialSection;
    if (old?.controller != widget.controller || (changed && request == null)) {
      _selectSection(widget.initialSection);
    } else if (request == null && _pendingSerial != null) {
      _selectSection(_section);
    }
    if (request == null && widget.initialShowDiagnostics &&
        (changed || old?.initialShowDiagnostics != true)) {
      _revealDiagnostics();
    }
  }

  void _revealDiagnostics() {
    final revision = _searchRevision;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final context = _diagnosticsAnchor.currentContext;
      if (!mounted || context == null || revision != _searchRevision) return;
      unawaited(Scrollable.ensureVisible(context));
    });
  }

  void _located(String? reason) {
    final serial = _pendingSerial;
    _pendingSerial = null;
    _match = null;
    if (reason != null) widget.controller.pushToast(reason);
    if (serial != null) widget.onSettingsConsumed?.call(serial);
  }

  void _selectSection(ControlCenterSection section, [SettingsMatch? match, int? serial]) {
    _searchRevision++;
    _pendingSerial = serial;
    _match = match;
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
      final snapshot =
          await (widget.snapshotLoader?.call() ??
              StartupEnvironmentProbe(
                playbackCompatibility: widget.controller.settingsStore.isolateOverwolf,
              ).probe(
                runtimeConfig: widget.controller.runtimeConfig,
              ));
      final summary = await IssueFeedbackHelper.buildRedactedIssueSummary(snapshot);
      if (!mounted) return;
      await Clipboard.setData(ClipboardData(text: summary));
      if (!mounted) return;
      _openProjectLink(
        IssueFeedbackHelper.buildGitHubIssueUri(
          appVersion: kAppVersion,
          environmentSummary: summary,
        ),
      );
      widget.controller.pushToast('已复制脱敏诊断摘要，请在反馈页补充复现步骤');
    } catch (_) {
      if (mounted) widget.controller.pushToast('反馈未完成，请重试');
    }
  }

  void _showChangelog(BuildContext context) {
    unawaited(
      showControlCenterDialog<void>(
        context: context,
        builder: (_) => ChangelogDialog(
          onOpenGitHub: () => _openProjectLink(
            Uri.parse(
              'https://github.com/Moonhan2025/Vela-player/blob/v$kAppVersion/CHANGELOG.md',
            ),
          ),
        ),
      ),
    );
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
    if ((key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) &&
        _search.currentState?.submit() == true) {
      return KeyEventResult.handled;
    }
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
      final search = _search.currentState;
      final input = primary?.context?.findAncestorStateOfType<EditableTextState>();
      final range = input?.widget.controller.value.composing;
      if (search?.composing == true ||
          (range != null && range.isValid && !range.isCollapsed)) {
        // Keep the text client attached and let the platform IME handle Esc.
        return KeyEventResult.skipRemainingHandlers;
      }
      if (search?.collapse() == true) {
        _overlayFocusNode.requestFocus();
        return KeyEventResult.handled;
      }
      if (primary != null && primary != _overlayFocusNode && _isTextInputFocused(primary)) {
        primary.unfocus();
        _overlayFocusNode.requestFocus();
        return KeyEventResult.handled;
      }
      widget.onClose();
      return KeyEventResult.handled;
    }
    final coordinator = widget.shortcutCoordinator;
    final keys = HardwareKeyboard.instance;
    final action = coordinator != null
        ? coordinator.resolveKeyEvent(event)
        : ShortcutConfig.defaults.matchAction(
            ShortcutChord(
              usbHidUsage: resolveShortcutUsbHidUsage(event),
              ctrl: keys.isControlPressed,
              alt: keys.isAltPressed,
              shift: keys.isShiftPressed,
              meta: keys.isMetaPressed,
            ),
          );
    if (action == ShortcutAction.openDiagnostics) {
      if (_section == ControlCenterSection.shortcuts && _isRecordingShortcut) {
        return KeyEventResult.handled;
      }
      if (_isTextInputFocused(FocusManager.instance.primaryFocus)) {
        return KeyEventResult.ignored;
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
    final inheritedScope = context.dependOnInheritedWidgetOfExactType<VelaAppearanceScope>();
    return ValueListenableBuilder<AppearancePreferences>(
      valueListenable: store?.preferencesListenable ?? _temporaryAppearance,
      child: Builder(builder: _buildPanel),
      builder: (context, preferences, child) => ValueListenableBuilder<AppRuntimePreferences>(
        valueListenable: widget.controller.runtimePreferencesListenable,
        child: child,
        builder: (context, runtime, panel) {
          final effectiveReduceMotion =
              (inheritedScope?.tokens.reduceMotion ?? false) ||
              runtime.effectiveReduceMotion;
          final tokens = store == null && !_hasTemporaryAppearance && inheritedScope != null
              ? (effectiveReduceMotion == inheritedScope.tokens.reduceMotion
                    ? inheritedScope.tokens
                    : resolveLiveVelaVisualTokens(
                        context,
                        preferences,
                        effectiveReduceMotion: effectiveReduceMotion,
                      ))
              : resolveLiveVelaVisualTokens(
                  context,
                  preferences,
                  effectiveReduceMotion: effectiveReduceMotion,
                );
          return VelaAppearanceScope(tokens: tokens, child: panel!);
        },
      ),
    );
  }

  Widget _buildPanel(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return Theme(data: controlCenterTheme(context, tokens), child: _buildFrame(tokens));
  }

  Widget _buildFrame(VelaVisualTokens tokens) {
    return Focus(
      focusNode: _overlayFocusNode,
      autofocus: true,
      onKeyEvent: _handleKey,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final panelWidth = (constraints.maxWidth - 32).clamp(0.0, 1040.0).toDouble();
          final panelHeight = (constraints.maxHeight - 32).clamp(0.0, 720.0).toDouble();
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
                child: VelaOverlayTransition(
                  opacityOnly: true,
                  child: ColoredBox(color: tokens.scrimColor),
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
                  onPanStart: (_) => unawaited(widget.controller.beginWindowDrag()),
                  onDoubleTap: () => unawaited(widget.controller.toggleMaximizeWindow()),
                ),
              ),
              Center(
                child: VelaOverlayTransition(
                  child: Container(
                    decoration: BoxDecoration(
                      borderRadius: VelaVisualTokensFlutterX.dialogRadius,
                      boxShadow: tokens.elevatedDropShadows,
                    ),
                    width: panelWidth,
                    height: panelHeight,
                    child: Material(
                      color: tokens.oledPureBlack
                          ? tokens.stageMaskColor
                          : tokens.surfaceColor,
                      surfaceTintColor: tokens.surfaceColor.withValues(alpha: 0),
                      shadowColor: tokens.shadowTintColor.withValues(alpha: 0),
                      elevation: 24,
                      animationDuration: controlCenterDuration(tokens, kThemeChangeDuration),
                      borderRadius: VelaVisualTokensFlutterX.dialogRadius,
                      clipBehavior: Clip.antiAlias,
                      child: DecoratedBox(
                        position: DecorationPosition.foreground,
                        decoration: BoxDecoration(
                          borderRadius: VelaVisualTokensFlutterX.dialogRadius,
                          border: tokens.overlayBorder,
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            ControlCenterSearchBar(
                              key: _search,
                              width: navWidth,
                              compact: narrow,
                              section: _section,
                              onSelect: (section, match) {
                                _overlayFocusNode.requestFocus();
                                setState(() => _selectSection(section, match));
                              },
                              onBeginDrag: () =>
                                  unawaited(widget.controller.beginWindowDrag()),
                              onToggleMaximize: () =>
                                  unawaited(widget.controller.toggleMaximizeWindow()),
                            ),
                            VerticalDivider(
                              width: 1,
                              thickness: 1,
                              color: tokens.subtleDividerColor,
                            ),
                            Expanded(
                              child: Container(
                                margin: const EdgeInsets.all(8),
                                clipBehavior: Clip.antiAlias,
                                decoration: BoxDecoration(
                                  borderRadius: VelaVisualTokensFlutterX.cardRadius,
                                  color: tokens.oledPureBlack
                                      ? tokens.stageMaskColor
                                      : tokens.isLight
                                      ? tokens.insetSurfaceColor
                                      : tokens.cardSurfaceColor,
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: <Widget>[
                                    _ContentHeader(
                                      section: _section,
                                      onClose: widget.onClose,
                                      onBeginDrag: () =>
                                          unawaited(widget.controller.beginWindowDrag()),
                                      onToggleMaximize: () =>
                                          unawaited(widget.controller.toggleMaximizeWindow()),
                                    ),
                                    Divider(
                                      indent: 16,
                                      endIndent: 16,
                                      height: 1,
                                      thickness: 1,
                                      color: tokens.subtleDividerColor,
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
    return ClipRect(
      child: LayoutBuilder(
        builder: (context, constraints) => WorkspaceTransition(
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
              child: _SettingsPage(
                key: PageStorageKey(_section),
                controller: widget.controller,
                revision: _searchRevision,
                match: _match,
                isCurrent: (revision) =>
                    mounted && revision == _searchRevision && _match != null,
                onLocated: _located,
                child: _buildSection(),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSection() {
    return switch (_section) {
      ControlCenterSection.enhancement => ValueListenableBuilder<EnhancementStatus>(
        valueListenable: widget.enhancementStatus,
        builder: (context, status, _) => ValueListenableBuilder<ManagedRuntimeSnapshot>(
          valueListenable:
              widget.managedRuntimeState ??
              const _ConstantValueListenable<ManagedRuntimeSnapshot>(
                ManagedRuntimeSnapshot.initial,
              ),
          builder: (context, managedRuntime, _) =>
              ValueListenableBuilder<EnhancementDownloadTaskState>(
                valueListenable:
                    widget.enhancementDownloadState ??
                    const _ConstantValueListenable<EnhancementDownloadTaskState>(
                      EnhancementDownloadTaskState.idle,
                    ),
                builder: (context, downloadState, _) =>
                    ValueListenableBuilder<List<EnhancementChainOption>>(
                      valueListenable:
                          widget.availableChainOptions ??
                          const _ConstantValueListenable<List<EnhancementChainOption>>(
                            <EnhancementChainOption>[],
                          ),
                      builder: (context, availableChainOptions, _) =>
                          ValueListenableBuilder<EnhancementSlotBindings>(
                            valueListenable:
                                widget.slotBindings ??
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
                              onChangeManagedRoot:
                                  widget.onChangeManagedRoot ??
                                  widget.controller.pickAndChangeManagedRuntimeRoot,
                              onResetManagedRoot:
                                  widget.onResetManagedRoot ??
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
      ControlCenterSection.library => ControlCenterPanelBody(
        children: [
          const ControlCenterSectionTitle(title: '最近观看'),
          ControlCenterCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Builder(
                  builder: (context) => Text(
                    '也会记录未达到续播条件的剧集。',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                const SizedBox(height: 10),
                ControlCenterActionButton(
                  label: '观看历史',
                  icon: Icons.history_rounded,
                  onPressed: widget.onHistory,
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          const ControlCenterSectionTitle(title: '番剧信息与封面'),
          ValueListenableBuilder<AppRuntimePreferences>(
            valueListenable: widget.controller.runtimePreferencesListenable,
            builder: (_, prefs, _) => ControlCenterSwitchRow(
              label: '使用备用封面来源',
              description:
                  '官方封面缺失时，用匹配的弹幕海报，或从 jsDelivr 获取 bangumi-data 在本机匹配。'
                  '图片服务可见封面路径和 IP。关闭后保留缓存。',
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
          ControlCenterCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Builder(
                  builder: (context) => Text(
                    '重新匹配自动识别项，保留手动绑定和进度。',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                const SizedBox(height: 10),
                ControlCenterActionButton(
                  label: '重置自动匹配',
                  icon: Icons.refresh,
                  onPressed: widget.onResetMatches,
                ),
              ],
            ),
          ),
        ],
      ),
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
      ControlCenterSection.shortcuts => _buildShortcuts(widget.shortcutCoordinator),
      ControlCenterSection.appearance => _buildAppearance(widget.appearanceStore),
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
            // Align the heading even when diagnostics exceeds the viewport.
            key: _diagnosticsAnchor,
            child: const SizedBox.shrink(),
          ),
          DiagnosticsPane(
            snapshotLoader: widget.snapshotLoader,
            onOpenLink: (uri) async {
              await (widget.onOpenProjectLink ?? widget.controller.openProjectLink)(uri);
              return null;
            },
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
              _temporaryShortcuts.value = _temporaryShortcuts.value.resetAction(action);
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
              _temporaryShortcuts.value = _temporaryShortcuts.value.copyWith(
                mouseWheelAction: action,
              );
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
          onRecordingStateChanged: (recording) => _isRecordingShortcut = recording,
          onToast: widget.controller.pushToast,
        ),
      );

  Widget _preferences(PlaybackPage page) =>
      PlaybackSettingsPane(key: ValueKey(page), controller: widget.controller, page: page);

  Future<void> _saveAppearance({
    VelaAccentPalette? accent,
    bool? oledPureBlack,
    VelaSurfaceTheme? surfaceTheme,
    bool? followSystemBrightness,
    VisualQualityTier? qualityTier,
    HomeBackgroundTexture? backgroundTexture,
    bool? homeAmbientTintEnabled,
    HomeLayoutMode? homeLayoutMode,
    WorkspaceStartTab? defaultStartTab,
    bool? minimalHideTopBar,
    WorkspaceNavLayout? navLayout,
  }) async {
    final store = widget.appearanceStore;
    if (store == null) {
      final next = _temporaryAppearance.value.copyWith(
        accent: accent,
        oledPureBlack: oledPureBlack,
        surfaceTheme: surfaceTheme,
        followSystemBrightness: followSystemBrightness,
        qualityTier: qualityTier,
        backgroundTexture: backgroundTexture,
        homeAmbientTintEnabled: homeAmbientTintEnabled,
        homeLayoutMode: homeLayoutMode,
        defaultStartTab: defaultStartTab,
        minimalHideTopBar: minimalHideTopBar,
        navLayout: navLayout,
      );
      if (_temporaryAppearance.value == next) return;
      _hasTemporaryAppearance = true;
      _temporaryAppearance.value = next;
      return;
    }
    try {
      await store.patch(
        accent: accent,
        oledPureBlack: oledPureBlack,
        surfaceTheme: surfaceTheme,
        followSystemBrightness: followSystemBrightness,
        qualityTier: qualityTier,
        backgroundTexture: backgroundTexture,
        homeAmbientTintEnabled: homeAmbientTintEnabled,
        homeLayoutMode: homeLayoutMode,
        defaultStartTab: defaultStartTab,
        minimalHideTopBar: minimalHideTopBar,
        navLayout: navLayout,
        current: () => mounted && widget.appearanceStore == store,
      );
    } catch (_) {
      if (!mounted) return;
      widget.controller.pushToast('外观设置未能保存到磁盘');
    }
  }

  Widget _buildAppearance(AppearanceStore? store) => AppearanceSettingsPane(
    fontSettings: _preferences(PlaybackPage.fonts),
    preferencesListenable: store?.preferencesListenable ?? _temporaryAppearance,
    onSurfaceThemeChanged: (value) => unawaited(_saveAppearance(surfaceTheme: value)),
    onFollowSystemBrightnessChanged: (value) =>
        unawaited(_saveAppearance(followSystemBrightness: value)),
    onQualityTierChanged: (value) => unawaited(_saveAppearance(qualityTier: value)),
    onAccentChanged: (value) => unawaited(_saveAppearance(accent: value)),
    onOledPureBlackChanged: (value) => unawaited(_saveAppearance(oledPureBlack: value)),
    onBackgroundTextureChanged: (value) =>
        unawaited(_saveAppearance(backgroundTexture: value)),
    onHomeAmbientTintChanged: (value) =>
        unawaited(_saveAppearance(homeAmbientTintEnabled: value)),
    onHomeLayoutModeChanged: (value) => unawaited(_saveAppearance(homeLayoutMode: value)),
    onDefaultStartTabChanged: (value) => unawaited(_saveAppearance(defaultStartTab: value)),
    onMinimalHideTopBarChanged: (value) =>
        unawaited(_saveAppearance(minimalHideTopBar: value)),
    onNavLayoutChanged: (value) => unawaited(_saveAppearance(navLayout: value)),
  );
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
    final tokens = VelaAppearanceScope.of(context);
    final accent = tokens.isLight ? tokens.focusRingColor : tokens.accentColor;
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
                child: ClipRect(
                  child: WorkspaceTransition(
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
                                ?.copyWith(color: tokens.textPrimaryColor),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: IconButton(
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
              style: IconButton.styleFrom(
                hoverColor: tokens.controlHoverFillColor,
                focusColor: tokens.controlActiveFillColor,
                shape: const RoundedRectangleBorder(
                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                ),
              ).copyWith(
                side: WidgetStateProperty.resolveWith((states) =>
                    states.contains(WidgetState.focused)
                        ? BorderSide(color: tokens.focusRingColor, width: 2)
                        : BorderSide.none),
              ),
              onPressed: onClose,
              icon: Icon(
                Icons.close_rounded,
                size: 17,
                color: tokens.iconMutedColor,
                semanticLabel: '关闭',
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

// Each transition layer owns its scroll position. An outgoing panel must
// never attach to the incoming wheel controller or answer a later search.
class _SettingsPage extends StatefulWidget {
  const _SettingsPage({
    super.key,
    required this.isCurrent,
    required this.onLocated,
    required this.controller,
    required this.revision,
    required this.match,
    required this.child,
  });

  final VelaPlayerController controller;
  final int revision;
  final bool Function(int) isCurrent;
  final ValueChanged<String?> onLocated;
  final SettingsMatch? match;
  final Widget child;

  @override
  State<_SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<_SettingsPage> {
  final _scroll = ScrollController();
  final _locator = SettingsTargetLocator();
  Rect? _highlight;
  Timer? _expiry;

  @override
  void initState() {
    super.initState();
    _reveal();
  }

  @override
  void didUpdateWidget(_SettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Acknowledging the request must not erase its still-visible mark.
    if (widget.revision != oldWidget.revision) {
      _cancel();
      _reveal();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!TickerMode.valuesOf(context).enabled) _cancel();
  }

  void _cancel() {
    _locator.cancel();
    _expiry?.cancel();
    _highlight = null;
  }

  void _reveal() {
    final match = widget.match;
    if (match == null) return;
    final revision = widget.revision;
    _locator.reveal(
      context,
      match,
      serial: revision,
      isCurrent: () => mounted && widget.revision == revision &&
          widget.match == match && widget.isCurrent(revision),
      onComplete: (mark, reason) {
        if (mark != null) {
          setState(() => _highlight = mark);
          _expiry = Timer(const Duration(seconds: 2), _clear);
        }
        widget.onLocated(reason);
      },
    );
  }

  void _clear() {
    if (_highlight != null) setState(() => _highlight = null);
  }

  @override
  void dispose() {
    _cancel();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return Stack(
      fit: StackFit.expand,
      children: [
        NotificationListener<ScrollStartNotification>(
          onNotification: (event) {
            if (event.depth == 0) _clear();
            return false;
          },
          child: ListenableBuilder(
            listenable: widget.controller,
            builder: (context, child) => VelaSmoothWheelScroll(
              enabled: !widget.controller.mediaVisible,
              controller: _scroll,
              child: child!,
            ),
            child: PrimaryScrollController(
              controller: _scroll,
              automaticallyInheritForPlatforms: TargetPlatform.values.toSet(),
              child: widget.child,
            ),
          ),
        ),
        if (_highlight case final rect?)
          Positioned.fromRect(
            rect: rect,
            child: IgnorePointer(
              child: DecoratedBox(
                key: const ValueKey('control-center-search-highlight'),
                decoration: BoxDecoration(
                  color: tokens.controlActiveFillColor,
                  border: Border.all(color: tokens.focusRingColor),
                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                ),
              ),
            ),
          ),
      ],
    );
  }
}
