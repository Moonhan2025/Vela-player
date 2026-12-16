import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

final key = LogicalEpisodeKey('orbit', 's1:e2');

void main() {
  test('1A exact boundaries, unknown duration and force', () {
    for (final duration in [-1, 0, 1, 99999, 100001, 1500000, 2000000]) {
      final minimum = duration <= 0 ? 30000 : ((duration + 49) ~/ 50).clamp(1, 30000);
      expect(EffectiveWatchPolicy.eligible(
        watchedMs: minimum - 1, durationMs: duration, force: true,
      ), isFalse);
      expect(EffectiveWatchPolicy.eligible(
        watchedMs: minimum, durationMs: duration,
      ), isTrue);
    }
    expect(EffectiveWatchPolicy.completed(positionMs: 89, durationMs: 100), isFalse);
    expect(EffectiveWatchPolicy.completed(positionMs: 90, durationMs: 100), isFalse);
    expect(EffectiveWatchPolicy.completed(positionMs: 100, durationMs: 100), isTrue);
    expect(EffectiveWatchPolicy.completed(positionMs: 0, durationMs: 0), isFalse);
    expect(EffectiveWatchPolicy.completed(positionMs: 0, durationMs: 0, inCredits: true), isFalse);
    expect(EffectiveWatchPolicy.completed(positionMs: 0, durationMs: 0, eof: true), isTrue);
  });

  test('logical key rejects arbitrarily long bare numbers across seasons', () {
    for (final id in ['1', ' 01 ', '999999999999999999999999999999']) {
      expect(() => LogicalEpisodeKey('orbit', id), throwsArgumentError, reason: id);
    }
  });

  late EffectiveWatchTracker tracker;
  setUp(() => tracker = EffectiveWatchTracker(key));
  List<PlaybackReportEvent> tick(int time, int position, {
    PlaybackStatus status = PlaybackStatus.playing,
    int duration = 0,
    bool seek = false,
  }) => tracker.sample(
    elapsedMs: time, discontinuity: seek,
    state: PlaybackState(
      status: status, position: Duration(milliseconds: position),
      duration: Duration(milliseconds: duration),
    ),
  );

  test('restores, frozen video, buffering and seeks cannot trigger reports', () {
    expect(tick(0, 0, status: PlaybackStatus.opening), isEmpty);
    expect(tick(60000, 180000), isEmpty);
    expect(tick(120000, 180000), isEmpty);
    expect(tick(120100, 250000), isEmpty);
    expect(tick(130000, 251000, seek: true), isEmpty);
    expect(tick(140000, 5000), isEmpty);
    expect(tick(190000, 5010, status: PlaybackStatus.buffering), isEmpty);
    expect(tick(200000, 5010), isEmpty);
    expect(tick(229999, 35009), isEmpty);
    expect(tracker.watchedMs, 29999);
    expect(tracker.eligible(force: true), isFalse);
    expect(tracker.close(), isEmpty);
  });

  test('sparse stalled samples cannot turn a single frame into 30 seconds', () {
    tick(0, 1000);
    expect(tick(30000, 1040), isEmpty);
    expect(tracker.watchedMs, 40);
  });

  test('same episode failover retains time, progress every 10s and pause edges', () {
    tick(0, 0);
    expect(tick(20000, 20000), isEmpty);
    expect(() => tracker.switchSource(LogicalEpisodeKey('orbit', 's2:e2')),
        throwsStateError);
    tracker.switchSource(LogicalEpisodeKey('orbit', 's1:e2'));
    expect(tick(50000, 300000), isEmpty);
    expect(tick(60000, 310000), [PlaybackReportEvent.playing]);
    expect(tick(69999, 319999), isEmpty);
    expect(tick(70000, 320000), [PlaybackReportEvent.progress]);
    expect(tick(70001, 320000, status: PlaybackStatus.paused), [PlaybackReportEvent.progress]);
    expect(tick(90000, 320000, status: PlaybackStatus.paused), isEmpty);
    expect(tick(90001, 320000), [PlaybackReportEvent.progress]);
    expect(tracker.watchedMs, 40000);
    expect(tracker.close(), [PlaybackReportEvent.stopped]);
    expect(tracker.close(), isEmpty);
    expect(tick(150000, 379999), isEmpty);
  });

  test('EOF below gate is silent, exact last interval starts and stops once', () {
    tick(0, 98001, duration: 100000);
    expect(tick(1999, 100000, duration: 100000, status: PlaybackStatus.completed), isEmpty);
    tracker = EffectiveWatchTracker(key);
    tick(0, 98000, duration: 100000);
    expect(tick(2000, 100000, duration: 100000, status: PlaybackStatus.completed),
        [PlaybackReportEvent.playing, PlaybackReportEvent.stopped]);
    expect(tracker.close(), isEmpty);
  });

  test('EOF with cleared duration keeps the admitted session stop', () {
    tick(0, 0, duration: 100000);
    expect(tick(2000, 2000, duration: 100000), [PlaybackReportEvent.playing]);
    expect(tick(2100, 0, status: PlaybackStatus.completed), [PlaybackReportEvent.stopped]);
  });
}
