import 'dart:async';
import 'dart:convert';

import 'package:file_selector/file_selector.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import '../../app/vela_player_controller.dart';
import '../appearance_tokens_ext.dart';
import '../enhancement_status_capsule.dart';
import '../slot_labels.dart';
import '../vela_toast.dart';
import 'control_center_widgets.dart';
import 'custom_slot_risk_dialog.dart';
import 'custom_slot_workshop_dialog.dart';
import 'managed_enhancement_widgets.dart';

/// Shell-less enhancement centre pane ("NVIDIA AI 增强（AJI 原生加速）").
///
/// Decoupling contract:
/// - receives immutable [status], [managedRuntime], and [downloadState]
///   snapshots from the overlay's localized `ValueListenableBuilder`s; it
///   never copies business state into local fields;
/// - only the busy flag for in-flight injected callbacks and pure UI state
///   (`_includeRife`, `_confirmUninstall`, `_proxyCollapsed`, proxy input focus/
///   controller) live in State;
/// - never dismisses a dialog, never opens a route, never calls the
///   controller directly — every cross-boundary action is an injected
///   callback.
class EnhancementCenterPane extends StatefulWidget {
  const EnhancementCenterPane({
    super.key,
    required this.status,
    required this.onImportRuntime,
    required this.onRemoveRuntime,
    required this.onSetEnabled,
    required this.onSelectPreset,
    required this.onRefreshPreflight,
    this.managedRuntime = ManagedRuntimeSnapshot.initial,
    this.downloadState = EnhancementDownloadTaskState.idle,
    this.onStartManagedInstall,
    this.onInstallRifeAddon,
    this.onPauseManagedDownload,
    this.onResumeManagedDownload,
    this.onCancelManagedDownload,
    this.onSwitchRuntimeSource,
    this.onUninstallManagedRuntime,
    this.onClearDownloadCache,
    this.onSetProxyOverride,
    this.availableChainOptions = const [],
    this.slotBindings = EnhancementSlotBindings.defaults,
    this.onBindSlot,
    this.workshop,
  });

  final EnhancementStatus status;
  final Future<void> Function() onImportRuntime;
  final Future<void> Function() onRemoveRuntime;
  final Future<void> Function(bool enabled) onSetEnabled;
  final Future<void> Function(EnhancementPreset preset) onSelectPreset;
  final Future<void> Function() onRefreshPreflight;

  final ManagedRuntimeSnapshot managedRuntime;
  final EnhancementDownloadTaskState downloadState;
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
  final List<EnhancementChainOption> availableChainOptions;
  final EnhancementSlotBindings slotBindings;
  final Future<void> Function(EnhancementConfigurableSlot slot, String? optionId)?
      onBindSlot;
  final Widget? workshop;

  @override
  State<EnhancementCenterPane> createState() => _EnhancementCenterPaneState();
}

class _EnhancementCenterPaneState extends State<EnhancementCenterPane> {
  bool _busy = false;
  bool _includeRife = false;
  bool _confirmUninstall = false;
  bool _proxyCollapsed = false;
  late final TextEditingController _proxyController;
  late final FocusNode _proxyFocusNode;

  @override
  void initState() {
    super.initState();
    _proxyController = TextEditingController(
      text: widget.managedRuntime.proxyOverride,
    );
    _proxyFocusNode = FocusNode(debugLabel: 'enhancement-proxy-input');
  }

