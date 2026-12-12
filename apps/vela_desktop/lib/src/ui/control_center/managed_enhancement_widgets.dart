import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';
import 'control_center_widgets.dart';

/// A fixed semantic slot that can use any verified chain in the current runtime.
class EnhancementSlotBindingCard extends StatelessWidget {
  const EnhancementSlotBindingCard({
    super.key,
    required this.slot,
    required this.activeOrigin,
    required this.options,
    required this.optionId,
    required this.onChanged,
  });

  final EnhancementConfigurableSlot slot;
  final EnhancementChainOrigin? activeOrigin;
  final List<EnhancementChainOption> options;
  final String? optionId;
  final ValueChanged<String?>? onChanged;

  static String _originLabel(EnhancementChainOrigin origin) =>
      origin == EnhancementChainOrigin.managed ? '官方组件' : '自备目录';

  @override
  Widget build(BuildContext context) {
    final title = switch (slot) {
      EnhancementConfigurableSlot.upscale => QualityTierLabels.upscale,
      EnhancementConfigurableSlot.interpolate => QualityTierLabels.interpolate,
      EnhancementConfigurableSlot.dualEngine => QualityTierLabels.dualEngine,
    };
    final selected = options.where((option) => option.id == optionId).firstOrNull;
    final current = selected?.origin == activeOrigin ? selected : null;
    final missing = optionId != null && current == null;
    final usesRife = current?.usesRife ??
        (!missing && slot != EnhancementConfigurableSlot.upscale);
    final origin = current?.origin ?? activeOrigin;
    final summary = current?.modelSummary ?? '';
    final color = missing ? kControlCenterWarning : Colors.white70;
    final canChoose = onChanged != null && (options.isNotEmpty || optionId != null);

    return ControlCenterCard(
      padding: const EdgeInsets.fromLTRB(14, 16, 14, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            title,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          if (missing) ...[
            Text('所选链不可用，使用${QualityTierLabels.passthrough}', style: TextStyle(color: color)),
            const SizedBox(height: 4),
          ],
          if (summary.isNotEmpty) ...[
            Tooltip(
              message: summary,
              child: Text(
                summary,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: color, fontSize: 11),
              ),
            ),
            const SizedBox(height: 4),
          ],
          if (!missing && origin != null) ...[
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: <Widget>[
                _SlotBadge(label: _originLabel(origin)),
                _SlotBadge(label: usesRife ? 'RIFE 已启用' : 'RIFE 已关闭'),
              ],
            ),
            const SizedBox(height: 8),
          ],
          ControlCenterDropdown<String>(
            key: ValueKey<String>('enhancement-chain-${slot.name}'),
            value: missing ? null : optionId ?? '',
            hint: missing ? (canChoose ? '选择可用链' : '所选链不可用') : '运行时默认链',
            selectedLabel: missing ? null : optionId == null ? '运行时默认链' : current?.label,
            items: [
              const ControlCenterOption('', '恢复默认'),
              for (final option in options)
                ControlCenterOption(
                  option.id,
                  '${option.label} · ${_originLabel(option.origin)}'
                  '${option.origin == activeOrigin ? '' : '（需切换来源）'}',
                  enabled: option.origin == activeOrigin,
                ),
            ],
            onChanged: canChoose ? (value) => onChanged!(value.isEmpty ? null : value) : null,
          ),
        ],
      ),
    );
  }
}

class _SlotBadge extends StatelessWidget {
  const _SlotBadge({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Colors.white10,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Text(label, style: const TextStyle(color: Colors.white70, fontSize: 10)),
      ),
    );
  }
}

/// Switcher between Official Managed Runtime (`VelaDataDir`) and BYOR.
class RuntimeSourceSwitcherCard extends StatelessWidget {
  const RuntimeSourceSwitcherCard({
    super.key,
    required this.managedRuntime,
    required this.busy,
    required this.onSwitchSource,
  });

  final ManagedRuntimeSnapshot managedRuntime;
  final bool busy;
  final Future<void> Function(EnhancementRuntimeSource source)? onSwitchSource;

