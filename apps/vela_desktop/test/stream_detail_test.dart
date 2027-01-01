import 'dart:async';

import 'package:flutter/gestures.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/local_library/library_cover_resolver.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_diagnostic.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_view.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';
import 'package:vela_desktop/src/ui/workspace/stream_cover_image.dart';

const _localSource = WorkPlaySourceViewData(
  sourceId: 'local-1',
  displayName: '本地目录',
  detailLabel: '1080p',
  isLocal: true,
  routes: <WorkPlayRouteViewData>[
    WorkPlayRouteViewData(routeId: 'local-a', label: '线路 A'),
    WorkPlayRouteViewData(routeId: 'local-b', label: '线路 B'),
  ],
);

const _onlineSource = WorkPlaySourceViewData(
  sourceId: 'online-1',
  displayName: '在线片源',
  detailLabel: '1080p',
  routes: <WorkPlayRouteViewData>[
    WorkPlayRouteViewData(routeId: 'online-a', label: '线路 A'),
    WorkPlayRouteViewData(routeId: 'online-b', label: '线路 B'),
  ],
);

WorkDetailViewModel _seriesModel({
  String workId = 'work-series',
  WorkSourceMode sourceMode = WorkSourceMode.localFirst,
  int generation = 1,
  List<WorkSeasonViewData>? seasons,
  String? selectedSeasonKey = 's1',
  String? selectedChapterKey = 'ep1',
  WorkResumeViewData resume = const WorkResumeViewData(
    chapterKey: 'ep1',
    positionMs: 300000,
    durationMs: 1440000,
    knownCut: true,
    nearbyPositionMs: 360000,
  ),
  WorkCorrectionViewData correction = const WorkCorrectionViewData(
    locked: false,
    canUndo: true,
  ),
  bool isMovie = false,
  double initialScrollOffset = 0,
  bool isLoading = false,
  String? loadingStageLabel,
  double? loadingProgress,
  String? failureMessage,
}) {
  return WorkDetailViewModel(
    workId: workId,
    title: isMovie ? '星海剧场版' : '群星物语',
    originalTitle: isMovie ? 'Star Ocean' : 'Star Story',
    subtitle: isMovie ? '2024 · 剧场版' : '2 季 · 5 集',
    metadata: isMovie ? const ['2024', '剧场版'] : const ['2025', '番剧'],
    gradientPlaceholder: CoverGradientSpec.fromTitle(
      isMovie ? '星海剧场版' : '群星物语',
    ),
    sourceMode: sourceMode,
    isMovie: isMovie,
    generation: generation,
    selectedSeasonKey: selectedSeasonKey,
    selectedChapterKey: selectedChapterKey,
    initialScrollOffset: initialScrollOffset,
    resume: resume,
    correction: correction,
    isLoading: isLoading,
    loadingStageLabel: loadingStageLabel,
    loadingProgress: loadingProgress,
    failureMessage: failureMessage,
    seasons: seasons ??
        <WorkSeasonViewData>[
          WorkSeasonViewData(
            seasonKey: 's1',
            label: '第 1 季',
            chapters: <WorkChapterViewData>[
              WorkChapterViewData(
                chapterKey: 'ep1',
                episodeNumber: 1,
                title: '启程',
                durationLabel: '24:00',
                progress: 0.4,
                isCurrent: true,
                preferredSourceId: 'local-1',
                preferredRouteId: 'local-a',
                sources: const <WorkPlaySourceViewData>[_localSource],
              ),
              WorkChapterViewData(
                chapterKey: 'ep2',
                episodeNumber: 2,
                title: '回声',
                durationLabel: '24:00',
                sources: const <WorkPlaySourceViewData>[
                  _onlineSource,
                  _localSource,
                ],
              ),
              WorkChapterViewData(
                chapterKey: 'recap1',
                episodeNumber: 1,
                title: '总集篇 上',
                kind: WorkChapterKind.recap,
                durationLabel: '48:00',
              ),
              WorkChapterViewData(
                chapterKey: 'sp1',
                episodeNumber: 1,
                title: '小剧场',
                kind: WorkChapterKind.special,
                durationLabel: '5:00',
              ),
            ],
          ),
          WorkSeasonViewData(
            seasonKey: 's2',
            label: '第 2 季',
            chapters: <WorkChapterViewData>[
              WorkChapterViewData(
                chapterKey: 'ep3',
                episodeNumber: 3,
                title: '新章',
                durationLabel: '24:00',
                sources: const <WorkPlaySourceViewData>[_onlineSource],
              ),
            ],
          ),
        ],
  );
}

