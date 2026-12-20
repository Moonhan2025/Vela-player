import 'dart:async';
import 'dart:io' show File;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show ValueChanged, immutable;
import 'package:vela_core/vela_core.dart'
    show CommandPaletteEntry, CommandPaletteEntryKind, MediaTitleSanitizer;

import '../../app/stream_discovery/session_models.dart';
import '../../app/vela_player_controller.dart';
import '../../media/local_file_media_source_provider.dart' show RecentWatchEntry;
import '../../config/vela_profile_backup_service.dart';
import '../control_center/control_center.dart';

/// Optional workspace series item surfaced inside the Ctrl+K command palette.
@immutable
final class WorkspaceCommandPaletteSeries {
  const WorkspaceCommandPaletteSeries({
    required this.canonicalId,
    required this.title,
    this.subtitle = '',
    this.badge,
    this.keywords = const <String>[],
  });

  final String canonicalId;
  final String title;
  final String subtitle;
  final String? badge;
  final List<String> keywords;
}

/// Optional workspace media source endpoint surfaced inside Ctrl+K.
@immutable
final class WorkspaceCommandPaletteSource {
  const WorkspaceCommandPaletteSource({
    required this.endpointId,
    required this.displayName,
    this.subtitle = '',
    this.badge,
    this.keywords = const <String>[],
  });

  final String endpointId;
  final String displayName;
  final String subtitle;
  final String? badge;
  final List<String> keywords;
}

/// Builds command palette entries for recent watches, optional workspace
/// series/sources, quality slots, and control center sections.
///
/// Opaque entry ids: `recent:<locator>`, `series:<canonicalId>`,
/// `source:<endpointId>`, `slot:<slotIndex>`, `custom-slot:<customSlotId>`,
/// `section:<sectionName>`.
List<CommandPaletteEntry> buildShellCommandPaletteEntries(
  VelaPlayerController controller, {
  Iterable<WorkspaceCommandPaletteSeries> seriesItems =
      const <WorkspaceCommandPaletteSeries>[],
  Iterable<WorkspaceCommandPaletteSource> sourceItems =
      const <WorkspaceCommandPaletteSource>[],
  Iterable<CommandPaletteEntry> extraEntries = const <CommandPaletteEntry>[],
}) {
  String recentTitle(RecentWatchEntry entry) {
    if (!isStreamRecentLocator(entry.locator)) return entry.displayTitle;
    return entry.seriesTitle ?? streamWorkTitle(entry.episodeTitle) ?? '网络媒体';
  }

  final activeSpec = controller.activeSlotSpec;
  return [
    for (final entry in controller.recentWatch.take(8))
      CommandPaletteEntry(
        id: 'recent:${entry.locator}',
        kind: CommandPaletteEntryKind.recentWatch,
        title: '继续观看 · ${recentTitle(entry)}',
        subtitle: isStreamRecentLocator(entry.locator)
            ? (entry.seriesTitle == null ? '' : streamWorkTitle(entry.episodeTitle) ?? '')
            : MediaTitleSanitizer.stripDirectory(entry.locator),
        keywords: const ['续播', '最近观看'],
      ),
    for (final series in seriesItems)
      CommandPaletteEntry(
        id: 'series:${series.canonicalId}',
        kind: CommandPaletteEntryKind.recentWatch,
        title: '番剧 · ${series.title}',
        subtitle: series.subtitle,
        badge: series.badge,
        keywords: <String>['番剧', '剧集', ...series.keywords],
      ),
    for (final source in sourceItems)
      CommandPaletteEntry(
        id: 'source:${source.endpointId}',
        kind: CommandPaletteEntryKind.controlCenterSection,
        title: '片源 · ${source.displayName}',
        subtitle: source.subtitle,
        badge: source.badge,
        keywords: <String>['片源', '媒体库', ...source.keywords],
      ),
    ...extraEntries,
    for (final slot in controller.qualitySlots)
      if (slot.customSlotId case final customId?)
        CommandPaletteEntry(
          id: 'custom-slot:$customId',
          kind: CommandPaletteEntryKind.qualitySlot,
          title: '扩展画质槽 · ${slot.name}',
          subtitle: '自定义槽',
          keywords: ['画质', '扩展槽', '自定义', slot.name],
          isActive: activeSpec.customSlotId == customId,
        )
      else
        CommandPaletteEntry(
          id: 'slot:${slot.slotIndex}',
          kind: CommandPaletteEntryKind.qualitySlot,
          title: '画质槽 S${slot.slotIndex}',
          subtitle: slot.name,
          keywords: const ['画质', '槽位', '切换'],
          isActive:
              activeSpec.customSlotId == null &&
              slot.slotIndex == controller.activeSlot,
        ),
    for (final section in ControlCenterSection.values)
      CommandPaletteEntry(
        id: 'section:${section.name}',
        kind: CommandPaletteEntryKind.controlCenterSection,
        title: '设置 · ${section.label}',
        keywords: [section.label, ...section.keywords.split(' ')],
      ),
  ];
}

