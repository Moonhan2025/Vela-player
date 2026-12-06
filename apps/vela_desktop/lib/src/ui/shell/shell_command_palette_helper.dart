import 'dart:async';
import 'dart:io' show File;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show ValueChanged;
import 'package:vela_core/vela_core.dart'
    show CommandPaletteEntry, CommandPaletteEntryKind, MediaTitleSanitizer;

import '../../app/vela_player_controller.dart';
import '../../config/vela_profile_backup_service.dart';
import '../control_center/control_center.dart';

/// Builds command palette entries for recent watches, quality slots, and
/// control center sections.
///
/// Opaque entry ids: `recent:<locator>`, `slot:<slotIndex>`,
/// `custom-slot:<customSlotId>`, `section:<sectionName>`.
List<CommandPaletteEntry> buildShellCommandPaletteEntries(
  VelaPlayerController controller,
) {
  final activeSpec = controller.activeSlotSpec;
  return [
    for (final entry in controller.recentWatch.take(8))
      CommandPaletteEntry(
        id: 'recent:${entry.locator}',
        kind: CommandPaletteEntryKind.recentWatch,
        title: '继续观看 · ${entry.displayTitle}',
        subtitle: MediaTitleSanitizer.stripDirectory(entry.locator),
        keywords: const ['续播', '最近观看'],
      ),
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
        keywords: [section.label],
      ),
  ];
}

/// Routes a selected [CommandPaletteEntry] to playback, enhancement slot, or
/// control center section navigation.
void handleShellCommandPaletteSelected({
  required VelaPlayerController controller,
  required CommandPaletteEntry entry,
  required ValueChanged<ControlCenterSection> onOpenControlCenter,
}) {
  final id = entry.id;
  if (id.startsWith('recent:')) {
    final locator = id.substring('recent:'.length);
    final recent = controller.recentEntryForLocator(locator);
    if (recent != null) unawaited(controller.openRecentEntry(recent));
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
  }
}

/// Exports a sanitized `.vela-profile` backup using either [picker] or the
/// native save dialog.
Future<VelaProfileTransferResult?> exportShellProfile({
  VelaProfileBackupService? profileBackupService,
  Future<String?> Function()? picker,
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
