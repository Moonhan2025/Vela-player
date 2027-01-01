import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmaku_block_rule_store.dart';
import 'package:vela_desktop/src/danmaku/danmaku_layout_engine.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/vela_micro_widgets.dart';

DanmakuComment _comment(String id, int timeMs, String text) => DanmakuComment(
  id: id,
  sourceId: 'remote',
  timestamp: Duration(milliseconds: timeMs),
  text: text,
  mode: DanmakuMode.scrollRtl,
  colorArgb: 0xFFFFFFFF,
);

Future<DanmakuLoadResult> _load(
  VelaDanmakuPipeline pipeline,
  List<DanmakuComment> comments,
) => pipeline.applyRemoteComments(
  episodeKey: 'episode',
  comments: comments,
  label: 'remote',
  serverUrl: '',
  serverLabel: '',
  sourceId: 'remote',
);

void main() {
  group('rules and peaks', () {
    late Directory directory;
    late File file;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('vela-danmaku-rules-');
      file = File('${directory.path}/vela_danmaku_filters.json');
    });

    tearDown(() => directory.delete(recursive: true));

    test('concurrent edits persist a complete atomic snapshot', () async {
      final store = DanmakuBlockRuleStore(directory: directory);
      addTearDown(store.dispose);
      expect(store.load(), same(store.load()));
      await store.addRule(pattern: 'remove');
      await store.addRule(pattern: 'toggle');
      final remove = store.current.rules.first.id;
      final toggle = store.current.rules.last.id;
      final first = store.addRule(pattern: ' First ');
      final second = store.addRule(pattern: 'second');
      final duplicate = store.addRule(pattern: 'first');
      await Future.wait<void>([
        store.removeRule(remove),
        store.toggleRule(toggle, false),
        store.setSpoilerFirewallEnabled(true),
      ]);
      expect((await first).isValid, isTrue);
      expect((await second).isValid, isTrue);
      expect(store.current.rules.map((rule) => rule.pattern),
          ['toggle', 'First', 'second']);
      expect((await duplicate).isValid, isFalse);
      expect(store.current.rules.first.enabled, isFalse);
      expect(store.current.rules.map((rule) => rule.id).toSet(), hasLength(3));
      final envelope = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(envelope['schemaVersion'], DanmakuBlockListConfig.currentSchemaVersion);
      expect(envelope['payload'], store.current.toJson());
      expect(await File('${file.path}.tmp').exists(), isFalse);
      final reopened = DanmakuBlockRuleStore(file: file);
      addTearDown(reopened.dispose);
      await reopened.load();
      expect(reopened.current, store.current);
      expect(reopened.current.spoilerFirewallEnabled, isTrue);
    });

    test('blank patterns are rejected without writing', () async {
      final store = DanmakuBlockRuleStore(file: file);
      addTearDown(store.dispose);
      expect((await store.addRule(pattern: '   ')).isValid, isFalse);
      expect(await file.exists(), isFalse);
    });

    test('invalid regex is rejected without writing', () async {
      final store = DanmakuBlockRuleStore(file: file);
      addTearDown(store.dispose);
      final invalid = await store.addRule(pattern: '[unclosed', isRegex: true);
      expect(invalid.isValid, isFalse);
      expect(invalid.errorMessage, isNotEmpty);
      expect(await file.exists(), isFalse);
    });

    test('corrupt rules are backed up and the recovered store can write', () async {
      await file.writeAsString('{broken');
      final store = DanmakuBlockRuleStore(file: file);
      addTearDown(store.dispose);
      await store.load();
      expect(store.current, DanmakuBlockListConfig.defaults);
      expect(await File('${file.path}.corrupt.bak').readAsString(), '{broken');
      await store.replaceConfig(const DanmakuBlockListConfig(rules: [
        DanmakuBlockRule(id: '1', pattern: ' keep '),
        DanmakuBlockRule(id: '2', pattern: 'KEEP'),
        DanmakuBlockRule(id: '3', pattern: '  '),
      ]));
      expect(store.current.rules.single.pattern, 'keep');
      expect(await File('${file.path}.tmp').exists(), isFalse);
    });

    test('disposing during load prevents queued writes', () async {
      final store = DanmakuBlockRuleStore(file: file);
      final loading = store.load();
      final updating = store.setSpoilerFirewallEnabled(true);
      store.dispose();
      await loading;
      await updating;
      await store.load();
      expect(await file.exists(), isFalse);
    });

    test('rules filter raw and converted text before peaks and hotwords', () async {
      await file.writeAsString(jsonEncode({
        'rules': [
          {'id': 'bad', 'pattern': '[unclosed', 'isRegex': true},
        ],
      }));
      final store = DanmakuBlockRuleStore(file: file);
      addTearDown(store.dispose);
      final pipeline = VelaDanmakuPipeline(blockRuleStore: store);
      addTearDown(pipeline.dispose);
      await pipeline.updateFilter(pipeline.filterConfig.copyWith(
        scriptMode: DanmakuScriptMode.toSimplified,
        blockedKeywords: ['legacy'],
      ));
      await _load(pipeline, [
        for (var i = 0; i < 3; i++) ...[
          _comment('safe-$i', 1200 + i * 20, '高能'),
          _comment('spoiler-$i', 5200 + i * 20, '結局'),
          _comment('raw-$i', 9200 + i * 20, '動畫'),
          _comment('regex-$i', 13200 + i * 20, 'spam123'),
        ],
        _comment('legacy', 15000, 'LEGACY comment'),
      ]);
      final initial = pipeline.currentBurstPeaks;
      expect(initial.expand((peak) => peak.hotwords), [
        '高能 ×3', '结局 ×3', '动画 ×3', 'spam123 ×3',
      ]);
      await store.load();
      expect(pipeline.currentBurstPeaks, initial);
      await store.setSpoilerFirewallEnabled(true);
      expect(pipeline.currentBurstPeaks, hasLength(3));
      await store.addRule(pattern: '動畫');
      await store.addRule(pattern: r'^spam\d+$', isRegex: true);
      expect(pipeline.mergedComments.single.text, '高能 ×3');
      expect(pipeline.currentBurstPeaks.single.hotwords, ['高能 ×3']);
      expect(() => pipeline.currentBurstPeaks.clear(), throwsUnsupportedError);

      final rawRule = store.current.rules.firstWhere((rule) => rule.pattern == '動畫');
      await store.toggleRule(rawRule.id, false);
      expect(pipeline.currentBurstPeaks.expand((peak) => peak.hotwords),
          ['高能 ×3', '动画 ×3']);
    });

    test('duration changes refresh peaks before notification and clear resets them', () async {
      final pipeline = VelaDanmakuPipeline();
      addTearDown(pipeline.dispose);
      await _load(pipeline, [
        for (var i = 0; i < 3; i++) _comment('$i', 1200 + i * 20, 'burst'),
      ]);
      final before = pipeline.currentBurstPeaks.single;
      final revisions = <List<DanmakuBurstPeak>>[];
      pipeline.timelineChanges.addListener(() {
        revisions.add(pipeline.currentBurstPeaks);
      });

      pipeline.updateMediaDuration(const Duration(minutes: 2));
      final after = pipeline.currentBurstPeaks.single;
      expect(after.bucketIndex, 1);
      expect(after.startMs, 1000);
      expect(after.endMs, 2000);
      expect(after, isNot(before));
      expect(after.hotwords, ['burst ×3']);
      expect(revisions, [[after]]);

      await pipeline.clear();
      expect(pipeline.currentBurstPeaks, isEmpty);
      pipeline.updateMediaDuration(const Duration(minutes: 3));
      expect(pipeline.currentBurstPeaks, isEmpty);
    });

    test('disposed pipeline detaches from the externally owned store', () async {
      final store = DanmakuBlockRuleStore(file: file);
      addTearDown(store.dispose);
      final pipeline = VelaDanmakuPipeline(blockRuleStore: store);
      await _load(pipeline, [_comment('1', 1200, 'block me')]);
      await pipeline.dispose();
      final revision = pipeline.timelineRevision;
      await store.addRule(pattern: 'block me');
      expect(pipeline.timelineRevision, revision);
      expect(pipeline.mergedComments.single.text, 'block me');
      expect(store.current.rules.single.pattern, 'block me');
    });
  });

  test('duration-only changes notify timeline listeners after rebucketing', () async {
    final pipeline = VelaDanmakuPipeline();
    addTearDown(pipeline.dispose);
    await _load(pipeline, [_comment('1', 1200, 'hello')]);
    final previousRevision = pipeline.timelineRevision;
    final publishedEnds = <Duration>[];
    pipeline.timelineChanges.addListener(() {
      publishedEnds.add(pipeline.currentDensityBuckets.last.end);
    });

    const duration = Duration(minutes: 2);
    pipeline.updateMediaDuration(duration);
    pipeline.updateMediaDuration(duration);

    expect(pipeline.timelineRevision, previousRevision + 1);
    expect(publishedEnds, [duration]);
  });

  test('layout constructor and static layout use the larger text and line height', () {
    final comments = [_comment('1', 1200, 'hello')];
    final engine = DanmakuLayoutEngine(
      comments: comments,
      canvasWidth: 800,
      canvasHeight: 600,
      measureWidth: (_, size) => size,
    );
    expect(engine.baseFontSize, 28);
    expect(engine.lineHeightScale, 1.35);
    final item = DanmakuLayoutEngine.layout(
      comments: comments,
      canvasWidth: 800,
      canvasHeight: 600,
      measureWidth: (_, size) => size,
    ).single;
    expect(item.height, closeTo(28 * 1.35, 0.001));
  });

  testWidgets('active icon follows the accent and respects an explicit override',
      (tester) async {
    final tokens = VelaVisualTokens.fromPreferences(
      AppearancePreferences(accent: VelaAccentPalette.values.last),
    );
    await tester.pumpWidget(MaterialApp(
      home: VelaAppearanceScope(
        tokens: tokens,
        child: Row(children: [
          VelaInteractiveIconButton(
            icon: Icons.comment,
            active: true,
            onTap: () {},
          ),
          VelaInteractiveIconButton(
            icon: Icons.send,
            active: true,
            activeColor: Colors.amber,
            onTap: () {},
          ),
        ]),
      ),
    ));
    expect(tester.widget<Icon>(find.byIcon(Icons.comment)).color, tokens.accentColor);
    expect(tester.widget<Icon>(find.byIcon(Icons.send)).color, Colors.amber);
  });

  test('old blue is absent from controls and send swatches stay fixed', () {
    const ui = 'lib/src/ui';
    final quickBar = File('$ui/osd/osd_danmaku_quick_bar.dart').readAsStringSync();
    final palette = RegExp(r'_palette = <int>\[([^\]]+)\]').firstMatch(quickBar)!;
    expect(RegExp(r'0x[0-9A-F]{8}').allMatches(palette[1]!).map((m) => m[0]), [
      '0xFFFF5D5D', '0xFFFF9F43', '0xFFFFD93D', '0xFFFFF066',
      '0xFFB8E986', '0xFF7ED321', '0xFF50E3C2', '0xFF00AEEC',
      '0xFF4A90E2', '0xFF9013FE', '0xFFFF69B4', '0xFFFB7299',
      '0xFFFFFFFF', '0xFFBFBFBF', '0xFF7F7F7F', '0xFF000000',
    ]);
    final controls = [
      quickBar.replaceRange(palette.start, palette.end, ''),
      File('$ui/danmaku_search_dialog.dart').readAsStringSync(),
      File('$ui/vela_micro_widgets.dart').readAsStringSync(),
    ];
    for (final source in controls) {
      final accents = RegExp(r'0x[0-9a-f]{2}(00aeec|fb7299|7fd4ff)',
          caseSensitive: false).allMatches(source);
      expect(accents.map((match) => match[0]), isEmpty);
    }
  });
}
