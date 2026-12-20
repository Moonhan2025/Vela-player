import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_library/local_library.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

LocalClassifiedMedia classify(String path, {String root = 'media'}) =>
    LocalMediaClassifier.classify(filePath: '$root/$path.mkv', rootPath: root);

SourceItemRef arcRef(
  String arc,
  int number, {
  String? locator,
  String? episodeKey,
}) =>
    SourceItemRef(
      endpointId: 'ep',
      providerItemId: '$arc#$number',
      kind: MediaSourceKind.localFile,
      locator: locator ?? 'media/Series.$arc/$arc $number.mkv',
      seriesCanonicalId: 'local_series_arc_$arc',
      episodeKey: episodeKey ?? 's01e${number.toString().padLeft(2, '0')}',
    );

void main() {
  group('T06 classification edges', () {
    test('episode 00 stays distinct from regular 01', () {
      final zero = classify('Show/Show - 00');
      final zeroBracket = classify('Show/[Group] Show [00][1080p]');
      final one = classify('Show/Show - 01');
      expect(zero.isSpecial, isTrue);
      expect(zero.specialType, LocalSpecialType.episodeZero);
      expect(zero.episodeNumber, isNull);
      expect(zero.episodeKey, startsWith('sp_'));
      expect(zero.releaseEpisodeNumber, '00');
      expect(zeroBracket.isSpecial, isTrue);
      expect(zeroBracket.specialType, LocalSpecialType.episodeZero);
      expect(zeroBracket.episodeNumber, isNull);
      expect(one.isSpecial, isFalse);
      expect(one.specialType, LocalSpecialType.none);
      expect((one.seasonNumber, one.episodeNumber), (1, 1));
      expect(one.episodeKey, 's01e01');
      expect(one.episodeKey, isNot(zero.episodeKey));
    });

    test('regular 23 and SP23 beta keep distinct identities and reason', () {
      final main = classify('物语系列/Show - 23');
      final sp = classify('物语系列/Show SP23β');
      final bareBeta = classify('物语系列/Show 23β');
      expect(main.isSpecial, isFalse);
      expect(main.episodeNumber, 23);
      expect(main.episodeKey, 's01e23');
      expect(main.releaseEpisodeNumber, '23');
      expect(main.specialType, LocalSpecialType.none);
      for (final row in [sp, bareBeta]) {
        expect(row.isSpecial, isTrue);
        expect(row.specialType, LocalSpecialType.numberedSpecial);
        expect(row.episodeNumber, isNull);
        expect(row.episodeKey, startsWith('sp_'));
        expect(row.episodeKey, isNot(main.episodeKey));
        expect(row.releaseEpisodeNumber, contains('23β'));
        expect(
          row.conflictReasons,
          contains(LocalClassifiedMedia.numberedSpecialCollision),
        );
      }
    });

    test('fractional episode records exact release number and stays special', () {
      final row = classify('Show/Show 08.5');
      expect(row.isSpecial, isTrue);
      expect(row.specialType, LocalSpecialType.fractionalEpisode);
      expect(row.fractionalEpisodeNumber, 8.5);
      expect(row.releaseEpisodeNumber, '08.5');
      expect(row.episodeNumber, isNull);
      expect(row.episodeKey, startsWith('sp_'));
    });

    test('multi-episode range keeps start and end without single mapping', () {
      final bracketed = classify('Show/[Group] Show [01-03][1080p]');
      final dashed = classify('Show/Show - 02~04');
      for (final (row, start, end) in [
        (bracketed, 1, 3),
        (dashed, 2, 4),
      ]) {
        expect(row.isMultiEpisodeRange, isTrue);
        expect(row.episodeStart, start);
        expect(row.episodeEnd, end);
        expect(row.episodeNumber, isNull);
        expect(row.isSpecial, isFalse);
        expect(row.releaseEpisodeNumber, contains('$start'));
        expect(row.releaseEpisodeNumber, contains('$end'));
      }
    });

    test('same-episode segments share identity and expose package order', () {
      final partA = classify('Show/Show [01] Part 1');
      final partB = classify('Show/Show [01] Part 2');
      expect(partA.episodeKey, 's01e01');
      expect(partB.episodeKey, 's01e01');
      expect(partA.seriesCanonicalId, partB.seriesCanonicalId);
      expect(partA.providerItemId, isNot(partB.providerItemId));
      expect((partA.segmentIndex, partB.segmentIndex), (1, 2));
      expect(partA.isMultiSegment, isTrue);
      expect(partB.isMultiSegment, isTrue);
      expect(partA.packageOrder!, lessThan(partB.packageOrder!));
      final ep2 = classify('Show/Show [02]');
      expect(ep2.packageOrder!, greaterThan(partB.packageOrder!));
    });

    test('continuous cross-season numbers keep release numbers', () {
      final s1 = classify('Show/Season 1/Show - 12');
      final s2 = classify('Show/Season 2/Show - 13');
      expect(s1.seriesCanonicalId, s2.seriesCanonicalId);
      expect((s1.seasonNumber, s1.episodeNumber), (1, 12));
      expect((s2.seasonNumber, s2.episodeNumber), (2, 13));
      expect(s2.episodeKey, 's02e13');
      expect(s2.releaseEpisodeNumber, '13');
      expect(s2.conflictReasons, isEmpty);
      final disc2 = classify('Show/Season 2/Disc 2/Show - 13');
      expect(disc2.seasonNumber, 2);
      expect(disc2.episodeKey, 's02e13');
      expect(disc2.discNumber, 2);
      expect(disc2.packageOrder!, greaterThan(s2.packageOrder!));
    });

    test('different movies in one directory do not merge into one card', () async {
      final root = await Directory.systemTemp.createTemp('vela_stream_movies_');
      addTearDown(() => root.delete(recursive: true));
      await File(p.join(root.path, 'Movies', 'Movie Alpha (2024).mkv'))
          .create(recursive: true);
      await File(p.join(root.path, 'Movies', 'Movie Beta (2024).mkv'))
          .create(recursive: true);
      LocalClassifiedMedia row(String name) => LocalMediaClassifier.classify(
            filePath: p.join(root.path, 'Movies', name),
            rootPath: root.path,
          );
      final alpha = row('Movie Alpha (2024).mkv');
      final beta = row('Movie Beta (2024).mkv');
      expect(alpha.isSpecial, isFalse);
      expect(beta.isSpecial, isFalse);
      expect(alpha.episodeKey, startsWith('ep_'));
      expect(beta.episodeKey, startsWith('ep_'));
      expect(alpha.seriesCanonicalId, isNot(beta.seriesCanonicalId));
      expect(alpha.seriesDisplayTitle, isNot(beta.seriesDisplayTitle));
    });

    test('13 season label conflict variants retain release number and reason', () {
      final variants = <(String, String, String)>[
        ('作品/第一季', 'Show S02E01', '01'),
        ('作品/Season 2', 'Show S01E05', '05'),
        ('作品/S3', 'Show 2nd Season 01', '01'),
        ('作品/第二季', 'Show 第一季 01', '01'),
        ('作品/S2', 'Show S1 - 03', '03'),
        ('作品/-R1', 'Show Season 2 - 01', '01'),
        ('作品/Season 2', 'Show Season 3 - 04', '04'),
        ('作品/第三季', 'Show 4th Season 05', '05'),
        ('作品/Season 2/Part 1', 'Show S3E06', '06'),
        ('作品/S2', 'Show 第三季 07', '07'),
        ('作品/Cour 2', 'Show S1E08', '08'),
        ('作品/第三季', 'Show II - 09', '09'),
        ('作品/第一季', 'Show 2x10', '10'),
      ];
      for (final (folder, name, release) in variants) {
        final row = classify('$folder/$name');
        expect(
          row.conflictReasons,
          contains(LocalClassifiedMedia.seasonLabelConflict),
          reason: '$folder/$name',
        );
        expect(row.releaseEpisodeNumber, release, reason: '$folder/$name');
        expect(row.episodeNumber, int.parse(release), reason: '$folder/$name');
      }
    });
  });

  group('T07 chapter mapping fixtures', () {
    Map<int, String> monogatariEpisodes({bool withRecaps = true}) {
      const arcSizes = <String, int>{
        '猫物语(白)': 4,
        '倾物语': 4,
        '囮物语': 4,
        '鬼物语': 3,
        '恋物语': 4,
        '花物语': 4,
      };
      final episodes = <int, String>{};
      var sort = 0;
      for (final entry in arcSizes.entries) {
        for (var i = 1; i <= entry.value; i++) {
          sort++;
          episodes[sort] = '${entry.key} 第$i话';
          if (withRecaps &&
              (entry.key == '猫物语(白)' || entry.key == '倾物语' || entry.key == '花物语') &&
              i == 2) {
            sort++;
            episodes[sort] = '${entry.key} 总集篇';
          }
        }
      }
      return episodes;
    }

    Map<String, List<int>> arcSorts(Map<int, String> episodes) {
      final result = <String, List<int>>{};
      for (final entry in episodes.entries) {
        if (entry.value.contains('总集篇')) continue;
        final arc = entry.value.split(' 第').first;
        (result[arc] ??= <int>[]).add(entry.key);
      }
      return result;
    }

    Map<String, List<SourceItemRef>> monogatariArcs(
      Map<String, List<int>> sorts, {
      Set<String> missingSecond = const {},
    }) => {
          for (final entry in sorts.entries)
            entry.key: [
              for (var i = 0; i < entry.value.length; i++)
                if (!(i == 1 && missingSecond.contains(entry.key)))
                  arcRef(entry.key, i + 1),
            ],
        };

    test('26 with 3 recap labels maps 23 files with sparse official sorts', () {
      final episodes = monogatariEpisodes();
      expect(episodes.length, 26);
      expect(episodes.values.where((t) => t.contains('总集篇')).length, 3);
      final sorts = arcSorts(episodes);
      final moves = LocalMediaClassifier.mapChapters(
        monogatariArcs(sorts),
        episodes,
      );
      expect(moves, isNotNull);
      expect(moves, hasLength(23));
      final recapKeys = {
        for (final e in episodes.entries)
          if (e.value.contains('总集篇')) e.key,
      };
      final mappedByKey = {for (final m in moves!) m.source.key: m};
      expect(moves.map((m) => m.sort).toSet(), hasLength(23));
      expect(moves.map((m) => m.sort).toSet().intersection(recapKeys), isEmpty);
      for (final entry in sorts.entries) {
        for (var i = 0; i < entry.value.length; i++) {
          final move = mappedByKey[arcRef(entry.key, i + 1).key]!;
          expect(move.sort, entry.value[i], reason: '${entry.key} ${i + 1}');
          expect(move.chapter, entry.key);
        }
      }
    });

    test('missing three files keeps original arc numbers without compaction', () {
      final episodes = monogatariEpisodes();
      final sorts = arcSorts(episodes);
      final arcs = monogatariArcs(
        sorts,
        missingSecond: const {'猫物语(白)', '倾物语', '花物语'},
      );
      final moves = LocalMediaClassifier.mapChapters(arcs, episodes);
      expect(moves, isNotNull);
      expect(moves, hasLength(20));
      final mappedByKey = {for (final m in moves!) m.source.key: m};
      for (final arc in const ['猫物语(白)', '倾物语', '花物语']) {
        final expected = sorts[arc]!;
        expect(mappedByKey[arcRef(arc, 1).key]!.sort, expected[0]);
        expect(mappedByKey[arcRef(arc, 3).key]!.sort, expected[2]);
        expect(mappedByKey[arcRef(arc, 4).key]!.sort, expected[3]);
        expect(mappedByKey.containsKey(arcRef(arc, 2).key), isFalse);
      }
    });

    test('23 files against 26 unlabeled episodes must not infer skipped three', () {
      final episodes = <int, String>{
        for (var i = 1; i <= 26; i++) i: '猫物语(白) 第$i话',
      };
      final arcs = {
        '猫物语(白)': [for (var i = 1; i <= 23; i++) arcRef('猫物语(白)', i)],
      };
      expect(LocalMediaClassifier.mapChapters(arcs, episodes), isNull);
    });

    test('mapping uses explicit chapter and recap evidence generically', () {
      final episodes = <int, String>{
        1: '甲章 第一话',
        2: '甲章 总集篇',
        3: '甲章 第二话',
        4: '乙章 第一话',
      };
      final arcs = {
        '甲章': [arcRef('甲章', 1), arcRef('甲章', 2)],
        '乙章': [arcRef('乙章', 1)],
      };
      final moves = LocalMediaClassifier.mapChapters(arcs, episodes);
      expect(moves, isNotNull);
      final byKey = {for (final m in moves!) m.source.key: m.sort};
      expect(byKey[arcRef('甲章', 1).key], 1);
      expect(byKey[arcRef('甲章', 2).key], 3);
      expect(byKey[arcRef('乙章', 1).key], 4);
      expect(
        LocalMediaClassifier.mapChapters(
          {
            '丙章': [arcRef('丙章', 1)],
          },
          episodes,
        ),
        isNull,
      );
    });

    test('range files are never mapped to their first episode', () {
      final refs = {
        '甲章': [
          arcRef(
            '甲章',
            1,
            locator: 'media/Series.甲章/[Group] 甲章 [01-03].mkv',
          ),
        ],
      };
      expect(
        LocalMediaClassifier.mapChapters(refs, {1: '甲章 第一话'}),
        isNull,
      );
    });
  });

  group('stream rescan integration', () {
    late Directory tempRoot;
    late Directory mediaRoot;
    late SqliteLibraryRepository repo;
    late LocalLibraryScanner scanner;

    MediaSourceEndpoint localEndpoint(String id, Directory dir) =>
        MediaSourceEndpoint(
          endpointId: id,
          kind: MediaSourceKind.localFile,
          displayName: id,
          baseUri: Uri.directory(dir.path),
          protocol: MediaSourceProtocol.localDirectory,
        );

    File writeVideo(String relative, {String content = 'video-stub'}) {
      final file = File(p.join(mediaRoot.path, relative));
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(content);
      return file;
    }

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('vela_stream_scan_');
      mediaRoot = Directory(p.join(tempRoot.path, 'media'))..createSync();
      final data = VelaDataDir.resolve({
        'LOCALAPPDATA': p.join(tempRoot.path, 'data'),
      });
      repo = await SqliteLibraryRepository.open(data);
      scanner = LocalLibraryScanner(repository: repo, batchSize: 3);
    });

    tearDown(() async {
      await scanner.dispose();
      await repo.close();
      if (tempRoot.existsSync()) await tempRoot.delete(recursive: true);
    });

    test('scan keeps batch/perf path and ignores unsupported formats', () async {
      writeVideo('ZeroShow/Show - 00.mkv');
      writeVideo('Show/Season 1/Show - 01.mkv');
      writeVideo('Show/Season 2/Show SP23β.mkv');
      writeVideo('Show/Season 2/Show - 13.mkv');
      writeVideo('RangeShow/RangeShow [01-03].mkv');
      writeVideo('SegmentShow/SegmentShow [01] Part 1.mkv');
      writeVideo('SegmentShow/SegmentShow [01] Part 2.mkv');
      writeVideo('Show/notes.txt');
      writeVideo('Show/cover.jpg');
      final endpoint = localEndpoint('local_stream', mediaRoot);
      final first = await scanner.scanEndpoint(endpoint);
      expect(first.completed, isTrue);
      expect(first.scannedFiles, 7);
      expect(scanner.workerSpawnCount, 1);
      await repo.readCatalogSnapshot((view) async {
        final items = await view.sourceItems();
        expect(items, hasLength(7));
        final keys = items.map((i) => i.episodeKey).toSet();
        expect(keys, contains('s01e01'));
        expect(keys, contains('s02e13'));
        expect(keys.where((k) => k!.startsWith('sp_')).length, 2);
      });
      final second = await scanner.scanEndpoint(endpoint);
      expect(second.completed, isTrue);
      expect(second.addedOrUpdatedFiles, 0);
      expect(second.skippedUnchangedFiles, 7);
      expect(scanner.workerSpawnCount, 1);
    });

    test('bound rescan preserves keys, metadata and bindings', () async {
      final file = writeVideo('Show/Season 2/Show S01E05.mkv');
      final endpoint = localEndpoint('local_bound', mediaRoot);
      final first = await scanner.scanEndpoint(endpoint);
      expect(first.completed, isTrue);
      late SourceItemRef source;
      late String seriesId;
      await repo.readCatalogSnapshot((view) async {
        source = (await view.sourceItems()).single;
        seriesId = source.seriesCanonicalId!;
      });
      final now = DateTime.utc(2026, 12, 17, 8);
      final actualKey = DanmakuBindingKey(
        mediaCanonicalId: seriesId,
        episodeKey: source.episodeKey!,
      );
      await repo.m4Transaction((tx) async {
        await tx.setDisplayOverride(seriesId, '人工番名');
        await tx.setPreference(
          seriesId,
          const SeriesPreference(slotRef: 'custom_slot', audioLanguage: 'ja'),
        );
        await tx.setManualBangumiBinding(
          'series:$seriesId',
          ManualBangumiSeriesBinding(
            seriesScopeKey: 'series:$seriesId',
            bangumiSubjectId: 4242,
            bangumiChineseTitle: '手动',
            updatedAtUtcIso: now.toIso8601String(),
          ),
        );
        await tx.putEpisode(
          LibraryEpisodeRecord(
            seriesCanonicalId: seriesId,
            episodeKey: source.episodeKey!,
            title: '保留进度',
            episodeNumber: source.episodeKey!.contains('e05') ? 5 : null,
            seasonNumber: 1,
            lastPositionMs: 45678,
            completed: true,
            revision: 3,
            updatedAt: now,
          ),
        );
        await tx.setEpisodeBinding(
          actualKey,
          DanmakuEpisodeBinding(
            mediaCanonicalId: seriesId,
            episodeKey: source.episodeKey!,
            episodeId: 7,
            label: '5',
            serverUrl: '',
            serverLabel: '',
            updatedAt: now,
            isManual: true,
          ),
        );
        await tx.setSeriesBinding(
          seriesId,
          DanmakuSeriesBinding(
            seriesKey: seriesId,
            bangumiId: 4242,
            bangumiTitle: '手动',
            serverUrl: '',
            serverLabel: '',
            updatedAt: now,
            isManual: true,
          ),
        );
      });
      await file.writeAsString('video-stub-updated-length');
      await file.setLastModified(DateTime.utc(2026, 12, 17, 9));
      final second = await scanner.scanEndpoint(endpoint);
      expect(second.completed, isTrue);
      expect(second.addedOrUpdatedFiles, 1);
      await repo.readM4Snapshot((view) async {
        final item = (await view.sourceItems()).single;
        expect(item.seriesCanonicalId, seriesId);
        expect(item.episodeKey, source.episodeKey);
        expect((await view.displayOverrides())[seriesId], '人工番名');
        expect((await view.preference(seriesId))?.slotRef, 'custom_slot');
        expect(
          (await view.manualBangumiBindings())['series:$seriesId']?.bangumiSubjectId,
          4242,
        );
        final episode = (await view.episodes(seriesId)).single;
        expect(episode.lastPositionMs, 45678);
        expect(episode.completed, isTrue);
        expect(episode.title, '保留进度');
        expect((await view.episodeBindings()).single.key, actualKey);
        expect((await view.seriesBindings()).single.seriesKey, seriesId);
      });
    });
  });
}
