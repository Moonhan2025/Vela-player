import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/workspace_library_coordinator.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_library/local_library.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/package_review_binding.dart';
import 'package:vela_desktop/src/ui/workspace/package_review_view.dart';

final _tokens = VelaVisualTokens.fromPreferences(
  AppearancePreferences(reduceMotion: true),
);

final class _Fixture {
  _Fixture(this.root, this.mediaRoot, this.dataDir, this.useWorkspace);

  final Directory root;
  final Directory mediaRoot;
  final VelaDataDir dataDir;
  final bool useWorkspace;
  late SqliteLibraryRepository repo;
  late LocalLibraryScanner scanner;
  late WorkspaceLibraryCoordinator coordinator;
  late PackageReviewBinding binding;
  late MediaSourceEndpoint endpoint;

  static Future<_Fixture> create({bool useWorkspace = false}) async {
    final root = await Directory.systemTemp.createTemp('vela_pkg_binding_');
    final mediaRoot = Directory(p.join(root.path, 'media'))..createSync(recursive: true);
    final dataDir = VelaDataDir.resolve({'LOCALAPPDATA': p.join(root.path, 'data')});
    final fixture = _Fixture(root, mediaRoot, dataDir, useWorkspace);
    fixture.repo = await SqliteLibraryRepository.open(dataDir);
    fixture.endpoint = MediaSourceEndpoint(
      endpointId: 'local-disk',
      kind: MediaSourceKind.localFile,
      displayName: '本地',
      baseUri: Uri.directory(mediaRoot.path),
      protocol: MediaSourceProtocol.localDirectory,
    );
    fixture.scanner = LocalLibraryScanner(repository: fixture.repo);
    fixture.coordinator = WorkspaceLibraryCoordinator(
      catalogRepository: fixture.repo,
      dataDir: dataDir,
      nowUtc: () => DateTime.utc(2026, 12, 17, 12),
    );
    fixture.binding = useWorkspace
        ? PackageReviewBinding.workspace(fixture.coordinator)
        : PackageReviewBinding.repository(fixture.repo);
    addTearDown(() async {
      await fixture.scanner.dispose();
      await fixture.coordinator.dispose();
      await fixture.repo.close();
      if (await root.exists()) await root.delete(recursive: true);
    });
    return fixture;
  }

  void write(String relative) {
    final file = File(p.join(mediaRoot.path, relative));
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(<int>[]);
  }

  Future<void> scan() async {
    final result = await scanner.scanEndpoint(endpoint);
    expect(result.completed, isTrue, reason: 'scan must complete');
  }

  Future<void> restart() async {
    await scanner.dispose();
    await coordinator.dispose();
    await repo.close();
    repo = await SqliteLibraryRepository.open(dataDir);
    scanner = LocalLibraryScanner(repository: repo);
    coordinator = WorkspaceLibraryCoordinator(
      catalogRepository: repo,
      dataDir: dataDir,
      nowUtc: () => DateTime.utc(2026, 12, 17, 12),
    );
    binding = useWorkspace
        ? PackageReviewBinding.workspace(coordinator)
        : PackageReviewBinding.repository(repo);
  }

  Future<List<SourceItemRef>> sourceItems() =>
      repo.readCatalogSnapshot((view) => view.sourceItems());
}

PackageReviewPackageSelection _selection(
  _Fixture fixture,
  String folder, {
  required String workId,
  required String workTitle,
  required List<PackageReviewChapter> chapters,
  String? packageId,
  Set<String> seriesCanonicalIds = const <String>{},
}) =>
    PackageReviewPackageSelection.fromWorkspace(
      packageId: packageId,
      workId: workId,
      workTitle: workTitle,
      endpointId: fixture.endpoint.endpointId,
      packageDirectory: p.join(fixture.mediaRoot.path, folder),
      chapters: chapters,
      seriesCanonicalIds: seriesCanonicalIds,
    );

List<PackageReviewChapter> packageReviewChapters(int count) =>
    <PackageReviewChapter>[
      for (var i = 1; i <= count; i++)
        PackageReviewChapter(
          chapterKey: 'ep$i',
          title: '第 $i 话',
          episodeNumber: i,
        ),
    ];

final class _MonogatariFixture {
  _MonogatariFixture({
    required this.paths,
    required this.chapters,
    required this.arcSorts,
    required this.recapSorts,
  });

  final List<String> paths;
  final List<PackageReviewChapter> chapters;
  final Map<String, List<int>> arcSorts;
  final List<int> recapSorts;
}

