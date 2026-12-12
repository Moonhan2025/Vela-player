import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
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
        expect(call.method, 'getAdvancedColorEnabled');
        if (hdr == null) throw PlatformException(code: 'unavailable');
        return hdr;
      });
      final listeners = <String, Future<void> Function(String)>{};
      await output.bindTargetPeak(PlayerBackendConfig.windowsPlanB(), (
        name,
        callback,
      ) async {
        listeners[name] = callback;
      });
      expect(output.writes, ['target-peak=250']);
      await listeners['vo-configured']!('yes');
      expect(output.writes.last, 'target-peak=250');
      hdr = true;
      await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(const MethodCall('onDisplayChanged')),
        (_) {},
      );
      await Future<void>.delayed(Duration.zero);
      expect(output.writes, [
        'target-peak=250',
        'target-peak=250',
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
    final old = Completer<bool>();
    var queries = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      queries++;
      if (queries == 2) return old.future;
      return true;
    });
    await output.bindTargetPeak(
      PlayerBackendConfig.windowsPlanB(),
      (name, callback) async {},
    );
    final pending = output.refreshTargetPeak();
    await Future<void>.delayed(Duration.zero);
    await output.refreshTargetPeak();
    old.complete(false);
    await pending;
    expect(output.writes, ['target-peak=auto', 'target-peak=auto']);
  });

  test('Fonts discovery no longer synchronously scans siblings', () {
    final source = File('lib/src/app/vela_player_controller.dart')
        .readAsStringSync();
    final body = source.substring(
      source.indexOf(' _siblingFontsDirectory(MediaItem?'),
      source.indexOf('Future<void> _prepareSubtitlePresentation'),
    );
    expect(body.contains('listSync('), isFalse);
    expect(body.contains('resolveSymbolicLinksSync'), isFalse);
  });
}
