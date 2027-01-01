import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/enhancement_coordinator.dart';
import 'package:vela_desktop/src/playback/libmpv_plan_b_player_backend.dart';
import 'package:vela_desktop/src/quality/animejanai_quality_engine.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

import 'control_center_ui_test.dart' show ControlCenterFakePlayerBackend;

void main() {
  late _Backend backend;
  late AnimeJaNaiQualityEngine engine;

  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('vela-aji-recovery-');
    addTearDown(() => dir.delete(recursive: true));
    backend = _Backend();
    engine = AnimeJaNaiQualityEngine(backend: backend);
    addTearDown(backend.dispose);
    addTearDown(engine.dispose);
    final dll = await File(p.join(dir.path, 'aji.dll')).create();
    await engine.loadOverlayProfile(
      QualityRuntimeConfig(
        ajiDllPath: dll.path,
        animejanaiConfPath: p.join(dir.path, 'animejanai.conf'),
        modelDir: dir.path,
        rifeModelDir: dir.path,
        statsLogPath: p.join(dir.path, 'stats.log'),
      ),
      '''
[slot_1]
chain_1_upscale=yes
chain_1_rife=yes
[slot_2]
chain_1_upscale=yes
chain_1_rife=no
''',
    );
    await engine.attachInitialFilter();
    backend.filterWrites.clear();
  });

  test('an obsolete paused command leaves exact refresh to the final slot', () async {
    var seeks = 0;
    var current = true;
    backend.paused = true;
    backend.onCommand = () => current = false;
    backend.refresh = () async { seeks++; };
    await engine.switchSlotIfCurrent(1, () => current);
    expect(seeks, 0);
    backend.onCommand = null;
    expect((await engine.switchSlot(2)).succeeded, isTrue);
    expect(seeks, 1);
    expect(engine.activeSlot, 2);
  });

  for (final fail in [false, true]) {
    test('paused exact refresh restores decoder policy even on failure=$fail', () async {
      const key = 'hr-seek-framedrop';
      backend.paused = true;
      backend.properties[key] = 'no';
      String? observed;
      backend.refresh = () async {
        observed = backend.properties[key];
        if (fail) throw StateError('refresh rejected');
      };
      final result = await engine.switchSlot(2);
      expect(result.succeeded, !fail);
      expect(backend.properties[key], 'no');
      expect(observed, 'yes');
    });
  }

  test('only paused media gets an exact refresh, never EOF or buffering', () async {
    var seeks = 0;
    backend.refresh = () async { seeks++; };
    for (final status in [PlaybackStatus.completed, PlaybackStatus.buffering,
      PlaybackStatus.opening, PlaybackStatus.error]) {
      backend.status = status;
      expect((await engine.switchSlot(1)).succeeded, isTrue);
      expect(seeks, 0, reason: status.name);
    }
    backend.paused = true;
    await engine.switchSlot(2);
    expect(seeks, 1);
  });

  test('fatal CUDA errors block AJI retries, ordinary failures stay recoverable', () async {
    await engine.switchSlot(1);
    backend.emit('ffmpeg', 'CUDA_ERROR_OUT_OF_MEMORY');
    await pumpEventQueue();
    expect(engine.activeSlot, 1);
    expect(engine.isFilterFailed, isFalse);
    final fallback = engine.activeSlotStream.first;
    backend.emit('ffmpeg/video', 'CUDA_ERROR_ILLEGAL_ADDRESS: an illegal memory access was encountered');
    expect(engine.isFilterFailed, isTrue);
    backend.disable();
    await pumpEventQueue();
    expect(await fallback, 0);
    expect(engine.activeSlot, 0);
    expect(backend.properties['vf'], isEmpty);
    backend.filterWrites.clear();
    engine.clearFilterFailure();
    expect((await engine.switchSlot(1)).succeeded, isFalse);
    expect((await engine.rebuildFilterChain(2)).succeeded, isFalse);
    expect((await engine.switchSlot(0)).succeeded, isTrue);
    expect(backend.filterWrites.where((value) => value.isNotEmpty), isEmpty);
  });

  void expectFallback() {
    expect(engine.activeSlot, 0);
    expect(engine.isFilterFailed, isTrue);
    expect(engine.isFilterAttached, isFalse);
    expect(backend.properties['vf'], isEmpty);
    expect(backend.properties['video-sync'], 'display-resample');
    expect(backend.properties['interpolation'], 'yes');
    expect(backend.properties['tscale'], 'oversample');
  }

  test(
    'S0 to RIFE disable during command clears the filter and restores sync',
    () async {
      backend.onCommand = backend.disable;
      expect((await engine.switchSlot(1)).succeeded, isFalse);
      await Future<void>.delayed(Duration.zero);
      expectFallback();
      backend.onCommand = null;
      final retry = await engine.switchSlot(2);
      expect(retry.succeeded, isTrue);
      expect(retry.rebuiltFilterChain, isTrue);
      expect(engine.activeSlot, 2);
      expect(engine.isFilterFailed, isFalse);
    },
  );

  test(
    'disable during paused refresh never publishes the requested slot',
    () async {
      final refreshing = Completer<void>();
      final release = Completer<void>();
      final observed = <int>[];
      final sub = engine.activeSlotStream.listen(observed.add);
      addTearDown(sub.cancel);
      backend.paused = true;
      backend.refresh = () async {
        refreshing.complete();
        await release.future;
      };
      final pending = engine.switchSlot(1);
      await refreshing.future.timeout(const Duration(seconds: 2));
      final during = engine.activeSlot;
      backend.disable();
      release.complete();
      expect((await pending).succeeded, isFalse);
      await Future<void>.delayed(Duration.zero);
      expect(during, 0);
      expect(observed, isNot(contains(1)));
      expectFallback();
      backend.refresh = null;
      expect((await engine.switchSlot(2)).succeeded, isTrue);
      expect(engine.activeSlot, 2);
    },
  );

  for (final rebuild in [false, true]) {
    test('clear failure restores sync even on rebuild=$rebuild', () async {
      expect((await engine.switchSlot(1)).succeeded, isTrue);
      backend.rejectClear = true;
      backend.onCommand = () => throw StateError('command rejected');
      final failed = await (rebuild
          ? engine.rebuildFilterChain(2)
          : engine.switchSlot(2));
      expect(failed.succeeded, isFalse);
      expect(
        failed.errorMessage,
        contains(rebuild ? 'clear rejected' : 'command rejected'),
      );
      expect(backend.properties['video-sync'], 'display-resample');
      expect(backend.properties['interpolation'], 'yes');
      expect(backend.properties['tscale'], 'oversample');
      expect(engine.activeSlot, 0);
      expect(engine.isFilterFailed, isTrue);
      expect(engine.isFilterAttached, isFalse);
      backend.rejectClear = false;
      backend.onCommand = null;
      backend.filterWrites.clear();
      expect((await engine.switchSlot(1)).succeeded, isTrue);
      expect(backend.filterWrites, ['', startsWith('@aji:animejanai')]);
      expect(backend.properties['video-sync'], 'audio');
    });
  }

  test('silent loss of vf on a hot switch rebuilds exactly once', () async {
    expect((await engine.switchSlot(1)).succeeded, isTrue);
    backend.onCommand = () => backend.properties['vf'] = '';
    final result = await engine.switchSlot(2);
    expect(result.succeeded, isTrue);
    expect(result.rebuiltFilterChain, isTrue);
    expect(backend.filterWrites, ['', startsWith('@aji:animejanai')]);
    expect(engine.activeSlot, 2);
    expect(backend.properties['video-sync'], 'display-resample');
    expect(backend.commands, ['1', '2']);
  });

  for (final vf in [
    '@aji:!animejanai=lib=stub:slot=1',
    '!@aji:animejanai=lib=stub:slot=1',
    '@aji:animejanai_extra=slot=1',
    '@aji:scale=1280:720',
    '@other:animejanai=lib=stub:slot=1',
    'scale=1280:720,@aji:!animejanai=slot=1',
    'prefix@aji:animejanai=slot=1',
  ]) {
    test('inactive or unrelated vf is rebuilt: $vf', () async {
      backend.properties['vf'] = vf;
      final result = await engine.switchSlot(1);
      expect(result.succeeded, isTrue);
      expect(result.rebuiltFilterChain, isTrue);
      expect(backend.filterWrites, ['', startsWith('@aji:animejanai')]);
    });
  }

  test('disabled vf returned again after rebuild fails back to S0', () async {
    backend.disableAttach = true;
    backend.properties['vf'] = '@aji:!animejanai=slot=1';
    final result = await engine.switchSlot(1);
    expect(result.succeeded, isFalse);
    expectFallback();
    expect(backend.filterWrites.where((vf) => vf.isNotEmpty), hasLength(1));
  });

  test(
    'mpv readback and valid chained filters preserve hot switching',
    () async {
      for (final vf in [
        '@aji:animejanai=lib=stub:slot=1',
        'scale=1280:720,@aji:animejanai=lib=stub:slot=1',
        '@aji:animejanai:lib=stub:slot=1',
      ]) {
        backend.properties['vf'] = vf;
        expect((await engine.switchSlot(2)).succeeded, isTrue);
      }
      expect(backend.filterWrites, isEmpty);
    },
  );

  test('unavailable readback is not proof of a lost filter', () async {
    backend.readError = true;
    expect((await engine.switchSlot(1)).succeeded, isTrue);
    await engine.reassertAfterMediaOpen();
    expect(engine.activeSlot, 1);
    expect(backend.filterWrites, isEmpty);
  });

  test('an ignored vf write cannot claim a successful reactivation', () async {
    expect((await engine.switchSlot(1)).succeeded, isTrue);
    engine.markFilterFailed();
    backend.ignoreAttach = true;
    final failed = await engine.switchSlot(2);
    expect(failed.succeeded, isFalse);
    expectFallback();
    backend.ignoreAttach = false;
    expect((await engine.switchSlot(1)).succeeded, isTrue);
    expect(backend.properties['video-sync'], 'audio');
    expect(backend.properties['interpolation'], 'no');
  });

  test('a rejected command cannot leave a failed RIFE slot active', () async {
    expect((await engine.switchSlot(1)).succeeded, isTrue);
    backend.onCommand = () => throw StateError('command rejected');
    final failed = await engine.switchSlot(2);
    expect(failed.succeeded, isFalse);
    expectFallback();
  });

  test('a pending disable cannot override a newer queued activation', () async {
    backend.onCommand = backend.disable;
    final first = engine.switchSlot(1);
    final next = engine.switchSlot(2);
    expect((await first).succeeded, isFalse);
    expect((await next).succeeded, isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(engine.activeSlot, 2);
    expect(engine.isFilterFailed, isFalse);
    expect(backend.properties['vf'], startsWith('@aji:animejanai'));
    expect(backend.properties['video-sync'], 'display-resample');
  });

  test('healthy hot switches keep the same filter and RIFE policy', () async {
    for (final slot in [1, 2, 1, 0, 2]) {
      final result = await engine.switchSlot(slot);
      expect(result.succeeded, isTrue);
      expect(result.rebuiltFilterChain, isFalse);
      expect(
        backend.properties['video-sync'],
        slot == 1 ? 'audio' : 'display-resample',
      );
    }
    expect(backend.filterWrites, isEmpty);
    expect(backend.commands, ['1', '2', '1', '0', '2']);
  });

  group('native switch spacing', () {
    setUp(() async {
      final config = engine.runtimeConfig!;
      backend = _NativeBackend();
      engine = AnimeJaNaiQualityEngine(backend: backend);
      addTearDown(backend.dispose);
      addTearDown(engine.dispose);
      await engine.loadOverlayProfile(config, '[slot_1]\nchain_1_rife=yes');
      await engine.attachInitialFilter();
      backend.filterWrites.clear();
    });

    test('first switch is immediate, each following command waits for completion', () async {
      final clock = Stopwatch()..start();
      final sent = <int>[];
      backend.onCommand = () => sent.add(clock.elapsedMilliseconds);
      await engine.switchSlot(0);
      backend.paused = true;
      backend.refresh = () => Future<void>.delayed(const Duration(milliseconds: 100));
      final first = engine.switchSlot(1);
      final second = engine.switchSlot(0);
      expect((await first).succeeded, isTrue);
      final completed = clock.elapsedMilliseconds;
      expect((await second).succeeded, isTrue);
      expect(sent[1], lessThan(300));
      expect(sent[2] - completed, greaterThanOrEqualTo(345));
    });

    test('superseded request can be cancelled while settling', () async {
      await engine.switchSlot(1);
      var current = true;
      final pending = engine.switchSlotIfCurrent(0, () => current);
      await Future<void>.delayed(const Duration(milliseconds: 25));
      current = false;
      expect(await pending, isNull);
      expect(backend.commands, ['1']);
      expect(engine.activeSlot, 1);
    });

    test('a stale silent-loss retry cannot reattach a superseded slot', () async {
      backend.onCommand = () => backend.properties['vf'] = '';
      var current = true;
      final pending = engine.switchSlotIfCurrent(1, () => current);
      await Future<void>.delayed(const Duration(milliseconds: 25));
      current = false;
      expect(await pending, isNull);
      expect(backend.filterWrites, ['']);
      expect(engine.activeSlot, 0);
      expect(engine.isFilterAttached, isFalse);
      expect((await engine.switchSlot(2)).rebuiltFilterChain, isTrue);
    });

    test('no media never waits or starts a new quiet period', () async {
      backend.hasMedia = false;
      await engine.rebuildFilterChain(1);
      final clock = Stopwatch()..start();
      await engine.rebuildFilterChain(2);
      backend.hasMedia = true;
      await engine.switchSlot(1);
      expect(clock.elapsedMilliseconds, lessThan(300));
      expect(backend.commands, ['1']);
    });

    test('explicit rebuild waits and starts a new quiet period', () async {
      await engine.switchSlot(1);
      final clock = Stopwatch()..start();
      expect((await engine.rebuildFilterChain(2)).succeeded, isTrue);
      expect(clock.elapsedMilliseconds, greaterThanOrEqualTo(345));
      clock.reset();
      await engine.switchSlot(0);
      expect(clock.elapsedMilliseconds, greaterThanOrEqualTo(345));
    });

    test('a disable interrupts waiting without issuing the pending command', () async {
      await engine.switchSlot(1);
      final pending = engine.switchSlot(2);
      await Future<void>.delayed(const Duration(milliseconds: 25));
      final clock = Stopwatch()..start();
      backend.disable();
      final result = await pending;
      await Future<void>.delayed(Duration.zero);
      expect(result.succeeded, isFalse);
      expect(backend.commands, ['1']);
      expectFallback();
      expect(clock.elapsedMilliseconds, lessThan(250));
      expect((await engine.switchSlot(2)).rebuiltFilterChain, isTrue);
      expect(clock.elapsedMilliseconds, greaterThanOrEqualTo(290));
    });
  });

  EnhancementCoordinator createCoordinator({List<String>? subtitles}) {
    final coordinator = EnhancementCoordinator(
      qualityEngine: engine,
      playerBackend: backend,
      readMediaSession: () => (generation: 1, item: null, visible: true),
      applyHwdecPolicy: () async {},
      restoreHwdecPolicy: () async {},
      prepareManualSwitch: () async {},
      persistWatchProgress: () async {},
      enforceSpeedLock: ({bool announce = false}) {},
      setStatusMessage: (_) {},
      publishToast: (
        _, {
        String? subtitle,
        VelaToastKind? kind,
        Duration? duration,
      }) {
        if (subtitle != null) subtitles?.add(subtitle);
      },
    )..attach();
    addTearDown(coordinator.dispose);
    final sub = backend.logStream.listen(coordinator.handleBackendLog);
    addTearDown(sub.cancel);
    return coordinator;
  }

  for (final asynchronous in [false, true]) {
    test(
      'fallback status is consistent after disable async=$asynchronous',
      () async {
        final coordinator = createCoordinator();
        final config = engine.runtimeConfig!;
        await File(config.animejanaiConfPath).writeAsString(
          '[slot_1]\nchain_1_upscale=yes\nchain_1_rife=yes\n'
          '[slot_2]\nchain_1_upscale=yes\nchain_1_rife=no\n',
        );
        await coordinator.initialize(config, []);
        await coordinator.switchQualitySlot(1);
        expect(coordinator.statusNotifier.value.isActive, isTrue);
        if (asynchronous) {
          final fallback = engine.activeSlotStream.firstWhere(
            (slot) => slot == 0,
          );
          backend.disable();
          await fallback.timeout(const Duration(seconds: 3));
        } else {
          backend.onCommand = () => throw StateError('command rejected');
          await coordinator.switchQualitySlot(2);
          backend.onCommand = null;
        }
        await Future<void>.delayed(Duration.zero);
        expectFallback();
        final status = coordinator.statusNotifier.value;
        expect(status.isActive, isFalse);
        expect(status.effectivePreset, EnhancementPreset.s0Passthrough);
        expect(status.resolvedSlot, 0);
        expect(
          status.requestedPreset,
          asynchronous
              ? EnhancementPreset.s1UpscaleRife
              : EnhancementPreset.s2AjiBalanced,
        );
        await coordinator.switchQualitySlot(2);
        expect(coordinator.statusNotifier.value.isActive, isTrue);
        expect(engine.activeSlot, 2);
      },
    );
  }

  test('complete CUDA 700 errors latch once and prevent AJI reattachment', () async {
    final notices = <String>[];
    final coordinator = createCoordinator(subtitles: notices);
    const fatal = 'cudaError 700: an illegal memory access was encountered';
    await engine.switchSlot(1);
    backend.emit('aji', fatal, level: BackendLogLevel.warn);
    backend.emit('cplayer', fatal);
    backend.emit('vd', 'title: $fatal');
    backend.emit('animejanai', '$fatal.mkv');
    backend.emit('vo/gpu-next', 'https://example.invalid/$fatal');
    await pumpEventQueue();
    expect(engine.activeSlot, 1);
    expect(notices, isNot(contains(AnimeJaNaiQualityEngine.restartMessage)));
    expect(coordinator.filterDiagnostics, isNot(contains('illegal_address')));

    expect(engine.isFilterFailed, isFalse);
    final fallback = engine.activeSlotStream.first;
    backend.emit('animejanai', '[aji] $fatal');
    expect(engine.isFilterFailed, isTrue);
    backend.emit('aji', fatal);
    await pumpEventQueue();
    expect(await fallback, 0);
    expectFallback();
    expect(coordinator.filterDiagnostics, contains('lastGpuError=illegal_address'));
    expect(notices.where((s) => s == AnimeJaNaiQualityEngine.restartMessage),
        hasLength(1));
    backend.filterWrites.clear();
    engine.clearFilterFailure();
    expect((await engine.switchSlot(2)).succeeded, isFalse);
    expect((await engine.rebuildFilterChain(1)).succeeded, isFalse);
    expect(backend.filterWrites.where((value) => value.isNotEmpty), isEmpty);
  });

  test(
    'only fixed error categories and slot counters reach diagnostics',
    () async {
      final coordinator = createCoordinator();
      void log(String text) {
        backend.emit('aji', text);
      }

      log('TensorRT out of memory: PRIVATE_DATA');
      expect(
        coordinator.filterDiagnostics,
        contains('lastGpuError=out_of_memory'),
      );
      log('cudaError 700: PRIVATE_DATA');
      backend.onCommand = backend.disable;
      expect((await coordinator.switchEngineSlot(1))?.succeeded, isFalse);
      backend.onCommand = null;
      expect((await coordinator.switchEngineSlot(2))?.succeeded, isTrue);
      final info = coordinator.filterDiagnostics;
      expect(info, contains('last=2 active=2'));
      expect(info, contains('disabled=1 switchErrors=1 rebuilt=1'));
      expect(info, contains('lastGpuError=out_of_memory'));
      expect(info, isNot(contains('PRIVATE_DATA')));
    },
  );
}

