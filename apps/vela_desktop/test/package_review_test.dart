import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/local_library/local_media_classifier.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/package_review_view.dart';

final _tokens = VelaVisualTokens.fromPreferences(
  const AppearancePreferences(reduceMotion: true),
);

Widget _host(Widget child) => MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: VelaAppearanceScope(
        tokens: _tokens,
        child: Scaffold(body: child),
      ),
    );

LocalClassifiedMedia _classify(String relative) =>
    LocalMediaClassifier.classify(
      filePath: 'media/${relative.replaceAll('\\', '/')}.mkv',
      rootPath: 'media',
    );

PackageReviewChapter _chapter(int number) => PackageReviewChapter(
      chapterKey: 'ep$number',
      title: '第 $number 话',
      episodeNumber: number,
    );

PackageReviewTarget _target(int number) => PackageReviewTarget(
      workId: 'work',
      chapterKey: 'ep$number',
      chapterTitle: '第 $number 话',
      episodeNumber: number,
    );

PackageReviewInput _input(
  List<PackageReviewFile> files, {
  List<PackageReviewChapter>? chapters,
  List<ManualBangumiSeriesBinding> manualBindings = const [],
  int revision = 3,
}) =>
    PackageReviewInput(
      packageId: 'pkg',
      workId: 'work',
      workTitle: '整包作品',
      revision: revision,
      files: files,
      chapters: chapters ??
          <PackageReviewChapter>[
            for (var i = 1; i <= 5; i++) _chapter(i),
          ],
      manualBindings: manualBindings,
    );

