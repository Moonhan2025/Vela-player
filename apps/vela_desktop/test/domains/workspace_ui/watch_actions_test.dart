// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';

void main() {
  testWidgets('disabled version cannot activate the surrounding playable row', (t) async {
    final played = <String>[];
    final model = WorkspaceDrawerModel(
      seriesCanonicalId: 'show', title: 'Show', subtitle: 'Two files', primaryActionLabel: 'Play',
      primaryAction: const SeriesPlaybackAction.online(state: SeriesPlaybackState.watching),
      episodes: [WorkspaceDrawerEpisodeModel(episodeKey: 'ep', title: 'Story', episodeNumber: 1,
        sources: [for (final ok in [false, true]) WorkspaceDrawerSourceOption(
          sourceKey: (endpointId: 'disk', providerItemId: ok ? 'ok' : 'stale'), endpointName: 'Disk',
          protocol: MediaSourceProtocol.localDirectory, summaryLabel: ok ? 'Ready' : 'Missing',
          availability: ok ? SourceItemAvailability.available : SourceItemAvailability.missing,
        )],
      )],
    );
    await t.pumpWidget(MaterialApp(home: Scaffold(body: Stack(fit: StackFit.expand, children: [
      WorkspaceSeriesDrawer(isOpen: true, model: model, onClose: () {},
        onPrimaryPlay: (_) => fail('primary'), onPlayEpisode: (e) => played.add(e.episodeKey),
        onPlayVersion: (_, key) => played.add(key.providerItemId)),
    ]))));
    await t.pumpAndSettle();
    await t.tap(find.textContaining('Missing'));
    expect(played, isEmpty);
    await t.tap(find.textContaining('Ready'));
    await t.tap(find.text('Story'));
    expect(played, ['ok', 'ep']);
  });
  for (final online in [false, true]) {
    testWidgets('unavailable hero keeps episode access and respects online=$online', (t) async {
      final opened = <String>[];
      final hero = WorkspaceHeroItem(
        seriesCanonicalId: 'story', title: 'Story', statusText: 'Episode 1',
        primaryButtonLabel: online ? '查看与播放' : '暂不可播', isOnlineOnly: online,
        action: const SeriesPlaybackAction.online(state: SeriesPlaybackState.unavailable),
      );
      await t.pumpWidget(MaterialApp(home: Scaffold(body: WorkspaceCinemaHero(
        items: [hero], selectedIndex: 0, onSelectIndex: (_) {}, ambientTintEnabled: false,
        onPlay: (value) => opened.add('play'), onOpenDrawer: (value) => opened.add('drawer'),
      ))));
      await t.pumpAndSettle();
      final button = find.byKey(const ValueKey('workspace-hero-primary-cta'));
      expect(t.widget<FilledButton>(button).onPressed != null, online);
      await t.tap(button);
      await t.tap(find.byKey(const ValueKey('workspace-hero-drawer-button')));
      expect(opened, [if (online) 'play', 'drawer']);
    });
  }
  for (final (ratio, label) in [
    (175583 / 210000, '83%'), (.29, '29%'), (.99999, '99%'), (1.0, '100%'),
  ]) {
    testWidgets('continue shelf reads the displayed whole percent $label', (t) async {
      await t.pumpWidget(MaterialApp(home: Scaffold(body: SizedBox(
        width: 200, height: 360,
        child: WorkspaceContinueCard(
          model: WorkspaceContinueCardModel(
            seriesCanonicalId: 'show', title: '示例',
            action: SeriesPlaybackAction.online(
              state: SeriesPlaybackState.watching, progress: ratio, label: '第 10 集 · $label',
            ),
          ),
          onTap: () {}, onOpenDrawer: () {}, onQuickPlay: () {},
        ),
      ))));
      await t.pumpAndSettle();
      final progress = find.byType(LinearProgressIndicator);
      expect(t.widget<LinearProgressIndicator>(progress).value, ratio);
      expect(t.getSemantics(progress).value, label);
    });
  }

  for (final (number, label) in [
    (10, '从第 10 集播放 ›'), (1, '从第 1 集播放 ›'), (null, '从首项播放 ›'),
  ]) {
    testWidgets('drawer names actual first item $number and preserves action', (t) async {
      const ratio = 175583 / 210000;
      final model = WorkspaceDrawerModel(
        seriesCanonicalId: 'series', title: '示例', subtitle: '共 1 集',
        primaryActionLabel: '继续播放', primaryAction: const SeriesPlaybackAction.online(
          state: SeriesPlaybackState.watching, label: '第 2 季 · 83%', progress: ratio,
        ),
        episodes: [WorkspaceDrawerEpisodeModel(
          episodeKey: 's02e10', episodeNumber: number, title: '',
          seasonNumber: 2, progress: ratio,
        )],
      );
      final calls = <WorkspaceDrawerModel>[];
      await t.pumpWidget(MaterialApp(home: Scaffold(body: Stack(children: [
        WorkspaceSeriesDrawer(
          isOpen: true, model: model, onClose: () {},
          onPrimaryPlay: (_) => fail('wrong action'),
          onPlayEpisode: (_) => fail('unexpected episode'),
          onPlayFromFirst: calls.add,
        ),
      ]))));
      await t.pumpAndSettle();
      expect(find.text(label), findsOneWidget);
      expect(find.text('已看 83%'), findsOneWidget);
      expect(find.text('已看 84%'), findsNothing);
      final bar = find.byType(LinearProgressIndicator);
      expect(t.widget<LinearProgressIndicator>(bar).value, ratio);
      expect(t.getSemantics(bar).value, '83%');
      await t.tap(find.text(label));
      expect(calls, [same(model)]);
    });
  }

  for (final theme in VelaSurfaceTheme.values) {
    testWidgets('continue shelf separates details and resume for $theme', (
      tester,
    ) async {
      final actions = <String>[];
      final tokens = VelaVisualTokens.fromPreferences(
        AppearancePreferences(surfaceTheme: theme),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: tokens,
            child: Scaffold(
              body: SizedBox(
                width: 162,
                height: 306,
                child: WorkspaceContinueCard(
                  model: const WorkspaceContinueCardModel(
                    seriesCanonicalId: 'test',
                    title: '示例 第二季',
                    sourceLabel: '家庭服务器',
                    action: SeriesPlaybackAction.online(
                      state: SeriesPlaybackState.watching,
                      progress: 0.3,
                      label: '第 7 集 · 30%',
                      startPositionMs: 605000,
                    ),
                  ),
                  onQuickPlay: () => actions.add('resume'),
                  onOpenDrawer: () => actions.add('drawer'),
                  onTap: () => actions.add('details'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('示例 第二季'));
      expect(actions, ['details']);
      final quick = find.byKey(const ValueKey('continue-quick-play'));
      expect(quick, findsOneWidget);
      final label = tester.getSemantics(find.text('第 7 集 · 30%')).label;
      for (final token in ['示例 第二季', '第 7 集', '家庭服务器', '10:05']) {
        expect(label, contains(token));
      }
      await _hoverWithoutSummary(tester, quick, '上次看到 10:05');
      await tester.tap(quick);
      expect(actions, ['details', 'resume']);
      Focus.of(tester.element(find.text('第 7 集 · 30%'))).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      expect(actions, ['details', 'resume', 'resume', 'resume']);
      expect(tester.takeException(), isNull);
    });
  }
  testWidgets('online summary never obscures the next row and preserves long press', (tester) async {
    final calls = <String>[];
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: SizedBox(
      width: 216, height: 398,
      child: WorkspaceContinueCard(
        model: const WorkspaceContinueCardModel(
          seriesCanonicalId: 'online', title: '示例 第三季', isOnlineOnly: true, sourceLabel: '在线',
          action: SeriesPlaybackAction.online(
            state: SeriesPlaybackState.watching, label: '继续观看 第 49 集', progress: .04,
            startPositionMs: 61000,
          ),
        ),
        onQuickPlay: () => calls.add('resume'),
        onOpenDrawer: () => calls.add('drawer'),
        onTap: () => calls.add('details'),
      ),
    ))));
    await tester.pumpAndSettle();
    final quick = find.byKey(const ValueKey('continue-quick-play'));
    expect(find.text('在线'), findsOneWidget);
    expect(find.text('继续观看 第 49 集'), findsOneWidget);
    expect(tester.getSemantics(find.text('继续观看 第 49 集')).label, contains('示例 第三季 · 继续观看 第 49 集 · 在线 · 上次看到 01:01'));
    await _hoverWithoutSummary(tester, quick, '上次看到 01:01');
    expect(calls, isEmpty);
    await tester.longPress(quick);
    await tester.tap(find.text('示例 第三季'));
    expect(calls, ['resume', 'details']);
  });

  testWidgets('drawer reveals the full season and progress without starting playback', (tester) async {
    final action = SeriesPlaybackActionResolver.resolve(
      resolvedSeriesId: 'series',
      episodes: [LibraryEpisodeRecord(seriesCanonicalId: 'series', episodeKey: 's02e119',
          title: 'Episode 119', seasonNumber: 2, episodeNumber: 119, updatedAt: DateTime.utc(2026),
          lastPositionMs: 754000, durationMs: 1300000, watchedMs: 754000)],
      sources: [SourceItemRef(endpointId: 'local', providerItemId: '119', seriesCanonicalId: 'series',
          episodeKey: 's02e119', kind: MediaSourceKind.localFile)],
      selection: SourceSelectionPolicy(identity: IdentityResolutionEngine(const [])),
    );
    expect(action.label, '第 2 季 · 第 119 集 · 58%');
    await tester.binding.setSurfaceSize(const Size(960, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Stack(children: [
      WorkspaceSeriesDrawer(
        isOpen: true,
        model: WorkspaceDrawerModel(
          seriesCanonicalId: 'series', title: '示例', subtitle: '共 120 集',
          primaryAction: action, primaryActionLabel: '继续播放 第 119 集',
        ),
        onClose: () {},
        onPrimaryPlay: (_) => fail('unexpected playback'),
        onPlayEpisode: (_) => fail('unexpected episode'),
      ),
    ]))));
    await tester.pumpAndSettle();
    expect(find.text('共 120 集'), findsOneWidget);
    expect(find.text('继续播放 第 119 集'), findsOneWidget);
    final visible = tester.renderObjectList<RenderParagraph>(find.byType(RichText));
    expect(visible.where((p) => p.text.toPlainText() == action.label && !p.didExceedMaxLines), hasLength(1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('a gap keeps its label and opens selection instead of skipping episodes', (tester) async {
    final action = SeriesPlaybackActionResolver.resolve(
      resolvedSeriesId: 'gap',
      episodes: [
        for (final n in [11, 13])
          LibraryEpisodeRecord(seriesCanonicalId: 'gap', episodeKey: 's01e$n', episodeNumber: n,
              title: 'Episode $n', updatedAt: DateTime.utc(2026), completed: n == 11),
      ],
      sources: [SourceItemRef(endpointId: 'local', providerItemId: '13', seriesCanonicalId: 'gap',
          episodeKey: 's01e13', kind: MediaSourceKind.localFile)],
      selection: SourceSelectionPolicy(identity: IdentityResolutionEngine(const [])),
    );
    expect(action.skippedGapFromEpisode, 12);
    var drawers = 0;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: SizedBox(
      width: 216, height: 398,
      child: WorkspaceContinueCard(
        model: WorkspaceContinueCardModel(seriesCanonicalId: 'gap', title: '示例', action: action),
        onQuickPlay: () => fail('skipped a gap'),
        onOpenDrawer: () => drawers++,
        onTap: () => fail('unexpected details'),
      ),
    ))));
    await tester.pumpAndSettle();
    final quick = find.byKey(const ValueKey('continue-quick-play'));
    const summary = '缺少第 12 集，请选集';
    expect(find.text(summary), findsOneWidget);
    expect(tester.getSemantics(find.text(summary)).label, contains(summary));
    await _hoverWithoutSummary(tester, quick, '示例 · 缺少第');
    await tester.tap(quick);
    await tester.longPress(quick);
    Focus.of(tester.element(find.text(summary))).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(drawers, 3);
  });
}

Future<void> _hoverWithoutSummary(WidgetTester tester, Finder quick, String text) async {
  final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await mouse.addPointer();
  await mouse.moveTo(tester.getCenter(quick));
  await tester.pump(const Duration(seconds: 1));
  await tester.pumpAndSettle();
  expect(find.textContaining(text, findRichText: true), findsNothing);
  expect(find.descendant(of: quick, matching: find.byType(Tooltip)), findsNothing);
  await mouse.removePointer();
  await tester.pumpAndSettle();
}