_MonogatariFixture _monogatariFixture({
  bool includeRecapFiles = false,
  Set<String> missingSecond = const <String>{},
  Set<String> onlyArcs = const <String>{},
}) {
  const arcSizes = <String, int>{
    '猫物语(白)': 4,
    '倾物语': 4,
    '囮物语': 4,
    '鬼物语': 3,
    '恋物语': 4,
    '花物语': 4,
  };
  final chapters = <PackageReviewChapter>[];
  final paths = <String>[];
  final arcSorts = <String, List<int>>{};
  final recapSorts = <int>[];
  var sort = 0;
  for (final entry in arcSizes.entries) {
    if (onlyArcs.isNotEmpty && !onlyArcs.contains(entry.key)) continue;
    final sorts = <int>[];
    for (var i = 1; i <= entry.value; i++) {
      final include = !(i == 2 && missingSecond.contains(entry.key));
      if (include) {
        paths.add(
          'Monogatari/${entry.key}/[Group] Show - ${i.toString().padLeft(2, '0')}.mkv',
        );
      }
      sort++;
      chapters.add(
        PackageReviewChapter(
          chapterKey: 'ep$sort',
          title: '${entry.key} 第$i话',
          episodeNumber: sort,
        ),
      );
      sorts.add(sort);
      if (const {'猫物语(白)', '倾物语', '花物语'}.contains(entry.key) && i == 2) {
        sort++;
        chapters.add(
          PackageReviewChapter(
            chapterKey: 'ep$sort',
            title: '${entry.key} 总集篇',
            episodeNumber: sort,
            kind: PackageReviewChapterKind.recap,
          ),
        );
        recapSorts.add(sort);
        if (includeRecapFiles) {
          paths.add('Monogatari/${entry.key}/[Group] ${entry.key} 总集篇.mkv');
        }
      }
    }
    arcSorts[entry.key] = sorts;
  }
  return _MonogatariFixture(
    paths: paths,
    chapters: chapters,
    arcSorts: arcSorts,
    recapSorts: recapSorts,
  );
}

Map<String, PackageReviewOutputItem> _byPath(PackageReviewOutput output) => {
      for (final item in output.items)
        item.classification.locator.replaceAll('\\', '/'): item,
    };

