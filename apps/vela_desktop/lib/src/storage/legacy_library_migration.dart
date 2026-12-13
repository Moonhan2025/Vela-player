import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';

abstract interface class LibraryDataRoot {
  VelaDataDir get dataDir;
}

VelaDataDir libraryRoot(LibraryRepository? repository) =>
    repository is LibraryDataRoot
        ? (repository as LibraryDataRoot).dataDir
        : VelaDataDir.current();

typedef HistoryRow = Map<String, Object?>;

/// Desktop-only evidence for the inherited binding lookup. Keep it alongside
/// the binding payload, never in the portable v1 profile.
abstract interface class BindingEvidenceView {
  Future<List<HistoryRow>> bindingEvidence();
}

abstract interface class BindingEvidenceWriter {
  Future<void> setBindingEvidence(DanmakuBindingKey key, HistoryRow? evidence);
}

String locatorKey(String path) => path.replaceAll(r'\', '/').toLowerCase();

LibraryWatchRecord locatedWatch(HistoryRow row, {LibraryWatchRecord? previous}) {
  final locator = row['locator'] as String;
  return LibraryWatchRecord(
    recordId: previous?.recordId ?? 'local-${sha256.convert(utf8.encode(locatorKey(locator)))}',
    sourceKey: previous?.sourceKey,
    seriesCanonicalId: previous?.seriesCanonicalId,
    locator: locator,
    episodeKey: row['episodeKey'] as String?,
    displayTitle: row['displayTitle'] as String? ?? '',
    lastPositionMs: (row['lastPositionMs'] as num?)?.toInt() ?? 0,
    durationMs: (row['durationMs'] as num?)?.toInt() ?? 0,
    lastOpenedAt: DateTime.tryParse(row['lastOpenedAt'] as String? ?? '') ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    metadata: row,
  );
}

Future<HistoryRow> _read(File file, int version) async {
  try {
    final decoded = decodeVersionedJsonEnvelope(
      await file.readAsString(), currentSchemaVersion: version,
    );
    if (!decoded.isUsable || decoded.status == EnvelopeDecodeStatus.futureVersion) {
      throw const FormatException('Invalid legacy library document');
    }
    return decoded.payload!;
  } on PathNotFoundException {
    return {};
  }
}

typedef LegacyLibrary = ({HistoryRow state, HistoryRow bindings});

Future<LegacyLibrary> readLegacyLibrary(VelaDataDir data) async {
  final state = await _read(File(data.child('vela_state.json')), 2);
  final bindings = await _read(File(data.child('vela_danmaku_bindings.json')), 1);
  if ((bindings['version'] ?? 1) != 1) {
    throw const FormatException('Unsupported legacy bindings');
  }
  return (state: state, bindings: bindings);
}

Future<void> migrateLegacyLibrary(LibraryTransaction tx, LegacyLibrary legacy) async {
  final (:state, :bindings) = legacy;
  final rows = state['recent'] as List? ?? const [];
  for (final (i, raw) in rows.indexed) {
    final row = raw as HistoryRow;
    if ((row['locator'] as String?)?.trim().isNotEmpty ?? false) {
      await tx.putWatch(locatedWatch(row));
    } else {
      await tx.putPendingWatch(PendingWatchRecord.fromLegacy(
        row, recordId: 'legacy-$i',
        fallbackTime: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      ));
    }
  }
  final titles = state['displayOverrides'] as HistoryRow? ?? {};
  for (final entry in titles.entries) {
    await tx.setDisplayOverride(entry.key, (entry.value as String).trim());
  }
  final manual = state['manualBangumiBindings'];
  for (final item in manual is Map ? manual.values : manual as List? ?? const []) {
    final binding = ManualBangumiSeriesBinding.fromJson(item);
    if (binding == null) throw const FormatException('Invalid manual binding');
    await tx.setManualBangumiBinding(binding.seriesScopeKey, binding);
  }
  for (final item in bindings['bindings'] as List? ?? const []) {
    final binding = DanmakuEpisodeBinding.fromJson(item);
    if (binding == null) throw const FormatException('Invalid episode binding');
    await tx.setEpisodeBinding(binding.key, binding);
  }
  for (final item in bindings['seriesBindings'] as List? ?? const []) {
    final binding = DanmakuSeriesBinding.fromJson(item);
    if (binding == null) throw const FormatException('Invalid series binding');
    await tx.setSeriesBinding(binding.seriesKey.toLowerCase(), binding);
  }
  for (final item in bindings['identityIndex'] as List? ?? const []) {
    final row = item as HistoryRow;
    final key = DanmakuBindingKey(
      mediaCanonicalId: row['mediaCanonicalId'] as String? ?? '',
      episodeKey: row['episodeKey'] as String,
    );
    await (tx as BindingEvidenceWriter).setBindingEvidence(key, row);
  }
}