Future<void> _pump(WidgetTester tester, Widget child) async {
  await tester.binding.setSurfaceSize(const Size(900, 1200));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(_host(child));
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  group('immutable planner', () {
    test('missing numbers come from explicit numbers, never file index', () {
      final e1 = _classify('Show/Show - 01');
      final e2 = _classify('Show/Show - 02');
      final e4 = _classify('Show/Show - 04');
      final input = _input(
        [
          PackageReviewFile(classification: e1),
          PackageReviewFile(classification: e2),
          PackageReviewFile(classification: e4),
        ],
        chapters: [_chapter(1), _chapter(2), _chapter(3), _chapter(4)],
      );
      final output = PackageReviewPlanner.build(input);
      expect(output.missingEpisodeNumbers, [3]);
      expect(output.changeCount, 3);
      expect(output.items.every((item) => item.changed), isTrue);
      expect(
        output.items.map((item) => item.target?.chapterKey),
        ['ep1', 'ep2', 'ep4'],
      );

      final unnamed = [
        for (final title in ['Note Alpha', 'Note Beta', 'Note Gamma'])
          PackageReviewFile(
            classification: _classify('Show/${title.replaceAll(' ', '-')}'),
          ),
      ];
      final unnumbered = PackageReviewPlanner.build(
        _input(
          unnamed,
          chapters: [_chapter(1), _chapter(2), _chapter(3)],
        ),
      );
      expect(unnumbered.missingEpisodeNumbers, [1, 2, 3]);
      expect(unnumbered.ambiguousCount, 3);
      expect(unnumbered.items.every((item) => item.target == null), isTrue);
      expect(unnumbered.items.every((item) => item.decision == PackageReviewDecision.exclude), isTrue);
    });

    test('multi-episode range stays a single item and is never split', () {
      final range = _classify('Show/Show [01-03]');
      expect(range.isMultiEpisodeRange, isTrue);
      final input = _input(
        [PackageReviewFile(classification: range)],
        chapters: [_chapter(1), _chapter(2), _chapter(3)],
      );
      final output = PackageReviewPlanner.build(input);
      expect(output.items, hasLength(1));
      expect(output.rangeCount, 1);
      expect(output.items.single.isRange, isTrue);
      expect(output.items.single.category, PackageReviewItemCategory.range);
      expect(output.items.single.decision, PackageReviewDecision.exclude);
      expect(output.missingEpisodeNumbers, [1, 2, 3]);
      expect(
        output.items.where((item) => item.target != null),
        isEmpty,
      );

      final modified = PackageReviewPlanner.build(
        input,
        edits: {
          range.providerItemId: PackageReviewEdit(
            overrideTarget: _target(2),
          ),
        },
      );
      expect(modified.items, hasLength(1));
      expect(modified.items.single.isRange, isTrue);
      expect(modified.items.single.category, PackageReviewItemCategory.range);
      expect(modified.items.single.target?.chapterKey, 'ep2');
      expect(modified.items.single.decision, PackageReviewDecision.change);
    });

    test('shows specials, extras and ambiguous conflicts as separate categories', () {
      final special = _classify('Show/Show SP23β');
      final zero = _classify('Show/Show - 00');
      final fraction = _classify('Show/Show 08.5');
      final extra = _classify('Show/Show - 99');
      final conflict = _classify('Show/Season 2/Show S01E05');
      final unnumbered = _classify('Show/Show Note');
      expect(special.specialType, LocalSpecialType.numberedSpecial);
      expect(conflict.conflictReasons, isNotEmpty);

      final output = PackageReviewPlanner.build(
        _input(
          [
            PackageReviewFile(classification: special),
            PackageReviewFile(classification: zero),
            PackageReviewFile(classification: fraction),
            PackageReviewFile(classification: extra),
            PackageReviewFile(classification: conflict),
            PackageReviewFile(classification: unnumbered),
          ],
          chapters: [for (var i = 1; i <= 6; i++) _chapter(i)],
        ),
      );
      expect(output.specialCount, 3);
      expect(output.extraCount, 1);
      expect(output.ambiguousCount, 2);
      final byId = {for (final item in output.items) item.sourceId: item};
      expect(byId[special.providerItemId]!.category, PackageReviewItemCategory.special);
      expect(byId[extra.providerItemId]!.category, PackageReviewItemCategory.extra);
      expect(byId[conflict.providerItemId]!.category, PackageReviewItemCategory.ambiguous);
      expect(byId[conflict.providerItemId]!.reasonLabel, contains('季标冲突'));
      expect(byId[unnumbered.providerItemId]!.category, PackageReviewItemCategory.ambiguous);
      expect(output.changeCount, 0);
    });

    test('manual binding is locked and cannot be auto-overwritten or excluded', () {
      final media = _classify('Show/Show - 01');
      final binding = ManualBangumiSeriesBinding(
        seriesScopeKey: 'series:${media.seriesCanonicalId}',
        bangumiSubjectId: 88,
        bangumiChineseTitle: '手动番名',
        updatedAtUtcIso: '2026-01-01T00:00:00.000Z',
      );
      final input = _input(
        [
          PackageReviewFile(
            classification: media,
            existingTarget: _target(2),
          ),
        ],
        manualBindings: [binding],
      );
      final output = PackageReviewPlanner.build(
        input,
        edits: {
          media.providerItemId: PackageReviewEdit(
            excluded: true,
            overrideTarget: _target(3),
          ),
        },
      );
      final item = output.items.single;
      expect(item.manualProtected, isTrue);
      expect(item.decision, PackageReviewDecision.locked);
      expect(item.locked, isTrue);
      expect(item.excluded, isFalse);
      expect(item.target?.chapterKey, 'ep2');
      expect(item.changed, isFalse);
      expect(output.changeCount, 0);
      expect(output.preservedCount, 1);
      expect(output.preservedManualScopes, contains(binding.seriesScopeKey));
    });

    test('duplicate targets are ambiguous instead of guessed by list order', () {
      final first = _classify('Show/Show - 01');
      final second = _classify('Show/Show [01][1080p]');
      final input = _input(
        [
          PackageReviewFile(classification: first),
          PackageReviewFile(classification: second),
        ],
        chapters: [_chapter(1), _chapter(2)],
      );
      final output = PackageReviewPlanner.build(input);
      expect(output.items, hasLength(2));
      expect(output.ambiguousCount, 2);
      expect(output.changeCount, 0);
      expect(output.items.every((item) => item.decision == PackageReviewDecision.exclude), isTrue);
      expect(output.missingEpisodeNumbers, [1, 2]);
    });

    test('kept and changed counts distinguish existing matching bindings', () {
      final same = _classify('Show/Show - 01');
      final next = _classify('Show/Show - 02');
      final output = PackageReviewPlanner.build(
        _input([
          PackageReviewFile(classification: same, existingTarget: _target(1)),
          PackageReviewFile(classification: next),
        ]),
      );
      expect(output.keepCount, 1);
      expect(output.changeCount, 1);
      expect(output.preservedCount, 1);
      expect(output.items.first.decision, PackageReviewDecision.keep);
      expect(output.items.last.decision, PackageReviewDecision.change);
    });

    test('fromClassified wiring keeps immutable inputs and serializable targets', () {
      final media = _classify('Show/Show - 01');
      final binding = ManualBangumiSeriesBinding(
        seriesScopeKey: 'series:${media.seriesCanonicalId}',
        bangumiSubjectId: 9,
        bangumiChineseTitle: '手绑',
        updatedAtUtcIso: '2026-01-01T00:00:00.000Z',
      );
      final input = PackageReviewInput.fromClassified(
        packageId: 'pkg',
        workId: 'work',
        workTitle: '整包作品',
        revision: 2,
        classified: [media],
        chapters: [_chapter(1)],
        manualBindings: [binding],
        existingTargets: {media.providerItemId: _target(1)},
        manualBoundSourceIds: {media.providerItemId},
      );
      expect(input.files.single.sourceId, media.providerItemId);
      expect(input.files.single.existingTarget, _target(1));
      expect(input.files.single.isManualBound, isTrue);
      expect(
        () => input.files.add(PackageReviewFile(classification: media)),
        throwsUnsupportedError,
      );
      final output = PackageReviewPlanner.build(input);
      expect(output.items.single.manualProtected, isTrue);
      expect(output.items.single.decision, PackageReviewDecision.locked);
      final target = _target(1);
      expect(target.toJson()['workId'], 'work');
      expect(target.toJson()['chapterKey'], 'ep1');
      expect(target.toJson()['episodeNumber'], 1);
      expect(target.toJson()['partKey'], 'main');
    });
  });

  group('PackageReviewView', () {
    PackageReviewInput fixtureInput({
      List<ManualBangumiSeriesBinding> manualBindings = const [],
    }) {
      final ep1 = _classify('Show/Show - 01');
      final ep2 = _classify('Show/Show - 02');
      final ep4 = _classify('Show/Show - 04');
      final unnumbered = _classify('Show/Show Note');
      final extra = _classify('Show/Show - 99');
      final range = _classify('Show/Show [01-03]');
      final special = _classify('Show/Show SP23β');
      final conflict = _classify('Show/Season 2/Show S01E05');
      final manual = _classify('ManualShow/ManualShow - 05');
      final binding = ManualBangumiSeriesBinding(
        seriesScopeKey: 'series:${manual.seriesCanonicalId}',
        bangumiSubjectId: 5,
        bangumiChineseTitle: '手绑',
        updatedAtUtcIso: '2026-01-01T00:00:00.000Z',
      );
      return _input(
        [
          PackageReviewFile(classification: ep1),
          PackageReviewFile(classification: ep2, existingTarget: _target(2)),
          PackageReviewFile(classification: ep4),
          PackageReviewFile(classification: unnumbered),
          PackageReviewFile(classification: extra),
          PackageReviewFile(classification: range),
          PackageReviewFile(classification: special),
          PackageReviewFile(classification: conflict),
          PackageReviewFile(classification: manual, existingTarget: _target(5)),
        ],
        chapters: [for (var i = 1; i <= 5; i++) _chapter(i)],
        manualBindings: [...manualBindings, binding],
      );
    }

    testWidgets('renders category and change/keep counts with no side effects', (tester) async {
      final temp = Directory.systemTemp.createTempSync('vela_pkg_review_');
      addTearDown(() {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      });
      final diskFile = File(p.join(temp.path, 'Show - 01.mkv'))
        ..createSync(recursive: true)
        ..writeAsStringSync('unchanged-stub');
      final input = fixtureInput();
      var commits = 0;
      await _pump(
        tester,
        PackageReviewView(
          input: input,
          onCommit: (request) async {
            commits++;
            return const PackageReviewCommitResult(revision: 9);
          },
        ),
      );
      expect(find.byKey(const ValueKey('package-review-view')), findsOneWidget);
      expect(find.byKey(const ValueKey('package-review-count-missing')), findsOneWidget);
      expect(find.text('缺号 1'), findsOneWidget);
      expect(find.text('额外 1'), findsOneWidget);
      expect(find.text('歧义 2'), findsOneWidget);
      expect(find.text('范围 1'), findsOneWidget);
      expect(find.text('特典 1'), findsOneWidget);
      expect(find.text('将改变 2'), findsOneWidget);
      expect(find.text('保留 2'), findsOneWidget);
      expect(find.byKey(const ValueKey('package-review-missing-list')), findsOneWidget);
      expect(commits, 0);
      expect(diskFile.readAsStringSync(), 'unchanged-stub');
      expect(temp.listSync(), hasLength(1));
    });

    testWidgets('supports exclude, modify and lock with explicit second confirm', (tester) async {
      final input = fixtureInput();
      final ep1 = input.files[0].classification;
      final ep4 = input.files[2].classification;
      final unnumbered = input.files[3].classification;
      final commits = <PackageReviewCommitRequest>[];
      final reverts = <PackageReviewRevisionRequest>[];
      await _pump(
        tester,
        PackageReviewView(
          input: input,
          onCommit: (request) async {
            commits.add(request);
            return const PackageReviewCommitResult(revision: 7);
          },
          onRevertRevision: (request) async {
            reverts.add(request);
          },
        ),
      );

      await _tap(
        tester,
        find.byKey(ValueKey('package-review-exclude-${ep1.providerItemId}')),
      );
      await _tap(
        tester,
        find.byKey(ValueKey('package-review-lock-${ep4.providerItemId}')),
      );
      await _tap(
        tester,
        find.byKey(ValueKey('package-review-modify-${unnumbered.providerItemId}')),
      );
      expect(find.byKey(const ValueKey('package-review-modify-field')), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('package-review-modify-field')),
        'ep3',
      );
      await _tap(tester, find.byKey(const ValueKey('package-review-modify-confirm')));

      await _tap(tester, find.byKey(const ValueKey('package-review-apply')));
      expect(find.text('确认整包映射变更'), findsOneWidget);
      expect(commits, isEmpty);
      await _tap(tester, find.byKey(const ValueKey('package-review-confirm-cancel')));
      expect(commits, isEmpty);

      await _tap(tester, find.byKey(const ValueKey('package-review-apply')));
      await _tap(tester, find.byKey(const ValueKey('package-review-confirm-apply')));
      expect(commits, hasLength(1));
      final request = commits.single;
      expect(request.expectedRevision, 3);
      expect(request.packageId, 'pkg');
      expect(request.workId, 'work');
      final byId = {for (final item in request.output.items) item.sourceId: item};
      expect(byId[ep1.providerItemId]!.excluded, isTrue);
      expect(byId[ep1.providerItemId]!.decision, PackageReviewDecision.exclude);
      expect(byId[ep4.providerItemId]!.locked, isTrue);
      expect(byId[ep4.providerItemId]!.decision, PackageReviewDecision.locked);
      expect(byId[unnumbered.providerItemId]!.target?.chapterKey, 'ep3');
      expect(byId[unnumbered.providerItemId]!.decision, PackageReviewDecision.change);
      expect(find.byKey(const ValueKey('package-review-success')), findsOneWidget);

      await _tap(tester, find.byKey(const ValueKey('package-review-revert')));
      expect(reverts, hasLength(1));
      expect(reverts.single.revision, 7);
      expect(reverts.single.packageId, 'pkg');
      expect(reverts.single.workId, 'work');
      expect(commits, hasLength(1));
    });

    testWidgets('failed commit keeps edits and state unchanged and shows error', (tester) async {
      final input = fixtureInput();
      final ep1 = input.files[0].classification;
      var calls = 0;
      await _pump(
        tester,
        PackageReviewView(
          input: input,
          onCommit: (request) async {
            calls++;
            throw StateError('boom');
          },
        ),
      );
      final excludeFinder = find.byKey(
        ValueKey('package-review-exclude-${ep1.providerItemId}'),
      );
      await _tap(tester, excludeFinder);
      expect(tester.widget<Switch>(excludeFinder).value, isTrue);

      await _tap(tester, find.byKey(const ValueKey('package-review-apply')));
      await _tap(tester, find.byKey(const ValueKey('package-review-confirm-apply')));
      expect(calls, 1);
      expect(find.byKey(const ValueKey('package-review-error')), findsOneWidget);
      expect(find.textContaining('提交失败，已保留原状'), findsOneWidget);
      expect(find.byKey(const ValueKey('package-review-success')), findsNothing);
      expect(find.byKey(const ValueKey('package-review-revert')), findsNothing);
      expect(tester.widget<Switch>(excludeFinder).value, isTrue);
      expect(find.byKey(const ValueKey('package-review-apply')), findsOneWidget);
    });

    testWidgets('manual bound item is visibly locked and its controls are disabled', (tester) async {
      final input = fixtureInput();
      final manual = input.files.last.classification;
      await _pump(
        tester,
        PackageReviewView(
          input: input,
          onCommit: (request) async =>
              const PackageReviewCommitResult(revision: 1),
        ),
      );
      expect(find.textContaining('手动绑定已锁定'), findsWidgets);
      final lock = tester.widget<Switch>(
        find.byKey(ValueKey('package-review-lock-${manual.providerItemId}')),
      );
      final exclude = tester.widget<Switch>(
        find.byKey(ValueKey('package-review-exclude-${manual.providerItemId}')),
      );
      expect(lock.value, isTrue);
      expect(lock.onChanged, isNull);
      expect(exclude.onChanged, isNull);
      final modify = tester.widget<OutlinedButton>(
        find.byKey(ValueKey('package-review-modify-${manual.providerItemId}')),
      );
      expect(modify.onPressed, isNull);
    });
  });
}