  @override
  void didUpdateWidget(EnhancementCenterPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.managedRuntime.proxyOverride !=
            oldWidget.managedRuntime.proxyOverride &&
        !_proxyFocusNode.hasFocus &&
        _proxyController.text != widget.managedRuntime.proxyOverride) {
      _proxyController.text = widget.managedRuntime.proxyOverride;
    }
    if (!widget.managedRuntime.isInstalled &&
        widget.managedRuntime.kind != ManagedRuntimeStateKind.corrupted &&
        _confirmUninstall) {
      _confirmUninstall = false;
    }
  }

  @override
  void dispose() {
    _proxyController.dispose();
    _proxyFocusNode.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _retryDownload() {
    final profile = widget.downloadState.profile;
    if (profile == EnhancementInstallProfile.rifeAddonOnly) {
      final action = widget.onInstallRifeAddon;
      if (action == null) return Future<void>.value();
      return _run(action);
    }
    final action = widget.onStartManagedInstall;
    if (action == null) return Future<void>.value();
    return _run(
      () => action(
        includeRife: profile == EnhancementInstallProfile.fullWithRife,
      ),
    );
  }

  Future<void> _applyProxy() async {
    final action = widget.onSetProxyOverride;
    if (action == null) return;
    await _run(() => action(_proxyController.text.trim()));
  }

  Future<void> _clearProxy() async {
    _proxyController.clear();
    final action = widget.onSetProxyOverride;
    if (action == null) return;
    await _run(() => action(''));
  }

  String _gpuTierLabel(EnhancementGpuTier tier) {
    return switch (tier) {
      EnhancementGpuTier.officialSm89 => '官方验证基线 RTX 40（sm89）',
      EnhancementGpuTier.tryRunSm75To86 => 'RTX 20/30（sm75–sm86）试运行',
      EnhancementGpuTier.unsupported => '非 NVIDIA 显卡 · 保持原画直通',
    };
  }

  @override
  Widget build(BuildContext context) {
    final status = widget.status;
    final activeOrigin = switch (status.runtimeSource) {
      EnhancementRuntimeSource.managed => EnhancementChainOrigin.managed,
      EnhancementRuntimeSource.byor => EnhancementChainOrigin.byor,
      EnhancementRuntimeSource.none => null,
    };
    final accent = enhancementActivationColor(status.activation);
    final manifest = EnhancementManifest.official;
    final unresolvedLicenses = manifest.components
        .where((component) => component.license == 'unresolved')
        .toList(growable: false);
    final verifiedCount = manifest.components
        .where((component) => component.isVerified)
        .length;

    return ControlCenterPanelBody(
      key: const ValueKey<String>('control-center-enhancement-pane'),
      children: <Widget>[
        const ControlCenterPaneHeader(
          icon: Icons.auto_awesome_rounded,
          title: 'NVIDIA AI 增强（AJI 原生加速）',
          subtitle: kEnhancementHardwareNote,
        ),
        const SizedBox(height: 14),
        if (status.isBypassed) ...<Widget>[
          _BypassBanner(message: EnhancementStatus.sourceOutOfRangeMessage),
          const SizedBox(height: 10),
        ],
        ControlCenterCard(
          color: accent.withValues(alpha: 0.10),
          borderColor: accent.withValues(alpha: 0.40),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(
                enhancementActivationIcon(status.activation),
                size: 18,
                color: accent,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      enhancementStatusLabel(status),
                      key: const ValueKey<String>('enhancement-status-headline'),
                      style: TextStyle(
                        color: accent,
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      status.activation == EnhancementActivation.ready
                          ? '${QualityTierLabels.passthrough}直通，无需增强运行时。'
                          : status.detail,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 11.5,
                        height: 1.45,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 14,
                      runSpacing: 4,
                      children: <Widget>[
                        _MiniFact(
                          icon: Icons.memory_rounded,
                          text: status.gpuLabel.trim().isEmpty
                              ? '显卡未检测到'
                              : status.gpuLabel,
                        ),
                        _MiniFact(
                          icon: Icons.verified_user_outlined,
                          text: _gpuTierLabel(status.gpuTier),
                        ),
                        _MiniFact(
                          icon: Icons.folder_special_outlined,
                          text: status.runtimeRootDisplay.trim().isEmpty
                              ? '运行时未绑定'
                              : '运行时 ${status.runtimeRootDisplay}',
                        ),
                        _MiniFact(
                          icon: Icons.layers_outlined,
                          text: '当前生效 ${enhancementPresetPrimaryLabel(status.effectivePreset)}',
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        ControlCenterSwitchRow(
          label: '启用 NVIDIA AI 增强',
          description:
              '关闭后立即回到${QualityTierLabels.passthrough}；播放中切换失败会自动回退。',
          value: status.enabled,
          switchKey: const ValueKey<String>('enhancement-enabled-switch'),
          enabled: !_busy,
          onChanged: (value) =>
              unawaited(_run(() => widget.onSetEnabled(value))),
        ),
        const SizedBox(height: 12),
        const ControlCenterSectionTitle(title: '画质档位'),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            for (final preset in EnhancementPreset.values)
              _PresetTile(
                key: ValueKey<String>(
                  'enhancement-preset-${preset.shortLabel.toLowerCase()}',
                ),
                preset: preset,
                selected: status.requestedPreset == preset,
                enabled: !_busy,
                onTap: () =>
                    unawaited(_run(() => widget.onSelectPreset(preset))),
              ),
          ],
        ),
        const SizedBox(height: 14),
        const ControlCenterSectionTitle(title: '增强链配置'),
        for (final slot in EnhancementConfigurableSlot.values)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: EnhancementSlotBindingCard(
              slot: slot,
              activeOrigin: activeOrigin,
              options: widget.availableChainOptions,
              optionId: widget.slotBindings.optionIdFor(slot),
              onChanged: _busy || widget.onBindSlot == null
                  ? null
                  : (id) => unawaited(_run(() => widget.onBindSlot!(slot, id))),
            ),
          ),
        ?widget.workshop,
        const SizedBox(height: 6),
        const ControlCenterSectionTitle(title: '运行时来源'),
        RuntimeSourceSwitcherCard(
          managedRuntime: widget.managedRuntime,
          busy: _busy,
          onSwitchSource: widget.onSwitchRuntimeSource == null
              ? null
              : (source) => _run(() => widget.onSwitchRuntimeSource!(source)),
        ),
        if (widget.downloadState.phase !=
            EnhancementDownloadPhase.idle) ...<Widget>[
          const SizedBox(height: 14),
          const ControlCenterSectionTitle(title: '受管运行时下载与安装进度'),
          DownloadProgressCard(
            downloadState: widget.downloadState,
            onPause: widget.onPauseManagedDownload,
            onResume: widget.onResumeManagedDownload,
            onCancel: widget.onCancelManagedDownload,
            onRetry: (widget.downloadState.profile ==
                            EnhancementInstallProfile.rifeAddonOnly
                        ? widget.onInstallRifeAddon
                        : widget.onStartManagedInstall) ==
                    null
                ? null
                : _retryDownload,
          ),
        ],
        const SizedBox(height: 14),
        const ControlCenterSectionTitle(title: '官方受管运行时（VelaDataDir）'),
        ManagedRuntimeCard(
          managedRuntime: widget.managedRuntime,
          downloadState: widget.downloadState,
          includeRife: _includeRife,
          confirmUninstall: _confirmUninstall,
          busy: _busy,
          onToggleIncludeRife: (value) =>
              setState(() => _includeRife = value),
          onStartManagedInstall: widget.onStartManagedInstall == null
              ? null
              : ({required bool includeRife}) => _run(
                    () => widget.onStartManagedInstall!(
                      includeRife: includeRife,
                    ),
                  ),
          onInstallRifeAddon: widget.onInstallRifeAddon == null
              ? null
              : () => _run(widget.onInstallRifeAddon!),
          onClearDownloadCache: widget.onClearDownloadCache == null
              ? null
              : () => _run(widget.onClearDownloadCache!),
          onRequestUninstall: widget.onUninstallManagedRuntime == null
              ? null
              : () => setState(() => _confirmUninstall = true),
          onCancelUninstall: () => setState(() => _confirmUninstall = false),
          onConfirmUninstall: () {
            final action = widget.onUninstallManagedRuntime;
            setState(() => _confirmUninstall = false);
            if (action != null) {
              unawaited(_run(action));
            }
          },
        ),
        const SizedBox(height: 10),
        ProxyOverrideCard(
          controller: _proxyController,
          focusNode: _proxyFocusNode,
          collapsed: _proxyCollapsed,
          busy: _busy,
          onToggleCollapsed: () =>
              setState(() => _proxyCollapsed = !_proxyCollapsed),
          onApply: widget.onSetProxyOverride == null
              ? null
              : () => unawaited(_applyProxy()),
          onClear: widget.onSetProxyOverride == null
              ? null
              : () => unawaited(_clearProxy()),
        ),
        const SizedBox(height: 14),
        const ControlCenterSectionTitle(title: 'BYOR 自备运行时'),
        ControlCenterCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              const Text(
                'Vela 不随包携带任何 aji*.dll / nvinfer_11.dll / .onnx / .engine。'
                '导入你自备的 AnimeJaNai 运行时目录后，Vela 仅只读校验并按需生成原生优先 conf overlay。',
                style: TextStyle(
                  color: Colors.white54,
                  fontSize: 11,
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  FilledButton.icon(
                    key: const ValueKey<String>('enhancement-import'),
                    style: FilledButton.styleFrom(
                      backgroundColor: kControlCenterBlue,
                      foregroundColor: Colors.white,
                    ),
                    onPressed: _busy
                        ? null
                        : () => unawaited(
                              _run(widget.onImportRuntime),
                            ),
                    icon: const Icon(Icons.folder_open_rounded, size: 16),
                    label: const Text('导入自备运行时目录'),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey<String>('enhancement-remove'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white70,
                      side: const BorderSide(color: Colors.white24),
                    ),
                    onPressed: _busy
                        ? null
                        : () => unawaited(
                              _run(widget.onRemoveRuntime),
                            ),
                    icon: const Icon(Icons.link_off_rounded, size: 16),
                    label: const Text('移除绑定，恢复原画'),
                  ),
                  TextButton.icon(
                    key: const ValueKey<String>('enhancement-refresh'),
                    onPressed: _busy
                        ? null
                        : () => unawaited(
                              _run(widget.onRefreshPreflight),
                            ),
                    icon: const Icon(Icons.refresh_rounded, size: 16),
                    label: const Text('一键重新检测'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              ControlCenterKeyValue(
                label: '原生优先',
                value:
                    'backend=${EnhancementNativeFirst.backend} · '
                    'native=${EnhancementNativeFirst.native} · '
                    'backend_auto_fallback=${EnhancementNativeFirst.backendAutoFallback}',
                monospace: true,
              ),
              const ControlCenterKeyValue(
                label: '运行时',
                value: 'AJI Native CUDA + TensorRT Runtime',
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        ControlCenterSectionTitle(
          title: '预检缺件对照表',
          trailing: Text(
            status.preflight.summary,
            style: TextStyle(
              color: status.preflight.ready
                  ? const Color(0xFF00C9A7)
                  : kControlCenterWarning,
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        _PreflightList(status: status),
        const SizedBox(height: 14),
        ControlCenterSectionTitle(
          title: '官方基线 AnimeJaNai ${manifest.upstreamVersion}',
          trailing: Text(
            'SHA-256 $verifiedCount/${manifest.components.length} 已验证',
            style: const TextStyle(color: Colors.white54, fontSize: 11),
          ),
        ),
        ControlCenterCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              for (final component in manifest.components)
                _ManifestComponentRow(component: component),
              const Divider(color: Colors.white12, height: 18),
              Text(
                '许可：animejanai overlay = GPL-2.0；'
                '${unresolvedLicenses.map((c) => c.fileName).join(' / ')} = '
                'unresolved（未取得可复核 SPDX 声明，不在此处猜测）。',
                style: const TextStyle(
                  color: Colors.white54,
                  fontSize: 10.5,
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 6),
              const Text(
                '上游官方下载页（Vela 不 rehost、不随包分发；M5b 将提供下载器）：',
                style: TextStyle(color: Colors.white38, fontSize: 10.5),
              ),
              const SizedBox(height: 4),
              for (final component in manifest.components)
                _ManifestLinkRow(component: component),
            ],
          ),
        ),
      ],
    );
  }
}

class CustomSlotWorkshopSection extends StatefulWidget {
  const CustomSlotWorkshopSection({super.key, required this.controller});

  final VelaPlayerController controller;

  @override
  State<CustomSlotWorkshopSection> createState() => _CustomSlotWorkshopSectionState();
}

class _CustomSlotWorkshopSectionState extends State<CustomSlotWorkshopSection> {
  bool _working = false;
  int _nextId = 0;
  VelaPlayerController get _controller => widget.controller;
  List<CustomEnhancementSlot> get _slots => _controller.customSlotsNotifier.value;
  bool get _full => _slots.length >= kMaxCustomEnhancementSlots;

  String _newId() {
    String id;
    do {
      id = 'workshop-${DateTime.now().microsecondsSinceEpoch}-${_nextId++}';
    } while (_slots.any((slot) => slot.id == id));
    return id;
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_working || _controller.busy) return;
    setState(() => _working = true);
    try {
      await action();
    } on FormatException {
      if (mounted) _controller.pushToast('方案 JSON 无效', kind: VelaToastKind.error);
    } catch (_) {
      if (mounted) _controller.pushToast('画质方案操作失败', kind: VelaToastKind.error);
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _edit([CustomEnhancementSlot? existing]) async {
    if (existing == null && _full) return;
    final overrides = _controller.globalEngineOverridesNotifier.value;
    final result = await CustomSlotWorkshopDialog.show(
      context,
      slot: existing ?? CustomEnhancementSlot(id: _newId(), name: ''),
      globalOverrides: overrides,
      upscaleModels: _controller.discoverAvailableUpscaleModels(),
      rifeModels: _controller.discoverAvailableRifeModels(),
      creating: existing == null,
    );
    if (result == null || !mounted || (existing == null && _full)) return;
    if (existing != null && !_slots.any((slot) => slot.id == existing.id)) return;
    final (slot, nextOverrides) = result;
    final controller = _controller;
    await controller.saveCustomSlot(slot);
    if (nextOverrides != overrides) {
      await controller.updateGlobalEngineOverrides(nextOverrides);
    }
  }

  Future<bool> _confirmRisks(CustomEnhancementSlot slot) async {
    for (final feature in slot.activeHighRiskFeatures) {
      if (!mounted || !await CustomSlotRiskDialog.confirm(context, feature)) return false;
    }
    return mounted;
  }

  Future<void> _import() async {
    if (_full) return;
    final file = await openFile(acceptedTypeGroups: const [
      XTypeGroup(label: '画质方案 JSON', extensions: ['json']),
    ]);
    if (file == null || !mounted || _full) return;
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! Map<String, dynamic>) throw const FormatException();
    final raw = decoded['extraRawKeys'];
    if (raw != null && (raw is! Map<String, dynamic> ||
        raw.values.any((value) => value is! String) ||
        !validateCustomSlotRawIni(raw.cast<String, String>()).isValid)) {
      throw const FormatException();
    }
    final slot = CustomEnhancementSlot.fromImportJson(decoded, overrideId: _newId());
    if (slot == null) throw const FormatException();
    if (mounted && !_full && await _confirmRisks(slot) && !_full) {
      await _controller.saveCustomSlot(slot);
    }
  }

  Future<void> _clone({CustomEnhancementSlot? slot, EnhancementPreset? preset}) async {
    if (_full || (slot != null && !await _confirmRisks(slot))) return;
    if (!mounted || _full) return;
    final clone = await _controller.cloneToCustomSlot(
      fromCustomSlotId: slot?.id,
      fromBuiltInPreset: preset,
    );
    if (mounted && clone == null) {
      _controller.pushToast(_full ? '最多可创建 5 个方案' : '当前预设尚无可克隆的增强链');
    }
  }

  Future<void> _move(CustomEnhancementSlot slot, {required bool down}) async {
    final slots = _slots;
    final index = slots.indexWhere((current) => current.id == slot.id);
    final target = down ? index + 1 : index - 1;
    if (index < 0 || target < 0 || target >= slots.length) return;
    await _controller.reorderCustomSlots(index, down ? target + 1 : target);
  }

  Future<void> _export(CustomEnhancementSlot slot) async {
    final text = const JsonEncoder.withIndent('  ').convert(slot.toSanitizedExportJson());
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) _controller.pushToast('JSON 已复制，已剥离本机 GLSL 路径');
  }

  Future<void> _delete(CustomEnhancementSlot slot) async {
    final tokens = VelaAppearanceScope.of(context);
    final active = _controller.activeCustomSlotIdNotifier.value == slot.id;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: tokens.surfaceColor,
        shape: const RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.dialogRadius,
        ),
        title: Text('删除「${slot.name}」？', style: const TextStyle(
          fontSize: VelaTypographyTokens.title,
        )),
        content: active ? const Text(
          '删除正在使用的方案后会自动回到原画（S0）。',
          style: TextStyle(fontSize: VelaTypographyTokens.body),
        ) : null,
        actions: [
          TextButton(
            style: TextButton.styleFrom(foregroundColor: tokens.accentColor),
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: kControlCenterWarning),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) await _controller.deleteCustomSlot(slot.id);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      _controller.customSlotsNotifier,
      _controller.activeCustomSlotIdNotifier,
      _controller.enhancementCoordinator.busyNotifier,
      _controller.openingMediaNotifier,
    ]),
    builder: (context, _) {
      final tokens = VelaAppearanceScope.of(context);
      final actionsEnabled = !_working && !_controller.busy;
      final canAdd = actionsEnabled && !_full;
      final slots = _slots;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 8),
          ControlCenterSectionTitle(title: '自定义扩展槽（${slots.length} / $kMaxCustomEnhancementSlots）'),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              TextButton.icon(
                key: const ValueKey('custom-slot-new'),
                style: TextButton.styleFrom(foregroundColor: tokens.accentColor),
                onPressed: canAdd ? () => unawaited(_run(_edit)) : null,
                icon: const Icon(Icons.add, size: 16),
                label: const Text('新建方案'),
              ),
              TextButton(
                key: const ValueKey('custom-slot-import'),
                style: TextButton.styleFrom(foregroundColor: tokens.accentColor),
                onPressed: canAdd ? () => unawaited(_run(_import)) : null,
                child: const Text('导入 JSON'),
              ),
              PopupMenuButton<EnhancementPreset>(
                key: const ValueKey('custom-slot-clone-preset'),
                enabled: canAdd,
                tooltip: '克隆内置预设',
                color: tokens.surfaceColor,
                onSelected: (preset) => unawaited(_run(() => _clone(preset: preset))),
                itemBuilder: (_) => [
                  for (final preset in EnhancementPreset.values)
                    PopupMenuItem(value: preset, child: Text(preset.displayName)),
                ],
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  child: Text('克隆内置预设', style: TextStyle(
                    color: canAdd ? tokens.accentColor : Colors.white38,
                    fontSize: VelaTypographyTokens.label,
                  )),
                ),
              ),
            ],
          ),
          if (_full) const Text('最多可创建 5 个方案', style: TextStyle(
            color: Colors.white54,
            fontSize: VelaTypographyTokens.caption,
          )),
          for (final (index, slot) in slots.indexed)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: _slotCard(slot, index, actionsEnabled, canAdd, tokens),
            ),
          const SizedBox(height: 8),
        ],
      );
    },
  );

  Widget _slotCard(
    CustomEnhancementSlot slot,
    int index,
    bool enabled,
    bool canClone,
    VelaVisualTokens tokens,
  ) {
    final active = _controller.activeCustomSlotIdNotifier.value == slot.id;
    final capabilities = [
      if (slot.isPurePostProcess) '纯 Vulkan/GLSL',
      if (slot.usesUpscale) '超分',
      if (slot.usesRife) '补帧',
      if (slot.isExperimental) '实验',
    ].join(' · ');
    return ControlCenterCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          VelaSettingRow(
            label: slot.name,
            description: [capabilities, if (slot.note.isNotEmpty) slot.note].join('\n'),
            control: Wrap(
              alignment: WrapAlignment.end,
              spacing: 4,
              children: [
                TextButton(
                  style: TextButton.styleFrom(foregroundColor: tokens.accentColor),
                  onPressed: enabled && !active
                      ? () => unawaited(_run(() => _controller.selectCustomSlot(slot.id)))
                      : null,
                  child: Text(active ? '已启用' : '启用'),
                ),
                TextButton(
                  style: TextButton.styleFrom(foregroundColor: tokens.accentColor),
                  onPressed: enabled ? () => unawaited(_run(() => _edit(slot))) : null,
                  child: const Text('编辑'),
                ),
                PopupMenuButton<_SlotAction>(
                  key: ValueKey('custom-slot-actions-${slot.id}'),
                  enabled: enabled,
                  tooltip: '方案选项',
                  color: tokens.surfaceColor,
                  onSelected: (action) => unawaited(_run(() => switch (action) {
                    _SlotAction.up => _move(slot, down: false),
                    _SlotAction.down => _move(slot, down: true),
                    _SlotAction.clone => _clone(slot: slot),
                    _SlotAction.export => _export(slot),
                    _SlotAction.delete => _delete(slot),
                  })),
                  itemBuilder: (_) => [
                    PopupMenuItem(value: _SlotAction.up, enabled: index > 0, child: const Text('上移')),
                    PopupMenuItem(value: _SlotAction.down, enabled: index + 1 < _slots.length, child: const Text('下移')),
                    PopupMenuItem(value: _SlotAction.clone, enabled: canClone, child: const Text('克隆')),
                    const PopupMenuItem(value: _SlotAction.export, child: Text('复制脱敏 JSON')),
                    const PopupMenuItem(value: _SlotAction.delete, child: Text('删除')),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

enum _SlotAction { up, down, clone, export, delete }

class _BypassBanner extends StatelessWidget {
  const _BypassBanner({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey<String>('enhancement-bypass-banner'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: kControlCenterWarning.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: kControlCenterWarning.withValues(alpha: 0.45)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Icon(
            Icons.swap_horiz_rounded,
            size: 16,
            color: kControlCenterWarning,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(
                color: kControlCenterWarning,
                fontSize: 11.5,
                height: 1.45,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MiniFact extends StatelessWidget {
  const _MiniFact({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Icon(icon, size: 12, color: Colors.white38),
        const SizedBox(width: 4),
        Flexible(
          child: Text(
            text,
            style: const TextStyle(color: Colors.white54, fontSize: 10.5),
          ),
        ),
      ],
    );
  }
}

class _PresetTile extends StatelessWidget {
  const _PresetTile({
    super.key,
    required this.preset,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  final EnhancementPreset preset;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final color = selected ? kControlCenterAccent : Colors.white24;
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? onTap : null,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
          decoration: BoxDecoration(
            color: selected
                ? kControlCenterAccent.withValues(alpha: 0.12)
                : kControlCenterInset,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: color),
          ),
          child: Text(
            enhancementPresetPrimaryLabel(preset),
            style: TextStyle(
              color: selected ? kControlCenterAccent : Colors.white70,
              fontSize: 12,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      ),
    );
  }
}

class _PreflightList extends StatelessWidget {
  const _PreflightList({required this.status});

  final EnhancementStatus status;

  @override
  Widget build(BuildContext context) {
    final items = status.preflight.items;
    if (items.isEmpty) {
      return ControlCenterCard(
        child: Text(
          status.requestedPreset == EnhancementPreset.s0Passthrough
              ? '${QualityTierLabels.passthrough}直通无需预检。'
              : '未发现缺件项。',
          style: const TextStyle(
            color: Colors.white54,
            fontSize: 11.5,
            height: 1.45,
          ),
        ),
      );
    }
    return ControlCenterCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          for (final item in items)
            Padding(
              key: ValueKey<String>('enhancement-check-${item.id.name}'),
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Container(
                    margin: const EdgeInsets.only(top: 4),
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: item.blocking
                          ? kControlCenterDanger
                          : kControlCenterWarning,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            Expanded(
                              child: Text(
                                item.label,
                                style: TextStyle(
                                  color: item.blocking
                                      ? kControlCenterDanger
                                      : kControlCenterWarning,
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            Text(
                              item.blocking ? '阻断' : '提示',
                              style: TextStyle(
                                color: item.blocking
                                    ? kControlCenterDanger
                                    : kControlCenterWarning,
                                fontSize: 10,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          item.hint,
                          style: const TextStyle(
                            color: Colors.white54,
                            fontSize: 10.5,
                            height: 1.4,
                          ),
                        ),
                      ],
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

class _ManifestComponentRow extends StatelessWidget {
  const _ManifestComponentRow({required this.component});

  final EnhancementComponent component;

  @override
  Widget build(BuildContext context) {
    final digest = component.sha256;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                component.isVerified
                    ? Icons.verified_rounded
                    : Icons.help_outline_rounded,
                size: 13,
                color: component.isVerified
                    ? const Color(0xFF00C9A7)
                    : kControlCenterWarning,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  component.fileName,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11.5,
                    fontFamily: 'Consolas',
                    fontFamilyFallback: <String>[
                      'Microsoft YaHei UI',
                      'sans-serif',
                    ],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            '${formatControlCenterBytes(component.sizeBytes)} · '
            '${component.digestStatus.name} · license=${component.license}',
            style: const TextStyle(color: Colors.white54, fontSize: 10.5),
          ),
          if (digest != null && digest.isNotEmpty) ...<Widget>[
            const SizedBox(height: 2),
            SelectableText(
              digest,
              style: const TextStyle(
                color: Colors.white38,
                fontSize: 9.5,
                fontFamily: 'Consolas',
                fontFamilyFallback: <String>[
                  'Microsoft YaHei UI',
                  'sans-serif',
                ],
              ),
            ),
          ],
          const SizedBox(height: 2),
          Text(
            component.contentsNote,
            style: const TextStyle(
              color: Colors.white38,
              fontSize: 10,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }
}

class _ManifestLinkRow extends StatelessWidget {
  const _ManifestLinkRow({required this.component});

  final EnhancementComponent component;

  @override
  Widget build(BuildContext context) {
    return Row(
      key: ValueKey<String>('enhancement-link-${component.id}'),
      children: <Widget>[
        const Icon(Icons.link_rounded, size: 12, color: Colors.white38),
        const SizedBox(width: 4),
        Expanded(
          child: SelectableText(
            component.metadataUrl,
            style: const TextStyle(
              color: kControlCenterBlue,
              fontSize: 9.5,
              fontFamily: 'Consolas',
              fontFamilyFallback: <String>[
                'Microsoft YaHei UI',
                'sans-serif',
              ],
            ),
          ),
        ),
        IconButton(
          key: ValueKey<String>('enhancement-copy-link-${component.id}'),
          tooltip: '复制下载页链接',
          padding: EdgeInsets.zero,
          visualDensity: VisualDensity.compact,
          constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
          onPressed: () => unawaited(
            Clipboard.setData(ClipboardData(text: component.metadataUrl)),
          ),
          icon: const Icon(
            Icons.content_copy_rounded,
            size: 12,
            color: Colors.white38,
          ),
        ),
      ],
    );
  }
}