/// Routes a selected [CommandPaletteEntry] to playback, workspace series/source,
/// enhancement slot, or control center section navigation.
void handleShellCommandPaletteSelected({
  required VelaPlayerController controller,
  required CommandPaletteEntry entry,
  required ValueChanged<ControlCenterSection> onOpenControlCenter,
  ValueChanged<String>? onOpenSeries,
  ValueChanged<String>? onOpenSource,
  ValueChanged<CommandPaletteEntry>? onUnhandledEntry,
}) {
  final id = entry.id;
  if (id.startsWith('recent:')) {
    final locator = id.substring('recent:'.length);
    final recent = controller.recentEntryForLocator(locator);
    if (recent != null) unawaited(controller.openRecentEntry(recent));
  } else if (id.startsWith('series:')) {
    final canonicalId = id.substring('series:'.length);
    if (canonicalId.isNotEmpty) onOpenSeries?.call(canonicalId);
  } else if (id.startsWith('source:')) {
    final endpointId = id.substring('source:'.length);
    if (endpointId.isNotEmpty) onOpenSource?.call(endpointId);
  } else if (id.startsWith('custom-slot:')) {
    final customId = id.substring('custom-slot:'.length);
    if (customId.isNotEmpty) unawaited(controller.selectCustomSlot(customId));
  } else if (id.startsWith('slot:')) {
    final index = int.tryParse(id.substring('slot:'.length));
    if (index != null) unawaited(controller.switchQualitySlot(index));
  } else if (id.startsWith('section:')) {
    final name = id.substring('section:'.length);
    for (final section in ControlCenterSection.values) {
      if (section.name == name) {
        onOpenControlCenter(section);
        break;
      }
    }
  } else {
    onUnhandledEntry?.call(entry);
  }
}

/// Exports a sanitized `.vela-profile` backup using either [picker] or the
/// native save dialog.
Future<VelaProfileTransferResult?> exportShellProfile({
  VelaProfileBackupService? profileBackupService,
  Future<String?> Function()? picker,
  Future<bool> Function(VelaProfileExportInspection inspection)?
  confirmLanEndpoints,
}) async {
  final service = profileBackupService ?? VelaProfileBackupService();
  String? path;
  if (picker != null) {
    path = await picker();
  } else {
    final location = await getSaveLocation(
      suggestedName: 'vela-profile.vela-profile',
      acceptedTypeGroups: const <XTypeGroup>[
        XTypeGroup(label: 'Vela 配置文件', extensions: <String>['vela-profile']),
      ],
    );
    path = location?.path;
  }
  if (path == null) return null;
  final inspection = await service.inspectExport();
  if (inspection.containsLanEndpoints) {
    final confirm = confirmLanEndpoints;
    if (confirm == null || !await confirm(inspection)) return null;
  }
  return service.exportToFile(File(path));
}

/// Imports a `.vela-profile` backup and invokes [onReload] when persisted stores
/// must hot-refresh.
Future<VelaProfileTransferResult?> importShellProfile({
  VelaProfileBackupService? profileBackupService,
  Future<String?> Function()? picker,
  required Future<void> Function() onReload,
}) async {
  final service = profileBackupService ?? VelaProfileBackupService();
  String? path;
  if (picker != null) {
    path = await picker();
  } else {
    final file = await openFile(
      acceptedTypeGroups: const <XTypeGroup>[
        XTypeGroup(label: 'Vela 配置文件', extensions: <String>['vela-profile']),
      ],
    );
    path = file?.path;
  }
  if (path == null) return null;
  final result = await service.importFromFile(File(path));
  if (result.success && result.needsReload) {
    await onReload();
  }
  return result;
}
