import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';

DanmakuComment _row(String id, String source, int timeMs, String text) => DanmakuComment(
  id: '$source-$id',
  sourceId: source,
  timestamp: Duration(milliseconds: timeMs),
  text: text,
  mode: DanmakuMode.scrollRtl,
  colorArgb: 0xffffffff,
);

List<DanmakuComment> _scenes(
  String source,
  int delay, {
  List<String> words = const ['哈哈', '高能', '反转', '泪目'],
}) => [
  for (final (i, ms) in [170000, 184230, 223500, 240000, 248090, 261000, 283300, 317000].indexed)
    for (var j = 0; j < 10; j++) _row('$i-$j', source, ms + delay + j, words[i % words.length]),
];

void main() {
  late VelaDanmakuPipeline pipeline;
  setUp(() async {
    pipeline = VelaDanmakuPipeline();
    await pipeline.updateFilter(
      pipeline.filterConfig.copyWith(
        dedupStrength: DanmakuDedupStrength.off,
        burstClusterEnabled: false,
      ),
    );
  });
  tearDown(() => pipeline.dispose());

  Future<void> add(List<DanmakuComment> rows) async {
    final source = rows.first.sourceId;
    await pipeline.applyRemoteComments(
      episodeKey: 's1e1',
      comments: rows,
      label: source,
      serverLabel: '',
      serverUrl: '',
      sourceId: source,
    );
  }

  test('closed windows preserve duplicates, order and ownership across replacements', () async {
    const at = Duration(seconds: 10);
    expect(pipeline.queryWindow(at), isEmpty);
    expect(pipeline.queryWindowView(at), isEmpty);
    await add([
      for (final (i, ms) in [1999, 2000, 2000, 10000, 10500, 10500, 10501].indexed)
        _row('$i', 'main', ms, 'line $i'),
    ]);
    final copy = pipeline.queryWindow(at);
    final view = pipeline.queryWindowView(at);
    expect(view, copy);
    expect(view, pipeline.mergedComments.sublist(1, 6));
    expect(() => view[0] = view[1], throwsUnsupportedError);
    expect(() => view.add(view.first), throwsUnsupportedError);
    expect(() => view.clear(), throwsUnsupportedError);
    copy.clear();
    copy.add(view.last);
    expect(pipeline.queryWindow(at), view);
    expect(view, hasLength(5));
    expect(pipeline.queryWindowView(const Duration(days: 1)), isEmpty);
    expect(() => pipeline.queryWindow(Duration.zero).add(view.first), throwsUnsupportedError);
    await add([_row('new', 'main', 10000, 'replacement')]);
    expect(pipeline.queryWindowView(at).single.text, 'replacement');
    expect(view, hasLength(5));
    expect(view.first.timestamp, const Duration(seconds: 2));
  });

  test('50k immutable snapshot gives equivalent custom windows including reverse seeks', () async {
    await add([for (var i = 0; i < 50000; i++) _row('$i', 'main', i ~/ 2 * 40, 'row $i')]);
    expect(pipeline.totalMergedCount, 50000);
    final revision = pipeline.timelineRevision;
    for (final t in [0, 1000, 8000, 10000, 999960, 5000, -20000, 2000000]) {
      for (final (left, right) in [(0, 0), (1, 0), (8000, 500), (500, 8000), (-10, -10)]) {
        final position = Duration(milliseconds: t);
        final before = Duration(milliseconds: left);
        final after = Duration(milliseconds: right);
        final copy = pipeline.queryWindow(position, lookbehind: before, lookahead: after);
        final view = pipeline.queryWindowView(position, lookbehind: before, lookahead: after);
        final expected = pipeline.mergedComments.where(
          (c) => c.timestamp >= position - before && c.timestamp <= position + after,
        );
        expect(view, orderedEquals(expected));
        expect(copy, orderedEquals(view));
      }
    }
    expect(pipeline.timelineRevision, revision);
  });

  test('relative offset uses the later reference once and manual zero always wins', () async {
    await add(_scenes('target', 37250));
    await add([..._scenes('main', 0), _row('more', 'main', 319000, 'extra')]);
    await pipeline.setSourceOffset('main', const Duration(seconds: 2));
    final estimate = pipeline.alignmentResults['target']!;
    expect(estimate.suggestedOffsetMs, -37250);
    expect(estimate.autoApplied, isTrue);
    expect(estimate.appliedOffsetMs, -35250);
    expect(pipeline.mergedComments.first.timestamp, const Duration(seconds: 172));
    await pipeline.setSourceOffset('target', Duration.zero);
    final manual = pipeline.alignmentResults['target']!;
    expect(manual.autoApplied, isFalse);
    expect(manual.manualOverride, isTrue);
    expect(manual.appliedOffsetMs, 0);
  });

  test('supplement follows the primary once and distinguishes trusted zero from refusal', () async {
    const extra = VelaDanmakuPipeline.supplementalSourceId;
    await add(_scenes('danmu_api', 0));
    await pipeline.setSourceOffset('danmu_api', const Duration(seconds: 3));
    await add(_scenes(extra, 37250));
    expect(pipeline.alignmentResults[extra]!.appliedOffsetMs, -34250);
    await add(_scenes(extra, 0));
    expect(pipeline.alignmentResults[extra]!.autoApplied, isTrue);
    expect(pipeline.alignmentResults[extra]!.appliedOffsetMs, 3000);
    await add(_scenes(extra, 0, words: ['日落', '风景']));
    final rejected = pipeline.alignmentResults[extra]!;
    expect(rejected.reason, 'insufficientAnchors');
    expect(rejected.autoApplied, isFalse);
    expect(rejected.appliedOffsetMs, 0);
    expect(pipeline.currentSources.singleWhere((s) => s.sourceId == extra).enabled, isFalse);
  });

  test('exact clocks cannot override contradictory shared anchors', () async {
    await add(_scenes('reference', 0, words: ['春天', '夏天', '秋天', '冬天']));
    await add(_scenes('target', 6000, words: ['春天', '夏天', '冬天', '秋天']));
    final result = pipeline.alignmentResults['target']!;
    expect(result.reason, 'anchorDisagreement');
    expect(result.appliedOffsetMs, 0);
    expect(result.autoApplied, isFalse);
  });

  test('one differing timestamp disqualifies an otherwise exact relabelled copy', () async {
    List<DanmakuComment> pool(String source, int delay, {int drift = 0}) => [
      for (var i = 0; i < 25; i++)
        _row('$i', source, 1000 * i * i + delay + (i == 4 ? drift : 0), '$source line $i'),
    ];
    await add(pool('reference', 0));
    await add(pool('target', 4000));
    expect(pipeline.alignmentResults['target']!.appliedOffsetMs, -4000);
    await add(pool('target', 4000, drift: 1));
    expect(pipeline.alignmentResults['target']!.autoApplied, isFalse);
    expect(pipeline.alignmentResults['target']!.appliedOffsetMs, 0);
  });

  test('classification is rebuilt from the same buckets before duration notifications', () async {
    await pipeline.updateFilter(pipeline.filterConfig.copyWith(burstClusterEnabled: true));
    pipeline.updateMediaDuration(const Duration(seconds: 120));
    await add([
      for (var i = 0; i < 16; i++) _row('$i', 'main', 4200 + i, '片头'),
      for (var i = 0; i < 3; i++) _row('small-$i', 'main', 12200 + i, '高能'),
    ]);
    final before = pipeline.currentHighlightPeaks;
    expect(before.single.kind, HighlightKind.opening);
    expect(before.single.peak.bucketIndex, 4);
    expect(before.single.peak.hotwords, ['片头 ×16']);
    expect(pipeline.currentBurstPeaks, hasLength(2));
    expect(() => before.clear(), throwsUnsupportedError);
    final notifications = <int>[];
    pipeline.timelineChanges.addListener(() {
      for (final highlight in pipeline.currentHighlightPeaks) {
        notifications.add(highlight.peak.bucketIndex);
      }
    });
    pipeline.updateMediaDuration(const Duration(seconds: 240));
    expect(notifications, [2]);
    expect(pipeline.currentHighlightPeaks.single.kind, HighlightKind.opening);
    expect(pipeline.currentHighlightPeaks.single.peak.hotwords, ['片头 ×16']);
    await pipeline.clear();
    expect(pipeline.currentHighlightPeaks, isEmpty);
  });
}
