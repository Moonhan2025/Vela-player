import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/track_presentation_coordinator.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/playback/libmpv_plan_b_player_backend.dart';
import 'package:vela_desktop/src/playback/win32_plan_b_surface_host.dart';

class _Output extends LibmpvPlanBPlayerBackend {
  _Output() : super(surfaceHost: Win32PlanBSurfaceHost());
  final writes = <String>[];

  @override
  Future<void> writeMpvProperty(String name, String value) async {
    writes.add('$name=$value');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('vela/plan_b_surface');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));
  test('DXGI active output overrides ambiguous advanced color flags', () async {
    final output = _Output();
    addTearDown(output.dispose);
    Object? reply;
    messenger.setMockMethodCallHandler(channel, (_) async => reply);
    await output.bindTargetPeak(
      PlayerBackendConfig.windowsPlanB(),
      (_, _) async {},
    );
    for (final (flags, bits, space, peak) in [
      (7, 10, 0, 'auto'),
      (1, 8, 0, 'auto'),
      (7, 10, 12, 'auto'),
      (7, 10, 99, 'auto'),
      (1, 8, null, 'auto'),
    ]) {
      reply = {
        'advancedColorEnabled': flags & 2 != 0,
        'wideColorEnforced': flags & 4 != 0,
        'bits': bits,
        'colorSpace': space,
      };
      await output.refreshTargetPeak();
      expect(
        output.displayDiagnostics,
        contains(
          space == 0
              ? ' SDR'
              : space == 12
              ? ' HDR'
              : 'Unknown',
        ),
      );
      expect(
        output.writes.last,
        'target-peak=$peak',
        reason: 'flags=$flags bits=$bits space=$space',
      );
    }
    await output.bindTargetPeak(
      PlayerBackendConfig.windowsPlanB(mpvTargetPeak: 200),
      (_, _) async {},
    );
    expect(output.writes.last, 'target-peak=200');
    expect(output.displayDiagnostics, contains('override=true'));
  });

  test('read-only runtime override rejects bad types', () async {
    final temp = await Directory.systemTemp.createTemp('vela_peak');
    addTearDown(() => temp.delete(recursive: true));
    final file = File(p.join(temp.path, 'vela_runtime.json'));
    for (final value in ['300', 'null', '"300"', 'false', '101.5']) {
      final source = '{"mpvTargetPeak":$value}';
      await file.writeAsString(source);
      final config = VelaRuntimeConfig.load(
        resolvedExecutable: p.join(temp.path, 'app.exe'),
        workingDirectory: temp.path,
      );
      expect(config.mpvTargetPeak, value == '300' ? 300 : null);
      expect(await file.readAsString(), source);
    }
  });

  test(
    'SDR, VO recreation, HDR change and query failure reapply peak',
    () async {
      final output = _Output();
      addTearDown(output.dispose);
      bool? hdr = false;
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'getDisplayColor');
        if (hdr == null) throw PlatformException(code: 'unavailable');
        return {'colorSpace': hdr ? 12 : 0};
      });
      final listeners = <String, Future<void> Function(String)>{};
      await output.bindTargetPeak(PlayerBackendConfig.windowsPlanB(), (
        name,
        callback,
      ) async {
        listeners[name] = callback;
      });
      expect(output.writes, ['target-peak=auto']);
      await listeners['vo-configured']!('yes');
      expect(output.writes.last, 'target-peak=auto');
      hdr = true;
      await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(const MethodCall('onDisplayChanged')),
        (_) {},
      );
      await Future<void>.delayed(Duration.zero);
      expect(output.writes, [
        'target-peak=auto',
        'target-peak=auto',
        'target-peak=auto',
      ]);
      hdr = null;
      await listeners['current-vo']!('gpu-next');
      expect(output.writes.last, 'target-peak=auto');
      expect(output.writes, hasLength(4));
    },
  );

  test('late display reply cannot supersede a newer HDR event', () async {
    final output = _Output();
    addTearDown(output.dispose);
    final old = Completer<Map<String, int>>();
    var queries = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      queries++;
      if (queries == 2) return old.future;
      return {'colorSpace': 12};
    });
    await output.bindTargetPeak(
      PlayerBackendConfig.windowsPlanB(),
      (name, callback) async {},
    );
    final pending = output.refreshTargetPeak();
    await Future<void>.delayed(Duration.zero);
    await output.refreshTargetPeak();
    old.complete({'colorSpace': 0});
    await pending;
    expect(output.writes, ['target-peak=auto', 'target-peak=auto']);
  });

  test('Fonts discovery probes asynchronously and rejects redirected siblings', () async {
    final root = await Directory.systemTemp.createTemp('vela-fonts-');
    addTearDown(() => root.delete(recursive: true));
    final media = await Directory(p.join(root.path, 'media')).create();
    final item = MediaItem(
      id: 'ep',
      providerId: 'local',
      kind: MediaSourceKind.localFile,
      locator: p.join(media.path, 'episode.mkv'),
      displayTitle: 'episode',
    );
    final probes = <String>[];
    final existsGate = Completer<void>();
    final outer = Zone.current;
    Future<String> discover() => IOOverrides.runZoned(
      () => TrackPresentationCoordinator.siblingFontsDirectory(
        item, SubtitlePresentationConfig.defaults, enabled: true,
      ),
      createDirectory: (path) {
        probes.add(path);
        final directory = outer.run(() => Directory(path));
        if (!Platform.isWindows) return directory;
        return _FontProbe(directory, existsGate.future);
      },
    );

    final mixed = await Directory(p.join(media.path, 'fOnTs')).create();
    final pending = discover();
    if (Platform.isWindows) {
      expect(probes, contains(p.join(media.path, 'Fonts')));
      var completed = false;
      unawaited(pending.then((_) => completed = true));
      await pumpEventQueue();
      expect(completed, isFalse);
    }
    existsGate.complete();
    final physical = await mixed.resolveSymbolicLinks();
    expect(await pending, physical.replaceAll('\\', '/'));
    await mixed.delete();
    expect(await discover(), isEmpty);
    final outside = await Directory(p.join(root.path, 'external')).create();
    final link = Link(p.join(media.path, 'Fonts'));
    try {
      await link.create(outside.path);
    } on FileSystemException catch (error) {
      if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
      // Unprivileged Windows hosts can create a real directory junction.
      final result = await Process.run(
        'cmd.exe', ['/d', '/c', 'mklink', '/J', r'media\Fonts', 'external'],
        workingDirectory: root.path,
      );
      expect(result.exitCode, 0, reason: result.stderr.toString());
    }
    expect(await Directory(link.path).exists(), isTrue);
    expect(await discover(), isEmpty);
    await link.delete();

    final source = await File('lib/src/app/track_presentation_coordinator.dart')
        .readAsString();
    expect(source, isNot(matches(RegExp(r'\b(listSync|resolveSymbolicLinksSync|existsSync)\b'))));
  });
}

// Forward only the asynchronous operations allowed by the Windows direct probe.
// Enumeration or a synchronous filesystem call fails instead of touching disk.
class _FontProbe extends Fake implements Directory {
  _FontProbe(this.directory, this.gate);

  final Directory directory;
  final Future<void> gate;

  @override
  String get path => directory.path;

  @override
  Future<bool> exists() async {
    await gate;
    return directory.exists();
  }

  @override
  Future<String> resolveSymbolicLinks() => directory.resolveSymbolicLinks();
}
