import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/foundation.dart' show ValueListenable;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import '../../app/app_version.dart';
import '../../app/vela_player_controller.dart';
import '../vela_brand_mark.dart';
import 'control_center_widgets.dart';
import 'danmaku_settings_pane.dart';
import 'diagnostics_pane.dart';
import 'enhancement_center_pane.dart';
import 'general_update_pane.dart';
import 'playback_settings_pane.dart';

/// The five left-rail destinations of the Vela control centre.
enum ControlCenterSection { enhancement, playback, danmaku, general, diagnostics }

extension ControlCenterSectionInfo on ControlCenterSection {
  String get label => switch (this) {
    ControlCenterSection.enhancement => '画质增强中控',
    ControlCenterSection.playback => '播放与字幕',
    ControlCenterSection.danmaku => '弹幕',
    ControlCenterSection.general => '常规与更新',
    ControlCenterSection.diagnostics => '诊断与关于',
  };

  IconData get icon => switch (this) {
    ControlCenterSection.enhancement => Icons.auto_awesome_rounded,
    ControlCenterSection.playback => Icons.play_circle_outline_rounded,
    ControlCenterSection.danmaku => Icons.subtitles_rounded,
    ControlCenterSection.general => Icons.system_update_alt_rounded,
    ControlCenterSection.diagnostics => Icons.analytics_outlined,
  };
}

/// Centered split "Vela 控制中心" thin shell.
///
/// Responsibilities (deliberately minimal):
/// - scrim + centered split card;
/// - left rail with the five sections;
/// - close button, Escape and Ctrl+Shift+D (toggle-off prototype);
/// - mounting one shell-less pane at a time.
///
/// It does **not** own business state: enhancement state is read from the
/// injected `ValueListenable<EnhancementStatus>`, and every cross-boundary
/// action (import / remove / enable / preset / refresh / close) is an injected
/// callback. Escaping the dialog is routed through [onClose]; T4 remains the
/// owner of the global Esc ladder when this overlay is wired into the shell.
class ControlCenterOverlay extends StatefulWidget {
  const ControlCenterOverlay({
    super.key,
    required this.controller,
    required this.enhancementStatus,
    required this.initialSection,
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
  });

  final VelaPlayerController controller;
  final ValueListenable<EnhancementStatus> enhancementStatus;
  final ControlCenterSection initialSection;
  final VoidCallback onClose;
  final Future<void> Function() onImportRuntime;
  final Future<void> Function() onRemoveRuntime;
  final Future<void> Function(bool enabled) onSetEnhancementEnabled;
  final Future<void> Function(EnhancementPreset preset)
      onSelectEnhancementPreset;
  final Future<void> Function() onRefreshPreflight;
  final ValueListenable<double>? uiFps;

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

  @override
  State<ControlCenterOverlay> createState() => _ControlCenterOverlayState();
}

class _ControlCenterOverlayState extends State<ControlCenterOverlay> {
  late ControlCenterSection _section = widget.initialSection;
  final FocusNode _overlayFocusNode = FocusNode(
    debugLabel: 'control-center-overlay',
  );

  @override
  void didUpdateWidget(ControlCenterOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialSection != widget.initialSection) {
      _section = widget.initialSection;
    }
  }

  @override
  void dispose() {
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
      // Toggle-off prototype: opening the centre stays the shell's job.
      widget.onClose();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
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
          final navWidth = narrow ? 136.0 : 200.0;
          return Stack(
            key: const ValueKey<String>('control-center-overlay'),
            fit: StackFit.expand,
            children: <Widget>[
              GestureDetector(
                key: const ValueKey<String>('control-center-scrim'),
                behavior: HitTestBehavior.opaque,
                onTap: widget.onClose,
                child: const ColoredBox(color: Color(0x99000000)),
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
                child: SizedBox(
                  width: panelWidth,
                  height: panelHeight,
                  child: Material(
                    color: kControlCenterSurface,
                    elevation: 24,
                    borderRadius: BorderRadius.circular(18),
                    clipBehavior: Clip.antiAlias,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(color: const Color(0x26FFFFFF)),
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
                            onClose: widget.onClose,
                            onBeginDrag: () =>
                                unawaited(widget.controller.beginWindowDrag()),
                            onToggleMaximize: () => unawaited(
                              widget.controller.toggleMaximizeWindow(),
                            ),
                          ),
                          const VerticalDivider(
                            width: 1,
                            thickness: 1,
                            color: Color(0x1FFFFFFF),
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
                                const Divider(
                                  height: 1,
                                  thickness: 1,
                                  color: Color(0x1AFFFFFF),
                                ),
                                Expanded(
                                  child: KeyedSubtree(
                                    key: ValueKey<String>(
                                      'control-center-content-${_section.name}',
                                    ),
                                    child: _buildSection(),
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
            ],
          );
        },
      ),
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
            builder: (context, downloadState, _) => EnhancementCenterPane(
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
            ),
          ),
        ),
      ),
      ControlCenterSection.playback => PlaybackSettingsPane(
        controller: widget.controller,
      ),
      ControlCenterSection.danmaku => DanmakuSettingsPane(
        controller: widget.controller,
      ),
      ControlCenterSection.general => GeneralUpdatePane(
        controller: widget.controller.selfUpdate,
        currentVersion: kAppVersion,
        channel: kAppReleaseChannel,
      ),
      ControlCenterSection.diagnostics => DiagnosticsPane(
        controller: widget.controller,
        enhancementStatus: widget.enhancementStatus,
        uiFps: widget.uiFps,
      ),
    };
  }
}

