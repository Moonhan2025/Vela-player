import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/danmaku/danmaku_layout_engine.dart';
import 'package:vela_desktop/src/danmaku/danmaku_parser.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/playback/libmpv_plan_b_player_backend.dart';
import 'package:vela_desktop/src/quality/animejanai_quality_engine.dart';

void main() {
  test('development Release finds ancestor config and prefers exe sibling', () async {
    final sandbox = await Directory.systemTemp.createTemp('vela-runtime-');
    addTearDown(() => sandbox.delete(recursive: true));
    final project = p.join(sandbox.path, 'checkout');
    final app = p.join(project, 'apps', 'vela_desktop');
    final release = p.join(app, 'build', 'windows', 'x64', 'runner', 'Release');
    final exe = p.join(release, 'vela_desktop.exe');
    final cwd = p.join(sandbox.path, 'unrelated', 'subdirectory');
    await Directory(cwd).create(recursive: true);

    Future<File> writeConfig(String dir, String hwdec) async {
      final file = File(p.join(dir, VelaRuntimeConfig.fileName));
      await file.parent.create(recursive: true);
      return file.writeAsString(jsonEncode({'defaultHwdec': hwdec}));
    }

    VelaRuntimeConfig load() => VelaRuntimeConfig.load(
      resolvedExecutable: exe,
      workingDirectory: cwd,
    );

    final ancestor = await writeConfig(app, 'developer');
    expect(load().sourcePath, VelaRuntimeConfig.normalizePath(ancestor.path));
    expect(load().defaultHwdec, 'developer');

    final fromCwd = await writeConfig(p.dirname(cwd), 'cwd');
    expect(load().sourcePath, VelaRuntimeConfig.normalizePath(fromCwd.path));

    final packaged = await writeConfig(release, 'portable');
    expect(load().sourcePath, VelaRuntimeConfig.normalizePath(packaged.path));
    expect(load().defaultHwdec, 'portable');
  });

  test('VelaRuntimeConfig.load tolerates wrong-typed text fields without dropping valid neighbors', () async {
    final sandbox = await Directory.systemTemp.createTemp('vela-runtime-types-');
    addTearDown(() => sandbox.delete(recursive: true));
    final exe = p.join(sandbox.path, 'vela_desktop.exe');
    final cfgFile = File(p.join(sandbox.path, VelaRuntimeConfig.fileName));
    final relConf = await File(p.join(sandbox.path, 'rel.conf')).writeAsString('[global]\n');
    final relLog = await File(p.join(sandbox.path, 'rel.log')).writeAsString('');
    VelaRuntimeConfig load() => VelaRuntimeConfig.load(resolvedExecutable: exe, workingDirectory: sandbox.path);
    Future<List<int>> write(Object payload) async {
      final bytes = utf8.encode(payload is String ? payload : jsonEncode(payload));
      await cfgFile.writeAsBytes(bytes);
      return bytes;
    }

    final reproBytes = await write({'ajiRuntimeRoot': 42, 'defaultHwdec': 'nvdec'});
    expect(load().defaultHwdec, 'nvdec');
    expect(cfgFile.readAsBytesSync(), reproBytes);

    await write(<String, Object?>{});
    final base = load();
    const fields = ['ajiRuntimeRoot', 'animejanaiConfPath', 'danmuApiLauncherPath', 'danmuApiEndpoint', 'defaultHwdec', 'defaultMediaDir', 'mpvLogFile', 'mpvLogLevel'];
    String read(VelaRuntimeConfig c, String k) => switch (k) {
      'ajiRuntimeRoot' => c.ajiRuntimeRoot, 'animejanaiConfPath' => c.animejanaiConfPath,
      'danmuApiLauncherPath' => c.danmuApiLauncherPath, 'danmuApiEndpoint' => c.danmuApiEndpoint,
      'defaultHwdec' => c.defaultHwdec, 'defaultMediaDir' => c.defaultMediaDir,
      'mpvLogFile' => c.mpvLogFile, _ => c.mpvLogLevel.name,
    };
    for (final field in fields) {
      final nk = field == 'defaultHwdec' ? 'defaultMediaDir' : 'defaultHwdec';
      final nv = field == 'defaultHwdec' ? 'neighbor-media' : 'custom-hwdec';
      for (final bad in <Object?>[42, true, <Object?>[], <String, Object?>{}, null, '']) {
        final raw = await write(<String, Object?>{field: bad, nk: nv});
        final cfg = load();
        expect(read(cfg, field), read(base, field), reason: '$field=$bad');
        expect(read(cfg, nk), nv, reason: '$field=$bad neighbor');
        expect(cfgFile.readAsBytesSync(), raw);
      }
    }
    await write({'animejanaiConfPath': 'rel.conf', 'mpvLogFile': 'rel.log', 'defaultHwdec': 'd3d11va', 'mpvLogLevel': 'debug'});
    final ok = load();
    expect(ok.animejanaiConfPath, VelaRuntimeConfig.normalizePath(relConf.path));
    expect(ok.mpvLogFile, VelaRuntimeConfig.normalizePath(relLog.path));
    expect([ok.defaultHwdec, ok.mpvLogLevel], ['d3d11va', BackendLogLevel.debug]);
    await write('{invalid');
    expect(load().defaultHwdec, base.defaultHwdec);
  });

  group('AnimeJaNaiQualityEngine', () {
    test('parses slots, RIFE flags, and skips unconfigured profiles', () {
      const conf = '''
[global]
config_version=3
backend=TensorRT

[slot_1]
profile_name=HD Upscale + RIFE 2x
chain_1_min_resolution=960x540
chain_1_max_resolution=1920x1080
chain_1_upscale=yes
chain_1_model_1_name=2x_AnimeJaNai_HD_V3.1_Balanced
chain_1_rife=yes
chain_1_rife_factor_numerator=2
chain_1_rife_factor_denominator=1

[slot_3]
profile_name=V3.1Sharp1 Balanced
chain_1_upscale=yes
chain_1_model_1_name=2x_AnimeJaNai_HD_V3.1Sharp1_Balanced
chain_1_rife=no

[slot_4]
profile_name=New Profile
''';
      final slots = AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(conf);
      expect(slots, hasLength(2));
      expect(slots[0].slotIndex, 1);
      expect(slots[0].tier, QualityTier.flagship);
      expect(slots[0].usesRife, isTrue);
      expect(slots[0].rifeFactor, 2.0);
      expect(slots[1].slotIndex, 3);
      expect(slots[1].tier, QualityTier.upscaleOnly);
      expect(slots[1].usesRife, isFalse);
    });

    test('flags test-only models as experimental', () {
      const conf = '''
[global]
config_version=3
backend=TensorRT

[slot_1]
profile_name=HD Upscale
chain_1_upscale=yes
chain_1_model_1_name=2x_AnimeJaNai_HD_V3.1_Balanced

[slot_2]
profile_name=SVFI V2 Compact 2x
chain_1_upscale=yes
chain_1_model_1_name=AnimeJaNai_V2_Compact_2x_nc_test_only
''';
      final slots = AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(conf);
      expect(slots, hasLength(2));
      expect(slots[0].isExperimental, isFalse);
      expect(slots[1].isExperimental, isTrue);
    });

    test('hot-switches slots, binds RIFE sync policy, and self-heals on vf failure', () async {
      final tempDir = await Directory.systemTemp.createTemp('vela_aji_test_');
      addTearDown(() => tempDir.delete(recursive: true));

      final dllFile = File(p.join(tempDir.path, 'aji.dll'))..writeAsStringSync('stub');
      final confFile = File(p.join(tempDir.path, 'animejanai.conf'))
        ..writeAsStringSync('''
[global]
backend=TensorRT
[slot_1]
profile_name=Flagship
chain_1_upscale=yes
chain_1_rife=yes
[slot_3]
profile_name=Upscale
chain_1_upscale=yes
chain_1_rife=no
''');

      final backend = _FakeQualityPlayerBackend();
      final engine = AnimeJaNaiQualityEngine(backend: backend);
      addTearDown(engine.dispose);

      final slots = await engine.loadProfile(
        QualityRuntimeConfig(
          ajiDllPath: dllFile.path,
          animejanaiConfPath: confFile.path,
          modelDir: tempDir.path,
          rifeModelDir: tempDir.path,
          statsLogPath: p.join(tempDir.path, 'stats.log'),
        ),
      );
      expect(slots.map((s) => s.slotIndex), <int>[0, 1, 3]);

      await engine.attachInitialFilter(initialSlot: 0);
      expect(engine.isFilterAttached, isTrue);
      expect(backend.properties['video-sync'], 'display-resample');

      final res1 = await engine.switchSlot(1);
      expect(res1.succeeded, isTrue);
      expect(res1.rebuiltFilterChain, isFalse);
      expect(backend.commands.last, <String>['vf-command', 'aji', 'slot', '1']);
      expect(backend.properties['video-sync'], 'audio');
      expect(backend.properties['interpolation'], 'no');

      final before = backend.propertyWrites;
      expect((await engine.switchSlot(1)).succeeded, isTrue);
      expect(backend.propertyWrites,before,reason:'unchanged RIFE should not rewrite sync');
      await dllFile.rename(p.join(tempDir.path,'moved'));
      expect((await engine.switchSlot(1)).succeeded,isTrue,reason:'use session DLL check');
      await File(p.join(tempDir.path,'moved')).rename(dllFile.path);

      // Simulate mpv disabling filter aji and verify self-healing rebuild.
      backend.emitLog(
        BackendLogEntry(
          level: BackendLogLevel.error,
          prefix: 'vf',
          message: 'Disabling filter aji because it has failed.',
          timestamp: DateTime.now(),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(engine.isFilterFailed, isTrue);

      final res3 = await engine.switchSlot(3);
      expect(res3.succeeded, isTrue);
      expect(res3.rebuiltFilterChain, isTrue);
      expect(engine.isFilterFailed, isFalse);
      expect(backend.properties['video-sync'], 'display-resample');
      expect(backend.properties['interpolation'], 'yes');
      expect(backend.properties['tscale'], 'oversample');
    });
  });

  group('DanmakuParser & VelaDanmakuPipeline', () {
    test('parses XML, computes 120-segment heatmap, queries window, and persists sent comment', () async {
      final tempDir = await Directory.systemTemp.createTemp('vela_dm_test_');
      addTearDown(() => tempDir.delete(recursive: true));

      final xmlFile = File(p.join(tempDir.path, 'ep01.xml'))
        ..writeAsStringSync('''
<?xml version="1.0" encoding="utf-8"?>
<i>
  <d p="1.50,1,25,16777215">前排打卡</d>
  <d p="2.00,1,25,16777215">前排打卡</d>
  <d p="12.00,5,25,16478873">名场面高能</d>
  <d p="45.00,4,25,44783">完结撒花</d>
</i>
''');

      final pipeline = VelaDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user-danmaku'),
      );
      addTearDown(pipeline.dispose);

      final loaded = await pipeline.loadForEpisode(
        episodeKey: 'test-ep01',
        localSidecarPath: xmlFile.path,
        mediaDuration: const Duration(seconds: 60),
        querySidecarApi: false,
      );

      // Duplicate '前排打卡' within 1s is merged cleanly -> 3 comments remain.
      expect(loaded.totalMergedCount, 3);
      expect(loaded.densityBuckets, hasLength(120));

      final windowAt12 = pipeline.queryWindow(
        const Duration(seconds: 13),
        lookbehind: const Duration(seconds: 3),
        lookahead: const Duration(milliseconds: 500),
      );
      expect(windowAt12.map((c) => c.text), <String>['名场面高能']);

      // Shift source offset +5s and verify queryWindow shifts accordingly.
      await pipeline.setSourceOffset('local_sidecar', const Duration(seconds: 5));
      expect(
        pipeline.queryWindow(
          const Duration(seconds: 17),
          lookbehind: const Duration(seconds: 1),
        ).map((c) => c.text),
        <String>['名场面高能'],
      );

      // Send a user comment and verify local persistence across reload.
      final sent = await pipeline.sendComment(
        const DanmakuSendRequest(
          episodeKey: 'test-ep01',
          timestamp: Duration(seconds: 25),
          text: 'Vela 真 4K 丝滑！',
          colorArgb: 0xFF00AEEC,
        ),
      );
      expect(sent.persistedLocally, isTrue);

      final reloaded = await pipeline.loadForEpisode(
        episodeKey: 'test-ep01',
        mediaDuration: const Duration(seconds: 60),
        querySidecarApi: false,
      );
      expect(
        reloaded.sources.any((s) => s.sourceId == 'user_local'),
        isTrue,
      );
      expect(
        pipeline.queryWindow(
          const Duration(seconds: 26),
          lookbehind: const Duration(seconds: 2),
        ).map((c) => c.text),
        contains('Vela 真 4K 丝滑！'),
      );

      final jsonParsed = DanmakuParser.parseJson(
        '{"comments":[{"p":"3.50,1,16777215","m":"JSON测试"}]}',
        sourceId: 'json_test',
      );
      expect(jsonParsed, hasLength(1));
      expect(jsonParsed.single.text, 'JSON测试');
    });
  });

  group('LocalFileMediaSourceProvider', () {
    test('parses episode title/number and computes partial 16MB MD5', () async {
      final parsed = LocalFileMediaSourceProvider.parseTitleAndEpisode(
        '[LoliHouse] Frieren Beyond Journeys End - 01 [WebRip 1080p HEVC]',
      );
      expect(parsed.title, 'Frieren Beyond Journeys End');
      expect(parsed.episodeNumber, 1);

      final gbcParsed = LocalFileMediaSourceProvider.parseTitleAndEpisode(
        '[Sakurato] Girls Band Cry [01][HEVC-10bit 1080p AAC][CHS&CHT]',
      );
      expect(gbcParsed.title, 'Girls Band Cry');
      expect(gbcParsed.episodeNumber, 1);

      final aveParsed = LocalFileMediaSourceProvider.parseTitleAndEpisode(
        '[Up to 21°C] BanG Dream! Ave Mujica - 04 (Baha 1920x1080 AVC AAC MP4) [16982E4A]',
      );
      expect(aveParsed.title, 'BanG Dream! Ave Mujica');
      expect(aveParsed.episodeNumber, 4);

      final tempDir = await Directory.systemTemp.createTemp('vela_media_test_');
      addTearDown(() => tempDir.delete(recursive: true));
      final sampleFile = File(p.join(tempDir.path, 'Frieren S01E02.mkv'))
        ..writeAsBytesSync(<int>[1, 2, 3, 4, 5, 6]);

      final history = LocalWatchHistoryStore(
        stateFilePath: p.join(tempDir.path, 'state.json'),
      );
      final provider = LocalFileMediaSourceProvider(historyStore: history);
      final identity = await provider.resolveFromLocalFile(sampleFile.path);
      expect(identity, isNotNull);
      expect(identity!.series.title, 'Frieren');
      expect(identity.episodeIndex, 2);
      expect(identity.partialFileHash16Mb, hasLength(32));
    });
  });

  group('VRAM Subtitle Guard & DanmakuArray & Sidecar Search', () {
    test('LibmpvPlanBPlayerBackend probes optional VRAM guard options safely', () async {
      final applied = <String, String>{};
      final result = await LibmpvPlanBPlayerBackend.applyOptionalOptions(
        options: LibmpvPlanBPlayerBackend.vramSafeSubtitleOptions,
        supportsOption: (name) async => name != 'sub-present-guard-ms',
        applyOption: (name, value) async {
          applied[name] = value;
        },
      );
      expect(applied.containsKey('sub-gpu-raster'), isTrue);
      expect(applied.containsKey('sub-render-ahead-frames'), isTrue);
      expect(applied.containsKey('sub-ass-render-threads'), isTrue);
      expect(applied['sub-ass-render-threads'], '1');
      expect(applied.containsKey('sub-present-guard-ms'), isFalse);
      expect(result, equals(applied));
    });

    test('DanmakuArray detects catch-up collisions, caps lanes, and formats xN merges', () async {
      // Short slow comment at t=0 followed closely by long fast comment -> collides!
      expect(
        DanmakuLayoutEngine.rollingDanmakuCollides(
          previousStartTime: 0.0,
          previousEndTime: 11.0,
          previousLength: 60.0,
          previousVelocity: (1280 + 60) / 11.0,
          startTime: 1.0,
          velocity: (1280 + 500) / 11.0,
        ),
        isTrue,
      );
      // Equal velocity after clearing previous tail + gap -> does not collide.
      expect(
        DanmakuLayoutEngine.rollingDanmakuCollides(
          previousStartTime: 0.0,
          previousEndTime: 11.0,
          previousLength: 60.0,
          previousVelocity: 120.0,
          startTime: 1.5,
          velocity: 120.0,
        ),
        isFalse,
      );

      // High-density burst of 80 simultaneous comments obeys maxVisibleLanes & maxScreenDanmaku.
      final burst = List<DanmakuComment>.generate(
        80,
        (i) => DanmakuComment(
          id: 'c$i',
          sourceId: 's',
          timestamp: Duration(milliseconds: i * 10),
          text: 'Ave Mujica 高能弹幕 $i',
          mode: DanmakuMode.scrollRtl,
          colorArgb: 0xFFFFFFFF,
        ),
      );
      final laidOut = DanmakuLayoutEngine.layout(
        comments: burst,
        canvasWidth: 1280,
        canvasHeight: 720,
        measureWidth: (text, fs) => text.length * fs * 0.6,
        displayAreaFraction: 0.55,
        maxVisibleLanes: 6,
        maxScreenDanmaku: 20,
      );
      expect(laidOut.length, lessThanOrEqualTo(6));
      for (final item in laidOut) {
        expect(item.y + item.height, lessThanOrEqualTo(720 * 0.55 + 1.0));
      }

      // Duplicate merge tracking in pipeline produces x3 label & larger font.
      final tempDir = await Directory.systemTemp.createTemp('vela_merge_test_');
      addTearDown(() => tempDir.delete(recursive: true));
      final xmlFile = File(p.join(tempDir.path, 'burst.xml'))
        ..writeAsStringSync('''
<?xml version="1.0" encoding="utf-8"?>
<i>
  <d p="5.00,1,25,16777215">名场面</d>
  <d p="5.40,1,25,16777215">名场面</d>
  <d p="5.80,1,25,16777215">名场面</d>
</i>
''');
      final pipeline = VelaDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user-dm'),
      );
      addTearDown(pipeline.dispose);
      final loaded = await pipeline.loadForEpisode(
        episodeKey: 'merge-ep',
        localSidecarPath: xmlFile.path,
        mediaDuration: const Duration(seconds: 60),
        querySidecarApi: false,
      );
      expect(loaded.totalMergedCount, 1);
      final rep = pipeline.mergedComments.single;
      expect(pipeline.mergeCountFor(rep.id), 3);
      expect(rep.text, '名场面 ×3');
      expect(pipeline.hasFormattedBurst(rep.id), isTrue);
      expect(DanmakuLayoutEngine.formatMergedText('名场面', 3), '名场面x3');
    });

    test('DanmuApiSidecarClient searches anime and fetches bangumi episodes', () async {
      http.Response jsonUtf8(String body) => http.Response.bytes(
            utf8.encode(body),
            200,
            headers: const <String, String>{
              'content-type': 'application/json; charset=utf-8',
            },
          );

      final mockHttp = MockClient((request) async {
        if (request.url.path.endsWith('/api/v2/search/anime')) {
          return jsonUtf8(
            '{"animes":[{"bangumiId":"1186527818","animeTitle":"Ave Mujica","typeDescription":"动漫","episodeCount":13}]}',
          );
        }
        if (request.url.path.endsWith('/api/v2/bangumi/1186527818')) {
          return jsonUtf8(
            '{"bangumi":{"episodes":[{"episodeId":10069,"episodeNumber":"4","episodeTitle":"第4话"}]}}',
          );
        }
        if (request.url.path.endsWith('/api/v2/comment/10069')) {
          return jsonUtf8(
            '{"comments":[{"p":"10.5,1,16777215","m":"神回"}]}',
          );
        }
        return http.Response('{}', 404);
      });

      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321/87654321',
        httpClient: mockHttp,
      );
      addTearDown(client.dispose);

      final animes = await client.searchAnime('Ave Mujica');
      expect(animes, hasLength(1));
      expect(animes.single.bangumiId, '1186527818');

      final episodes = await client.fetchBangumiEpisodes('1186527818');
      expect(episodes, hasLength(1));
      expect(episodes.single.parsedEpisodeNumber, 4);

      final comments = await client.fetchCommentsByEpisodeId(
        10069,
        sourceId: 'danmu_api',
      );
      expect(comments, hasLength(1));
      expect(comments.single.text, '神回');
    });

    test('DanmuApiSidecarClient prefers the richest pool across servers and maps absolute episodes', () async {
      http.Response jsonUtf8(String body) => http.Response.bytes(
            utf8.encode(body),
            200,
            headers: const <String, String>{
              'content-type': 'application/json; charset=utf-8',
            },
          );

      String bangumiJson(int firstId, int firstNumber, int count) {
        final episodes = List<String>.generate(
          count,
          (i) =>
              '{"episodeId":${firstId + i},"episodeNumber":"${firstNumber + i}","episodeTitle":"第${firstNumber + i}话"}',
        ).join(',');
        return '{"bangumi":{"episodes":[$episodes]}}';
      }

      const local = 'http://127.0.0.1:9321/87654321';
      const proxy = 'https://danmaku.example.test';

      final mockHttp = MockClient((request) async {
        final path = request.url.path;
        final host = request.url.host;
        if (path.endsWith('/api/v2/match')) {
          return jsonUtf8('{"isMatched":false,"matches":[]}');
        }
        if (path.endsWith('/api/v2/search/anime')) {
          final keyword = request.url.queryParameters['keyword'] ?? '';
          if (!keyword.toLowerCase().contains('koori')) {
            return jsonUtf8('{"animes":[]}');
          }
          if (host == '127.0.0.1') {
            return jsonUtf8(
              '{"animes":['
              '{"bangumiId":"535669","animeTitle":"冰之城墙(2026)【TV动画】from animeko","aliases":["Koori no Jouheki"],"episodeCount":14,"source":"animeko"},'
              '{"bangumiId":"665390","animeTitle":"冰之城墙 第二季(2026)【TV动画】from animeko","aliases":["Koori no Jouheki 2nd Season"],"episodeCount":13,"source":"animeko"}'
              ']}',
            );
          }
          return jsonUtf8(
            '{"animes":['
            '{"bangumiId":"19139","animeTitle":"冰之城墙","episodeCount":14},'
            '{"bangumiId":"20168","animeTitle":"冰之城墙 第二季","episodeCount":13}'
            ']}',
          );
        }
        if (path.endsWith('/api/v2/bangumi/535669')) {
          // SP/OVA entries inflate the array; official episodeCount stays 14.
          return jsonUtf8(bangumiJson(100000001, 1, 16));
        }
        if (path.endsWith('/api/v2/bangumi/665390')) {
          // animeko keeps absolute numbering in season 2 (15..27).
          return jsonUtf8(bangumiJson(200000015, 15, 13));
        }
        if (path.endsWith('/api/v2/bangumi/19139')) {
          return jsonUtf8(bangumiJson(300000001, 1, 14));
        }
        if (path.endsWith('/api/v2/bangumi/20168')) {
          return jsonUtf8(bangumiJson(201680001, 1, 13));
        }
        if (path.endsWith('/api/v2/comment/200000020')) {
          return jsonUtf8(
            '{"comments":[{"p":"1,1,16777215","m":"weak-match"}]}',
          );
        }
        if (path.endsWith('/api/v2/comment/201680006')) {
          final comments = List<String>.generate(
            25,
            (i) => '{"p":"${i + 1}.5,1,16777215","m":"rich-$i"}',
          ).join(',');
          return jsonUtf8('{"comments":[$comments]}');
        }
        if (path.endsWith('/api/v2/comment/201680004')) {
          // Wrong-episode pool (absolute 20 mis-mapped to local 4); must lose
          // against the number-verified season-2 episode 6 even if richer.
          final comments = List<String>.generate(
            40,
            (i) => '{"p":"${i + 1}.5,1,16777215","m":"wrong-ep-$i"}',
          ).join(',');
          return jsonUtf8('{"comments":[$comments]}');
        }
        return jsonUtf8('{"comments":[]}');
      });

      final client = DanmuApiSidecarClient(
        baseEndpoint: local,
        serverEndpoints: const <DanmuServer>[
          (url: proxy, label: '弹弹play'),
        ],
        httpClient: mockHttp,
      );
      addTearDown(client.dispose);

      final result = await client.matchAndFetch(
        sourceId: 'danmu_api',
        fileName:
            '[SweetSub&LoliHouse] Koori no Jouheki - 20 [WebRip 1080p].mkv',
        fileHash16Mb: 'aa',
        fileSizeBytes: 123,
        videoDurationSeconds: 1420,
        fallbackTitle: 'Koori no Jouheki',
        fallbackEpisodeNumber: 20,
      );

      expect(result, isNotNull);
      // Absolute 20 = season 2 episode 6 on the dandanplay server; its pool
      // (25) must beat the animeko absolute-20 entry (1).
      expect(result!.episodeId, 201680006);
      expect(result.comments, hasLength(25));
      expect(result.serverUrl, proxy);
    });
  });

  group('Local playlist', () {
    test('naturally orders episode filenames', () {
      expect(
        LocalFileMediaSourceProvider.naturalCompare(
          'Koori no Jouheki - 2 [WebRip].mkv',
          'Koori no Jouheki - 10 [WebRip].mkv',
        ),
        lessThan(0),
      );
      expect(
        LocalFileMediaSourceProvider.naturalCompare('第2话.mkv', '第10话.mkv'),
        lessThan(0),
      );
      expect(
        LocalFileMediaSourceProvider.naturalCompare('EP10.mkv', 'EP10.MKV'),
        0,
      );
    });

    test('scans sibling videos in natural order and ignores non-video', () async {
      final tempDir = await Directory.systemTemp.createTemp('vela_playlist_');
      addTearDown(() => tempDir.delete(recursive: true));
      for (final name in <String>['EP10.mkv', 'EP2.mkv', 'note.txt']) {
        File(p.join(tempDir.path, name)).writeAsStringSync('');
      }
      Directory(p.join(tempDir.path, 'sub')).createSync();

      final provider = LocalFileMediaSourceProvider(
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      final paths = await provider.listSiblingVideoPaths(
        p.join(tempDir.path, 'EP10.mkv'),
      );
      expect(paths, hasLength(2));
      expect(p.basename(paths.first), 'EP2.mkv');
      expect(p.basename(paths.last), 'EP10.mkv');
    });
  });
}

