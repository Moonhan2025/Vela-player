import 'dart:async';
import 'dart:io' show File;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show ValueChanged, VoidCallback, immutable;
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart'
    show BangumiSubjectCandidate, CommandPaletteEntry, CommandPaletteEntryKind, MediaTitleSanitizer;

import '../../app/playback_orchestrator/index.dart';
import '../../media/bangumi/index.dart' show LocalFileMediaSourceProvider, RecentWatchEntry;
import '../../config/index.dart' show VelaProfileBackupService, VelaProfileTransferResult, VelaProfileExportInspection;
import '../control_center/control_center.dart';
import '../workspace/search/search_result_projection.dart';
import '../workspace/stream_discovery/models.dart';
import 'shell_stream_palette.dart';
import 'workspace_shell/workspace_history_and_labels.dart' show WorkspaceHistoryAction;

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
  CommandPaletteEntry recentCommand(RecentWatchEntry entry) {
    final online = isStreamRecentLocator(entry.locator);
    final file = online ? '' : MediaTitleSanitizer.stripDirectory(entry.locator);
    final chinese = entry.bangumiChineseTitle?.trim() ?? '';
    final title = online
        ? entry.seriesTitle ?? streamWorkTitle(entry.episodeTitle) ?? '网络媒体'
        : chinese.isNotEmpty ? chinese : entry.displayTitle.trim();
    final detail = online
        ? (entry.seriesTitle == null ? '' : streamWorkTitle(entry.episodeTitle) ?? '')
        : file;
    final label = title.isEmpty ? file : title;
    return _bindRecent(entry, CommandPaletteEntry(
      id: 'recent:${entry.locator}',
      kind: CommandPaletteEntryKind.recentWatch,
      title: '继续观看 · $label',
      subtitle: detail.toLowerCase() == label.toLowerCase() ? '' : detail,
      keywords: ['续播', '最近观看', if (file.isNotEmpty) file],
    ));
  }

  final activeSpec = controller.activeSlotSpec;
  return [
    for (final entry in controller.recentWatch.take(_recentLimit)) recentCommand(entry),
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
  unawaited(_runPaletteAction(controller, () => _resolvePaletteAction(
    controller, entry,
    openSection: onOpenControlCenter,
    openSeries: onOpenSeries == null ? null : (id) async { onOpenSeries(id); },
    openSource: onOpenSource == null ? null : (id) async { onOpenSource(id); },
    other: onUnhandledEntry == null ? null : () async { onUnhandledEntry(entry); },
  )));
}

typedef _Action = Future<void> Function();

Future<void> _runPaletteAction(
  VelaPlayerController controller,
  _Action? Function() resolve,
) async {
  try {
    final action = resolve();
    if (action == null) {
      controller.pushToast('目标已失效或暂不可用');
      return;
    }
    await action();
  } catch (_) {
    controller.pushToast('操作失败，请重试');
  }
}

// CommandPaletteEntry is final. Attach the original immutable evidence to
// its lifetime without putting version data in the ID or searchable fields.
final _recentEvidence = Expando<RecentWatchEntry>();
const _recentLimit = 8;

/// Share file checks across telemetry rebuilds and reordering only for the same target.
final class PaletteRecentChecks {
  PaletteRecentChecks(this._changed);
  final VoidCallback _changed;
  var _files = <Object, _FileCheck>{};
  Object? rowKey(CommandPaletteEntry entry) => switch (_recentEvidence[entry]) {
    final r? => (r.locator, r.episodeKey, r.seriesKey, r.localFileRevision, r.strongVersionKey),
    null => null,
  };

