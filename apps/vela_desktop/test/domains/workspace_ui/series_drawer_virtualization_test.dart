import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';

void main() {
  for (final count in [50, 300, 1000]) {
    testWidgets('drawer builds viewport only for $count episodes', (tester) async {
      tester.view.devicePixelRatio = count == 50 ? 1 : 2;
      tester.view.physicalSize = const Size(800, 600) * tester.view.devicePixelRatio;
      addTearDown(tester.view.reset);
      String? played;
      var closed = false;
      final model = WorkspaceDrawerModel(
        seriesCanonicalId: 'series',
        title: 'Series',
        subtitle: 'Season 1',
        primaryActionLabel: 'Play',
        primaryAction: const SeriesPlaybackAction.online(state: SeriesPlaybackState.watching),
        posterFile: File('missing-poster-$count.png'),
        episodes: [
          for (var i = 1; i <= count; i++)
            WorkspaceDrawerEpisodeModel(
              episodeKey: 'ep-$i',
              title: 'Episode name $i',
              seasonNumber: 1,
              episodeNumber: i,
              isCurrent: i == 2,
            ),
        ],
      );
      await tester.pumpWidget(MaterialApp(home: VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
        child: Scaffold(body: Stack(children: [
          WorkspaceSeriesDrawer(isOpen: true, model: model, onClose: () => closed = true,
            onPrimaryPlay: (_) {}, onPlayEpisode: (episode) => played = episode.episodeKey),
        ])),
      )));
      final rows = find.byWidgetPredicate(
        (widget) => widget.key is ValueKey<String> &&
            (widget.key! as ValueKey<String>).value.startsWith('workspace-drawer-episode-'),
        skipOffstage: false,
      ).evaluate().length;
      debugPrint('drawer count=$count firstFrameRows=$rows');
      expect(rows, inInclusiveRange(2, 24));
      final poster = tester.widget<Image>(find.byType(Image)).image;
      expect(poster, isA<ResizeImage>().having((image) => image.width, 'cache width', count == 50 ? 480 : 640));
      expect(tester.widget<Text>(find.text('Episode name 2')).style!.fontWeight, FontWeight.w700);
      await tester.tap(find.text('Episode name 2'));
      expect(played, 'ep-2');
      final list = find.descendant(of: find.byType(CustomScrollView), matching: find.byType(Scrollable));
      final last = find.byKey(ValueKey('workspace-drawer-episode-ep-$count'));
      await tester.scrollUntilVisible(last, 1200, scrollable: list, maxScrolls: 80);
      await tester.pumpAndSettle();
      await tester.ensureVisible(last);
      await tester.pump();
      await tester.tap(last);
      expect(played, 'ep-$count');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      expect(closed, isTrue);
    });
  }
}