  @override
  Widget build(BuildContext context) {
    final active = managedRuntime.activeSource;
    final bothReady = managedRuntime.isInstalled && managedRuntime.byorBound;

    return ControlCenterCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          LayoutBuilder(
            builder: (context, constraints) {
              final twoColumns = constraints.maxWidth >= 460;
              final tileWidth = twoColumns
                  ? (constraints.maxWidth - 8) / 2
                  : constraints.maxWidth;
              return Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  SizedBox(
                    width: tileWidth,
                    child: _SourceOptionTile(
                      key: const ValueKey<String>('enhancement-source-managed'),
                      title: '官方内置组件',
                      subtitle: _managedSubtitle(),
                      active: active == EnhancementRuntimeSource.managed,
                      available: managedRuntime.isInstalled,
                      enabled: !busy && onSwitchSource != null,
                      onTap: () => unawaited(
                        onSwitchSource!(
                          EnhancementRuntimeSource.managed,
                        ),
                      ),
                    ),
                  ),
                  SizedBox(
                    width: tileWidth,
                    child: _SourceOptionTile(
                      key: const ValueKey<String>('enhancement-source-byor'),
                      title: '本地自备目录',
                      subtitle: managedRuntime.byorBound
                          ? '已选择自备目录（仅读取校验）'
                          : '未选择自备目录',
                      active: active == EnhancementRuntimeSource.byor,
                      available: managedRuntime.byorBound,
                      enabled: !busy && onSwitchSource != null,
                      onTap: () => unawaited(
                        onSwitchSource!(
                          EnhancementRuntimeSource.byor,
                        ),
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
          if (bothReady) ...<Widget>[
            const SizedBox(height: 8),
            Text(
              '官方内置组件与本地自备目录均已就绪；当前生效：'
              '${active == EnhancementRuntimeSource.managed ? '官方内置组件' : active == EnhancementRuntimeSource.byor ? '本地自备目录' : '未激活'}',
              key: const ValueKey<String>('enhancement-source-both-note'),
              style: const TextStyle(
                color: Colors.white54,
                fontSize: 10.5,
                height: 1.4,
              ),
            ),
          ],
        ],
      ),
    );
  }

  String _managedSubtitle() {
    if (managedRuntime.kind == ManagedRuntimeStateKind.corrupted) {
      return '文件异常，建议重新下载修复';
    }
    if (managedRuntime.isInstalled) {
      final version = managedRuntime.installedBundleVersion.trim();
      return version.isEmpty ? '已安装，可随时切换激活' : '已安装 $version';
    }
    return '尚未安装，可下方一键下载';
  }
}

class _SourceOptionTile extends StatelessWidget {
  const _SourceOptionTile({
    super.key,
    required this.title,
    required this.subtitle,
    required this.active,
    required this.available,
    required this.enabled,
    required this.onTap,
  });

  final String title;
  final String subtitle;
  final bool active;
  final bool available;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final borderColor = active
        ? tokens.accentColor
        : (available ? Colors.white24 : Colors.white12);
    final background = active
        ? tokens.accentColor.withValues(alpha: 0.12)
        : tokens.surfaceColor;
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? onTap : null,
        child: Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: background,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: borderColor),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      title,
                      style: TextStyle(
                        color: active ? Colors.white : Colors.white70,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (active)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: tokens.accentColor.withValues(alpha: 0.20),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        '当前生效',
                        style: TextStyle(
                          color: tokens.accentColor,
                          fontSize: 9.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                subtitle,
                style: const TextStyle(
                  color: Colors.white54,
                  fontSize: 10.5,
                  height: 1.35,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Official managed runtime card: install / RIFE add-on / update / cache / uninstall.
class ManagedRuntimeCard extends StatelessWidget {
  const ManagedRuntimeCard({
    super.key,
    required this.managedRuntime,
    required this.downloadState,
    required this.includeRife,
    required this.confirmUninstall,
    required this.busy,
    required this.onToggleIncludeRife,
    required this.onStartManagedInstall,
    required this.onInstallRifeAddon,
    required this.onClearDownloadCache,
    required this.onRequestUninstall,
    required this.onConfirmUninstall,
    required this.onCancelUninstall,
    this.onChangeLocation,
    this.onResetLocation,
    this.onUninstallPreviousLocation,
  });

  final ManagedRuntimeSnapshot managedRuntime;
  final EnhancementDownloadTaskState downloadState;
  final bool includeRife;
  final bool confirmUninstall;
  final bool busy;
  final ValueChanged<bool> onToggleIncludeRife;
  final Future<void> Function({required bool includeRife})? onStartManagedInstall;
  final Future<void> Function()? onInstallRifeAddon;
  final Future<void> Function()? onClearDownloadCache;
  final VoidCallback? onRequestUninstall;
  final VoidCallback onConfirmUninstall;
  final VoidCallback onCancelUninstall;
  final Future<void> Function()? onChangeLocation;
  final Future<void> Function()? onResetLocation;
  final Future<void> Function()? onUninstallPreviousLocation;

  @override
  Widget build(BuildContext context) {
    final manifest = EnhancementManifest.official;
    final baseComponents = EnhancementDownloadPolicy.selectComponents(
      manifest: manifest,
      profile: EnhancementInstallProfile.baseOnly,
    );
    final selectedComponents = EnhancementDownloadPolicy.selectComponents(
      manifest: manifest,
      profile: includeRife
          ? EnhancementInstallProfile.fullWithRife
          : EnhancementInstallProfile.baseOnly,
    );
    final rifeComponent = manifest.componentById(EnhancementComponentIds.rife);

    final baseDownloadBytes = baseComponents.fold<int>(
      0,
      (sum, c) => sum + (c.sizeBytes ?? 0),
    );
    final selectedDownloadBytes = selectedComponents.fold<int>(
      0,
      (sum, c) => sum + (c.sizeBytes ?? 0),
    );
    final requiredDiskBytes =
        EnhancementDownloadPolicy.estimateRequiredDiskBytes(selectedComponents);
    final rifeSizeText = formatControlCenterBytes(rifeComponent?.sizeBytes);
    final baseSizeText = formatControlCenterBytes(baseDownloadBytes);
    final taskBusy =
        busy || downloadState.isRunning || downloadState.canResume;
    final canStartAction =
        !taskBusy && managedRuntime.extractorAvailable;

    return ControlCenterCard(
      key: const ValueKey<String>('managed-runtime-card'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (!managedRuntime.extractorAvailable) ...<Widget>[
            _InlineAlertBanner(
              key: const ValueKey<String>('managed-extractor-missing-warning'),
              color: kControlCenterWarning,
              icon: Icons.warning_amber_rounded,
              title: '未检测到 7zr.exe 解压工具',
              body:
                  '当前环境无法自动解压官方组件安装包'
                  '${managedRuntime.extractorLabel.trim().isNotEmpty ? '（${managedRuntime.extractorLabel.trim()}）' : ''}。'
                  '请通过下方「本地自备目录」手动导入已解压的目录，或补齐 7zr.exe 后重试。',
            ),
            const SizedBox(height: 10),
          ],
          if (managedRuntime.kind ==
              ManagedRuntimeStateKind.corrupted) ...<Widget>[
            _InlineAlertBanner(
              key: const ValueKey<String>('managed-corrupted-banner'),
              color: kControlCenterDanger,
              icon: Icons.error_outline_rounded,
              title: '官方组件文件不完整或校验异常',
              body: (managedRuntime.lastMessage ?? '').trim().isNotEmpty
                  ? managedRuntime.lastMessage!.trim()
                  : '请点击下方重新下载并修复，或先卸载再重装。',
            ),
            const SizedBox(height: 10),
          ],
          if (managedRuntime.previousLocationHasInstalled) ...<Widget>[
            Container(
              key: const ValueKey<String>('managed-previous-location-notice'),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: kControlCenterWarning.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: kControlCenterWarning.withValues(alpha: 0.42),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  const Text(
                    '原保存位置仍保留已安装的旧版本官方组件，可一键清理以释放原磁盘空间。',
                    style: TextStyle(
                      color: Colors.white70,
                      fontSize: 10.5,
                      height: 1.45,
                    ),
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    key: const ValueKey<String>(
                      'managed-cleanup-previous-location',
                    ),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: kControlCenterWarning,
                      side: BorderSide(
                        color: kControlCenterWarning.withValues(alpha: 0.45),
                      ),
                    ),
                    onPressed: !taskBusy && onUninstallPreviousLocation != null
                        ? () => unawaited(onUninstallPreviousLocation!())
                        : null,
                    icon: const Icon(Icons.cleaning_services_outlined, size: 15),
                    label: const Text('清理旧目录释放空间'),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
          ],
          if (!managedRuntime.isInstalled) ...<Widget>[
            Text(
              '基础超分包（必选）：约 $baseSizeText，支持${QualityTierLabels.upscale}。',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 8),
            InkWell(
              key: const ValueKey<String>('managed-include-rife-checkbox'),
              borderRadius: BorderRadius.circular(8),
              onTap: taskBusy ? null : () => onToggleIncludeRife(!includeRife),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                decoration: BoxDecoration(
                  color: VelaAppearanceScope.of(context).surfaceColor,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: includeRife
                        ? VelaAppearanceScope.of(context).accentColor.withValues(alpha: 0.55)
                        : Colors.white12,
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Checkbox(
                      value: includeRife,
                      activeColor: VelaAppearanceScope.of(context).accentColor,
                      visualDensity: VisualDensity.compact,
                      onChanged: taskBusy
                          ? null
                          : (value) => onToggleIncludeRife(value ?? false),
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              '同时安装 RIFE 4.26 补帧模型包（约 $rifeSizeText）',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 2),
                            const Text(
                              '安装后可使用${QualityTierLabels.dualEngine}与${QualityTierLabels.interpolate}的默认链，也可稍后补装。',
                              style: TextStyle(
                                color: Colors.white54,
                                fontSize: 10.5,
                                height: 1.4,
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
            const SizedBox(height: 8),
            Text(
              '预计下载：${formatControlCenterBytes(selectedDownloadBytes)} · '
              '所需可用空间：${formatControlCenterBytes(requiredDiskBytes)} · '
              '下载完成后自动校验 SHA-256 摘要',
              style: const TextStyle(
                color: Colors.white70,
                fontSize: 10.5,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 6),
            const Text(
              '许可声明：animejanai_overlay 为 GPL-2.0；trt_runtime_windows_x64 与 '
              'component_rife 的上游许可状态仍为 unresolved（未取得可复核 SPDX 声明），'
              '仅在你主动点击安装后从官方 GitHub Releases 直接下载。',
              key: ValueKey<String>('managed-license-notice'),
              style: TextStyle(
                color: Colors.white54,
                fontSize: 10.5,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 10),
            _ManagedPrimaryActionRow(
              actions: <Widget>[
                FilledButton.icon(
                  key: const ValueKey<String>('managed-install-button'),
                  style: FilledButton.styleFrom(
                    backgroundColor: VelaAppearanceScope.of(context).accentColor,
                    foregroundColor: Colors.black,
                  ),
                  onPressed: canStartAction && onStartManagedInstall != null
                      ? () => unawaited(
                            onStartManagedInstall!(includeRife: includeRife),
                          )
                      : null,
                  icon: const Icon(Icons.download_rounded, size: 16),
                  label: Text(
                    managedRuntime.kind == ManagedRuntimeStateKind.corrupted
                        ? '重新下载并修复官方组件'
                        : (includeRife
                            ? '下载并安装官方组件（含 RIFE 4.26）'
                            : '下载并安装基础超分包'),
                  ),
                ),
              ],
              storageLocation: _StorageLocationRow(
                managedRuntime: managedRuntime,
                taskBusy: taskBusy,
                onChangeLocation: onChangeLocation,
                onResetLocation: onResetLocation,
              ),
            ),
          ] else ...<Widget>[
            ControlCenterKeyValue(
              label: '已装版本',
              value: managedRuntime.installedBundleVersion.trim().isEmpty
                  ? '未知'
                  : managedRuntime.installedBundleVersion.trim(),
              highlight: true,
              monospace: true,
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: <Widget>[
                _StatusChip(
                  label: managedRuntime.hasBase ? '基础超分包 · 已就绪' : '基础超分包 · 缺失',
                  ok: managedRuntime.hasBase,
                ),
                _StatusChip(
                  label: managedRuntime.hasRife ? 'RIFE 4.26 · 已就绪' : 'RIFE 4.26 · 未安装',
                  ok: managedRuntime.hasRife,
                ),
                if (managedRuntime.hasPendingCleanup)
                  const _StatusChip(
                    label: '存在待清理旧版本文件',
                    ok: false,
                  ),
              ],
            ),
            if (managedRuntime.canInstallRifeAddon) ...<Widget>[
              const SizedBox(height: 10),
              Container(
                key: const ValueKey<String>('managed-rife-addon-card'),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: VelaAppearanceScope.of(context).accentColor.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: VelaAppearanceScope.of(context).accentColor.withValues(alpha: 0.38),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    const Text(
                      '已安装基础超分包（${QualityTierLabels.upscale}可用，${QualityTierLabels.dualEngine}与${QualityTierLabels.interpolate}默认链需 RIFE 4.26）',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '增量下载 RIFE 4.26 模型包（约 $rifeSizeText，自动校验摘要；component_rife 许可为 unresolved）。',
                      style: const TextStyle(
                        color: Colors.white60,
                        fontSize: 10.5,
                        height: 1.4,
                      ),
                    ),
                    const SizedBox(height: 8),
                    FilledButton.icon(
                      key: const ValueKey<String>('managed-install-rife-addon'),
                      style: FilledButton.styleFrom(
                        backgroundColor: VelaAppearanceScope.of(context).accentColor,
                        foregroundColor: Colors.black,
                      ),
                      onPressed: canStartAction && onInstallRifeAddon != null
                          ? () => unawaited(onInstallRifeAddon!())
                          : null,
                      icon: const Icon(Icons.add_circle_outline_rounded, size: 16),
                      label: const Text('增量补装 RIFE 4.26'),
                    ),
                  ],
                ),
              ),
            ],
            if (managedRuntime.hasUpdate) ...<Widget>[
              const SizedBox(height: 10),
              Container(
                key: const ValueKey<String>('managed-update-card'),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: VelaAppearanceScope.of(context).accentColor.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: VelaAppearanceScope.of(context).accentColor.withValues(alpha: 0.42),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      '发现新版本：${managedRuntime.installedBundleVersion} → ${managedRuntime.targetBundleVersion}',
                      style: TextStyle(
                        color: VelaAppearanceScope.of(context).accentColor,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 6),
                    FilledButton.icon(
                      key: const ValueKey<String>('managed-update-button'),
                      style: FilledButton.styleFrom(
                        backgroundColor: VelaAppearanceScope.of(context).accentColor,
                        foregroundColor: Colors.black,
                      ),
                      onPressed: canStartAction && onStartManagedInstall != null
                          ? () => unawaited(
                                onStartManagedInstall!(
                                  includeRife: managedRuntime.hasRife,
                                ),
                              )
                          : null,
                      icon: const Icon(Icons.system_update_alt_rounded, size: 16),
                      label: Text('更新至 ${managedRuntime.targetBundleVersion}'),
                    ),
                  ],
                ),
              ),
            ],
          ],
          const SizedBox(height: 10),
          if (!managedRuntime.isInstalled)
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                OutlinedButton.icon(
                  key: const ValueKey<String>('managed-clear-cache'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white70,
                    side: const BorderSide(color: Colors.white24),
                  ),
                  onPressed:
                      !busy && !downloadState.isRunning && onClearDownloadCache != null
                          ? () => unawaited(onClearDownloadCache!())
                          : null,
                  icon: const Icon(Icons.cleaning_services_outlined, size: 15),
                  label: const Text('清理下载缓存'),
                ),
                if (managedRuntime.kind == ManagedRuntimeStateKind.corrupted)
                  OutlinedButton.icon(
                    key: const ValueKey<String>('managed-uninstall-button'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: kControlCenterDanger,
                      side: BorderSide(
                        color: kControlCenterDanger.withValues(alpha: 0.45),
                      ),
                    ),
                    onPressed: !busy &&
                            !downloadState.isRunning &&
                            onRequestUninstall != null
                        ? onRequestUninstall
                        : null,
                    icon: const Icon(Icons.delete_outline_rounded, size: 15),
                    label: const Text('卸载官方组件'),
                  ),
              ],
            )
          else
            _ManagedPrimaryActionRow(
              actions: <Widget>[
                OutlinedButton.icon(
                  key: const ValueKey<String>('managed-clear-cache'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white70,
                    side: const BorderSide(color: Colors.white24),
                  ),
                  onPressed:
                      !busy && !downloadState.isRunning && onClearDownloadCache != null
                          ? () => unawaited(onClearDownloadCache!())
                          : null,
                  icon: const Icon(Icons.cleaning_services_outlined, size: 15),
                  label: const Text('清理下载缓存'),
                ),
                OutlinedButton.icon(
                  key: const ValueKey<String>('managed-uninstall-button'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: kControlCenterDanger,
                    side: BorderSide(
                      color: kControlCenterDanger.withValues(alpha: 0.45),
                    ),
                  ),
                  onPressed: !busy &&
                          !downloadState.isRunning &&
                          onRequestUninstall != null
                      ? onRequestUninstall
                      : null,
                  icon: const Icon(Icons.delete_outline_rounded, size: 15),
                  label: const Text('卸载官方组件'),
                ),
              ],
              storageLocation: _StorageLocationRow(
                managedRuntime: managedRuntime,
                taskBusy: taskBusy,
                onChangeLocation: onChangeLocation,
                onResetLocation: onResetLocation,
              ),
            ),
          if (confirmUninstall) ...<Widget>[
            const SizedBox(height: 10),
            Container(
              key: const ValueKey<String>('managed-uninstall-confirm-bar'),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: kControlCenterDanger.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: kControlCenterDanger.withValues(alpha: 0.45),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  const Text(
                    '确认卸载官方内置组件？此操作将删除当前保存位置内的官方组件文件，不会影响本地自备目录。',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                      height: 1.45,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: <Widget>[
                      FilledButton(
                        key: const ValueKey<String>('managed-uninstall-confirm'),
                        style: FilledButton.styleFrom(
                          backgroundColor: kControlCenterDanger,
                          foregroundColor: Colors.white,
                        ),
                        onPressed: busy ? null : onConfirmUninstall,
                        child: const Text('确认卸载'),
                      ),
                      OutlinedButton(
                        key: const ValueKey<String>('managed-uninstall-cancel'),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: Colors.white70,
                          side: const BorderSide(color: Colors.white24),
                        ),
                        onPressed: busy ? null : onCancelUninstall,
                        child: const Text('取消'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Live download / verify / 7z extraction progress card driven by [downloadState].
class DownloadProgressCard extends StatelessWidget {
  const DownloadProgressCard({
    super.key,
    required this.downloadState,
    required this.onPause,
    required this.onResume,
    required this.onCancel,
    required this.onRetry,
  });

  final EnhancementDownloadTaskState downloadState;
  final Future<void> Function()? onPause;
  final Future<void> Function()? onResume;
  final Future<void> Function()? onCancel;
  final Future<void> Function()? onRetry;

  @override
  Widget build(BuildContext context) {
    final phase = downloadState.phase;
    final phaseColor = _phaseColor(context, phase);
    final progress = _progressValue();
    final activeFileName = _resolveActiveFileName();
    final showRetry = phase == EnhancementDownloadPhase.failed ||
        phase == EnhancementDownloadPhase.cancelled;

    return ControlCenterCard(
      key: const ValueKey<String>('managed-download-progress-card'),
      borderColor: phaseColor.withValues(alpha: 0.45),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              Container(
                key: const ValueKey<String>('managed-download-phase-badge'),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: phaseColor.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: phaseColor.withValues(alpha: 0.45)),
                ),
                child: Text(
                  _phaseLabel(phase),
                  style: TextStyle(
                    color: phaseColor,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              Text(
                _profileLabel(downloadState.profile),
                style: const TextStyle(
                  color: Colors.white70,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          if (activeFileName.isNotEmpty) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              '当前组件：$activeFileName',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 11,
                fontFamily: 'Consolas',
                fontFamilyFallback: <String>[
                  'Microsoft YaHei UI',
                  'sans-serif',
                ],
              ),
            ),
          ],
          if (showControlCenterProgress(context, progress)) ...[
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: progress,
                minHeight: 6,
                backgroundColor: Colors.white12,
                valueColor: AlwaysStoppedAnimation<Color>(phaseColor),
              ),
            ),
          ],
          const SizedBox(height: 6),
          Wrap(
            spacing: 12,
            runSpacing: 4,
            children: <Widget>[
              Text(
                _progressMetricText(),
                style: const TextStyle(
                  color: Colors.white70,
                  fontSize: 10.5,
                  fontFamily: 'Consolas',
                  fontFamilyFallback: <String>[
                    'Microsoft YaHei UI',
                    'sans-serif',
                  ],
                ),
              ),
              if (downloadState.proxyDisplay.trim().isNotEmpty)
                Text(
                  '通道：${downloadState.proxyDisplay.trim()}',
                  style: const TextStyle(color: Colors.white54, fontSize: 10.5),
                ),
            ],
          ),
          if (downloadState.components.isNotEmpty) ...<Widget>[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: <Widget>[
                for (final comp in downloadState.components)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: VelaAppearanceScope.of(context).surfaceColor,
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: Colors.white12),
                    ),
                    child: Text(
                      '${comp.fileName} · ${_phaseLabel(comp.phase)}'
                      '${comp.resumed ? '（断点续传）' : ''}'
                      '${comp.source == null ? '' : ' · ${comp.source!.label}'}',
                      style: const TextStyle(
                        color: Colors.white54,
                        fontSize: 9.5,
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
          ],
          if (phase == EnhancementDownloadPhase.failed) ...<Widget>[
            const SizedBox(height: 8),
            _InlineAlertBanner(
              key: const ValueKey<String>('managed-download-error-banner'),
              color: kControlCenterDanger,
              icon: Icons.error_outline_rounded,
              title: _errorTitle(downloadState.errorCode),
              body: _errorBody(),
            ),
          ],
          if (downloadState.canPause ||
              downloadState.canResume ||
              downloadState.canCancel ||
              showRetry) ...<Widget>[
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                if (downloadState.canPause)
                  OutlinedButton.icon(
                    key: const ValueKey<String>('managed-download-pause'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white,
                      side: const BorderSide(color: Colors.white24),
                    ),
                    onPressed: onPause == null ? null : () => unawaited(onPause!()),
                    icon: const Icon(Icons.pause_rounded, size: 15),
                    label: const Text('暂停'),
                  ),
                if (downloadState.canResume)
                  FilledButton.icon(
                    key: const ValueKey<String>('managed-download-resume'),
                    style: FilledButton.styleFrom(
                      backgroundColor: VelaAppearanceScope.of(context).accentColor,
                      foregroundColor: Colors.black,
                    ),
                    onPressed: onResume == null ? null : () => unawaited(onResume!()),
                    icon: const Icon(Icons.play_arrow_rounded, size: 15),
                    label: const Text('继续下载'),
                  ),
                if (showRetry)
                  FilledButton.icon(
                    key: const ValueKey<String>('managed-download-retry'),
                    style: FilledButton.styleFrom(
                      backgroundColor: VelaAppearanceScope.of(context).accentColor,
                      foregroundColor: Colors.black,
                    ),
                    onPressed: onRetry == null ? null : () => unawaited(onRetry!()),
                    icon: const Icon(Icons.refresh_rounded, size: 15),
                    label: const Text('重试 / 续传'),
                  ),
                if (downloadState.canCancel)
                  OutlinedButton.icon(
                    key: const ValueKey<String>('managed-download-cancel'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: kControlCenterDanger,
                      side: BorderSide(
                        color: kControlCenterDanger.withValues(alpha: 0.45),
                      ),
                    ),
                    onPressed: onCancel == null ? null : () => unawaited(onCancel!()),
                    icon: const Icon(Icons.close_rounded, size: 15),
                    label: const Text('取消'),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  String _resolveActiveFileName() {
    final activeId = downloadState.activeComponentId;
    if (activeId == null || activeId.trim().isEmpty) {
      return '';
    }
    for (final comp in downloadState.components) {
      if (comp.componentId == activeId) {
        return comp.fileName;
      }
    }
    return EnhancementManifest.official.componentById(activeId)?.fileName ??
        activeId;
  }

  double? _progressValue() {
    return switch (downloadState.phase) {
      EnhancementDownloadPhase.extracting =>
        downloadState.extractFraction.clamp(0.0, 1.0),
      EnhancementDownloadPhase.downloading ||
      EnhancementDownloadPhase.paused =>
        downloadState.totalBytes > 0
            ? downloadState.overallDownloadFraction
            : null,
      EnhancementDownloadPhase.completed => 1.0,
      EnhancementDownloadPhase.failed ||
      EnhancementDownloadPhase.cancelled =>
        downloadState.totalBytes > 0
            ? downloadState.overallDownloadFraction
            : 0.0,
      EnhancementDownloadPhase.idle ||
      EnhancementDownloadPhase.preflightSpace ||
      EnhancementDownloadPhase.verifying ||
      EnhancementDownloadPhase.inspecting ||
      EnhancementDownloadPhase.activating =>
        null,
    };
  }

  String _progressMetricText() {
    if (downloadState.phase == EnhancementDownloadPhase.extracting) {
      final pct =
          (downloadState.extractFraction * 100).clamp(0, 100).toStringAsFixed(0);
      return '7z 解压进度 $pct%';
    }
    final bytes =
        '${formatControlCenterTransferBytes(downloadState.receivedBytes)} / '
        '${formatControlCenterTransferBytes(downloadState.totalBytes)}';
    if (downloadState.phase == EnhancementDownloadPhase.downloading &&
        downloadState.speedBytesPerSec > 0) {
      return '$bytes · ${formatControlCenterTransferBytes(downloadState.speedBytesPerSec)}/s';
    }
    return bytes;
  }

  String _errorBody() {
    final parts = <String>[];
    final msg = (downloadState.errorMessage ?? '').trim();
    if (msg.isNotEmpty) {
      parts.add(msg);
    }
    if (downloadState.errorCode ==
        EnhancementDownloadErrorCode.insufficientDiskSpace) {
      final req = formatControlCenterTransferBytes(downloadState.requiredDiskBytes);
      final avail = downloadState.availableDiskBytes != null
          ? formatControlCenterTransferBytes(downloadState.availableDiskBytes)
          : '未知';
      parts.add('需要磁盘空间：$req · 当前可用：$avail');
    }
    if (parts.isEmpty) {
      return '发生未知错误，请检查网络或磁盘空间后重试。';
    }
    return parts.join('\n');
  }

  Color _phaseColor(BuildContext context, EnhancementDownloadPhase phase) {
    return switch (phase) {
      EnhancementDownloadPhase.completed => VelaAppearanceScope.of(context).accentColor,
      EnhancementDownloadPhase.failed => kControlCenterDanger,
      EnhancementDownloadPhase.paused ||
      EnhancementDownloadPhase.cancelled => kControlCenterWarning,
      _ => VelaAppearanceScope.of(context).accentColor,
    };
  }

  String _phaseLabel(EnhancementDownloadPhase phase) {
    return switch (phase) {
      EnhancementDownloadPhase.idle => '空闲',
      EnhancementDownloadPhase.preflightSpace => '检查磁盘空间',
      EnhancementDownloadPhase.downloading => '下载中',
      EnhancementDownloadPhase.paused => '已暂停',
      EnhancementDownloadPhase.verifying => '校验 SHA-256',
      EnhancementDownloadPhase.extracting => '7z 解压中',
      EnhancementDownloadPhase.inspecting => '校验目录结构',
      EnhancementDownloadPhase.activating => '激活组件',
      EnhancementDownloadPhase.completed => '安装完成',
      EnhancementDownloadPhase.cancelled => '已取消',
      EnhancementDownloadPhase.failed => '安装失败',
    };
  }

  String _profileLabel(EnhancementInstallProfile profile) {
    return switch (profile) {
      EnhancementInstallProfile.baseOnly => '基础超分包',
      EnhancementInstallProfile.fullWithRife => '完整包（含 RIFE 4.26）',
      EnhancementInstallProfile.rifeAddonOnly => 'RIFE 4.26 扩展包',
    };
  }

  String _errorTitle(EnhancementDownloadErrorCode code) {
    return switch (code) {
      EnhancementDownloadErrorCode.insufficientDiskSpace => '磁盘空间不足',
      EnhancementDownloadErrorCode.digestMismatch => 'SHA-256 摘要校验失败',
      EnhancementDownloadErrorCode.sizeMismatch => '文件大小不匹配',
      EnhancementDownloadErrorCode.rangeMismatch => '断点续传校验不一致',
      EnhancementDownloadErrorCode.proxyError => '代理连接失败',
      EnhancementDownloadErrorCode.timeout => '下载请求超时',
      EnhancementDownloadErrorCode.networkError => '网络请求失败',
      EnhancementDownloadErrorCode.extractorMissing => '缺少 7zr.exe 解压工具',
      EnhancementDownloadErrorCode.unsafeArchivePath => '压缩包包含不安全路径',
      EnhancementDownloadErrorCode.extractionFailed => '7z 解压失败',
      EnhancementDownloadErrorCode.layoutInvalid => '解压后目录结构校验失败',
      EnhancementDownloadErrorCode.fileLockedDeferred => '目标文件被占用',
      EnhancementDownloadErrorCode.manifestIncomplete => '官方清单不完整',
      EnhancementDownloadErrorCode.cancelled => '任务已取消',
      EnhancementDownloadErrorCode.none ||
      EnhancementDownloadErrorCode.unknown => '下载或安装失败',
    };
  }
}

/// Optional collapsible/compact proxy override input card.
class ProxyOverrideCard extends StatelessWidget {
  const ProxyOverrideCard({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.collapsed,
    required this.busy,
    required this.onToggleCollapsed,
    required this.onApply,
    required this.onClear,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final bool collapsed;
  final bool busy;
  final VoidCallback onToggleCollapsed;
  final VoidCallback? onApply;
  final VoidCallback? onClear;

  @override
  Widget build(BuildContext context) {
    return ControlCenterCard(
      key: const ValueKey<String>('managed-proxy-card'),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              const Expanded(
                child: Text(
                  '下载代理设置（可选）',
                  style: TextStyle(
                    color: Colors.white70,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton.icon(
                key: const ValueKey<String>('managed-proxy-toggle'),
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  minimumSize: const Size(0, 28),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: onToggleCollapsed,
                icon: Icon(
                  collapsed
                      ? Icons.expand_more_rounded
                      : Icons.expand_less_rounded,
                  size: 16,
                  color: Colors.white54,
                ),
                label: Text(
                  collapsed ? '展开' : '收起',
                  style: const TextStyle(color: Colors.white54, fontSize: 10.5),
                ),
              ),
            ],
          ),
          if (!collapsed) ...<Widget>[
            const SizedBox(height: 8),
            LayoutBuilder(
              builder: (context, constraints) {
                final textField = TextField(
                  key: const ValueKey<String>('managed-proxy-input'),
                  controller: controller,
                  focusNode: focusNode,
                  enabled: !busy,
                  maxLines: 1,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11.5,
                    fontFamily: 'Consolas',
                    fontFamilyFallback: <String>[
                      'Microsoft YaHei UI',
                      'sans-serif',
                    ],
                  ),
                  decoration: InputDecoration(
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 9,
                    ),
                    filled: true,
                    fillColor: VelaAppearanceScope.of(context).surfaceColor,
                    hintText: '留空跟随系统代理 / 直连，例如 http://127.0.0.1:端口',
                    hintStyle: const TextStyle(
                      color: Colors.white60,
                      fontSize: 11,
                      fontFamily: null,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: const BorderSide(color: Colors.white12),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: const BorderSide(color: Colors.white24),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: BorderSide(color: VelaAppearanceScope.of(context).accentColor),
                    ),
                  ),
                  onSubmitted: busy || onApply == null ? null : (_) => onApply!(),
                );

                final applyButton = FilledButton(
                  key: const ValueKey<String>('managed-proxy-apply'),
                  style: FilledButton.styleFrom(
                    backgroundColor: VelaAppearanceScope.of(context).accentColor,
                    foregroundColor: Colors.black,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                  ),
                  onPressed: busy || onApply == null ? null : onApply,
                  child: const Text('应用'),
                );

                final clearButton = OutlinedButton(
                  key: const ValueKey<String>('managed-proxy-clear'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white70,
                    side: const BorderSide(color: Colors.white24),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                  ),
                  onPressed: busy || onClear == null ? null : onClear,
                  child: const Text('清空'),
                );

                if (constraints.maxWidth >= 480) {
                  return Row(
                    children: <Widget>[
                      Expanded(child: textField),
                      const SizedBox(width: 8),
                      applyButton,
                      const SizedBox(width: 6),
                      clearButton,
                    ],
                  );
                }

                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    textField,
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: <Widget>[applyButton, clearButton],
                    ),
                  ],
                );
              },
            ),
          ],
        ],
      ),
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.label, required this.ok});

  final String label;
  final bool ok;

  @override
  Widget build(BuildContext context) {
    final color = ok ? VelaAppearanceScope.of(context).accentColor : kControlCenterWarning;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.40)),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _InlineAlertBanner extends StatelessWidget {
  const _InlineAlertBanner({
    super.key,
    required this.color,
    required this.icon,
    required this.title,
    required this.body,
  });

  final Color color;
  final IconData icon;
  final String title;
  final String body;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.42)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(icon, size: 16, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  title,
                  style: TextStyle(
                    color: color,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  body,
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 10.5,
                    height: 1.45,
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

class _ManagedPrimaryActionRow extends StatelessWidget {
  const _ManagedPrimaryActionRow({
    required this.actions,
    required this.storageLocation,
  });

  final List<Widget> actions;
  final Widget storageLocation;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final actionWrap = Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: actions,
        );
        if (constraints.maxWidth < 520) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              actionWrap,
              const SizedBox(height: 10),
              Align(
                alignment: Alignment.centerRight,
                child: storageLocation,
              ),
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            actionWrap,
            const SizedBox(width: 12),
            Expanded(
              child: Align(
                alignment: Alignment.centerRight,
                child: storageLocation,
              ),
            ),
          ],
        );
      },
    );
  }
}

class _StorageLocationRow extends StatelessWidget {
  const _StorageLocationRow({
    required this.managedRuntime,
    required this.taskBusy,
    required this.onChangeLocation,
    required this.onResetLocation,
  });

  final ManagedRuntimeSnapshot managedRuntime;
  final bool taskBusy;
  final Future<void> Function()? onChangeLocation;
  final Future<void> Function()? onResetLocation;

  @override
  Widget build(BuildContext context) {
    final pathText = managedRuntime.isCustomLocation
        ? (managedRuntime.managedRootDisplay.trim().isEmpty
              ? '<自定义目录>'
              : managedRuntime.managedRootDisplay.trim())
        : '默认位置';
    return Wrap(
      key: const ValueKey<String>('managed-storage-location-row'),
      alignment: WrapAlignment.end,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 8,
      runSpacing: 6,
      children: <Widget>[
        Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Text('保存位置', style: controlCenterSecondaryText),
            const SizedBox(width: 6),
            Flexible(
              child: Tooltip(
                message: pathText,
                child: Text(
                  pathText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: VelaTypographyTokens.caption,
                    height: 1.4,
                    fontFamily: managedRuntime.isCustomLocation ? 'Consolas' : null,
                    fontFamilyFallback: managedRuntime.isCustomLocation
                        ? const <String>['Microsoft YaHei UI', 'sans-serif']
                        : null,
                  ),
                ),
              ),
            ),
          ],
        ),
        OutlinedButton.icon(
          key: const ValueKey<String>('managed-change-location'),
          style: OutlinedButton.styleFrom(
            foregroundColor: Colors.white70,
            side: const BorderSide(color: Colors.white24),
          ),
          onPressed: !taskBusy && onChangeLocation != null
              ? () => unawaited(onChangeLocation!())
              : null,
          icon: const Icon(Icons.drive_file_move_outlined, size: 15),
          label: const Text('更改位置'),
        ),
        if (managedRuntime.isCustomLocation)
          TextButton.icon(
            key: const ValueKey<String>('managed-reset-location'),
            onPressed: !taskBusy && onResetLocation != null
                ? () => unawaited(onResetLocation!())
                : null,
            icon: const Icon(Icons.restart_alt_rounded, size: 15),
            label: const Text('恢复默认'),
          ),
      ],
    );
  }
}