class _ControlCenterNav extends StatelessWidget {
  const _ControlCenterNav({
    required this.width,
    required this.compact,
    required this.section,
    required this.onSelect,
    required this.onClose,
    required this.onBeginDrag,
    required this.onToggleMaximize,
  });

  final double width;
  final bool compact;
  final ControlCenterSection section;
  final ValueChanged<ControlCenterSection> onSelect;
  final VoidCallback onClose;
  final VoidCallback onBeginDrag;
  final VoidCallback onToggleMaximize;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: width,
      color: const Color(0xFF101218),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          GestureDetector(
            key: const ValueKey<String>('control-center-nav-header-drag'),
            behavior: HitTestBehavior.opaque,
            onPanStart: (_) => onBeginDrag(),
            onDoubleTap: onToggleMaximize,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 16, 12, 10),
              child: Row(
                children: <Widget>[
                  const VelaBrandMark(size: 30, borderRadius: 9),
                  if (!compact) ...<Widget>[
                    const SizedBox(width: 9),
                    const Expanded(
                      child: Text(
                        'Vela 控制中心',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const Divider(height: 1, color: Color(0x14FFFFFF)),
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
          const Divider(height: 1, color: Color(0x14FFFFFF)),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                if (!compact)
                  const Padding(
                    padding: EdgeInsets.only(bottom: 8),
                    child: Text(
                      '版本 $kAppVersion · 渠道 $kAppReleaseChannel',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: Colors.white38, fontSize: 10),
                    ),
                  ),
                OutlinedButton.icon(
                  key: const ValueKey<String>('control-center-close'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white70,
                    side: const BorderSide(color: Colors.white24),
                    padding: const EdgeInsets.symmetric(vertical: 8),
                  ),
                  onPressed: onClose,
                  icon: const Icon(Icons.close_rounded, size: 15),
                  label: const Text(
                    '关闭 (Esc)',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5),
                  ),
                ),
              ],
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
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          key: ValueKey<String>('control-center-nav-${section.name}'),
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            padding: EdgeInsets.symmetric(
              horizontal: compact ? 9 : 11,
              vertical: 9,
            ),
            decoration: BoxDecoration(
              color: active
                  ? kControlCenterAccent.withValues(alpha: 0.16)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(9),
              border: Border.all(
                color: active
                    ? kControlCenterAccent.withValues(alpha: 0.55)
                    : Colors.transparent,
              ),
            ),
            child: Row(
              children: <Widget>[
                Icon(
                  section.icon,
                  size: 16,
                  color: active ? kControlCenterAccent : Colors.white54,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    section.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: active ? Colors.white : Colors.white60,
                      fontSize: compact ? 11 : 12,
                      fontWeight:
                          active ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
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
    return Row(
      children: <Widget>[
        Expanded(
          child: GestureDetector(
            key: const ValueKey<String>('control-center-header-drag'),
            behavior: HitTestBehavior.opaque,
            onPanStart: (_) => onBeginDrag(),
            onDoubleTap: onToggleMaximize,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 12, 8, 12),
              child: Row(
                children: <Widget>[
                  Icon(section.icon, size: 15, color: kControlCenterAccent),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      section.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12.5,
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
            onPressed: onClose,
            icon: const Icon(
              Icons.close_rounded,
              size: 17,
              color: Colors.white54,
            ),
          ),
        ),
      ],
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
