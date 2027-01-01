import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/quality/animejanai_quality_engine.dart';

void main() {
  group('parseAnimeJaNaiConf multi-chain', () {
    test('parses a chain_2-only slot (chain_1 absent)', () {
      const conf = '''
[global]
backend=TensorRT
[slot_2]
profile_name=Chain2 Only
chain_2_min_resolution=960x540
chain_2_max_resolution=1920x1080
chain_2_upscale=yes
chain_2_model_1_name=2x_Model_Chain2
chain_2_rife=no
''';
      final slots = AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(conf);
      expect(slots, hasLength(1));
      expect(slots[0].slotIndex, 2);
      expect(slots[0].name, 'Chain2 Only');
      expect(slots[0].usesUpscale, isTrue);
      expect(slots[0].usesRife, isFalse);
      expect(slots[0].tier, QualityTier.upscaleOnly);
      expect(slots[0].minResolution, '960x540');
      expect(slots[0].maxResolution, '1920x1080');
    });

    test('chain_2 rife=yes drives usesRife and the RIFE factor', () {
      const conf = '''
[slot_1]
profile_name=Upscale then RIFE
chain_1_upscale=yes
chain_1_model_1_name=2x_Model
chain_1_rife=no
chain_2_rife=yes
chain_2_rife_factor_numerator=3
chain_2_rife_factor_denominator=1
''';
      final slots = AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(conf);
      expect(slots, hasLength(1));
      expect(slots[0].usesRife, isTrue);
      expect(slots[0].usesUpscale, isTrue);
      expect(slots[0].tier, QualityTier.flagship);
      expect(slots[0].rifeFactor, 3.0);
    });

    test('chain_1+chain_2 mixed flags and resolution aggregate across chains', () {
      const conf = '''
[slot_1]
profile_name=Mixed
chain_1_upscale=yes
chain_1_model_1_name=2x_Model
chain_1_rife=no
chain_1_min_resolution=960x540
chain_1_max_resolution=1920x1080
chain_2_upscale=no
chain_2_rife=yes
chain_2_min_resolution=0x0
chain_2_max_resolution=3840x2160
''';
      final slots = AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(conf);
      expect(slots, hasLength(1));
      expect(slots[0].usesUpscale, isTrue);
      expect(slots[0].usesRife, isTrue);
      expect(slots[0].tier, QualityTier.flagship);
      // Smallest declared lower bound / largest declared upper bound win.
      expect(slots[0].minResolution, '960x540');
      expect(slots[0].maxResolution, '3840x2160');
    });

    test('max aggregation skips unset 0x0 upper bounds in either order', () {
      const unsetFirst = '''
[slot_1]
profile_name=Unset First
chain_1_upscale=yes
chain_1_model_1_name=2x_Model
chain_1_max_resolution=0x0
chain_2_max_resolution=1920x1080
''';
      const unsetLast = '''
[slot_1]
profile_name=Unset Last
chain_1_upscale=yes
chain_1_model_1_name=2x_Model
chain_1_max_resolution=1920x1080
chain_2_max_resolution=0x0
''';
      const malformedLast = '''
[slot_1]
profile_name=Malformed Last
chain_1_upscale=yes
chain_1_model_1_name=2x_Model
chain_1_max_resolution=1920x1080
chain_2_max_resolution=not_a_size
''';
      for (final conf in <String>[unsetFirst, unsetLast, malformedLast]) {
        final slots = AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(conf);
        expect(slots, hasLength(1));
        // An unset/malformed upper bound must never beat a real one,
        // regardless of chain order (no `≤0x0` OSD regression).
        expect(slots[0].maxResolution, '1920x1080');
      }
    });

    test('max stays unset when every chain leaves the upper bound unset', () {
      const conf = '''
[slot_1]
profile_name=All Unset
chain_1_upscale=yes
chain_1_model_1_name=2x_Model
chain_1_max_resolution=0x0
chain_2_max_resolution=0x0
''';
      final slots = AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(conf);
      expect(slots, hasLength(1));
      expect(slots[0].maxResolution, isNull);
    });

    test('chain flags accept only yes/true, matching the lua sync script', () {
      const conf = '''
[slot_1]
profile_name=Numeric Flags
chain_1_upscale=1
chain_1_model_1_name=2x_Model
chain_1_rife=1
''';
      final slots = AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(conf);
      expect(slots, hasLength(1));
      // `1` is not a yes value in animejanai_rife_sync.lua; the Dart parser
      // must not enable RIFE (and the audio-sync coupling) behind its back.
      expect(slots[0].usesUpscale, isFalse);
      expect(slots[0].usesRife, isFalse);
      expect(slots[0].tier, QualityTier.custom);
      expect(slots[0].rifeFactor, 1.0);
    });

    test('YES/True stay accepted case-insensitively', () {
      const conf = '''
[slot_1]
profile_name=Mixed Case
chain_1_upscale=YES
chain_1_model_1_name=2x_Model
chain_1_rife=True
''';
      final slots = AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(conf);
      expect(slots, hasLength(1));
      expect(slots[0].usesUpscale, isTrue);
      expect(slots[0].usesRife, isTrue);
      expect(slots[0].tier, QualityTier.flagship);
    });

    test('unknown chain numbers such as chain_7 are parsed like any chain', () {
      const conf = '''
[slot_3]
profile_name=Chain7
chain_7_upscale=yes
chain_7_model_1_name=2x_Model7
chain_7_rife=yes
chain_7_rife_factor_numerator=2
chain_7_rife_factor_denominator=1
''';
      final slots = AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(conf);
      expect(slots, hasLength(1));
      expect(slots[0].slotIndex, 3);
      expect(slots[0].usesUpscale, isTrue);
      expect(slots[0].usesRife, isTrue);
      expect(slots[0].rifeFactor, 2.0);
    });

    test('rife-only chain yields interpolationOnly tier', () {
      const conf = '''
[slot_1]
profile_name=RIFE Only
chain_1_upscale=no
chain_1_rife=yes
''';
      final slots = AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(conf);
      expect(slots, hasLength(1));
      expect(slots[0].tier, QualityTier.interpolationOnly);
      expect(slots[0].usesUpscale, isFalse);
      expect(slots[0].usesRife, isTrue);
    });

    test('empty New Profile placeholders and chain-less sections stay skipped', () {
      const conf = '''
[slot_4]
profile_name=New Profile
[slot_5]
profile_name=Also Empty
chain_1_rife=no
chain_1_upscale=no
chain_1_model_1_name=
''';
      expect(AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(conf), isEmpty);
    });

    test('malformed lines and missing key values degrade safely', () {
      const conf = '''
[slot_1]
profile_name=Degraded
this line has no equals sign
=missingkey
chain_1_upscale=yes
chain_1_model_1_name=2x_Model
chain_1_rife=yes
chain_1_rife_factor_numerator=not_a_number
chain_1_rife_factor_denominator=0
''';
      final slots = AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(conf);
      expect(slots, hasLength(1));
      expect(slots[0].usesRife, isTrue);
      // Bad numerator falls back to 2, zero denominator disables the ratio.
      expect(slots[0].rifeFactor, 1.0);
      expect(slots[0].minResolution, isNull);
      expect(slots[0].maxResolution, isNull);
    });

    test('test-only model on any chain flags the slot experimental', () {
      const conf = '''
[slot_1]
profile_name=Normal Name
chain_1_upscale=yes
chain_1_model_1_name=2x_Model
chain_2_rife=yes
chain_2_model_1_name=rife_test_only
''';
      final slots = AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(conf);
      expect(slots, hasLength(1));
      expect(slots[0].isExperimental, isTrue);
    });

    test('single-chain slots keep the exact legacy values', () {
      const conf = '''
[slot_2]
profile_name=SVFI V2 Compact 2x
chain_1_min_resolution=0x0
chain_1_max_resolution=1920x1080
chain_1_upscale=yes
chain_1_model_1_name=AnimeJaNai_V2_Compact_2x_nc_test_only
chain_1_rife=no
''';
      final slots = AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(conf);
      expect(slots, hasLength(1));
      expect(slots[0].minResolution, '0x0');
      expect(slots[0].maxResolution, '1920x1080');
      expect(slots[0].isExperimental, isTrue);
      expect(slots[0].rifeFactor, 1.0);
    });
  });

  group('RifeSyncPolicy follows any-chain rife flag', () {
    test('slot with chain_2_rife=yes activates video-sync=audio coupling', () async {
      final tempDir = await Directory.systemTemp.createTemp('vela_aji_chain2_');
      addTearDown(() => tempDir.delete(recursive: true));
      final dllFile = File(p.join(tempDir.path, 'aji.dll'))
        ..writeAsStringSync('stub');
      final confFile = File(p.join(tempDir.path, 'animejanai.conf'))
        ..writeAsStringSync('''
[global]
backend=TensorRT
[slot_1]
profile_name=Chain2 RIFE
chain_1_upscale=yes
chain_1_model_1_name=2x_Model
chain_1_rife=no
chain_2_rife=yes
''');

      final backend = _FakeChainPlayerBackend();
      final engine = AnimeJaNaiQualityEngine(backend: backend);
      addTearDown(engine.dispose);

      await engine.loadProfile(
        QualityRuntimeConfig(
          ajiDllPath: dllFile.path,
          animejanaiConfPath: confFile.path,
          modelDir: tempDir.path,
          rifeModelDir: tempDir.path,
          statsLogPath: p.join(tempDir.path, 'stats.log'),
        ),
      );
      await engine.attachInitialFilter(initialSlot: 0);
      expect(backend.properties['video-sync'], 'display-resample');

      final res = await engine.switchSlot(1);
      expect(res.succeeded, isTrue);
      // Hot switch must stay on vf-command, never rebuild.
      expect(backend.commands.last, <String>['vf-command', 'aji', 'slot', '1']);
      expect(res.rebuiltFilterChain, isFalse);
      expect(backend.properties['video-sync'], 'audio');
      expect(backend.properties['interpolation'], 'no');

      final back = await engine.switchSlot(0);
      expect(back.succeeded, isTrue);
      expect(backend.properties['video-sync'], 'display-resample');
      expect(backend.properties['interpolation'], 'yes');
      expect(backend.properties['tscale'], 'oversample');
    });

    test(
      'suppresses vf-command when no media is loaded and applies on reassertAfterMediaOpen',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('vela_aji_idle_');
        addTearDown(() => tempDir.delete(recursive: true));
        final dllFile = File(p.join(tempDir.path, 'aji.dll'))
          ..writeAsStringSync('stub');
        final confFile = File(p.join(tempDir.path, 'animejanai.conf'))
          ..writeAsStringSync('''
[global]
backend=TensorRT
[slot_2]
profile_name=Balanced
chain_1_upscale=yes
chain_1_model_1_name=2x_Model
chain_1_rife=no
''');

        final backend = _FakeChainPlayerBackend()..hasMedia = false;
        final engine = AnimeJaNaiQualityEngine(backend: backend);
        addTearDown(engine.dispose);

        await engine.loadProfile(
          QualityRuntimeConfig(
            ajiDllPath: dllFile.path,
            animejanaiConfPath: confFile.path,
            modelDir: tempDir.path,
            rifeModelDir: tempDir.path,
            statsLogPath: p.join(tempDir.path, 'stats.log'),
          ),
        );
        await engine.attachInitialFilter(initialSlot: 0);
        final res = await engine.switchSlot(2);
        expect(res.succeeded, isTrue);
        expect(engine.activeSlot, 2);
        expect(backend.commands, isEmpty);

        // Once media opens, reassertAfterMediaOpen sends vf-command cleanly.
        backend.hasMedia = true;
        await engine.reassertAfterMediaOpen();
        expect(backend.commands.single, <String>[
          'vf-command',
          'aji',
          'slot',
          '2',
        ]);
      },
    );
  });
}

class _FakeChainPlayerBackend implements PlayerBackend {
  final _stateController = StreamController<PlaybackState>.broadcast();
  final _telemetryController = StreamController<PlaybackTelemetry>.broadcast();
  final _logController = StreamController<BackendLogEntry>.broadcast();

  final Map<String, String> properties = <String, String>{};
  final List<List<String>> commands = <List<String>>[];
  bool hasMedia = true;

  @override
  NativeVideoSurfaceHost get surfaceHost => throw UnimplementedError();

  @override
  PlaybackState get currentState => hasMedia
      ? const PlaybackState(status: PlaybackStatus.playing, currentUri: 'test.mkv')
      : const PlaybackState(status: PlaybackStatus.idle);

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