import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:vela_core/vela_core.dart';

String normalizeHistoryLocator(String path) => path.replaceAll('\\', '/').toLowerCase();

final _partialHashPattern = RegExp(r'^[0-9a-f]{32}$');
final _seriesWhitespacePattern = RegExp(r'\s+', unicode: true);

String? normalizedPartialHash(String? value) {
  final hash = value?.trim().toLowerCase();
  return hash != null && _partialHashPattern.hasMatch(hash) ? hash : null;
}

String? normalizedHistorySeriesKey(String? value) {
  if (value == null) return null;
  final halfWidth = String.fromCharCodes(
    value.runes.map((rune) => rune >= 0xff01 && rune <= 0xff5e ? rune - 0xfee0 : rune),
  ).replaceAll('\u3000', ' ');
  final key = halfWidth.trim().toLowerCase().replaceAll(_seriesWhitespacePattern, ' ');
  return key.isEmpty ? null : key;
}

typedef HistoryEvidence = ({
  String locator, String? revision, String? hash, String key,
  int? episode, int? subject, String? series,
});

HistoryEvidence historyEvidence(String path, String? revision, MediaEpisodeIdentity identity) {
  int? positive(int? n) => n != null && n > 0 ? n : null;
  final rev = revision?.trim();
  return (
    locator: normalizeHistoryLocator(path),
    revision: LibraryWatchRecord.isValidLocalFileRevision(rev) ? rev : null,
    hash: normalizedPartialHash(identity.partialFileHash16Mb),
    key: identity.episodeKey.trim(),
    episode: positive(identity.episodeNumber),
    subject: positive(identity.series.bangumiId),
    series: normalizedHistorySeriesKey(identity.series.seriesKey),
  );
}

bool _conflict(Object? a, Object? b) => a != null && b != null && a != b;

bool conflictingChapters(HistoryEvidence a, HistoryEvidence b) {
  if (_conflict(a.episode, b.episode) || _conflict(a.subject, b.subject) ||
      _conflict(a.series, b.series)) {
    return true;
  }
  if (a.key.isEmpty || b.key.isEmpty || a.key == b.key) return false;
  return a.episode == null || b.episode == null ||
      !(a.subject != null && a.subject == b.subject || a.series != null && a.series == b.series);
}

// The queue first saves a verified hash under the locator, then promotes
// the key on the next save. Keep this out of its chapter admission check.
bool _sameBookmarkVersion(HistoryEvidence a, HistoryEvidence b) {
  if (a.revision == null || a.revision != b.revision || a.hash == null || a.hash != b.hash ||
      a.episode != null || b.episode != null || a.series != null || b.series != null ||
      a.subject != null || b.subject != null) {
    return false;
  }
  final resolved = 'md5-${a.hash}';
  return a.key == resolved && normalizeHistoryLocator(b.key) == b.locator ||
      b.key == resolved && normalizeHistoryLocator(a.key) == a.locator;
}

bool sameHistoryPartition(HistoryEvidence a, HistoryEvidence b) =>
    a.locator == b.locator && !_conflict(a.revision, b.revision) &&
    !_conflict(a.hash, b.hash) && (!conflictingChapters(a, b) || _sameBookmarkVersion(a, b));

enum HistoryDecision { reuse, allocate, ambiguous }