Future<void> _pump(
  WidgetTester tester,
  Widget child, {
  Size size = const Size(1000, 900),
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      home: VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
        child: Scaffold(body: child),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Widget _detailHost(Widget detail, {double height = 860}) => Align(
  alignment: Alignment.topLeft,
  child: SizedBox(width: 440, height: height, child: detail),
);

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  if (finder.evaluate().isEmpty) {
    final state = tester.state<WorkDetailViewState>(find.byType(WorkDetailView));
    final controller = state.scrollController;
    controller.jumpTo(0);
    await tester.pumpAndSettle();
    while (finder.evaluate().isEmpty &&
        controller.offset < controller.position.maxScrollExtent) {
      controller.jumpTo((controller.offset + 150).clamp(0, controller.position.maxScrollExtent));
      await tester.pumpAndSettle();
    }
  }
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

StreamRuleManagerViewModel _ruleModel({
  List<StreamRuleEntryViewData> rules = const <StreamRuleEntryViewData>[],
  bool autoSelectSource = false,
  StreamRuleImportPreview? preview,
  bool isLoading = false,
  String? loadingStageLabel,
  double? loadingProgress,
  String? errorMessage,
}) {
  return StreamRuleManagerViewModel(
    rules: rules,
    autoSelectSource: autoSelectSource,
    preview: preview,
    isLoading: isLoading,
    loadingStageLabel: loadingStageLabel,
    loadingProgress: loadingProgress,
    errorMessage: errorMessage,
  );
}

void main() {
  testWidgets('missing still keeps 16:9 geometry without repeating the work poster', (tester) async {
    const poster = 'https://example.test/cover.jpg';
    await tester.pumpWidget(MaterialApp(home: VelaAppearanceScope(
      tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
      child: Scaffold(body: WorkDetailView(model: WorkDetailViewModel(
      workId: 'series', title: '作品', posterUrl: poster,
      seasons: [WorkSeasonViewData(seasonKey: 'main', label: '正片', chapters: [
        WorkChapterViewData(chapterKey: '37', title: '尾声', episodeNumber: 37),
      ])],
    ))))));
    await tester.pump();
    await tester.drag(find.byKey(const ValueKey('work-detail-scroll')), const Offset(0, -450));
    await tester.pumpAndSettle();
    final size = tester.getSize(find.byKey(const ValueKey('work-detail-chapter-37')));
    expect(size.aspectRatio, closeTo(16 / 9, .001));
    final card = find.byKey(const ValueKey('work-detail-chapter-37'));
    expect(find.descendant(of: card, matching: find.byType(StreamCoverImage)), findsNothing);
    expect(find.descendant(of: card, matching: find.byType(RawImage)), findsNothing);
    expect(find.descendant(of: card, matching: find.byType(DecoratedBox)), findsWidgets);
  });
  group('WorkDetailView', () {
    testWidgets(
      'negative: no-source movie stays usable and omits 01 while selection can add a source',
      (tester) async {
        final imports = <WorkSourceImportRequest>[];
        final plays = <WorkPlayRequest>[];
        var favorite = false;
        final model = _seriesModel(
          workId: 'work-movie',
          isMovie: true,
          resume: const WorkResumeViewData(),
          selectedSeasonKey: 'movie',
          selectedChapterKey: 'movie-main',
          seasons: <WorkSeasonViewData>[
            WorkSeasonViewData(
              seasonKey: 'movie',
              label: '正片',
              chapters: <WorkChapterViewData>[
                WorkChapterViewData(
                  chapterKey: 'movie-main',
                  episodeNumber: 1,
                  title: '全片',
                  kind: WorkChapterKind.main,
                  durationLabel: '1:58:00',
                ),
              ],
            ),
          ],
        );

        await _pump(
          tester,
          _detailHost(
            WorkDetailView(
              model: model,
              onPlayChapter: plays.add,
              onFavoriteChanged: (value) => favorite = value,
              onAddPlaySource: (request) async {
                imports.add(request);
                return WorkSourceImportOutcome.cancelled;
              },
            ),
          ),
        );

        expect(find.text('星海剧场版'), findsOneWidget);
        expect(find.text('Star Ocean'), findsOneWidget);
        expect(find.textContaining('2024'), findsWidgets);
        expect(find.text('01'), findsNothing);
        expect(find.text('追番'), findsOneWidget);
        expect(find.textContaining('暂无播放来源'), findsWidgets);
        expect(find.byKey(const ValueKey<String>('work-detail-add-source')), findsNothing);
        expect(find.byKey(const ValueKey('work-detail-hero-overflow')), findsOneWidget);

        await _tapVisible(tester, find.byKey(const ValueKey<String>('work-detail-favorite')));
        expect(favorite, isTrue);

        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-chapter-movie-main')),
        );
        expect(plays, isEmpty);

        await _tapVisible(tester, find.byKey(const ValueKey('work-detail-hero-overflow')));
        await _tapVisible(tester, find.byKey(const ValueKey<String>('work-detail-add-source')));
        expect(imports, hasLength(1));
        expect(imports.single.workId, 'work-movie');
        expect(imports.single.chapterKey, 'movie-main');
        expect(imports.single.generation, 1);
        expect(find.textContaining('已取消添加播放来源'), findsOneWidget);
      },
    );

    testWidgets(
      'chapter node auto plays, local-first resolution, kinds, seasons, intent, scroll and source mode callbacks work',
      (tester) async {
        final plays = <WorkPlayRequest>[];
        final intents = <WorkDetailIntent>[];
        final modes = <WorkSourceMode>[];
        final model = _seriesModel();

        await _pump(
          tester,
          _detailHost(
            WorkDetailView(
              model: model,
              onPlayChapter: plays.add,
              onIntentChanged: intents.add,
              onSourceModeChanged: modes.add,
            ),
            height: 320,
          ),
        );

        expect(find.text('继续播放 · 05:00', skipOffstage: false), findsOneWidget);
        await _tapVisible(tester, find.text('选集'));
        expect(find.text('总集篇'), findsWidgets);
        expect(find.text('特典'), findsWidgets);

        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-chapter-ep2')),
        );
        expect(plays, hasLength(1));
        expect(plays.single.chapterKey, 'ep2');
        expect(plays.single.sourceId, isNull);
        expect(plays.single.routeId, 'local-a');
        expect(plays.single.startPositionMs, 0);
        expect(plays.single.reason, WorkPlayReason.chapterTap);

        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-continue')),
        );
        expect(plays, hasLength(2));
        expect(plays.last.chapterKey, 'ep1');
        expect(plays.last.sourceId, 'local-1');
        expect(plays.last.startPositionMs, 300000);
        expect(plays.last.reason, WorkPlayReason.continueWatching);

        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-season-s2')),
        );
        expect(find.byKey(const ValueKey<String>('work-detail-chapter-ep1')), findsNothing);
        expect(find.byKey(const ValueKey<String>('work-detail-chapter-ep3')), findsOneWidget);
        expect(intents.last.seasonKey, 's2');
        expect(intents.last.chapterKey, 'ep3');

        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-mode-onlineOnly')),
        );
        expect(modes, <WorkSourceMode>[WorkSourceMode.onlineOnly]);

        await tester.drag(
          find.byKey(const ValueKey('work-detail-scroll')),
          const Offset(0, -160),
        );
        await tester.pumpAndSettle();
        expect(intents.last.scrollOffset, greaterThan(0));
      },
    );

    testWidgets(
      'regression: auto fallback first usable source sends null sourceId',
      (tester) async {
        final plays = <WorkPlayRequest>[];
        await _pump(
          tester,
          _detailHost(
            WorkDetailView(
              model: _seriesModel(workId: 'work-auto-fallback'),
              onPlayChapter: plays.add,
            ),
          ),
        );

        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-chapter-ep2')),
        );
        expect(plays, hasLength(1));
        expect(plays.single.chapterKey, 'ep2');
        expect(plays.single.sourceId, isNull);
        expect(plays.single.routeId, 'local-a');
        expect(plays.single.reason, WorkPlayReason.chapterTap);
        expect(plays.single.scope, WorkSourcePickScope.thisTime);
      },
    );

    testWidgets(
      'regression: explicit session and preferred source keep manual sourceId',
      (tester) async {
        final plays = <WorkPlayRequest>[];
        await _pump(
          tester,
          _detailHost(
            WorkDetailView(
              model: _seriesModel(workId: 'work-explicit-source'),
              onPlayChapter: plays.add,
            ),
          ),
        );

        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-chapter-more-ep2')),
        );
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-source-option-local-1')),
        );
        expect(find.byKey(const ValueKey('work-detail-scope-workPreference')), findsNothing);
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-source-option-online-1')),
        );
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-route-option-online-b')),
        );
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-source-confirm')),
        );
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-chapter-ep2')),
        );
        expect(plays, hasLength(1));
        expect(plays.single.sourceId, 'online-1');
        expect(plays.single.routeId, 'online-b');
        expect(plays.single.scope, WorkSourcePickScope.thisTime);

        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-chapter-ep1')),
        );
        expect(plays, hasLength(2));
        expect(plays.last.sourceId, 'local-1');
        expect(plays.last.routeId, 'local-a');
        expect(plays.last.scope, WorkSourcePickScope.workPreference);
      },
    );

    testWidgets(
      'regression: autoContinueAfterImport only sends sourceId for explicit selection',
      (tester) async {
        final autoCompleter = Completer<WorkSourceImportOutcome>();
        final autoPlays = <WorkPlayRequest>[];
        await _pump(
          tester,
          _detailHost(
            WorkDetailView(
              model: _seriesModel(
                workId: 'work-import-auto-source',
                generation: 5,
                selectedChapterKey: 'ep2',
                resume: const WorkResumeViewData(),
              ),
              onPlayChapter: autoPlays.add,
              onAddPlaySource: (_) => autoCompleter.future,
            ),
          ),
        );
        await _tapVisible(tester, find.byKey(const ValueKey('work-detail-hero-overflow')));
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-add-source')),
        );
        autoCompleter.complete(WorkSourceImportOutcome.succeeded);
        await tester.pumpAndSettle();
        expect(autoPlays, hasLength(1));
        expect(autoPlays.single.reason, WorkPlayReason.autoContinueAfterImport);
        expect(autoPlays.single.sourceId, isNull);
        expect(autoPlays.single.routeId, 'local-a');

        final explicitCompleter = Completer<WorkSourceImportOutcome>();
        final explicitPlays = <WorkPlayRequest>[];
        await _pump(
          tester,
          _detailHost(
            WorkDetailView(
              model: _seriesModel(
                workId: 'work-import-explicit-source',
                generation: 6,
                selectedChapterKey: 'ep1',
                resume: const WorkResumeViewData(),
              ),
              onPlayChapter: explicitPlays.add,
              onAddPlaySource: (_) => explicitCompleter.future,
            ),
          ),
        );
        await _tapVisible(tester, find.byKey(const ValueKey('work-detail-hero-overflow')));
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-add-source')),
        );
        explicitCompleter.complete(WorkSourceImportOutcome.succeeded);
        await tester.pumpAndSettle();
        expect(explicitPlays, hasLength(1));
        expect(
          explicitPlays.single.reason,
          WorkPlayReason.autoContinueAfterImport,
        );
        expect(explicitPlays.single.sourceId, 'local-1');
        expect(explicitPlays.single.routeId, 'local-a');
      },
    );

    testWidgets(
      'unknown cut starts from beginning, explicit nearby resumes, and correction lock undo callbacks work',
      (tester) async {
        final plays = <WorkPlayRequest>[];
        var corrected = 0;
        var undoCalls = 0;
        bool? lockValue;
        final model = _seriesModel(
          workId: 'work-unknown-cut',
          resume: const WorkResumeViewData(
            chapterKey: 'ep1',
            positionMs: 125000,
            knownCut: false,
            nearbyPositionMs: 180000,
          ),
          correction: const WorkCorrectionViewData(locked: false, canUndo: true),
        );

        await _pump(
          tester,
          _detailHost(
            WorkDetailView(
              model: model,
              onPlayChapter: plays.add,
              onCorrect: () => corrected++,
              onCorrectionLockChanged: (value) => lockValue = value,
              onUndoCorrection: () => undoCalls++,
            ),
          ),
        );

        expect(find.textContaining('缺少剪辑信息'), findsNothing);
        expect(find.byTooltip('片源版本可能不同，续播位置可能有偏差。'), findsNothing);
        expect(find.byTooltip('更多操作'), findsNothing);
        expect(find.text('从 03:00 附近继续'), findsOneWidget);

        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-chapter-ep1')),
        );
        expect(plays.last.startPositionMs, 0);
        expect(plays.last.reason, WorkPlayReason.chapterTap);

        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-nearby')),
        );
        expect(plays.last.startPositionMs, 180000);
        expect(plays.last.reason, WorkPlayReason.explicitNearby);

        await _tapVisible(tester, find.byKey(const ValueKey('work-detail-hero-overflow')));
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-correction-correct')),
        );
        expect(corrected, 1);
        await _tapVisible(tester, find.byKey(const ValueKey('work-detail-hero-overflow')));
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-correction-lock')),
        );
        expect(lockValue, isTrue);
        await _tapVisible(tester, find.byKey(const ValueKey('work-detail-hero-overflow')));
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-correction-undo')),
        );
        expect(undoCalls, 1);
      },
    );

    testWidgets(
      'source picker supports more and right click, routes, scope and source mode filtering',
      (tester) async {
        final picks = <WorkSourceChoice>[];
        final model = _seriesModel(workId: 'work-picker');
        await _pump(
          tester,
          _detailHost(
            WorkDetailView(
              model: model,
              onPlayChapter: (_) {},
              onSourceSelected: picks.add,
            ),
          ),
        );

        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-chapter-more-ep2')),
        );
        expect(find.byKey(const ValueKey<String>('work-detail-source-dialog')), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('work-detail-source-option-local-1')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('work-detail-source-option-online-1')),
          findsOneWidget,
        );

        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-source-option-online-1')),
        );
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-route-option-online-b')),
        );
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-scope-workPreference')),
        );
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-source-confirm')),
        );
        expect(picks, hasLength(1));
        expect(picks.single.chapterKey, 'ep2');
        expect(picks.single.sourceId, 'online-1');
        expect(picks.single.routeId, 'online-b');
        expect(picks.single.scope, WorkSourcePickScope.workPreference);

        final chapterCenter = tester.getCenter(
          find.byKey(const ValueKey<String>('work-detail-chapter-ep2')),
        );
        await tester.tapAt(chapterCenter, buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey<String>('work-detail-source-dialog')), findsOneWidget);
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-source-cancel')),
        );

        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-chapter-more-ep2')),
        );
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-source-option-local-1')),
        );
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-source-confirm')),
        );
        expect(picks, hasLength(2));
        expect(picks.last.sourceId, 'local-1');
        expect(picks.last.routeId, 'local-a');
        expect(picks.last.scope, WorkSourcePickScope.thisTime);

        await _pump(
          tester,
          _detailHost(
            WorkDetailView(
              model: _seriesModel(workId: 'work-picker-local', sourceMode: WorkSourceMode.localOnly),
              onSourceSelected: picks.add,
            ),
          ),
        );
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-chapter-more-ep2')),
        );
        expect(
          find.byKey(const ValueKey<String>('work-detail-source-option-local-1')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('work-detail-source-option-online-1')),
          findsNothing,
        );
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-source-cancel')),
        );

        final blockedPlays = <WorkPlayRequest>[];
        await _pump(
          tester,
          _detailHost(
            WorkDetailView(
              model: _seriesModel(
                workId: 'work-picker-online-only',
                sourceMode: WorkSourceMode.onlineOnly,
                selectedChapterKey: 'ep1',
                seasons: <WorkSeasonViewData>[
                  WorkSeasonViewData(
                    seasonKey: 's1',
                    label: '第 1 季',
                    chapters: <WorkChapterViewData>[
                      WorkChapterViewData(
                        chapterKey: 'ep1',
                        episodeNumber: 1,
                        title: '仅在线集',
                        sources: const <WorkPlaySourceViewData>[_onlineSource],
                      ),
                    ],
                  ),
                ],
              ),
              onPlayChapter: blockedPlays.add,
            ),
          ),
        );
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-chapter-more-ep1')),
        );
        expect(
          find.byKey(const ValueKey<String>('work-detail-source-option-online-1')),
          findsOneWidget,
        );
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-source-cancel')),
        );

        await _pump(
          tester,
          _detailHost(
            WorkDetailView(
              model: _seriesModel(
                workId: 'work-picker-local-only-blocked',
                sourceMode: WorkSourceMode.localOnly,
                selectedChapterKey: 'ep1',
                seasons: <WorkSeasonViewData>[
                  WorkSeasonViewData(
                    seasonKey: 's1',
                    label: '第 1 季',
                    chapters: <WorkChapterViewData>[
                      WorkChapterViewData(
                        chapterKey: 'ep1',
                        episodeNumber: 1,
                        title: '仅在线集',
                        sources: const <WorkPlaySourceViewData>[_onlineSource],
                      ),
                    ],
                  ),
                ],
              ),
              onPlayChapter: blockedPlays.add,
            ),
          ),
        );
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-chapter-ep1')),
        );
        expect(blockedPlays, isEmpty);
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-chapter-more-ep1')),
        );
        expect(find.text('当前没有符合来源策略的可用来源'), findsOneWidget);
      },
    );

    testWidgets(
      'import success auto continues original request only once in same generation',
      (tester) async {
        final completer = Completer<WorkSourceImportOutcome>();
        final plays = <WorkPlayRequest>[];
        final imports = <WorkSourceImportRequest>[];
        final model = _seriesModel(
          workId: 'work-import-once',
          generation: 7,
          selectedChapterKey: 'ep1',
          resume: const WorkResumeViewData(),
          seasons: <WorkSeasonViewData>[
            WorkSeasonViewData(
              seasonKey: 's1',
              label: '第 1 季',
              chapters: <WorkChapterViewData>[
                WorkChapterViewData(
                  chapterKey: 'ep1',
                  episodeNumber: 1,
                  title: '待补来源',
                ),
              ],
            ),
          ],
        );

        await _pump(
          tester,
          _detailHost(
            WorkDetailView(
              model: model,
              onPlayChapter: plays.add,
              onAddPlaySource: (request) {
                imports.add(request);
                return completer.future;
              },
            ),
          ),
        );

        await _tapVisible(tester, find.byKey(const ValueKey('work-detail-hero-overflow')));
        await _tapVisible(tester, find.byKey(const ValueKey<String>('work-detail-add-source')));
        expect(imports, hasLength(1));
        expect(imports.single.generation, 7);

        completer.complete(WorkSourceImportOutcome.succeeded);
        await tester.pumpAndSettle();
        expect(plays, hasLength(1));
        expect(plays.single.chapterKey, 'ep1');
        expect(plays.single.reason, WorkPlayReason.autoContinueAfterImport);
        expect(plays.single.startPositionMs, 0);
        expect(plays.single.generation, 7);

        await tester.pumpAndSettle();
        expect(plays, hasLength(1));
      },
    );

    testWidgets(
      'negative: stale generation import success does not continue and failure or cancel restores position',
      (tester) async {
        final staleCompleter = Completer<WorkSourceImportOutcome>();
        final stalePlays = <WorkPlayRequest>[];
        final staleModel = _seriesModel(
          workId: 'work-import-stale',
          generation: 1,
          resume: const WorkResumeViewData(),
          seasons: <WorkSeasonViewData>[
            WorkSeasonViewData(
              seasonKey: 's1',
              label: '第 1 季',
              chapters: <WorkChapterViewData>[
                WorkChapterViewData(chapterKey: 'ep1', episodeNumber: 1, title: '待补来源'),
              ],
            ),
          ],
        );

        await _pump(
          tester,
          _detailHost(
            WorkDetailView(
              model: staleModel,
              onPlayChapter: stalePlays.add,
              onAddPlaySource: (_) => staleCompleter.future,
            ),
          ),
        );
        await _tapVisible(tester, find.byKey(const ValueKey('work-detail-hero-overflow')));
        await _tapVisible(tester, find.byKey(const ValueKey<String>('work-detail-add-source')));

        await _pump(
          tester,
          _detailHost(
            WorkDetailView(
              model: _seriesModel(
                workId: 'work-import-stale',
                generation: 2,
                resume: const WorkResumeViewData(),
                seasons: staleModel.seasons,
              ),
              onPlayChapter: stalePlays.add,
            ),
          ),
        );
        staleCompleter.complete(WorkSourceImportOutcome.succeeded);
        await tester.pumpAndSettle();
        expect(stalePlays, isEmpty);

        final failedCompleter = Completer<WorkSourceImportOutcome>();
        final failureIntents = <WorkDetailIntent>[];
        final failureModel = _seriesModel(
          workId: 'work-import-failure',
          generation: 3,
          resume: const WorkResumeViewData(),
          initialScrollOffset: 40,
          seasons: <WorkSeasonViewData>[
            WorkSeasonViewData(
              seasonKey: 's1',
              label: '第 1 季',
              chapters: <WorkChapterViewData>[
                WorkChapterViewData(chapterKey: 'ep1', episodeNumber: 1, title: '第一集'),
                WorkChapterViewData(chapterKey: 'ep2', episodeNumber: 2, title: '第二集'),
                WorkChapterViewData(chapterKey: 'ep3', episodeNumber: 3, title: '第三集'),
                WorkChapterViewData(chapterKey: 'ep4', episodeNumber: 4, title: '第四集'),
              ],
            ),
          ],
        );

        await _pump(
          tester,
          _detailHost(
            WorkDetailView(
              model: failureModel,
              onIntentChanged: failureIntents.add,
              onAddPlaySource: (_) => failedCompleter.future,
            ),
            height: 300,
          ),
        );
        final state = tester.state<WorkDetailViewState>(find.byType(WorkDetailView));
        await _tapVisible(tester, find.byKey(const ValueKey('work-detail-hero-overflow')));
        await _tapVisible(tester, find.byKey(const ValueKey<String>('work-detail-add-source')));
        final offsetBefore = state.currentScrollOffset;
        expect(state.selectedChapterKey, 'ep1');

        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-chapter-ep2')),
        );
        expect(state.selectedChapterKey, 'ep2');
        await tester.drag(find.byKey(const ValueKey('work-detail-scroll')), const Offset(0, 80));
        await tester.pumpAndSettle();

        failedCompleter.complete(WorkSourceImportOutcome.failed);
        await tester.pumpAndSettle();
        expect(state.selectedChapterKey, 'ep1');
        expect(state.currentScrollOffset, closeTo(offsetBefore, 1.5));
        expect(find.text('添加播放来源失败，已返回原位置。'), findsOneWidget);
        expect(failureIntents.last.chapterKey, 'ep1');
        expect(failureIntents.last.scrollOffset, closeTo(offsetBefore, 1.5));

        final cancelCompleter = Completer<WorkSourceImportOutcome>();
        await _pump(
          tester,
          _detailHost(
            WorkDetailView(
              model: _seriesModel(
                workId: 'work-import-cancel',
                generation: 4,
                resume: const WorkResumeViewData(),
                seasons: <WorkSeasonViewData>[
                  WorkSeasonViewData(
                    seasonKey: 's1',
                    label: '第 1 季',
                    chapters: <WorkChapterViewData>[
                      WorkChapterViewData(chapterKey: 'ep1', episodeNumber: 1, title: '第一集'),
                    ],
                  ),
                ],
              ),
              onAddPlaySource: (_) => cancelCompleter.future,
            ),
          ),
        );
        await _tapVisible(tester, find.byKey(const ValueKey('work-detail-hero-overflow')));
        await _tapVisible(tester, find.byKey(const ValueKey<String>('work-detail-add-source')));
        cancelCompleter.complete(WorkSourceImportOutcome.cancelled);
        await tester.pumpAndSettle();
        expect(find.text('已取消添加播放来源，已返回原位置。'), findsOneWidget);
      },
    );

    testWidgets(
      'loading stage can be cancelled and failure feedback offers retry',
      (tester) async {
        var cancels = 0;
        var retries = 0;
        final model = _seriesModel(
          workId: 'work-loading',
          isLoading: true,
          loadingStageLabel: '正在整理章节与播放来源…',
          loadingProgress: 0.35,
          failureMessage: '加载失败：网络不可用',
        );
        await _pump(
          tester,
          _detailHost(
            WorkDetailView(
              model: model,
              onCancelLoading: () => cancels++,
              onRetryLoading: () => retries++,
            ),
          ),
        );

        expect(find.text('正在整理章节与播放来源…'), findsOneWidget);
        expect(find.text('加载失败：网络不可用'), findsOneWidget);
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-cancel-loading')),
        );
        expect(cancels, 1);
        await _tapVisible(tester, find.byKey(const ValueKey<String>('work-detail-retry')));
        expect(retries, 1);
      },
    );
  });

  group('StreamRuleView', () {
    testWidgets(
      'empty guide offers JSON file pick and paste without built-in gray examples',
      (tester) async {
        final previews = <List<String>>[];
        await _pump(
          tester,
          StreamRuleView(
            model: _ruleModel(),
            onPickJsonFiles: () async => <String>['[{"name":"fixture"}]'],
            onPreviewImport: previews.add,
          ),
          size: const Size(1100, 1000),
        );

        expect(find.byKey(const ValueKey<String>('stream-rule-empty-guide')), findsOneWidget);
        expect(find.text('还没有播放来源规则'), findsOneWidget);
        expect(find.textContaining('不内置任何站点规则'), findsOneWidget);
        expect(find.textContaining('http'), findsNothing);

        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('stream-rule-pick-json')),
        );
        expect(previews, hasLength(1));
        expect(previews.single, <String>['[{"name":"fixture"}]']);

        final pasteField = find.byKey(const ValueKey<String>('stream-rule-paste-field'));
        await tester.enterText(pasteField, '{"name":"pasted"}');
        await tester.pump();
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('stream-rule-preview-paste')),
        );
        expect(previews, hasLength(2));
        expect(previews.last, <String>['{"name":"pasted"}']);

        await tester.enterText(pasteField, '   ');
        await tester.pump();
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('stream-rule-preview-paste')),
        );
        expect(previews, hasLength(2));
        expect(find.text('请先粘贴 JSON 内容或选择 JSON 文件'), findsOneWidget);
      },
    );

    testWidgets(
      'batch preview lists added duplicate conflict invalid unsupported with counts and confirm gate',
      (tester) async {
        var confirms = 0;
        var previewCancels = 0;
        final preview = StreamRuleImportPreview(
          entries: const <StreamRuleImportPreviewEntry>[
            StreamRuleImportPreviewEntry(
              disposition: StreamRuleImportDisposition.added,
              name: '规则甲',
              ruleId: 'r1',
              versionLabel: 'v1',
            ),
            StreamRuleImportPreviewEntry(
              disposition: StreamRuleImportDisposition.duplicate,
              name: '规则乙',
              ruleId: 'r2',
            ),
            StreamRuleImportPreviewEntry(
              disposition: StreamRuleImportDisposition.conflict,
              name: '规则丙',
              ruleId: 'r3',
              versionLabel: 'v2',
            ),
            StreamRuleImportPreviewEntry(
              disposition: StreamRuleImportDisposition.invalid,
              name: '规则丁',
              message: '缺少必要字段',
            ),
            StreamRuleImportPreviewEntry(
              disposition: StreamRuleImportDisposition.unsupported,
              name: '规则戊',
              message: '不支持的响应格式',
            ),
          ],
        );
        await _pump(
          tester,
          StreamRuleView(
            model: _ruleModel(preview: preview),
            onConfirmImport: () => confirms++,
            onCancelPreview: () => previewCancels++,
          ),
          size: const Size(1100, 1200),
        );

        expect(find.text('新增 1'), findsOneWidget);
        expect(find.text('重复 1'), findsOneWidget);
        expect(find.text('冲突 1'), findsOneWidget);
        expect(find.text('无效 1'), findsOneWidget);
        expect(find.text('不支持 1'), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('stream-rule-preview-entry-0')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('stream-rule-preview-entry-4')), findsOneWidget);
        expect(find.textContaining('缺少必要字段'), findsOneWidget);
        expect(find.textContaining('不支持的响应格式'), findsOneWidget);

        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('stream-rule-confirm-import')),
        );
        expect(confirms, 1);
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('stream-rule-cancel-preview')),
        );
        expect(previewCancels, 1);

        final blockedPreview = StreamRuleImportPreview(
          entries: const <StreamRuleImportPreviewEntry>[
            StreamRuleImportPreviewEntry(
              disposition: StreamRuleImportDisposition.duplicate,
              name: '规则乙',
            ),
            StreamRuleImportPreviewEntry(
              disposition: StreamRuleImportDisposition.unsupported,
              name: '规则戊',
            ),
          ],
        );
        await _pump(
          tester,
          StreamRuleView(model: _ruleModel(preview: blockedPreview)),
          size: const Size(1100, 900),
        );
        final confirmButton = tester.widget<FilledButton>(
          find.byKey(const ValueKey<String>('stream-rule-confirm-import')),
        );
        expect(confirmButton.onPressed, isNull);
        expect(find.text('没有可导入的新增或冲突更新条目。'), findsOneWidget);
      },
    );

    testWidgets(
      'import loading can be cancelled with stage status and failure retry feedback',
      (tester) async {
        var cancels = 0;
        var retries = 0;
        await _pump(
          tester,
          StreamRuleView(
            model: _ruleModel(
              isLoading: true,
              loadingStageLabel: '正在解析规则 JSON…',
              loadingProgress: 0.5,
              errorMessage: '预览失败：JSON 格式错误',
            ),
            onCancelLoading: () => cancels++,
            onRetryLoading: () => retries++,
          ),
          size: const Size(1100, 900),
        );

        expect(find.text('正在解析规则 JSON…'), findsOneWidget);
        expect(find.text('预览失败：JSON 格式错误'), findsOneWidget);
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('stream-rule-cancel-loading')),
        );
        expect(cancels, 1);
        await _tapVisible(tester, find.byKey(const ValueKey<String>('stream-rule-retry')));
        expect(retries, 1);
      },
    );

    testWidgets(
      'rule rows distinguish imported compatible enabled recent playback and support enable delete sort rollback auto source',
      (tester) async {
        var autoSource = false;
        final toggles = <(String, bool)>[];
        final deletes = <String>[];
        final moves = <(int, int)>[];
        final rollbacks = <String>[];
        final rules = <StreamRuleEntryViewData>[
          StreamRuleEntryViewData(
            ruleId: 'r1',
            name: '规则一',
            versionLabel: 'v1',
            imported: true,
            compatible: true,
            enabled: true,
            lastPlayedAt: DateTime(2026, 12, 14, 10, 30),
            canRollback: true,
          ),
          const StreamRuleEntryViewData(
            ruleId: 'r2',
            name: '规则二',
            versionLabel: 'v2',
            imported: true,
            compatible: false,
            enabled: false,
            canRollback: false,
          ),
        ];
        await _pump(
          tester,
          StreamRuleView(
            model: _ruleModel(rules: rules),
            onAutoSelectSourceChanged: (value) => autoSource = value,
            onToggleRule: (id, enabled) => toggles.add((id, enabled)),
            onDeleteRule: deletes.add,
            onMoveRule: (from, to) => moves.add((from, to)),
            onRollbackRule: rollbacks.add,
          ),
          size: const Size(1100, 1200),
        );

        expect(
          tester.widget<Text>(
            find.descendant(
              of: find.byKey(const ValueKey<String>('stream-rule-imported-r1')),
              matching: find.byType(Text),
            ),
          ).data,
          '已导入',
        );
        expect(
          tester.widget<Text>(
            find.descendant(
              of: find.byKey(const ValueKey<String>('stream-rule-compatible-r1')),
              matching: find.byType(Text),
            ),
          ).data,
          '兼容',
        );
        expect(
          tester.widget<Text>(
            find.descendant(
              of: find.byKey(const ValueKey<String>('stream-rule-enabled-r1')),
              matching: find.byType(Text),
            ),
          ).data,
          '已启用',
        );
        expect(
          tester.widget<Text>(
            find.descendant(
              of: find.byKey(const ValueKey<String>('stream-rule-recent-r1')),
              matching: find.byType(Text),
            ),
          ).data,
          '最近实播 12-14 10:30',
        );
        expect(
          tester.widget<Text>(
            find.descendant(
              of: find.byKey(const ValueKey<String>('stream-rule-compatible-r2')),
              matching: find.byType(Text),
            ),
          ).data,
          '不兼容',
        );
        expect(
          tester.widget<Text>(
            find.descendant(
              of: find.byKey(const ValueKey<String>('stream-rule-enabled-r2')),
              matching: find.byType(Text),
            ),
          ).data,
          '已停用',
        );
        expect(
          tester.widget<Text>(
            find.descendant(
              of: find.byKey(const ValueKey<String>('stream-rule-recent-r2')),
              matching: find.byType(Text),
            ),
          ).data,
          '暂无实播',
        );
        expect(
          find.byKey(const ValueKey<String>('stream-rule-rollback-r2')),
          findsNothing,
        );

        await _tapVisible(tester, find.byKey(const ValueKey<String>('stream-rule-auto-source')));
        expect(autoSource, isTrue);

        final r2Switch = tester.widget<Switch>(
          find.byKey(const ValueKey<String>('stream-rule-toggle-r2')),
        );
        expect(r2Switch.value, isFalse);
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('stream-rule-toggle-r2')),
        );
        expect(toggles, <(String, bool)>[('r2', true)]);

        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('stream-rule-move-down-r1')),
        );
        expect(moves, <(int, int)>[(0, 1)]);
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('stream-rule-move-up-r2')),
        );
        expect(moves, <(int, int)>[(0, 1), (1, 0)]);

        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('stream-rule-rollback-r1')),
        );
        expect(rollbacks, <String>['r1']);

        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('stream-rule-delete-r1')),
        );
        expect(find.textContaining('确定删除规则「规则一」吗'), findsOneWidget);
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('stream-rule-confirm-delete')),
        );
        expect(deletes, <String>['r1']);
      },
    );

    testWidgets(
      'rule card test button opens diagnostic dialog with five live steps',
      (tester) async {
        StreamRuleDiagnosticInput? received;
        await _pump(
          tester,
          StreamRuleView(
            model: _ruleModel(
              rules: const <StreamRuleEntryViewData>[
                StreamRuleEntryViewData(
                  ruleId: 'r1',
                  name: '规则一',
                  imported: true,
                  compatible: true,
                  enabled: true,
                ),
              ],
            ),
            onDiagnoseRule: (rule, input, onProgress) async {
              received = input;
              onProgress(
                StreamRuleDiagnosticStep(
                  index: 1,
                  title: '搜索',
                  detail: 'HTTP 200；抠出 3 条',
                ),
              );
              for (var i = 2; i <= 5; i++) {
                onProgress(
                  StreamRuleDiagnosticStep(
                    index: i,
                    title: '步骤$i',
                    detail: '结果$i',
                  ),
                );
              }
            },
          ),
          size: const Size(1100, 1200),
        );
        expect(
          find.byKey(const ValueKey<String>('stream-rule-test-r1')),
          findsOneWidget,
        );
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('stream-rule-test-r1')),
        );
        expect(
          find.byKey(const ValueKey<String>('stream-rule-diagnostic-dialog')),
          findsOneWidget,
        );
        expect(received?.title, '葬送的芙莉莲');
        expect(received?.season, 1);
        expect(received?.episode, 1);
        expect(find.textContaining('HTTP 200；抠出 3 条'), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('stream-rule-diagnostic-copy')),
          findsOneWidget,
        );
        expect(
          find.byKey(
            const ValueKey<String>('stream-rule-diagnostic-season-episode'),
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'rule diagnostic dialog accepts second season absolute episode input',
      (tester) async {
        StreamRuleDiagnosticInput? received;
        await _pump(
          tester,
          StreamRuleView(
            model: _ruleModel(
              rules: const <StreamRuleEntryViewData>[
                StreamRuleEntryViewData(
                  ruleId: 'r1',
                  name: '规则一',
                  imported: true,
                  compatible: true,
                  enabled: true,
                ),
              ],
            ),
            onDiagnoseRule: (rule, input, onProgress) async {
              received = input;
            },
          ),
          size: const Size(1100, 1200),
        );
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('stream-rule-test-r1')),
        );
        await tester.pump();
        await tester.enterText(
          find.byKey(const ValueKey<String>('stream-rule-diagnostic-title')),
          '葬送的芙莉莲',
        );
        await tester.enterText(
          find.byKey(const ValueKey<String>('stream-rule-diagnostic-season')),
          '2',
        );
        await tester.enterText(
          find.byKey(const ValueKey<String>('stream-rule-diagnostic-episode')),
          '29',
        );
        await tester.enterText(
          find.byKey(
            const ValueKey<String>('stream-rule-diagnostic-season-episode'),
          ),
          '1',
        );
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('stream-rule-diagnostic-run')),
        );
        await tester.pump();
        expect(received?.season, 2);
        expect(received?.episode, 29);
        expect(received?.seasonEpisode, 1);
      },
    );
  });
}
