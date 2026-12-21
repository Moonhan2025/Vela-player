// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_session.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

void main() {
  test('recent chapter joins by external ID only with verified paging', () {
    final key = LogicalEpisodeKey('bangumi:42', 'bangumi:42:ep:501');
    final entry = RecentWatchEntry(
      locator: encodeStreamRecentLocator(key),
      displayTitle: 'Show Season 3',
      episodeKey: key.episodeKey,
      episodeNumber: 50,
      lastPosition: Duration.zero,
      duration: Duration.zero,
      lastOpenedAt: DateTime.utc(2026),
    );
    for (final total in [12, 13]) {
      final chapters = buildStreamRecentChapters(
        [entry],
        entry,
        key,
        catalog: BangumiEpisodeCatalog(
          subjectId: 42,
          status: BangumiFetchStatus.complete,
          expectedTotal: total,
          issue: null,
          episodes: [
            for (var n = 11; n >= 0; n--)
              BangumiEpisodeEntry(
                externalId: 500 + n,
                type: 0,
                rawSort: 49 + n,
                displayNumber: '$n',
                order: n,
                title: 'Ep$n',
              ),
          ],
        ),
        subjectDetail: BangumiSubjectDetail(
          subjectId: 42,
          date: '2026-01-01',
          name: 'Show Season 3',
        ),
      );
      expect(chapters.length, total == 12 ? 12 : 1);
      final chapter = chapters.singleWhere((c) => c.episode == key);
      expect(chapter.catalogComplete, total == 12);
      expect(chapter.seasonEpisodeNumber, total == 12 ? 2 : null);
      expect(chapter.query.seasonEpisodeNumber, total == 12 ? 2 : null);
      expect(chapter.absoluteEpisodeNumber, 50);
      expect(chapter.query.episodeNumber, 50);
      expect(chapter.seasonNumber, 3);
      expect(chapter.year, '2026');
      expect(chapter.originalTitle, 'Show Season 3');
    }
  });

  testWidgets(
    'history with a still omits redundant source summary and does not pin an online rule',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final plays = <WorkPlayRequest>[];
      final sources = [
        const WorkPlaySourceViewData(
          sourceId: 'ls:local',
          displayName: 'Local',
          isLocal: true,
        ),
        for (var n = 0; n < 12; n++)
          WorkPlaySourceViewData(
            sourceId: encodeStreamRuleSourceId('rule$n', '1'),
            displayName: 'Rule $n',
            routes: const [
              WorkPlayRouteViewData(routeId: 'road', label: 'Road'),
            ],
          ),
      ];
      final row = WorkChapterViewData(
        chapterKey: 'ep49',
        title: 'Episode',
        episodeNumber: 49,
        stillUrl: 'https://example.test/still.jpg',
        sources: sources,
        preferredSourceId: sources.last.sourceId,
        preferredRouteId: 'road',
        resumePreferredRuleId: 'rule11',
      );
      final model = WorkDetailViewModel(
        workId: 'show',
        title: 'Show',
        seasons: [
          WorkSeasonViewData(seasonKey: 's3', label: 'S3', chapters: [row]),
        ],
        resume: const WorkResumeViewData(
          chapterKey: 'ep49',
          positionMs: 131005,
          knownCut: true,
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(
              AppearancePreferences.defaults,
            ),
            child: Scaffold(
              body: SizedBox(
                width: 440,
                height: 860,
                child: WorkDetailView(model: model, onPlayChapter: plays.add),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 350));
      expect(
        find.byKey(const ValueKey('work-detail-source-summary-ep49')),
        findsNothing,
      );
      final button = find.byKey(const ValueKey('work-detail-continue'));
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pump(const Duration(milliseconds: 350));
      expect(plays.single.sourceId, isNull);
      expect(plays.single.routeId, isNull);
      expect(plays.single.startPositionMs, 131005);
    },
  );
}