class _NativeBackend extends _Backend implements LibmpvPlanBPlayerBackend {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Backend extends ControlCenterFakePlayerBackend {
  final _logs = StreamController<BackendLogEntry>.broadcast(sync: true);
  final properties = <String, String>{};
  final filterWrites = <String>[];
  final commands = <String>[];
  void Function()? onCommand;
  bool ignoreAttach = false;
  bool readError = false;
  bool disableAttach = false;
  bool rejectClear = false;
  bool hasMedia = true;
  bool paused = false;
  PlaybackStatus status = PlaybackStatus.playing;
  Future<void> Function()? refresh;

  @override
  PlaybackState get currentState => PlaybackState(
    status: paused ? PlaybackStatus.paused : status,
    currentUri: hasMedia ? 'test.mkv' : null,
  );

  @override
  Stream<BackendLogEntry> get logStream => _logs.stream;

  void disable() {
    emit('vf', 'Disabling filter aji because it has failed.');
  }

  void emit(String prefix, String message,
      {BackendLogLevel level = BackendLogLevel.error}) {
    _logs.add(
      BackendLogEntry(
        level: level,
        prefix: prefix,
        message: message,
        timestamp: DateTime.now(),
      ),
    );
  }

  @override
  Future<String?> getEngineProperty(String name) async {
    if (readError && name == 'vf') throw StateError('unavailable');
    return properties[name];
  }

  @override
  Future<void> setEngineProperty(String name, String value) async {
    if (name == 'vf') {
      filterWrites.add(value);
      if (rejectClear && value.isEmpty) throw StateError('clear rejected');
      if (ignoreAttach && value.isNotEmpty) return;
      if (disableAttach && value.isNotEmpty) value = '@aji:!animejanai=slot=1';
    }
    properties[name] = value;
  }

  @override
  Future<void> sendEngineCommand(List<String> command) async {
    if (command.first == 'no-osd') {
      expect(command, ['no-osd', 'seek', '0', 'exact']);
      await refresh?.call();
      return;
    }
    expect(command.take(3), ['vf-command', 'aji', 'slot']);
    commands.add(command.last);
    onCommand?.call();
  }

  @override
  Future<void> dispose() async {
    await _logs.close();
    await super.dispose();
  }
}