/// Only evidence supplied by the caller can distinguish compatible candidates.
/// In particular a saved ID or a recently opened row does not break a tie.
({HistoryDecision decision, T? target, List<T> duplicates}) selectHistory<T extends Object>(
  HistoryEvidence query, Iterable<T> candidates, HistoryEvidence Function(T) evidence,
) {
  final matches = <(T, HistoryEvidence)>[];
  final ambiguous = (decision: HistoryDecision.ambiguous, target: null, duplicates: <T>[]);
  for (final candidate in candidates) {
    final value = evidence(candidate);
    if (sameHistoryPartition(query, value)) matches.add((candidate, value));
  }
  if (matches.isEmpty) {
    return (decision: HistoryDecision.allocate, target: null, duplicates: <T>[]);
  }
  void prefer(bool Function(HistoryEvidence) exact) {
    if (matches.length < 2) return;
    final hits = matches.where((c) => exact(c.$2)).toList();
    if (hits.isEmpty) return;
    matches
      ..clear()
      ..addAll(hits);
  }

  if (query.hash != null) prefer((e) => e.hash == query.hash);
  if (query.revision != null) prefer((e) => e.revision == query.revision);
  if (query.episode != null) {
    if (query.subject != null) {
      prefer((e) => e.episode == query.episode && e.subject == query.subject);
    }
    if (query.series != null) {
      prefer((e) => e.episode == query.episode && e.series == query.series);
    }
  }
  final only = matches.first.$2;
  // Equal partial hashes alone are not enough to collapse two editions.
  if (matches.length > 1 &&
      (only.revision == null || only.hash == null || only.episode == null ||
       only.subject == null && only.series == null ||
       matches.skip(1).any((other) => other.$2 != only))) {
    return ambiguous;
  }
  if (only.subject != query.subject && only.series == null && query.series == null &&
      (query.hash == null || only.hash != query.hash) &&
      (query.key.isEmpty || only.key != query.key)) {
    return ambiguous;
  }
  return (
    decision: HistoryDecision.reuse,
    target: matches.first.$1,
    duplicates: matches.skip(1).map((c) => c.$1).toList(),
  );
}

String _sha(String value) => sha256.convert(utf8.encode(value)).toString();
String _base(String basis) => 'local-r-${_sha('vela-watch-partition-v1\u0000$basis')}';

typedef HistoryIds = ({String prefix, String base, Set<String> exact});

String _historyBase(HistoryEvidence e) =>
    _base('${e.locator}\u0000${e.revision ?? e.hash ?? e.key}');

// Only these three legacy IDs can change when a manual binding changes
// the subject of an otherwise identical progress write.
Set<String> historyBindingIds(HistoryEvidence e, {String? base}) {
  final path = e.locator, rev = e.revision ?? '';
  base ??= _historyBase(e);
  final fields = [
    if (e.episode != null) 'episode:${e.episode}',
    if (e.subject != null) 'subject:${e.subject}',
    if (e.series != null) 'series:${e.series}',
  ];
  if (fields.isEmpty) fields.add('key:${e.key}');
  final chapter = _base(jsonEncode([path, rev, fields]));
  return {
    chapter,
    _base(jsonEncode([base, path, rev, null, e.episode, e.subject, e.series, e.key])),
    _base(jsonEncode([chapter, e.hash ?? e.key])),
  };
}

HistoryIds historyIds(HistoryEvidence e) {
  final path = e.locator;
  final rev = e.revision ?? '';
  final base = _historyBase(e);
  String original(String suffix) =>
      suffix == (e.revision ?? e.hash ?? e.key) ? base : _base('$path\u0000$suffix');
  return (
    base: base,
    prefix: 'local-p-${_sha('vela-watch-locator-v1\u0000$path')}',
    exact: {
      base, 'local-${_sha(path)}', original(e.key),
      if (e.hash != null) original(e.hash!),
      if (e.hash != null) _base(jsonEncode([base, path, rev, e.hash])),
      ...historyBindingIds(e, base: base),
    },
  );
}

// A missing revision can hide competing rows even on reuse. A missing
// hash can hide a pre-revision base ID when allocating a new partition.
bool needsLegacyProbe(HistoryEvidence query, HistoryDecision decision) =>
    query.revision == null || query.hash == null && decision == HistoryDecision.allocate;

final _random = Random.secure();

// Revision-dependent IDs are lookup-only. Even the first row must be
// discoverable when a later probe cannot supply its revision.
String allocateHistoryId(HistoryIds ids, Set<String> occupied) {
  String id;
  do {
    final suffix = List.generate(4, (_) => _random.nextInt(1 << 32).toRadixString(16).padLeft(8, '0'));
    id = '${ids.prefix}~${suffix.join()}';
  } while (occupied.contains(id));
  return id;
}

const _field = 'versionConfirmationDigests';

Set<String> historyDigests(LibraryWatchRecord? record) {
  final raw = record?.metadata[_field];
  return raw is String ? raw.split(',').toSet() : <String>{};
}

