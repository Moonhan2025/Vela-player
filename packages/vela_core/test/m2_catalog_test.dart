import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

const key = (endpointId: 'nas', providerItemId: 'item1');
final date = DateTime.utc(2026);
final episode = LogicalEpisodeKey('orbit', 's1:e2');

void main() {
  test('legacy local and DAV are inferred, generic HTTP remains unspecified', () {
    MediaSourceEndpoint legacy(String uri, String kind) => MediaSourceEndpoint.fromJson({
      'endpointId': 'nas', 'kind': kind, 'displayName': 'Library', 'baseUri': uri,
    });
    expect(legacy('file:///media', 'localFile').protocol, MediaSourceProtocol.localDirectory);
    expect(legacy('davs://example.org', 'privateCloud').protocol, MediaSourceProtocol.webdav);
    final http = legacy('https://example.org', 'privateCloud');
    expect(http.protocol, isNull);
    expect(http.enabled, isTrue);
    expect(http.lastScannedAt, isNull);
    for (final protocol in ['emby', 'jellyfin']) {
      expect(MediaSourceEndpoint.fromJson({...http.toJson(), 'protocol': protocol})
          .protocol!.name, protocol);
    }
  });

  test('facts defensively copy external subtitles and keep request handles opaque', () {
    final tracks = [RemoteSubtitleTrack(trackId: 'sub-1', format: 'srt', language: 'zh')];
    final facts = SourceItemFacts(
      sourceKey: key, subtitles: tracks, container: 'mkv', videoWidth: 3840,
      videoHeight: 2160, fileSizeBytes: 5000, modifiedAt: date, etag: 'W/"abc"',
    );
    tracks.clear();
    expect(facts.subtitles.single.trackId, 'sub-1');
    expect(facts.subtitles.clear, throwsUnsupportedError);
    final descriptor = SubtitleFetchDescriptor(
      sourceKey: key, track: facts.subtitles.single, requiresAuthentication: true,
    );
    expect(descriptor.sourceKey, key);
    expect(facts.availability, SourceItemAvailability.unknown);
  });

  test('sensitive descriptors, encoded URLs, headers and assignments fail closed', () {
    for (final bad in [
      'Basic dTpw', 'Bearer marker', 'https://user:marker@example.org/',
      'https%253A%252F%252Fexample.org', 'X-Emby-Token: marker',
      'api_key%253Dmarker', 'Cookie=marker', 'header\r\nmarker',
    ]) {
      final rejects = throwsA(isA<FormatException>().having(
        (e) => e.toString(), 'diagnostic', isNot(contains('marker')),
      ));
      expect(() => RemoteSubtitleTrack(trackId: bad, format: 'srt'), rejects);
      expect(() => SourceItemFacts(sourceKey: key, etag: bad), rejects);
      expect(() => SourceItemFacts(
        sourceKey: (endpointId: 'nas', providerItemId: bad),
      ), rejects);
    }
  });

  test('connection diagnostics accept only product names and numeric versions', () {
    for (final status in ConnectionStatus.values) {
      for (final marker in ['marker', 'dTpw', 'Basic dTpw', 'api_key%3Dmarker']) {
        final report = ConnectionReport(status: status, serverName: marker, serverVersion: marker);
        expect(report.ok, status == ConnectionStatus.ok);
        expect(report.serverName, isNull);
        expect(report.serverVersion, isNull);
        expect(report.safeMessage, isNot(contains(marker)));
      }
    }
    final ok = ConnectionReport(
      status: ConnectionStatus.ok, serverName: 'jellyfin', serverVersion: '10.10.7', latencyMs: 5,
    );
    expect(ok.serverVersion, '10.10.7');
    expect(ok.serverName, 'Jellyfin');
  });

  test('only a complete uncancelled scan can mark missing', () {
    for (final complete in [false, true]) {
      for (final cancelled in [false, true]) {
        expect(LibraryScanCompletion(
          endpointId: 'nas', scanSessionId: 'run', finishedAt: date,
          complete: complete, cancelled: cancelled,
        ).mayMarkMissing, complete && !cancelled);
      }
    }
    expect(() => LibrarySeriesQuery(limit: 0), throwsArgumentError);
    final page = LibrarySeriesPage(items: [], nextOffset: 5);
    expect(page.items.clear, throwsUnsupportedError);
    expect(page.hasMore, isTrue);
  });

  test('scan batch rejects unrelated facts, ambiguous keys and signed locators', () {
    LibraryScanBatch batch({String? locator, String id = 's1:e2', SourceItemKey factsKey = key}) =>
        LibraryScanBatch(endpointId: 'nas', scanSessionId: 'run', items: [
          (
            item: SourceItemRef(
              endpointId: 'nas', providerItemId: 'item1', kind: MediaSourceKind.privateCloud,
              seriesCanonicalId: 'orbit', episodeKey: id, locator: locator,
            ),
            facts: SourceItemFacts(sourceKey: factsKey),
            metadata: EpisodeMetadataPatch(
              seriesCanonicalId: 'orbit', episodeKey: id, title: 'Orbit',
            ),
          ),
        ]);
    expect(batch().items.clear, throwsUnsupportedError);
    expect(() => batch(id: '2'), throwsArgumentError);
    expect(() => batch(factsKey: (endpointId: 'other', providerItemId: 'item1')),
        throwsArgumentError);
    expect(() => batch(locator: 'https://example.org/stream?sig=marker'), throwsFormatException);
  });

  test('progress blocks early writes, including forced completion', () {
    ProgressCommit commit(int watchedMs) => ProgressCommit(
      episode: episode, positionMs: 99000, durationMs: 100000,
      watchedMs: watchedMs, revision: 1, updatedAt: date, eof: true,
    );
    expect(() => commit(1999), throwsArgumentError);
    expect(commit(2000).completed, isTrue);
  });

  test('positive report revisions and stale ACK protection', () {
    PlaybackReportPayload report(int revision) => PendingPlaybackReport(
      reportKey: 'r1', endpointId: 'nas', providerItemId: 'item1',
      seriesCanonicalId: 'orbit', episodeKey: 's1:e2', event: PlaybackReportEvent.progress,
      positionMs: 50000, durationMs: 90000, played: false, revision: revision, updatedAt: date,
    );
    expect(() => report(0), throwsArgumentError);
    expect(report(3).canAcknowledge('r1', 2), isFalse);
    expect(report(3).canAcknowledge('r2', 3), isFalse);
    expect(report(3).canAcknowledge('r1', 3), isTrue);
    expect(report(3).canAcknowledge('r1', 4), isTrue);
  });
}