class _FakeQualityPlayerBackend implements PlayerBackend {
  final _stateController = StreamController<PlaybackState>.broadcast();
  final _telemetryController = StreamController<PlaybackTelemetry>.broadcast();
  final _logController = StreamController<BackendLogEntry>.broadcast();

  int propertyWrites = 0;
  final Map<String, String> properties = <String, String>{};
  final List<List<String>> commands = <List<String>>[];

  void emitLog(BackendLogEntry entry) => _logController.add(entry);

  @override
  NativeVideoSurfaceHost get surfaceHost => throw UnimplementedError();

  @override
  PlaybackState get currentState =>
      const PlaybackState(status: PlaybackStatus.playing, currentUri: 'test.mkv');

  @override
  Stream<PlaybackState> get stateStream => _stateController.stream;

  @override
  Stream<PlaybackTelemetry> get telemetryStream => _telemetryController.stream;

  @override
  Stream<BackendLogEntry> get logStream => _logController.stream;

  @override
  Future<void> initialize(PlayerBackendConfig config) async {}

  @override
  Future<void> open(MediaOpenRequest request) async {}

  @override
  Future<void> play() async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> togglePlayPause() async {}

  @override
  Future<void> seek(Duration position, {bool exact = false}) async {}

  @override
  Future<void> setRate(double rate) async {}

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setMuted(bool muted) async {}

  @override
  Future<void> selectTrack(TrackType type, String trackId) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> setEngineProperty(String name, String value) async {
    propertyWrites++;
    properties[name] = value;
  }

  @override
  Future<String?> getEngineProperty(String name) async => properties[name];

  @override
  Future<void> sendEngineCommand(List<String> command) async {
    commands.add(command);
  }

  @override
  Future<void> dispose() async {
    await _stateController.close();
    await _telemetryController.close();
    await _logController.close();
  }
}
