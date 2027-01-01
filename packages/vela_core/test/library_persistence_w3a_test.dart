import 'dart:convert';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

// W0 payload.recent[1], intentionally usable without the desktop package.
const legacy = <String, Object?>{
  'episodeKey': 'orbit-02',
  'displayTitle': 'Orbit 02',
  'lastPositionMs': 45000,
  'durationMs': 120000,
  'lastOpenedAt': '2026-12-10T12:00:00.000Z',
  'lastSlot': 2,
  'seriesKey': 'orbit',
  'episodeNumber': 2,
};

void main() {
  final now = DateTime.utc(2026, 12, 13);
  PendingWatchRecord pending(Map<String, Object?> row) =>
      PendingWatchRecord.fromLegacy(row, recordId: 'legacy:2', fallbackTime: now);

  test('locator-less raw row retains progress, key, time and pending status', () {
    final payload = Map.of(legacy);
    final record = pending(payload);
    payload.clear();
    expect(record.watch.toHistoryRow(), legacy);
    expect(record.watch.recordId, 'legacy:2');
    expect(record.watch.locator, isNull);
    expect(record.watch.metadata.clear, throwsUnsupportedError);
    expect(record.status, PendingWatchStatus.pending);
    expect(record.claimedBy, isNull);
    expect(() => pending({...legacy, 'locator': 'media/orbit.mkv'}),
        throwsArgumentError);
    expect(() => PendingWatchRecord(
      watch: record.watch, status: PendingWatchStatus.claimed,
    ), throwsArgumentError);
    final ref = SourceItemRef(
      endpointId: 'nas', providerItemId: 'ep2', kind: MediaSourceKind.privateCloud,
    );
    final claimed = PendingWatchRecord(
      watch: record.watch, status: PendingWatchStatus.claimed, claimedBy: ref.key,
    );
    expect(claimed.claimedBy, ref.key);
    final episode = LibraryEpisodeRecord(
      seriesCanonicalId: 'series-1',
      episodeKey: record.watch.episodeKey!,
      title: record.watch.displayTitle,
      episodeNumber: 2,
      lastPositionMs: record.watch.lastPositionMs,
      durationMs: record.watch.durationMs,
      updatedAt: record.watch.lastOpenedAt,
    );
    expect(episode.completed, isFalse);
    expect(episode.lastPositionMs, 45000);
    expect(episode.durationMs, 120000);
    expect(episode.episodeKey, 'orbit-02');
  });

  test('pending progress survives malformed optional metadata and blank paths', () {
    final watch = pending({
      ...legacy, 'locator': ' ', 'lastOpenedAt': 'invalid',
      'durationMs': -1, 'secret': 'marker', 'thumbnailKey': {'token': 'marker'},
    }).watch;
    expect(watch.lastOpenedAt, now);
    expect(watch.durationMs, 0);
    expect(watch.lastPositionMs, 45000);
    expect(jsonEncode(watch.toHistoryRow()), isNot(contains('marker')));
  });

  test('recoverable import uses v1/v2 and preserves portable pending fields', () {
    expect(VelaProfileBackup.currentSchemaVersion, 2);
    final original = pending(legacy).watch;
    final profile = VelaProfileBackup.sanitized(
      schemaVersion: VelaProfileBackup.v1SchemaVersion,
      exportedAtUtcIso: now.toIso8601String(),
      appVersion: '0.10.8',
      recentWatch: [original.toHistoryRow()],
    );
    final decoded = VelaProfileBackup.decodeAndValidate(profile.encodePrettyJson());
    expect(decoded.isValid, isTrue);
    final LibraryProfileImport intent = (
      operationId: 'import-1',
      profile: decoded.profile!,
      phase: LibraryImportPhase.prepared,
    );
    final portable = intent.profile.recentWatch.single;
    expect(portable, isNot(contains('episodeKey')));
    expect(portable, isNot(contains('locator')));
    expect(pending(portable).watch.toHistoryRow(), portable);
    expect(portable['lastPositionMs'], 45000);
    expect(portable['lastSlot'], 2);
    expect(intent.profile.schemaVersion, 1);
  });

  test('archive index accepts a normalized content digest without a body', () {
    const episode = DanmakuBindingKey(mediaCanonicalId: 'orbit', episodeKey: '02');
    OfflineDanmakuIndexEntry entry(String digest, int size) =>
        OfflineDanmakuIndexEntry(
          episode: episode, sourceId: 'danmu_api', sha256: digest,
          byteCount: size, archivedAt: now,
        );
    final valid = entry('AF' * 32, 124);
    expect(valid.sha256, 'af' * 32);
    expect(valid.episode, episode);
    expect(valid.archivedAt, now);
    expect(valid.byteCount, 124);
    for (final invalid in ['a' * 63, 'a' * 65, 'z' * 64, '../file']) {
      expect(() => entry(invalid, 10), throwsArgumentError);
    }
    expect(() => entry('a' * 64, -1), throwsArgumentError);
  });

  test('absent and malformed preset lists always yield just the sidecar', () {
    for (final raw in [null, 1, true, 'obsolete', <Object?>[], {'name': 'x'}]) {
      final local = DanmakuSourcePreset.parse(raw).single;
      expect(local.endpointUrl, 'http://127.0.0.1:9321/87654321');
      expect(local.type, DanmakuSourceType.localSidecar);
      expect(local.enabled && local.isDefault, isTrue);
    }
  });

  test('presets retain disabled rows but cannot hijack or duplicate default', () {
    const local = DanmakuSourcePreset.localSidecar();
    const remote = {
      'id': 'extra', 'name': 'Extra', 'endpointUrl': 'https://EXAMPLE.org/',
      'enabled': false, 'isDefault': true,
    };
    final rows = DanmakuSourcePreset.parse([
      false,
      {...remote, 'id': local.id},
      {...remote, 'id': 'shadow', 'type': 'localSidecar'},
      {...remote, 'id': 'alias', 'endpointUrl': '${local.endpointUrl}/'},
      {...remote, 'endpointUrl': 'https://user:invalid@example.org'},
      {...remote, 'endpointUrl': 'file:///remote'},
      {...remote, 'endpointUrl': 'https://example.org/?token=invalid'},
      remote,
      {...remote, 'id': 'duplicate', 'endpointUrl': 'https://example.org'},
      {...remote, 'endpointUrl': 'https://another.example.org'},
    ]);
    expect(rows, hasLength(2));
    expect(rows.where((row) => row.isDefault).single.id, local.id);
    expect(rows.first.enabled, isTrue);
    expect(rows.last.endpointUrl, 'https://example.org');
    expect(rows.last.type, DanmakuSourceType.remote);
    expect(rows.last.enabled, isFalse);
    expect(rows.clear, throwsUnsupportedError);
    final saved = jsonEncode(rows);
    expect(jsonEncode(DanmakuSourcePreset.parse(jsonDecode(saved))), saved);
  });
}