void main() {
  group('Monogatari package binding', () {
    test('26 files with recaps persist 23 mappings, keep unknown recaps and survive restart/rescan/revert', () async {
      final fixture = await _Fixture.create();
      final data = _monogatariFixture(includeRecapFiles: true);
      expect(data.paths, hasLength(26));
      for (final path in data.paths) {
        fixture.write(path);
      }
      await fixture.scan();
      final selection = _selection(
        fixture,
        'Monogatari',
        workId: 'work-monogatari',
        workTitle: '物语系列',
        chapters: data.chapters,
        packageId: 'pkg-monogatari',
      );
      final preview = await fixture.binding.loadPreview(selection);
      expect(preview.sourceItems, hasLength(26));
      expect(preview.output.changeCount, 23);
      expect(preview.output.specialCount, 3);
      expect(preview.output.ambiguousCount, 0);
      expect(preview.output.missingEpisodeNumbers, isEmpty);
      final byPath = _byPath(preview.output);
      for (final entry in data.arcSorts.entries) {
        for (var i = 0; i < entry.value.length; i++) {
          final item = byPath['${fixture.mediaRoot.path.replaceAll('\\', '/')}/Monogatari/${entry.key}/[Group] Show - ${(i + 1).toString().padLeft(2, '0')}.mkv']!;
          expect(item.decision, PackageReviewDecision.change);
          expect(item.target?.episodeNumber, entry.value[i]);
          expect(item.target?.chapterKey, 'ep${entry.value[i]}');
        }
      }
      final recapItems = preview.output.items.where((item) => item.category == PackageReviewItemCategory.special);
      expect(recapItems, hasLength(3));
      expect(recapItems.every((item) => item.decision == PackageReviewDecision.exclude), isTrue);

      final committed = await fixture.binding.commitForSelection(
        selection,
        PackageReviewCommitRequest(
          packageId: selection.packageId,
          workId: selection.workId,
          expectedRevision: preview.input.revision,
          output: preview.output,
        ),
      );
      expect(committed.revision, 1);
      final state = await fixture.repo.readStreamPackageAssignment(selection.packageId, selection.workId);
      expect(state, isNotNull);
      expect(state!.revision, 1);
      expect(state.activeBindings, hasLength(23));
      final stored = {for (final item in state.items) item.sourceKey: item};
      expect(stored.values.where((item) => item.action == StreamPackageAssignmentAction.assign), hasLength(23));
      expect(stored.values.where((item) => item.action == StreamPackageAssignmentAction.unknown), hasLength(3));
      expect(stored.values.where((item) => item.action == StreamPackageAssignmentAction.exclude), isEmpty);
      expect(state.activeBindings.every((binding) => !binding.hasSegment), isTrue);

      await fixture.restart();
      final restarted = await fixture.binding.loadPreview(selection);
      expect(restarted.assignmentState?.revision, 1);
      expect(restarted.output.changeCount, 0);
      expect(restarted.output.keepCount, 23);
      expect(restarted.output.missingEpisodeNumbers, isEmpty);

      await fixture.scan();
      final rescanned = await fixture.binding.loadPreview(selection);
      expect(rescanned.assignmentState?.revision, 1);
      expect(rescanned.output.keepCount, 23);
      expect(rescanned.output.changeCount, 0);

      final revert = await fixture.binding.revertRevision(
        PackageReviewRevisionRequest(
          packageId: selection.packageId,
          workId: selection.workId,
          revision: 1,
          baseRevision: 0,
        ),
      );
      expect(revert.succeeded, isTrue);
      expect(revert.revision, 0);
      expect(
        await fixture.repo.readStreamPackageAssignment(selection.packageId, selection.workId),
        isNull,
      );
      await fixture.scan();
      final afterUndo = await fixture.binding.loadPreview(selection);
      expect(afterUndo.input.revision, 0);
      expect(afterUndo.output.changeCount, 23);
    });

    test('recaps are filtered from 26 chapters to 23 sparse official sorts', () async {
      final fixture = await _Fixture.create();
      final data = _monogatariFixture();
      expect(data.paths, hasLength(23));
      for (final path in data.paths) {
        fixture.write(path);
      }
      await fixture.scan();
      final selection = _selection(
        fixture,
        'Monogatari',
        workId: 'work-monogatari-23',
        workTitle: '物语系列',
        chapters: data.chapters,
      );
      final preview = await fixture.binding.loadPreview(selection);
      expect(preview.output.changeCount, 23);
      expect(preview.output.ambiguousCount, 0);
      expect(preview.output.missingEpisodeNumbers, isEmpty);
      final targets = preview.output.items.map((item) => item.target?.episodeNumber).toSet();
      expect(targets, hasLength(23));
      expect(targets.intersection(data.recapSorts.toSet()), isEmpty);
      final committed = await fixture.binding.commitForSelection(
        selection,
        PackageReviewCommitRequest(
          packageId: selection.packageId,
          workId: selection.workId,
          expectedRevision: preview.input.revision,
          output: preview.output,
        ),
      );
      expect(committed.revision, 1);
      final active = await fixture.repo.readStreamPackageAssignment(selection.packageId, selection.workId);
      expect(active!.activeBindings, hasLength(23));
      final chapterKeys = active.activeBindings.map((binding) => binding.chapterKey).toSet();
      expect(chapterKeys, hasLength(23));
      expect(chapterKeys, isNot(contains('ep${data.recapSorts[0]}')));
    });

    test('missing three files keep original arc numbers and report three missing sorts', () async {
      final fixture = await _Fixture.create();
      final data = _monogatariFixture(
        missingSecond: const {'猫物语(白)', '倾物语', '花物语'},
      );
      expect(data.paths, hasLength(20));
      for (final path in data.paths) {
        fixture.write(path);
      }
      await fixture.scan();
      final selection = _selection(
        fixture,
        'Monogatari',
        workId: 'work-monogatari-missing',
        workTitle: '物语系列',
        chapters: data.chapters,
      );
      final preview = await fixture.binding.loadPreview(selection);
      expect(preview.output.changeCount, 20);
      expect(preview.output.missingEpisodeNumbers, hasLength(3));
      expect(preview.output.ambiguousCount, 0);
      final byPath = _byPath(preview.output);
      for (final arc in const ['猫物语(白)', '倾物语', '花物语']) {
        final sorts = data.arcSorts[arc]!;
        final third = byPath['${fixture.mediaRoot.path.replaceAll('\\', '/')}/Monogatari/$arc/[Group] Show - 03.mkv']!;
        final fourth = byPath['${fixture.mediaRoot.path.replaceAll('\\', '/')}/Monogatari/$arc/[Group] Show - 04.mkv']!;
        expect(third.target?.episodeNumber, sorts[2]);
        expect(fourth.target?.episodeNumber, sorts[3]);
      }
      final committed = await fixture.binding.commitForSelection(
        selection,
        PackageReviewCommitRequest(
          packageId: selection.packageId,
          workId: selection.workId,
          expectedRevision: preview.input.revision,
          output: preview.output,
        ),
      );
      expect(committed.revision, 1);
      final state = await fixture.repo.readStreamPackageAssignment(selection.packageId, selection.workId);
      expect(state!.activeBindings, hasLength(20));
    });

    test('arc folders keep independent numbering without collapsing cards', () async {
      final fixture = await _Fixture.create();
      final data = _monogatariFixture(onlyArcs: const {'猫物语(白)', '倾物语'});
      for (final path in data.paths) {
        fixture.write(path);
      }
      await fixture.scan();
      final selection = _selection(
        fixture,
        'Monogatari',
        workId: 'work-monogatari-arcs',
        workTitle: '物语系列',
        chapters: data.chapters,
      );
      final preview = await fixture.binding.loadPreview(selection);
      expect(preview.output.changeCount, 8);
      expect(preview.output.ambiguousCount, 0);
      final byPath = _byPath(preview.output);
      final firstArc = byPath['${fixture.mediaRoot.path.replaceAll('\\', '/')}/Monogatari/猫物语(白)/[Group] Show - 01.mkv']!;
      final secondArc = byPath['${fixture.mediaRoot.path.replaceAll('\\', '/')}/Monogatari/倾物语/[Group] Show - 01.mkv']!;
      expect(firstArc.target?.episodeNumber, data.arcSorts['猫物语(白)']!.first);
      expect(secondArc.target?.episodeNumber, data.arcSorts['倾物语']!.first);
      expect(firstArc.target?.episodeNumber, isNot(secondArc.target?.episodeNumber));
    });
  });

  group('edge classification packages', () {
    test('same-directory movies stay separate and are never index-filled', () async {
      final fixture = await _Fixture.create();
      fixture.write('Movies/Movie Alpha (2024).mkv');
      fixture.write('Movies/Movie Beta (2024).mkv');
      await fixture.scan();
      final sources = await fixture.sourceItems();
      final movieSources = sources.where((s) => s.locator?.contains('Movies') == true).toList();
      expect(movieSources, hasLength(2));
      expect(movieSources.map((s) => s.seriesCanonicalId).toSet(), hasLength(2));
      final selection = _selection(
        fixture,
        'Movies',
        workId: 'work-movies',
        workTitle: '电影合集',
        chapters: packageReviewChapters(2),
      );
      final preview = await fixture.binding.loadPreview(selection);
      expect(preview.input.files, hasLength(2));
      expect(preview.output.ambiguousCount, 2);
      expect(preview.output.changeCount, 0);
      expect(preview.output.missingEpisodeNumbers, [1, 2]);
      expect(preview.output.items.every((item) => item.target == null), isTrue);
      final plan = fixture.binding.buildAssignmentPlan(
        PackageReviewCommitRequest(
          packageId: selection.packageId,
          workId: selection.workId,
          expectedRevision: preview.input.revision,
          output: preview.output,
        ),
        endpointId: selection.endpointId,
      );
      expect(plan.items.every((item) => item.action == StreamPackageAssignmentAction.unknown), isTrue);
      expect(plan.items.any((item) => item.action == StreamPackageAssignmentAction.assign), isFalse);

      final oneMovie = _selection(
        fixture,
        'Movies',
        workId: 'work-movie-alpha',
        workTitle: 'Movie Alpha',
        chapters: packageReviewChapters(1),
        seriesCanonicalIds: {movieSources.first.seriesCanonicalId!},
      );
      final selected = await fixture.binding.loadPreview(oneMovie);
      expect(selected.input.files, hasLength(1));
      expect(selected.output.ambiguousCount, 1);
      expect(selected.output.changeCount, 0);
    });

    test('range stays one item, maps to unknown unless explicitly assigned once', () async {
      final fixture = await _Fixture.create();
      fixture.write('RangeShow/[Group] Range [01-03].mkv');
      await fixture.scan();
      final selection = _selection(
        fixture,
        'RangeShow',
        workId: 'work-range',
        workTitle: '范围作品',
        chapters: packageReviewChapters(3),
      );
      final preview = await fixture.binding.loadPreview(selection);
      expect(preview.input.files, hasLength(1));
      expect(preview.input.files.single.classification.isMultiEpisodeRange, isTrue);
      expect(preview.output.rangeCount, 1);
      expect(preview.output.items, hasLength(1));
      expect(preview.output.items.single.target, isNull);
      expect(preview.output.missingEpisodeNumbers, [1, 2, 3]);
      final firstCommit = await fixture.binding.commitForSelection(
        selection,
        PackageReviewCommitRequest(
          packageId: selection.packageId,
          workId: selection.workId,
          expectedRevision: preview.input.revision,
          output: preview.output,
        ),
      );
      expect(firstCommit.revision, 1);
      final firstState = await fixture.repo.readStreamPackageAssignment(selection.packageId, selection.workId);
      expect(firstState!.activeBindings, isEmpty);
      expect(firstState.items.single.action, StreamPackageAssignmentAction.unknown);

      final secondPreview = await fixture.binding.loadPreview(selection);
      final sourceId = secondPreview.input.files.single.sourceId;
      final edited = PackageReviewPlanner.build(
        secondPreview.input,
        edits: {
          sourceId: PackageReviewEdit(
            overrideTarget: PackageReviewTarget(
              workId: selection.workId,
              chapterKey: 'ep2',
              chapterTitle: '第 2 话',
              episodeNumber: 2,
            ),
          ),
        },
      );
      expect(edited.items, hasLength(1));
      expect(edited.items.single.target?.chapterKey, 'ep2');
      final secondCommit = await fixture.binding.commitForSelection(
        selection,
        PackageReviewCommitRequest(
          packageId: selection.packageId,
          workId: selection.workId,
          expectedRevision: secondPreview.input.revision,
          output: edited,
        ),
      );
      expect(secondCommit.revision, 2);
      final secondState = await fixture.repo.readStreamPackageAssignment(selection.packageId, selection.workId);
      expect(secondState!.activeBindings, hasLength(1));
      final binding = secondState.activeBindings.single;
      expect(binding.chapterKey, 'ep2');
      expect(binding.hasSegment, isFalse);
      expect(await fixture.repo.readStreamBindingsForChapter(selection.workId, 'ep1'), isEmpty);
      expect(await fixture.repo.readStreamBindingsForChapter(selection.workId, 'ep3'), isEmpty);
    });

    test('same-episode segments keep distinct part keys and separate progress', () async {
      final fixture = await _Fixture.create();
      fixture.write('SegmentShow/[Group] Show [01] Part 1.mkv');
      fixture.write('SegmentShow/[Group] Show [01] Part 2.mkv');
      await fixture.scan();
      final selection = _selection(
        fixture,
        'SegmentShow',
        workId: 'work-segment',
        workTitle: '分段作品',
        chapters: packageReviewChapters(1),
      );
      final preview = await fixture.binding.loadPreview(selection);
      expect(preview.input.files, hasLength(2));
      expect(
        preview.input.files.map((f) => f.classification.segmentIndex).toSet(),
        {1, 2},
      );
      expect(preview.output.items, hasLength(2));
      expect(preview.output.ambiguousCount, 0);
      expect(preview.output.missingEpisodeNumbers, isEmpty);
      expect(preview.output.preservedCount, 2);
      final targets = preview.output.items.map((item) => item.target).toList();
      expect(targets.map((t) => t?.chapterKey).toSet(), {'ep1'});
      expect(targets.map((t) => t?.partKey).toSet(), {'part1', 'part2'});
      final committed = await fixture.binding.commitForSelection(
        selection,
        PackageReviewCommitRequest(
          packageId: selection.packageId,
          workId: selection.workId,
          expectedRevision: preview.input.revision,
          output: preview.output,
        ),
      );
      expect(committed.revision, 1);
      final state = await fixture.repo.readStreamPackageAssignment(selection.packageId, selection.workId);
      expect(state!.activeBindings, hasLength(2));
      expect(
        state.activeBindings.map((binding) => binding.partKey).toSet(),
        {'part1', 'part2'},
      );
      expect(state.activeBindings.every((binding) => binding.chapterKey == 'ep1'), isTrue);
      expect(state.activeBindings.every((binding) => !binding.hasSegment), isTrue);

      final sources = (await fixture.sourceItems()).where((s) => s.locator?.contains('SegmentShow') == true).toList();
      SourceItemRef sourceFor(String part) => sources.firstWhere((s) => s.locator!.contains(part));
      final source1 = sourceFor('Part 1');
      final source2 = sourceFor('Part 2');
      final identity1 = StreamIdentity(
        episode: LogicalEpisodeKey(selection.workId, 'ep1'),
        sourceKey: source1.key,
        assetRevision: 'asset',
        bindingRevision: '1',
        part: 'part1',
      );
      final identity2 = StreamIdentity(
        episode: LogicalEpisodeKey(selection.workId, 'ep1'),
        sourceKey: source2.key,
        assetRevision: 'asset',
        bindingRevision: '1',
        part: 'part2',
      );
      final now = DateTime.utc(2026, 12, 17, 12);
      expect(
        await fixture.repo.writeStreamProgress(
          identity: identity1,
          positionMs: 1000,
          durationMs: 2000,
          watchedMs: 1000,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: now,
        ),
        isTrue,
      );
      expect(
        await fixture.repo.writeStreamProgress(
          identity: identity2,
          positionMs: 2000,
          durationMs: 2000,
          watchedMs: 2000,
          completed: true,
          revision: 1,
          expectedRevision: 0,
          updatedAt: now,
        ),
        isTrue,
      );
      expect((await fixture.repo.readStreamProgress(identity1))!.positionMs, 1000);
      expect((await fixture.repo.readStreamProgress(identity2))!.positionMs, 2000);
      await fixture.scan();
      expect((await fixture.repo.readStreamProgress(identity1))!.positionMs, 1000);
      expect((await fixture.repo.readStreamProgress(identity2))!.positionMs, 2000);
    });

    test('binding revision changes and revert never migrate progress between revisions', () async {
      final fixture = await _Fixture.create();
      fixture.write('Show/[Group] Show - 01.mkv');
      fixture.write('Show/[Group] Show - 02.mkv');
      await fixture.scan();
      final selection = _selection(
        fixture,
        'Show',
        workId: 'work-progress',
        workTitle: '进度作品',
        chapters: packageReviewChapters(3),
      );
      final preview = await fixture.binding.loadPreview(selection);
      expect(preview.output.changeCount, 2);
      await fixture.binding.commitForSelection(
        selection,
        PackageReviewCommitRequest(
          packageId: selection.packageId,
          workId: selection.workId,
          expectedRevision: 0,
          output: preview.output,
        ),
      );
      final sources = (await fixture.sourceItems()).where((s) => s.locator?.contains('/Show/') == true).toList();
      final sourceA = sources.firstWhere((s) => s.locator!.contains('Show - 01.mkv'));
      final oldIdentity = StreamIdentity(
        episode: LogicalEpisodeKey(selection.workId, 'ep1'),
        sourceKey: sourceA.key,
        assetRevision: 'asset',
        bindingRevision: '1',
        part: 'main',
      );
      expect(
        await fixture.repo.writeStreamProgress(
          identity: oldIdentity,
          positionMs: 5000,
          durationMs: 1000,
          watchedMs: 5000,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: DateTime.utc(2026, 12, 17, 12),
        ),
        isTrue,
      );
      final secondPreview = await fixture.binding.loadPreview(selection);
      final sourceAInput = secondPreview.input.files.firstWhere(
        (file) => file.classification.locator.endsWith('/Show/[Group] Show - 01.mkv'),
      );
      final edited = PackageReviewPlanner.build(
        secondPreview.input,
        edits: {
          sourceAInput.sourceId: PackageReviewEdit(
            overrideTarget: PackageReviewTarget(
              workId: selection.workId,
              chapterKey: 'ep3',
              chapterTitle: '第 3 话',
              episodeNumber: 3,
            ),
          ),
        },
      );
      final reassigned = await fixture.binding.commitForSelection(
        selection,
        PackageReviewCommitRequest(
          packageId: selection.packageId,
          workId: selection.workId,
          expectedRevision: secondPreview.input.revision,
          output: edited,
        ),
      );
      expect(reassigned.revision, 2);
      final newIdentity = StreamIdentity(
        episode: LogicalEpisodeKey(selection.workId, 'ep3'),
        sourceKey: sourceA.key,
        assetRevision: 'asset',
        bindingRevision: '2',
        part: 'main',
      );
      final sameChapterNewRevision = StreamIdentity(
        episode: LogicalEpisodeKey(selection.workId, 'ep1'),
        sourceKey: sourceA.key,
        assetRevision: 'asset',
        bindingRevision: '2',
        part: 'main',
      );
      expect(await fixture.repo.readStreamProgress(newIdentity), isNull);
      expect(await fixture.repo.readStreamProgress(sameChapterNewRevision), isNull);
      expect((await fixture.repo.readStreamProgress(oldIdentity))!.positionMs, 5000);
      expect(
        StreamAdmissionPolicy().mayInherit(target: newIdentity, reference: oldIdentity),
        isFalse,
      );
      final reverted = await fixture.binding.revertRevision(
        PackageReviewRevisionRequest(
          packageId: selection.packageId,
          workId: selection.workId,
          revision: 2,
          baseRevision: 1,
        ),
      );
      expect(reverted.succeeded, isTrue);
      expect(reverted.revision, 1);
      expect((await fixture.repo.readStreamProgress(oldIdentity))!.positionMs, 5000);
      final restored = await fixture.repo.readStreamPackageAssignment(selection.packageId, selection.workId);
      expect(
        restored!.activeBindings.any((b) => b.chapterKey == 'ep1' && b.bindingRevision == 1),
        isTrue,
      );
    });

    test('13 season-label conflicts stay unknown instead of error or manual', () async {
      final fixture = await _Fixture.create();
      const files = <String>[
        '作品/第一季/Show S02E01.mkv',
        '作品/Season 2/Show S01E05.mkv',
        '作品/S3/Show 2nd Season 01.mkv',
        '作品/第二季/Show 第一季 01.mkv',
        '作品/S2/Show S1 - 03.mkv',
        '作品/-R1/Show Season 2 - 01.mkv',
        '作品/Season 2/Show Season 3 - 04.mkv',
        '作品/第三季/Show 4th Season 05.mkv',
        '作品/Season 2/Part 1/Show S3E06.mkv',
        '作品/S2/Show 第三季 07.mkv',
        '作品/Cour 2/Show S1E08.mkv',
        '作品/第三季/Show II - 09.mkv',
        '作品/第一季/Show 2x10.mkv',
      ];
      for (final file in files) {
        fixture.write('Conflicts/$file');
      }
      await fixture.scan();
      final selection = _selection(
        fixture,
        'Conflicts',
        workId: 'work-conflicts',
        workTitle: '冲突作品',
        chapters: packageReviewChapters(10),
      );
      final preview = await fixture.binding.loadPreview(selection);
      expect(preview.input.files, hasLength(13));
      expect(preview.output.ambiguousCount, 13);
      expect(preview.output.changeCount, 0);
      expect(preview.output.lockedCount, 0);
      expect(preview.output.missingEpisodeNumbers, [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]);
      final committed = await fixture.binding.commitForSelection(
        selection,
        PackageReviewCommitRequest(
          packageId: selection.packageId,
          workId: selection.workId,
          expectedRevision: preview.input.revision,
          output: preview.output,
        ),
      );
      expect(committed.revision, 1);
      final state = await fixture.repo.readStreamPackageAssignment(selection.packageId, selection.workId);
      expect(state!.activeBindings, isEmpty);
      expect(state.items, hasLength(13));
      expect(
        state.items.every((item) => item.action == StreamPackageAssignmentAction.unknown),
        isTrue,
      );
      expect(state.items.any((item) => item.locked), isFalse);
      expect(
        state.items.every((item) => item.reasonCode == 'ambiguous_conflict'),
        isTrue,
      );
    });

    test('manual binding stays locked through commit, restart and rescan', () async {
      final fixture = await _Fixture.create();
      fixture.write('Package/ManualProtected/[Group] Show - 01.mkv');
      fixture.write('Package/OpenShow/[Group] Show - 02.mkv');
      await fixture.scan();
      final selection = _selection(
        fixture,
        'Package',
        workId: 'work-manual',
        workTitle: '手绑作品',
        chapters: packageReviewChapters(2),
      );
      final initial = await fixture.binding.loadPreview(selection);
      expect(initial.output.changeCount, 2);
      await fixture.binding.commitForSelection(
        selection,
        PackageReviewCommitRequest(
          packageId: selection.packageId,
          workId: selection.workId,
          expectedRevision: 0,
          output: initial.output,
        ),
      );
      final sources = (await fixture.sourceItems()).where((s) => s.locator?.contains('Package/') == true).toList();
      final protectedSource = sources.firstWhere((s) => s.locator!.contains('ManualProtected'));
      final scope = 'series:${protectedSource.seriesCanonicalId}';
      await fixture.repo.catalogTransaction((tx) async {
        await tx.setManualBangumiBinding(
          scope,
          ManualBangumiSeriesBinding(
            seriesScopeKey: scope,
            bangumiSubjectId: 77,
            bangumiChineseTitle: '手动',
            updatedAtUtcIso: '2026-12-17T12:00:00.000Z',
          ),
        );
      });
      final lockedPreview = await fixture.binding.loadPreview(selection);
      final protectedItem = lockedPreview.output.items.firstWhere(
        (item) => item.classification.locator.contains('ManualProtected'),
      );
      final openItem = lockedPreview.output.items.firstWhere(
        (item) => item.classification.locator.contains('OpenShow'),
      );
      expect(protectedItem.manualProtected, isTrue);
      expect(protectedItem.decision, PackageReviewDecision.locked);
      expect(protectedItem.target?.chapterKey, 'ep1');
      expect(openItem.decision, PackageReviewDecision.keep);
      final edited = PackageReviewPlanner.build(
        lockedPreview.input,
        edits: {
          protectedItem.sourceId: PackageReviewEdit(
            excluded: true,
            overrideTarget: PackageReviewTarget(
              workId: selection.workId,
              chapterKey: 'ep2',
              chapterTitle: '第 2 话',
              episodeNumber: 2,
            ),
          ),
        },
      );
      expect(edited.items.firstWhere((i) => i.sourceId == protectedItem.sourceId).decision, PackageReviewDecision.locked);
      final second = await fixture.binding.commitForSelection(
        selection,
        PackageReviewCommitRequest(
          packageId: selection.packageId,
          workId: selection.workId,
          expectedRevision: lockedPreview.input.revision,
          output: edited,
        ),
      );
      expect(second.revision, 2);
      final state = await fixture.repo.readStreamPackageAssignment(selection.packageId, selection.workId);
      final storedProtected = state!.items.firstWhere((i) => i.sourceKey == protectedSource.key);
      expect(storedProtected.action, StreamPackageAssignmentAction.locked);
      expect(storedProtected.reasonCode, 'manual_lock');
      expect(await fixture.repo.readStreamBindingsForChapter(selection.workId, 'ep1'), hasLength(1));
      expect(await fixture.repo.readStreamBindingsForChapter(selection.workId, 'ep2'), hasLength(1));
      final manuals = await fixture.repo.readCatalogSnapshot((v) => v.manualBangumiBindings());
      expect(manuals[scope]?.bangumiSubjectId, 77);

      await fixture.restart();
      await fixture.scan();
      final afterRestart = await fixture.binding.loadPreview(selection);
      final protectedAfter = afterRestart.output.items.firstWhere(
        (item) => item.classification.locator.contains('ManualProtected'),
      );
      expect(protectedAfter.manualProtected, isTrue);
      expect(protectedAfter.decision, PackageReviewDecision.locked);
      expect(protectedAfter.target?.chapterKey, 'ep1');
    });
  });

  group('PackageReview dialog binding entry', () {
    testWidgets('opens from workspace selection and drives confirm and revision revert', (tester) async {
      late _Fixture fixture;
      late PackageReviewPackagePreview preview;
      late PackageReviewPackageSelection selection;
      await tester.runAsync(() async {
        fixture = await _Fixture.create(useWorkspace: true);
        fixture.write('DialogShow/[Group] Show - 01.mkv');
        fixture.write('DialogShow/[Group] Show - 02.mkv');
        await fixture.scan();
        selection = _selection(
          fixture,
          'DialogShow',
          workId: 'work-dialog',
          workTitle: '弹窗作品',
          chapters: packageReviewChapters(2),
        );
        preview = await fixture.binding.loadPreview(selection);
      });
      final dialogBinding = _TestDialogBinding();
      await tester.binding.setSurfaceSize(const Size(900, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(useMaterial3: true),
          home: VelaAppearanceScope(
            tokens: _tokens,
            child: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: TextButton(
                    key: const ValueKey('open-package-review'),
                    onPressed: () => showPackageReviewDialog(
                      context,
                      binding: dialogBinding,
                      selection: selection,
                      preview: preview,
                    ),
                    child: const Text('打开整包预览'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      Future<void> tap(Finder finder) async {
        await tester.ensureVisible(finder);
        await tester.pumpAndSettle();
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      await tap(find.byKey(const ValueKey('open-package-review')));
      expect(find.byKey(const ValueKey('package-review-view')), findsOneWidget);
      expect(find.text('将改变 2'), findsOneWidget);
      final secondSource = preview.input.files[1].sourceId;
      await tap(find.byKey(ValueKey('package-review-exclude-$secondSource')));
      await tap(find.byKey(const ValueKey('package-review-apply')));
      expect(dialogBinding.commits, isEmpty);
      await tap(find.byKey(const ValueKey('package-review-confirm-apply')));
      expect(dialogBinding.commits, hasLength(1));
      expect(dialogBinding.commits.single.expectedRevision, 0);
      final byId = {for (final item in dialogBinding.commits.single.output.items) item.sourceId: item};
      expect(byId[secondSource]!.excluded, isTrue);
      await tap(find.byKey(const ValueKey('package-review-revert')));
      expect(dialogBinding.reverts, hasLength(1));
      expect(dialogBinding.reverts.single.revision, 5);
      expect(dialogBinding.reverts.single.baseRevision, 0);
      expect(dialogBinding.commits, hasLength(1));
      await tap(find.byKey(const ValueKey('package-review-cancel')));
      expect(find.byKey(const ValueKey('package-review-view')), findsNothing);
    });
  });
}

final class _TestDialogBinding extends PackageReviewBinding {
  _TestDialogBinding() : super(repositoryResolver: () async => null);

  final commits = <PackageReviewCommitRequest>[];
  final reverts = <PackageReviewRevisionRequest>[];

  @override
  Future<PackageReviewCommitResult> commit(
    PackageReviewCommitRequest request, {
    required String endpointId,
  }) async {
    commits.add(request);
    return const PackageReviewCommitResult(revision: 5);
  }

  @override
  Future<StreamPackageRevertResult> revertRevision(
    PackageReviewRevisionRequest request,
  ) async {
    reverts.add(request);
    return const StreamPackageRevertResult(
      outcome: StreamPackageRevertOutcome.reverted,
      revision: 0,
    );
  }
}
