import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:vela_desktop/src/app/workspace_library_coordinator.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_library/bangumi_negative_cache.dart';
import 'package:vela_desktop/src/media/local_library/local_media_classifier.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

LocalClassifiedMedia classify(String path, {String root = 'media'}) =>
    LocalMediaClassifier.classify(filePath: '$root/$path.mkv', rootPath: root);

void main() {
  test('season codes, packaging and bonus reels derive the enclosing work', () {
    expect(classify('系列/篇章(白).篇章(白)/Story 01').seriesDisplayTitle, '篇章(白)');
    expect(classify('系列/篇章(白).后篇/Story 01').seriesDisplayTitle, '篇章(白).后篇');
    const one = '[Group] Feature Name [HEVC-10bit 1080p AAC][CHS]';
    expect(classify('作品/作品 剧场版 新故事/$one/$one').seriesDisplayTitle, '作品 剧场版 新故事');
    final first = classify('作品标题/动画/-R1/Show -01');
    final recap = classify('作品标题/动画/-R1/Show -08.5[总集篇]');
    expect(first.seriesDisplayTitle, '作品标题');
    expect(recap.seriesCanonicalId, first.seriesCanonicalId);
    expect(recap.isSpecial, isTrue);
    expect(classify('作品标题/动画/-R2/Show R2 -01').episodeKey, 's02e01');
    expect(classify('作品标题/第四季/下半部分/Show 25').episodeKey, 's04e25');
    expect(classify('作品标题/第二部分/Show 14').seriesDisplayTitle, '作品标题');
    expect(classify('作品标题/Show_作品标题/Show 01').seriesCanonicalId,
        classify('作品标题/[Group] Show II 01-12 [BD x264 1920x1080 AAC]/Show II - 01').seriesCanonicalId);
    const pack = '作品标题/[Group][作品标题][01-13TV全集+SP+特典映像][1080P][BDRip]';
    final bonus = classify('$pack/花絮/[Group][Some Title][Clip][01][1080P]');
    expect(bonus.seriesCanonicalId, classify('$pack/[Group][Some Title][01][1080P]').seriesCanonicalId);
    expect(bonus.isSpecial, isTrue);
    expect(classify('$pack/[Group][Some Title extra story][1080P]').isSpecial, isTrue);
    expect(classify('作品标题/[Group] Some Title [13-25+SP][WebRip 1080p]/Some Title - Side Story').isSpecial, isTrue);
    expect(classify('作品标题/[Group][Some Title][01-12][1080p]/Some Title 01').seriesCanonicalId,
        classify('作品标题/[Group] Some Title [13-25+SP][WebRip 1080p]/Some Title 13').seriesCanonicalId);
    expect(classify('作品标题/第一季/Some Title [BD 1920x1080 HEVC]/Some Title 01').seriesCanonicalId,
        classify('作品标题/第二季/Some Title 02').seriesCanonicalId);
    expect(classify('作品标题/[Group] Show [00][1080p]').isSpecial, isTrue);
    expect(classify('作品标题/终篇/[Group][Show][88-90][GB][1080P]').episodeKey, 's01e88');
  });
  test('only a unique season on both sides can bridge a different release group', () async {
    final root = await Directory.systemTemp.createTemp('vela_bridge_');
    addTearDown(() => root.delete(recursive: true));
    final parent = '${root.path}/作品/第一季';
    const bundle = '[Group] Story S2 [13-19] [1080p]';
    await File('$parent/$bundle/[Group] Story S2 [19].mkv').create(recursive: true);
    LocalClassifiedMedia row() => classify(
        '作品/第一季/[Group][Story (2024)][20][GB][720P]', root: root.path);
    expect(row().episodeKey, 's01e20');
    await File('$parent/[Group] Story S2 [21].mkv').create();
    expect(row().episodeKey, 's02e20');
    await File('$parent/[Group] Story S3 [21].mkv').create();
    expect(row().episodeKey, 's01e20');
    expect(classify('作品/Story PROLOGUE [1080p]').isSpecial, isTrue);
  });

  test('W4 numbered OVA release joins only a unique matching main episode', () async {
    final root = await Directory.systemTemp.createTemp('vela_ova_');
    addTearDown(() => root.delete(recursive: true));
    const title = '[Group] Racing - Road to the Top';
    const tags = '[Webrip][1080P][HEVC_AAC]';
    const episode = '$title [02]$tags';
    const bundle = '$title $tags';
    const variant = '$episode[CHS]';
    LocalClassifiedMedia row(String path) => classify(path, root: root.path);
    Future<void> create(String path) async {
      await File('${root.path}/$path.mkv').create(recursive: true);
    }

    const copy = 'Series/OVA/$variant/$variant';
    const main = 'Series/Arc/$bundle/$episode';
    await create(copy);
    await create('Other/Arc/$bundle/$episode');
    await create('Series/Arc/$bundle/$title [01]$tags');
    expect(row(copy).isSpecial, isTrue);
    await create(main);
    final alternate = row(copy);
    expect(alternate.episodeKey, 's01e02');
    expect(alternate.isSpecial, isFalse);
    expect(alternate.seriesCanonicalId, row(main).seriesCanonicalId);
    expect(alternate.seriesDisplayTitle, row(main).seriesDisplayTitle);
    expect(alternate.providerItemId, isNot(row(main).providerItemId));
    expect(row('Series/OVA/$variant/SP02').isSpecial, isTrue);
    await create('Series/Another/$bundle/$episode');
    expect(row(copy).isSpecial, isTrue);
  });

  test('W4 compound extras share their parent and stay special', () {
    for (final name in ['特典映像', 'NCOP&NCED', 'SP＆OVA', 'SP+PV', 'NCOP_NCED']) {
      final row = classify('Series/$name/01');
      expect(row.seriesCanonicalId, classify('Series/01').seriesCanonicalId, reason: name);
      expect(row.isSpecial, isTrue);
    }
  });

  test('W4 release and part directories retain title boundaries and season', () {
    for (final sub in ['[Sakurato] Dungeon Meshi [01][HEVC-10bit 1080p AAC][CHS&CHT]',
        '迷宮飯 20']) {
      expect(classify('迷宫饭/$sub/01').seriesCanonicalId,
          classify('迷宫饭/02').seriesCanonicalId, reason: sub);
    }
    for (final part in ['Part 1', 'Part 2', '上半', '下半段', '前篇', '后篇', 'Final Season',
        '终篇/[BeanSub][Shingeki_no_Kyojin][91-94][GB][1080P][x264_AAC]']) {
      final row = classify('进击的巨人/进击的巨人第四季/$part/79');
      expect(row.seriesCanonicalId, classify('进击的巨人/进击的巨人第一季/01').seriesCanonicalId);
      expect(row.episodeKey, 's04e79');
    }
    expect(classify('A/第一季/[Group]/01').seriesCanonicalId, classify('A/02').seriesCanonicalId);
    expect(classify('A/B第一季/01').seriesCanonicalId, isNot(classify('A/01').seriesCanonicalId));
    expect(classify('A/第一季/01').seriesCanonicalId, isNot(classify('B/第一季/01').seriesCanonicalId));
    expect(classify('Foo 01').seriesCanonicalId, isNot(classify('Bar 01').seriesCanonicalId));
  });

  for (final (folder, names, numbers) in [
    ('迷宫饭', ['Dungeon Meshi 01', 'Delicious in Dungeon 02'], [1, 2]),
    ('不死者之王/第四季', ['Overlord IV 09', 'OVERLORD Ⅳ 11'], [9, 11]),
    ('东京喰种/第一季', ['Tokyo Ghoul 01', 'Tokyo Ghoul 12 END'], [1, 12]),
    ('FATE/FSF', ['Fate Strange Fake 10', '[11 苍白骑士]', '[12 逃避的尽头]', '[13 梦幻成现实]'],
        [10, 11, 12, 13]),
    for (final title in ['spice and wolf LWC', 'SAO GGO'])
      (title == 'SAO GGO' ? '刀剑' : '狼与香辛料', [
        for (var i = 1; i <= 12; i++)
          '$title ${i.toString().padLeft(2, '0')} ${title == 'SAO GGO' ? '(DABEE342)' : '3D8EBFEC'}',
      ], List.generate(12, (i) => i + 1)),
  ]) {
    test('B1 $folder keeps a single series and distinct episodes', () {
      final rows = names.map((file) => classify('$folder/$file')).toList();
      expect(rows.map((e) => e.seriesCanonicalId).toSet(), hasLength(1));
      expect(rows.map((e) => e.episodeKey).toSet(), hasLength(rows.length));
      expect(rows.map((e) => e.episodeNumber), numbers);
      if (folder.endsWith('第四季')) {
        expect(rows.map((e) => e.seasonNumber), everyElement(4));
      }
    });
  }

  test('B1 Chinese seasons and direct season folders retain season-local numbers', () {
    final first = classify('进击的巨人/第一季/Attack on Titan 01');
    for (final (season, name) in ['第一季', '第二季', '第三季'].indexed) {
      for (var i = 1; i <= 21; i++) {
        final row = classify('进击的巨人/$name/进击的巨人${name}BD第$i集');
        expect(row.seriesCanonicalId, first.seriesCanonicalId);
        expect((row.seasonNumber, row.episodeNumber), (season + 1, i));
      }
    }
    for (final folder in ['Season 2', 'S2', 'Cour 2']) {
      final row = classify('进击的巨人/$folder/25');
      expect((row.seriesCanonicalId, row.episodeKey), (first.seriesCanonicalId, 's02e25'));
    }
  });

  test('B1 release subfolders, credits and movie extras never split the card', () {
    const folder = '异世界叔叔/[BDrip] Isekai Ojisan S01 [1080p]';
    final base = classify('异世界叔叔/01');
    for (var i = 1; i <= 13; i++) {
      final row = classify('$folder/Isekai Ojisan - $i');
      expect(row.seriesCanonicalId, base.seriesCanonicalId);
      expect(row.episodeNumber, i);
    }
    for (final file in ['NCOP1', 'NCED2', '特典/01', 'SP/01', 'OVA/01',
        'Extra/01', 'NCOP/01', 'NCED/01', 'Isekai Ojisan 08.5']) {
      final row = classify('$folder/$file');
      expect(row.seriesCanonicalId, base.seriesCanonicalId, reason: file);
      expect(row.isSpecial, isTrue, reason: file);
      expect(row.episodeKey, startsWith('sp_'));
    }
    final movie = classify('剧场版/Gekijouban Overlord Sei Oukoku Hen BluRay HEVC');
    expect(movie.episodeKey, startsWith('ep_'));
    expect(movie.episodeTitle, 'Gekijouban Overlord Sei Oukoku Hen');
    for (var i = 1; i <= 14; i++) {
      final row = classify('剧场版/Overlord - EX${i.toString().padLeft(2, '0')}');
      expect((row.seriesCanonicalId, row.isSpecial), (movie.seriesCanonicalId, true));
    }
    expect(SeriesPlaybackActionResolver.inferIsMovie(episodes: [
      LibraryEpisodeRecord(seriesCanonicalId: movie.seriesCanonicalId,
          episodeKey: movie.episodeKey, seasonNumber: movie.seasonNumber,
          episodeNumber: movie.episodeNumber, title: movie.episodeTitle,
          updatedAt: DateTime.utc(2026)),
    ]), isTrue);
  });

  test('B1 unnumbered CRC releases and single feature keep usable clean titles', () {
    for (final name in ['spice and wolf LWC', 'SAO GGO']) {
      final rows = [
        for (var i = 0; i < 12; i++)
          classify('$name/$name (${(0xdabee342 + i).toRadixString(16)})'),
      ];
      expect(rows.map((r) => r.seriesCanonicalId).toSet(), hasLength(1));
      expect(rows.map((r) => r.episodeKey).toSet(), hasLength(12));
      expect(rows.map((r) => r.episodeKey), everyElement(startsWith('ep_')));
      expect(rows.map((r) => r.episodeTitle), everyElement(name));
    }
    final movie = classify('Your Name BluRay HEVC FLAC');
    expect((movie.episodeTitle, movie.seriesDisplayTitle), ('Your Name', 'Your Name'));
    expect(movie.episodeKey, startsWith('ep_'));
  });

  test('B1 flat normalization never erases the path of distinct series folders', () {
    expect(classify('東京 Ghoul S01E01').seriesCanonicalId,
        classify('东京_Ghoul S02E02').seriesCanonicalId);
    final ids = [
      for (final prefix in ['', 'A/FSF/', 'B/FSF/', 'B/FSF (2024)/'])
        classify('${prefix}Fate 01').seriesCanonicalId,
      classify('B/FSF/Fate 02', root: 'other').seriesCanonicalId,
      classify('Other 01').seriesCanonicalId,
    ];
    expect(ids.toSet(), hasLength(ids.length));
  });

  final now = DateTime.utc(2026, 12, 15);
  late VelaDataDir data;
  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('vela-m4-');
    addTearDown(() => dir.delete(recursive: true));
    data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
  });

  const key = (seriesCanonicalId: 'a', queryFingerprint: 'bc');
  const other = (seriesCanonicalId: 'ab', queryFingerprint: 'c');
  test('negative cache survives restart, separates queries, expires and evicts oldest', () async {
    var time = now;
    BangumiNegativeCache cache() =>
        BangumiNegativeCache(dataDir: data, maxEntries: 2, clock: () => time);
    await cache().recordMiss(key);
    expect(await cache().isMiss(key), isTrue);
    expect(await cache().isMiss(other), isFalse);
    const changed = (seriesCanonicalId: 'a', queryFingerprint: 'new');
    expect(await cache().isMiss(changed), isFalse);
    time = time.add(const Duration(hours: 1));
    await Future.wait([cache().recordMiss(other), cache().recordMiss(changed)]);
    expect(await cache().isMiss(key), isFalse);
    expect(await cache().isMiss(other), isTrue);
    expect(await cache().isMiss(changed), isTrue);
    time = time.add(const Duration(days: 7));
    expect(await cache().isMiss(other), isFalse);
  });

  test('negative cache recovers corrupt files and serializes reset after record', () async {
    final file = File(data.child('bangumi_negative_cache.json'));
    await file.parent.create(recursive: true);
    await file.writeAsBytes([255, 0]);
    final cache = BangumiNegativeCache(dataDir: data);
    expect(await cache.isMiss(key), isFalse);
    await cache.recordMiss(key);
    expect(await BangumiNegativeCache(dataDir: data).isMiss(key), isTrue);
    await Future.wait([cache.recordMiss(other), cache.clearAll()]);
    expect(await cache.isMiss(key), isFalse);
    expect(await BangumiNegativeCache(dataDir: data).isMiss(other), isFalse);
    expect(await File('${file.path}.tmp').exists(), isFalse);
  });

  Future<SqliteLibraryRepository> open() async {
    final repo = await SqliteLibraryRepository.open(data);
    addTearDown(repo.close);
    return repo;
  }

  Future<bool> patch(LibraryM4Transaction tx, String id, {String title = '译名'}) =>
      tx.patchAutoMatchedSeriesMetadata(seriesCanonicalId: id, displayTitle: title,
          originalTitle: '原文', coverUri: 'https://lain.bgm.tv/poster.jpg',
          bangumiId: 524707, updatedAt: now);

  test('upgrade rolls back all tables and marker, preserves locks and manual targets', () async {
    final repo = await open();
    final coordinator = WorkspaceLibraryCoordinator(catalogRepository: repo, dataDir: data);
    addTearDown(coordinator.dispose);
    final root = Directory(data.child('videos'));
    final target = classify('Series/Show 01', root: root.path).seriesCanonicalId;
    await repo.m4Transaction((tx) async {
      await tx.putEndpoint(MediaSourceEndpoint(endpointId: 'disk', kind: MediaSourceKind.localFile,
          protocol: MediaSourceProtocol.localDirectory, displayName: '本地', baseUri: Uri.directory(root.path)));
      for (final id in ['stale', 'split', 'merged', 'sink', target]) {
        await tx.putSeries(LibrarySeriesRecord(canonicalId: id, displayTitle: id,
            createdAt: now, updatedAt: now));
        if (id == target || id == 'sink') continue;
        await tx.putEpisode(LibraryEpisodeRecord(seriesCanonicalId: id, episodeKey: 'ep_$id',
            title: 'old', lastPositionMs: 3456, revision: 9, updatedAt: now));
        await tx.putSourceItem(SourceItemRef(endpointId: 'disk', providerItemId: id,
            kind: MediaSourceKind.localFile, locator: '${root.path}/Series/$id 01.mkv',
            seriesCanonicalId: id, episodeKey: 'ep_$id'));
      }
      await tx.appendOverride(IdentityOverride(overrideId: 'split', sequence: 1,
          kind: IdentityOverrideKind.split, fromSeriesId: 'split', toSeriesId: 'sink',
          sourceKey: (endpointId: 'disk', providerItemId: 'split'), createdAt: now));
      await tx.appendOverride(IdentityOverride(overrideId: 'merge', sequence: 2,
          kind: IdentityOverrideKind.merge, fromSeriesId: 'merged', toSeriesId: 'sink', createdAt: now));
      await tx.appendOverride(IdentityOverride(overrideId: 'undone', sequence: 3,
          kind: IdentityOverrideKind.merge, fromSeriesId: 'stale', toSeriesId: 'sink',
          createdAt: now, revertedAt: now));
      for (final id in ['stale', target]) {
        await tx.setDisplayOverride(id, id);
        await tx.setPreference(id, SeriesPreference(slotRef: id,
            audioLanguage: id == 'stale' ? 'ja' : null));
      }
      await tx.setManualBangumiBinding('series:$target', ManualBangumiSeriesBinding(
          seriesScopeKey: 'series:$target', bangumiSubjectId: 77, bangumiChineseTitle: '保留',
          updatedAtUtcIso: now.toIso8601String()));
    });
    final db = sqlite3.open(data.child('library/vela.db'));
    addTearDown(db.close);
    db.execute("CREATE TRIGGER stop BEFORE DELETE ON library_series "
        "BEGIN SELECT raise(ABORT,'test rollback'); END");
    await expectLater(coordinator.upgradeLocalLibrary(), throwsA(isA<Exception>()));
    expect(db.select("SELECT * FROM sqlite_schema WHERE name='library_meta'"), isEmpty);
    expect(db.select("SELECT series_id FROM source_items WHERE provider_item_id='stale'")
        .single['series_id'], 'stale');
    expect(db.select('SELECT sum(position_ms) AS pos FROM library_episodes').single['pos'], 3456 * 3);
    db.execute('DROP TRIGGER stop');
    await coordinator.upgradeLocalLibrary();
    expect(coordinator.matchGeneration, 1);
    await coordinator.upgradeLocalLibrary();
    expect(coordinator.matchGeneration, 1);
    await coordinator.resetAutoMatchedMetadata();
    expect(db.userVersion, 4);
    expect(
      db
          .select(
            "SELECT name FROM sqlite_schema WHERE type='table' AND name IN "
            "('stream_legacy_map','stream_progress','stream_bindings') ORDER BY name",
          )
          .map((row) => row['name'])
          .toList(),
      ['stream_bindings', 'stream_legacy_map', 'stream_progress'],
    );
    expect(db.select('PRAGMA foreign_key_check'), isEmpty);
    await repo.readM4Snapshot((v) async {
      final sources = {for (final s in await v.sourceItems()) s.providerItemId: s.seriesCanonicalId};
      expect(sources, {'stale': target, 'split': 'split', 'merged': 'merged'});
      expect((await v.episodes(target)).single.lastPositionMs, 3456);
      expect((await v.preference(target))?.slotRef, target);
      expect((await v.preference(target))?.audioLanguage, 'ja');
      expect((await v.displayOverrides())[target], target);
      expect((await v.manualBangumiBindings())['series:$target']!.bangumiSubjectId, 77);
      expect(await v.overrides(), hasLength(3));
    });
  });

  test('A1 reversible patch, rollback, legacy cleanup and progress preservation', () async {
    final repo = await open();
    await repo.m4Transaction((tx) async {
      for (final id in ['auto', 'legacy', 'custom']) {
        await tx.putSeries(LibrarySeriesRecord(
          canonicalId: id, displayTitle: id, createdAt: now, updatedAt: now,
          originalTitle: 'old',
          coverUri: id == 'legacy' ? 'https://lain.bgm.tv/legacy' : 'file:///art.jpg',
          externalIds: {'tmdb': '123', if (id == 'legacy') 'bangumi': '93714'},
        ));
      }
      await tx.putEpisode(LibraryEpisodeRecord(seriesCanonicalId: 'auto',
          episodeKey: 's01e01', title: 'raw', lastPositionMs: 123, watchedMs: 111,
          revision: 9, completed: true, updatedAt: now));
      await tx.putWatch(LibraryWatchRecord(recordId: 'watched', lastOpenedAt: now,
          lastPositionMs: 123, durationMs: 200, displayTitle: 'raw', seriesCanonicalId: 'auto'));
      await tx.setPreference('auto', const SeriesPreference(slotRef: 'slot'));
      expect(await patch(tx, 'missing'), isFalse);
      expect(await patch(tx, 'auto'), isTrue);
      expect(await patch(tx, 'auto', title: '再译'), isTrue);
      final row = (await tx.series()).firstWhere((s) => s.canonicalId == 'auto');
      expect((row.displayTitle, row.originalTitle, row.externalIds['bangumi'],
          row.coverUri), ('再译', '原文', '524707', 'https://lain.bgm.tv/poster.jpg'));
    });
    await expectLater(repo.m4Transaction<void>((tx) async {
      expect(await tx.resetAutoMatchedBangumiMetadata(updatedAt: now), 2);
      throw StateError('abort');
    }), throwsStateError);
    await repo.m4Transaction((tx) async {
      expect((await tx.series()).where((s) => s.displayTitle == '再译'), hasLength(1));
      expect(await tx.resetAutoMatchedBangumiMetadata(updatedAt: now), 2);
      expect(await tx.resetAutoMatchedBangumiMetadata(updatedAt: now), 0);
      for (final row in await tx.series()) {
        expect((row.displayTitle, row.originalTitle), (row.canonicalId, 'old'));
        expect(row.externalIds, {'tmdb': '123'});
        expect(row.coverUri, row.canonicalId == 'legacy' ? isNull : 'file:///art.jpg');
      }
      final ep = (await tx.allEpisodes()).single;
      expect((ep.lastPositionMs, ep.watchedMs, ep.revision, ep.completed), (123, 111, 9, true));
      expect((await tx.watchHistory()).single.lastPositionMs, 123);
      expect((await tx.allPreferences())['auto']?.slotRef, 'slot');
    });
  });

  test('A1 a late manual binding fences both automatic writers and reset', () async {
    final repo = await open();
    await repo.m4Transaction((tx) async {
      await tx.putSeries(LibrarySeriesRecord(
          canonicalId: 'a', displayTitle: 'local', createdAt: now, updatedAt: now));
      expect(await patch(tx, 'a'), isTrue);
      await tx.setManualBangumiBinding('series:a', ManualBangumiSeriesBinding(
          seriesScopeKey: 'series:a', bangumiSubjectId: 524707,
          bangumiChineseTitle: '手动', updatedAtUtcIso: now.toIso8601String()));
      expect(await patch(tx, 'a', title: 'late'), isFalse);
      expect(await tx.resetAutoMatchedBangumiMetadata(updatedAt: now), 0);
    });
    expect(await repo.patchSeriesCoverAndIdentity(
        canonicalId: 'a', bangumiId: '1', overwriteCover: true), isFalse);
    await repo.readM4Snapshot((view) async {
      final row = (await view.series()).single;
      expect((row.externalIds['bangumi'], row.displayTitle), ('524707', '译名'));
    });
  });

  test('A1 merge chains count once and protect every manual member in both directions', () async {
    final repo = await open();
    await repo.m4Transaction((tx) async {
      for (final id in ['a', 'b', 'c', 'd', 'e', 'm', 'n', 'o', 'p', 'q', 'r']) {
        await tx.putSeries(LibrarySeriesRecord(canonicalId: id, displayTitle: id,
            externalIds: {'bangumi': '93714'}, createdAt: now, updatedAt: now));
      }
      var seq = 0;
      for (final (from, to) in [('a', 'b'), ('b', 'c'), ('m', 'n'), ('o', 'p')]) {
        await tx.appendOverride(IdentityOverride(overrideId: from, sequence: ++seq,
            kind: IdentityOverrideKind.merge, fromSeriesId: from, toSeriesId: to, createdAt: now));
      }
      const path = 'media/番剧/第一季/01.mkv';
      await tx.putEndpoint(MediaSourceEndpoint(endpointId: 'local', kind: MediaSourceKind.localFile,
          displayName: 'local', baseUri: Uri.directory(data.rootPath)));
      await tx.putSourceItem(SourceItemRef(endpointId: 'local', providerItemId: 'file',
          kind: MediaSourceKind.localFile, locator: path, seriesCanonicalId: 'r', episodeKey: 's01e01'));
      for (final scope in ['m', 'series:q', ManualBangumiSeriesBinding.buildScopeKey(
          seriesFolderKey: 'media/番剧/第一季')]) {
        await tx.setManualBangumiBinding(scope, ManualBangumiSeriesBinding(
            seriesScopeKey: scope, bangumiSubjectId: 93714, bangumiChineseTitle: '手动',
            updatedAtUtcIso: now.toIso8601String()));
      }
      await tx.setDisplayOverride('p', '自定义');
      final folderScope = ManualBangumiSeriesBinding.buildScopeKey(
          seriesFolderKey: 'media/番剧/第一季');
      await tx.setDisplayOverride(folderScope, '同一路径');
      expect(await tx.findSharedAutoBangumiIds(), {'93714': ['c', 'd', 'e', 'p']});
      expect(await tx.findSharedAutoBangumiIds(minSeriesCount: 5), isEmpty);
      expect(await tx.findSharedAutoBangumiIds(minSeriesCount: 4),
          {'93714': ['c', 'd', 'e', 'p']});
      for (final id in ['m', 'n', 'o', 'p', 'q', 'r']) {
        expect(await patch(tx, id), isFalse, reason: id);
      }
      expect(await tx.resetAutoMatchedBangumiMetadata(updatedAt: now), 5);
      for (final row in (await tx.series()).where((s) => 'mnopqr'.contains(s.canonicalId))) {
        expect(row.externalIds['bangumi'], '93714');
        expect(row.displayTitle, row.canonicalId);
      }
      expect(await tx.displayOverrides(), {'p': '自定义', folderScope: '同一路径'});
      expect(await tx.manualBangumiBindings(), hasLength(3));
      expect(await tx.overrides(), hasLength(4));
    });
  });
}
