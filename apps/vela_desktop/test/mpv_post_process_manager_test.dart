import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/playback/mpv_post_process_manager.dart';

import 'control_center_ui_test.dart';

void main() {
  late _ShaderBackend backend;
  late MpvPostProcessManager manager;
  late Directory root;

  setUp(() async {
    backend = _ShaderBackend();
    manager = MpvPostProcessManager(backend);
    root = await Directory.systemTemp.createTemp('vela-shader-');
    addTearDown(() => root.delete(recursive: true));
    addTearDown(backend.dispose);
  });

  test('switching custom slots replaces shaders and restores omitted scalers', () async {
    final first = await File(p.join(root.path, 'first.glsl')).create();
    final second = await File(p.join(root.path, 'second.hook')).create();
    await manager.apply(MpvPostProcessConfig(
      scalePreset: MpvScalePreset.ewaLanczosSharp,
      glslShaderPaths: [first.path],
    ));
    await manager.apply(MpvPostProcessConfig(
      sharpen: 1.5,
      glslShaderPaths: [second.path],
    ));

    expect(backend.shaders, [second.path.replaceAll('\\', '/')]);
    expect(backend.properties['scale'], 'spline36');
    expect(backend.reads, MpvPostProcessConfig.baselinePropertyNames);
    await manager.restoreBaseline();
    expect(backend.shaders, isEmpty);
    expect(backend.properties['sharpen'], '0.35');
    expect(backend.properties['gamma'], '0');
    expect(backend.properties.keys, isNot(contains('vf')));
  });

  test('missing files, directories and rejected shader writes leave good shaders', () async {
    final directory = await Directory(p.join(root.path, 'directory.glsl')).create();
    final rejected = await File(p.join(root.path, 'rejected.glsl')).create();
    final good = await File(p.join(root.path, 'good.hook')).create();
    await manager.apply(MpvPostProcessConfig(glslShaderPaths: [
      p.join(root.path, 'missing.glsl'), directory.path, rejected.path, good.path,
    ]));
    expect(backend.shaders, [good.path.replaceAll('\\', '/')]);
    expect(manager.warnings.where((warning) => warning.shaderIndex != null)
        .map((warning) => warning.reason),
      ['invalid-or-missing-file', 'invalid-or-missing-file', 'append-failed']);
  });

  test('renderer compilation failure after a successful append drops the bad shader', () async {
    final bad = await File(p.join(root.path, 'bad.glsl')).create();
    final good = await File(p.join(root.path, 'good.hook')).create();
    await manager.apply(MpvPostProcessConfig(glslShaderPaths: [bad.path, good.path]));
    backend.rendererLogs.add(BackendLogEntry(
      level: BackendLogLevel.error,
      prefix: 'vo/gpu-next/libplacebo',
      message: 'Failed compiling GLSL shader bad.glsl',
      timestamp: DateTime.now(),
    ));
    await pumpEventQueue();
    expect(backend.shaders, [good.path.replaceAll('\\', '/')]);
    expect(manager.warnings, contains((property: 'glsl-shaders',
      reason: 'renderer-rejected-shader', shaderIndex: 0)));
  });

  test('an empty supported scaler is restored and a rejected write drops the old effect', () async {
    backend.properties['cscale'] = '';
    await manager.apply(const MpvPostProcessConfig(
      scalePreset: MpvScalePreset.spline36, sharpen: 1.0,
    ));
    await manager.apply(const MpvPostProcessConfig(sharpen: 2.0));

    expect(backend.properties['cscale'], '');
    expect(backend.properties['sharpen'], '0.35');
  });
}

class _ShaderBackend extends ControlCenterFakePlayerBackend {
  final properties = <String, String>{'scale': 'spline36', 'sharpen': '0.35'};
  final reads = <String>[];
  final shaders = <String>[];
  final rendererLogs = StreamController<BackendLogEntry>.broadcast();

  @override
  Stream<BackendLogEntry> get logStream => rendererLogs.stream;

  @override
  Future<String?> getEngineProperty(String name) async {
    reads.add(name);
    if (name == 'gamma') throw StateError('missing property');
    return properties[name];
  }

  @override
  Future<void> setEngineProperty(String name, String value) async {
    if (name == 'sharpen' && value == '2.0') {
      throw StateError('renderer rejected sharpen');
    }
    properties[name] = value;
    if (name == 'glsl-shaders' && value.isEmpty) shaders.clear();
  }

  @override
  Future<void> sendEngineCommand(List<String> command) async {
    expect(command.take(2), ['change-list', 'glsl-shaders']);
    final path = command[3];
    if (path.endsWith('rejected.glsl')) throw StateError('invalid shader');
    if (command[2] == 'append') shaders.add(path);
    if (command[2] == 'remove') shaders.remove(path);
  }

  @override
  Future<void> dispose() async {
    await rendererLogs.close();
    await super.dispose();
  }
}
