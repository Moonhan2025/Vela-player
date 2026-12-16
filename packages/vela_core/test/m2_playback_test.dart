import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

final now = DateTime.utc(2026);
LibraryEpisodeRecord episode(int n, {
  int season = 1, int position = 0, int? watched, bool done = false, bool ed = false, String? key,
}) => LibraryEpisodeRecord(
  seriesCanonicalId: 'B', episodeKey: key ?? 's${season}e$n',
  title: 'Feature', updatedAt: now, episodeNumber: n, seasonNumber: season,
  durationMs: 100000, lastPositionMs: position, completed: done, recommendNext: ed, watchedMs: watched,
);

SourceItemRef source(String name, {
  String series = 'B', String key = 's1e1', bool local = false,
}) => SourceItemRef(
  endpointId: name, providerItemId: key, seriesCanonicalId: series,
  episodeKey: key, kind: local ? MediaSourceKind.localFile : MediaSourceKind.privateCloud,
);

SeriesPlaybackAction resolve(List<LibraryEpisodeRecord> rows, {bool movie = false}) =>
    SeriesPlaybackActionResolver.resolve(
      resolvedSeriesId: 'B', episodes: rows, isMovie: movie,
      sources: rows.map((e) => source('nas', key: e.episodeKey)),
      selection: SourceSelectionPolicy(identity: IdentityResolutionEngine([])),
    );

void main() {
  test('unwatched ignores SP, accidental resume and scan order', () {
    final a = resolve([episode(2), episode(0), episode(1, position: 98000, watched: 1999)]);
    expect(a.state, SeriesPlaybackState.unwatched);
    expect(a.episode!.episodeKey, 's1e1');
    expect(a.showInContinueWatching, isFalse);
    expect(a.startPositionMs, 0);
  });

  test('watching keeps exact position, percentage and progress', () {
    final a = resolve([episode(1), episode(2, position: 29000, watched: 2000)]);
    expect(a.state, SeriesPlaybackState.watching);
    expect(a.showInContinueWatching, isTrue);
    expect(a.startPositionMs, 29000);
    expect(a.progress, .29);
    expect(a.showProgressBar, isTrue);
    expect(a.label, '第 2 集 · 29%');
  });

  test('only a reliable ED or completion advances the home recommendation', () {
    final late = episode(1, position: 90000);
    expect(resolve([late, episode(2)]).startPositionMs, 90000);
    final ed = episode(1, position: 90000, ed: true);
    expect(ed.completed, isFalse);
    expect(resolve([ed], movie: true).startPositionMs, 90000);
    expect(resolve([ed]).startPositionMs, 90000);
    for (final first in [ed, episode(1, done: true)]) {
      final a = resolve([first, episode(2)]);
      expect(a.kind, SeriesPlaybackActionKind.play);
      expect(a.state, SeriesPlaybackState.upNext);
      expect(a.label, '待看第 2 集');
      expect(a.startPositionMs, 0);
      expect(a.showInContinueWatching, isTrue);
      expect(a.showProgressBar, isFalse);
      expect(a.progress, isNull);
    }
  });

  test('completed opens drawer until new season arrives', () {
    final rows = [episode(1, done: true), episode(2, done: true)];
    final a = resolve(rows);
    expect(a.kind, SeriesPlaybackActionKind.openDrawer);
    expect(a.showInContinueWatching, isFalse);
    expect(a.candidates, isEmpty);
    final b = resolve([...rows, episode(1, season: 2)]);
    expect(b.episode!.episodeKey, 's2e1');
    expect(b.label, '待看第 2 季 · 第 1 集');
    expect(b.showProgressBar, isFalse);
    expect(b.showInContinueWatching, isTrue);
  });

  test('movie resumes or replays with remaining time or completed label', () {
    expect(resolve([episode(1)], movie: true).showInContinueWatching, isFalse);
    final a = resolve([episode(1, position: 40000)], movie: true);
    expect(a.state, SeriesPlaybackState.movie);
    expect(a.startPositionMs, 40000);
    expect(a.remainingMs, 60000);
    expect(a.label, '剩余 1 分钟');
    final b = resolve([episode(1, done: true)], movie: true);
    expect(b.kind, SeriesPlaybackActionKind.play);
    expect(b.startPositionMs, 0);
    expect(b.label, '已看完');
  });

  test('finishing out of order cannot hide an unfinished episode', () {
    final a = resolve([episode(1, position: 25000), episode(2, done: true)]);
    expect(a.state, SeriesPlaybackState.watching);
    expect(a.startPositionMs, 25000);
    expect(resolve([episode(1, done: true), episode(3, done: true)]).state,
        SeriesPlaybackState.completed);
  });

  test('late starts and gaps use the first available successor', () {
    expect(resolve([episode(2)]).episode!.episodeKey, 's1e2');
    final next = resolve([episode(1, done: true), episode(3)]);
    expect(next.episode!.episodeKey, 's1e3');
    expect(next.skippedGapCount, 1);
  });

  test('empty lists, ambiguous legacy keys and unavailable sources never play', () {
    expect(resolve([]).reason, PlaybackUnavailableReason.missingEpisode);
    expect(resolve([episode(1, key: '1')]).reason, PlaybackUnavailableReason.ambiguousEpisode);
    final a = SeriesPlaybackActionResolver.resolve(
      resolvedSeriesId: 'B', episodes: [episode(1)], sources: [source('nas')],
      selection: SourceSelectionPolicy(
        identity: IdentityResolutionEngine([]), disabledEndpoints: {'nas'},
      ),
    );
    expect(a.reason, PlaybackUnavailableReason.noPlayableSource);
    expect(a.kind, SeriesPlaybackActionKind.unavailable);
    expect(a.candidates, isEmpty);
  });

  test('merge projection, failover exclusions and cross-season keys', () {
    final identity = IdentityResolutionEngine([
      IdentityOverride(overrideId: 'merge', sequence: 1,
        kind: IdentityOverrideKind.merge, fromSeriesId: 'A', toSeriesId: 'B', createdAt: now),
    ]);
    final local = source('disk', local: true, series: 'A');
    final items = [
      source('unverified'), source('other', series: 'X'), source('nas', key: 's2e1'),
      source('failed'), source('disabledByUser'), source('transcode'), local, local,
      for (final status in SourceItemAvailability.values) source(status.name),
    ];
    final policy = SourceSelectionPolicy(
      identity: identity, failed: {source('failed').key}, disabledEndpoints: {'disabledByUser'},
      facts: {
        for (final status in SourceItemAvailability.values)
          source(status.name).key: SourceItemFacts(
            sourceKey: source(status.name).key, availability: status,
          ),
        source('transcode').key: SourceItemFacts(
          sourceKey: source('transcode').key, directPlay: false,
        ),
      },
    );
    final selected = policy.candidates(LogicalEpisodeKey('B', 's1e1'), items);
    expect(selected.map((item) => item.endpointId), ['disk', 'available', 'unverified', 'unknown']);
    expect(selected.first.seriesCanonicalId, 'A');
    expect(selected.clear, throwsUnsupportedError);
  });
}