/// A background patch owns only its changed fields. A newer record on disk
/// is always the base, even if the two writers used the same timestamp.
Map<String, Object?> mergeLocalHistory(
  Map<String, Object?> incoming, DateTime opened, LibraryWatchRecord? old, {
  required HistoryEvidence? progress,
  required bool bindingEdit,
  required Map<String, Object?>? observed,
}) {
  if (old == null) return incoming;
  if (bindingEdit) {
    final latest = old.toHistoryRow();
    for (final field in const [
      'bangumiSubjectId', 'bangumiChineseTitle', 'bangumiCoverUrl',
      'failureReason', 'nextRetryAt', 'retryCount', 'rejectedBangumiSubjectId',
    ]) {
      latest[field] = incoming[field];
    }
    return latest;
  }
  if (old.lastOpenedAt.isAfter(opened)) return old.toHistoryRow();
  if (progress == null) {
    final latest = old.toHistoryRow();
    if (observed == null || const [
      'episodeKey', 'partialHash16Mb', 'localFileRevision', 'strongVersionKey',
      'seriesKey', 'episodeNumber',
    ].any((key) => observed[key] != latest[key])) {
      return latest;
    }

    if (latest['thumbnailKey'] == observed['thumbnailKey'] && incoming['thumbnailKey'] != null) {
      latest['thumbnailKey'] = incoming['thumbnailKey'];
    }
    const binding = ['bangumiSubjectId', 'bangumiChineseTitle', 'bangumiCoverUrl'];
    if ([...binding, 'rejectedBangumiSubjectId', 'failureReason', 'nextRetryAt', 'retryCount']
        .any((key) => observed[key] != latest[key])) {
      return latest;
    }
    for (final key in [...binding, 'seriesKey', 'episodeNumber']) {
      if (incoming[key] == observed[key]) continue;
      if (incoming[key] == null) {
        latest.remove(key);
      } else {
        latest[key] = incoming[key];
      }
    }
    return latest;
  }
  final saved = old.metadata;
  for (final field in ['md5', 'localFileRevision', 'seriesKey', 'episodeNumber']) {
    incoming[field] ??= saved[field];
  }
  if (normalizedPartialHash(incoming['partialHash16Mb'] as String?) == null) {
    incoming['partialHash16Mb'] = saved['partialHash16Mb'];
  }
  incoming['thumbnailKey'] ??= saved['thumbnailKey'];
  // A cached binding may have been cleared or corrected by a second writer.
  if (progress.subject == null && incoming['bangumiSubjectId'] != saved['bangumiSubjectId']) {
    for (final field in ['bangumiSubjectId', 'bangumiChineseTitle', 'bangumiCoverUrl']) {
      incoming[field] = saved[field];
    }
  }
  final rejected = saved['rejectedBangumiSubjectId'];
  if (rejected != null && incoming['bangumiSubjectId'] == rejected) {
    incoming.remove('bangumiSubjectId');
    incoming.remove('bangumiChineseTitle');
    incoming.remove('bangumiCoverUrl');
  }
  incoming['rejectedBangumiSubjectId'] ??= rejected;
  incoming['bangumiSubjectId'] ??= saved['bangumiSubjectId'];
  if (incoming['bangumiSubjectId'] == saved['bangumiSubjectId']) {
    incoming['bangumiChineseTitle'] ??= saved['bangumiChineseTitle'];
    incoming['bangumiCoverUrl'] ??= saved['bangumiCoverUrl'];
  }
  return incoming;
}

LibraryWatchRecord historyRecord(
  String id, LibraryWatchRecord? old, Map<String, Object?> row, Set<String> digests,
) {
  row.remove(_field);
  if (digests.isNotEmpty) row[_field] = (digests.toList()..sort()).join(',');
  return LibraryWatchRecord(
    recordId: id,
    sourceKey: old?.sourceKey,
    seriesCanonicalId: old?.seriesCanonicalId,
    locator: row['locator'] as String?,
    episodeKey: row['episodeKey'] as String?,
    displayTitle: row['displayTitle'] as String,
    lastOpenedAt: DateTime.parse(row['lastOpenedAt'] as String),
    lastPositionMs: row['lastPositionMs'] as int,
    durationMs: row['durationMs'] as int,
    metadata: row,
  );
}

Iterable<LibraryWatchRecord> removeHistoryConfirmations(
  Iterable<LibraryWatchRecord> records, Set<String> removed,
) sync* {
  for (final record in records) {
    final digests = historyDigests(record);
    if (!digests.any(removed.contains)) continue;
    yield historyRecord(record.recordId, record, record.toHistoryRow(), digests..removeAll(removed));
  }
}