  void update(List<CommandPaletteEntry> entries) {
    final previous = _files;
    _files = {};
    for (final entry in entries.take(_recentLimit)) {
      final item = _recentEvidence[entry];
      if (item == null || !p.isAbsolute(item.locator)) continue;
      if (item.locator.replaceAll(r'\', '/').startsWith('//')) continue;
      final key = rowKey(entry)!;
      _files[key] ??= previous.remove(key) ?? _FileCheck(item, _changed);
    }
    for (final file in previous.values) {
      file.cancel();
    }
  }

  String? disabledReason(CommandPaletteEntry entry) {
    final item = _recentEvidence[entry];
    if (item == null) return entry.id.startsWith('recent:') ? '记录不可用' : null;
    final path = item.locator;
    if (isStreamRecentLocator(path)) return item.hasStreamIdentityConflict ? '在线记录身份不符' : null;
    if (path.startsWith('https://') || path.startsWith('http://')) return '远程记录无法直接续播';
    final file = _files[rowKey(entry)];
    return file == null ? '无法核实文件' : file.reason;
  }

  void dispose() => update(const []);
}

final class _FileCheck {
  _FileCheck(RecentWatchEntry item, this._changed) {
    _deadline = Timer(const Duration(seconds: 3), () => _finish('文件检查超时'));
    unawaited(LocalFileMediaSourceProvider.localFileRevisionForAsync(item.locator).then((live) {
      final valid = live != null && (item.localFileRevision == null || item.localFileRevision == live);
      _finish(valid ? null : '本地文件不可用');
    }));
  }

  String? reason = '正在检查文件';
  late final Timer _deadline;
  VoidCallback? _changed;

  void _finish(String? result) {
    if (_changed == null) return;
    reason = result;
    _changed!();
    cancel();
  }

  void cancel() {
    _deadline.cancel();
    _changed = null;
  }
}

CommandPaletteEntry _bindRecent(RecentWatchEntry recent, CommandPaletteEntry entry) {
  _recentEvidence[entry] = recent;
  return entry;
}

_Action? _resolvePaletteAction(
  VelaPlayerController controller,
  CommandPaletteEntry entry, {
  required ValueChanged<ControlCenterSection> openSection,
  required Future<void> Function(String)? openSeries,
  required Future<void> Function(String)? openSource,
  required _Action? other,
}) {
  final id = entry.id;
  final colon = id.indexOf(':');
  final target = id.substring(colon + 1);
  if (target.trim().isEmpty) return null;
  switch (colon < 0 ? '' : id.substring(0, colon)) {
    case 'recent':
      final original = _recentEvidence[entry];
      final recent = controller.recentEntryForLocator(target);
      if (original == null || recent == null ||
          (isStreamRecentLocator(target) && recent.hasStreamIdentityConflict) ||
          recent.locator != target || recent.episodeKey != original.episodeKey ||
          recent.seriesKey != original.seriesKey ||
          recent.localFileRevision != original.localFileRevision ||
          recent.strongVersionKey != original.strongVersionKey) {
        return null;
      }
      return () => controller.openRecentEntry(recent);
    case 'series':
      return openSeries == null ? null : () => openSeries(target);
    case 'source':
      return openSource == null ? null : () => openSource(target);
    case 'custom-slot':
      if (!controller.qualitySlots.any((s) => s.customSlotId == target)) return null;
      return () => controller.selectCustomSlot(target);
    case 'slot':
      final slot = controller.qualitySlots.where(
        (s) => s.customSlotId == null && s.slotIndex.toString() == target,
      ).firstOrNull;
      return slot == null ? null : () => controller.enhancementCoordinator
          .switchQualitySlot(slot.slotIndex, shortcut: false);
    case 'section':
      final section = ControlCenterSection.values.where((s) => s.name == target).firstOrNull;
      return section == null ? null : () async { openSection(section); };
    case 'stream':
      if (controller.mediaVisible || !streamPaletteEntries.any((e) => e.id == id)) {
        return null;
      }
  }
  return other;
}

typedef SearchReturnPoint = ({
  String rowKey, String intent, String target, String page,
  double scrollPx, String? focus,
});

/// Keep one instance per shell, outside build. B14 owns the query and IME,
/// B17 supplies live navigation callbacks and consumes the return point.
final class ShellSearchActions {
  ShellSearchActions({
    required this.controller,
    required this.openSeries,
    required this.openSource,
    required this.openSettings,
    required this.openSubject,
    required this.openDiscoveryTab,
    required this.openOnlineSourcesSegment,
    this.loadSearch,
    this.searchSources,
  });

  final VelaPlayerController controller;
  final Future<void> Function(String) openSeries;
  final Future<void> Function(String) openSource;
  final void Function(SettingsMatch, int serial) openSettings;
  final ValueChanged<BangumiSubjectCandidate> openSubject;
  final VoidCallback openDiscoveryTab;
  final VoidCallback openOnlineSourcesSegment;
  final StreamDiscoveryPageLoader? loadSearch;
  final Future<void> Function(String query, bool Function() current)? searchSources;

  Future<StreamDiscoveryPageResult> loadCatalog(StreamDiscoveryPageRequest request) async {
    final loader = loadSearch;
    if (loader != null) return loader(request);
    return StreamDiscoveryPageResult(
      items: await controller.searchBangumiAnime(request.query, abortTrigger: request.abortTrigger),
      status: StreamDiscoveryPageStatus.complete,
    );
  }
  int _serial = 0;
  bool _disposed = false;
  Completer<void>? _pending;
  SearchReturnPoint? _returnPoint;

  SearchReturnPoint? takeReturnPoint() {
    final point = _returnPoint;
    _returnPoint = null;
    return point;
  }

  /// Invalidate outstanding UI work on a new query, profile change or exit.
  /// Playback already admitted by the controller belongs to its session.
  void cancel() {
    _pending?.complete();
    _pending = null;
    _returnPoint = null;
  }

  void dispose() {
    _disposed = true;
    cancel();
  }

  _Action? _resolve(SearchResult result) {
    if (result.history case final row?) return row.open;
    if (result.setting case final match?) {
      return () async { openSettings(match, ++_serial); };
    }
    if (result.subject case final subject?) {
      return () async { openSubject(subject); };
    }
    final entry = result.entry!;
    final stream = streamPaletteAction(entry,
      openDiscoveryTab: openDiscoveryTab,
      openOnlineSourcesSegment: openOnlineSourcesSegment,
    );
    return _resolvePaletteAction(controller, entry,
      openSeries: openSeries, openSource: openSource,
      openSection: (section) => openSettings(
        (section: section, target: section.label, fallback: null), ++_serial,
      ),
      other: stream == null ? null : () async { stream(); },
    );
  }

  /// Explicit selection only. Use the current visible objects, never a new
  /// search by ID. isCurrent checks generation, binding and catalog activity.
  Future<bool> activate(
    SearchResult result, {
    required List<SearchResult> visible,
    required bool Function() isCurrent,
    required bool composing,
    required double scrollPx,
    required String? focus,
    bool repeat = false,
    String page = 'search',
  }) async {
    if (_disposed || composing || repeat) return false;
    if (_pending != null) {
      if (_returnPoint?.rowKey != result.id.rowKey ||
          _returnPoint?.target != result.id.target ||
          _returnPoint?.intent != result.id.intent) {
        controller.pushToast('正在处理上一个操作，请稍后重试');
      }
      return false;
    }
    if (!isCurrent() || !visible.contains(result) || controller.mediaVisible) {
      controller.pushToast('搜索结果已更新，请重新选择');
      return false;
    }
    if (result.disabledReason case final reason?) {
      controller.pushToast(reason);
      return false;
    }
    final pending = _pending = Completer<void>();
    bool current() => identical(_pending, pending) && isCurrent();
    try {
      final action = _resolve(result);
      if (action == null) {
        controller.pushToast('目标已失效或暂不可用');
        return false;
      }
      final id = result.id;
      _returnPoint = result.history?.actionKey(
        intent: id.intent, target: id.target, page: page,
        scrollPx: scrollPx, focus: focus,
      ) ?? (
        rowKey: id.rowKey, intent: id.intent, target: id.target,
        page: page, scrollPx: scrollPx, focus: focus,
      );
      await Future.any([action(), pending.future]).timeout(const Duration(seconds: 30));
      return current();
    } catch (error) {
      if (current()) {
        _returnPoint = null;
        controller.pushToast(error is TimeoutException ? '操作超时，请重试' : '操作失败，请重试');
      }
      return false;
    } finally {
      if (identical(_pending, pending)) _pending = null;
    }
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
