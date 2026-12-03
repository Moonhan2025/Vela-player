import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

/// Owns only gpu-next post-processing properties for the workshop.
class MpvPostProcessManager {
  MpvPostProcessManager(this._backend);

  static const _shaderProperty = 'glsl-shaders';
  static const _scalerDefaults = {
    'scale': 'bilinear',
    'cscale': 'bilinear',
    'dscale': 'hermite',
  };

  final PlayerBackend _backend;
  final _warnings = <({String property, String reason, int? shaderIndex})>[];
  final _shaders = <String, int>{};
  StreamSubscription<BackendLogEntry>? _shaderLogs;
  int _shaderRevision = 0;
  Map<String, String?>? _baseline;
  Future<void> _pending = Future<void>.value();

  List<({String property, String reason, int? shaderIndex})> get warnings =>
      List.unmodifiable(_warnings);

  Future<void> apply(MpvPostProcessConfig config) => _serialize(() async {
    _warnings.clear();
    if (config.isIdentity) {
      await _restoreBaseline();
      return;
    }
    _baseline ??= {
      for (final property in MpvPostProcessConfig.baselinePropertyNames)
        property: await _readBaseline(property),
    };
    final properties = config.toMpvProperties();
    final defaults = _safeDefaults;
    for (final property in MpvPostProcessConfig.baselinePropertyNames) {
      if (property == _shaderProperty) continue;
      final baseline = _baseline![property] ?? defaults[property]!;
      final value = properties[property] ?? baseline;
      if (!await _write(property, value) && value != baseline) {
        await _write(property, baseline);
      }
    }
    if (!await _clearShaders()) return;
    if (config.hasGlslShaders) _shaderLogs ??= _backend.logStream.listen(_onShaderLog);
    for (final (index, path) in config.glslShaderPaths.indexed) {
      final normalized = await _validatedShader(path);
      if (normalized == null) {
        _warn(_shaderProperty, 'invalid-or-missing-file', shaderIndex: index);
        continue;
      }
      if (_shaders.containsKey(normalized)) continue;
      try {
        await _backend.sendEngineCommand(
          ['change-list', _shaderProperty, 'append', normalized],
        );
        _shaders[normalized] = index;
      } catch (_) {
        _warn(_shaderProperty, 'append-failed', shaderIndex: index);
      }
    }
  });

  Future<void> restoreBaseline() => _serialize(_restoreBaseline);

  Future<void> _restoreBaseline() async {
    final baseline = _baseline;
    if (baseline != null) {
      final defaults = _safeDefaults;
      for (final property in MpvPostProcessConfig.baselinePropertyNames) {
        if (property == _shaderProperty) continue;
        await _write(property, baseline[property] ?? defaults[property]!);
      }
    }
    await _clearShaders();
  }

  Future<bool> _clearShaders() async {
    _shaderRevision++;
    _shaders.clear();
    return _write(_shaderProperty, '');
  }

  static bool isShaderRendererFailure(BackendLogEntry entry) {
    if (!entry.prefix.startsWith('vo/gpu') ||
        entry.level.index < BackendLogLevel.warn.index) {
      return false;
    }
    final message = entry.message.toLowerCase();
    final failure = message.contains('fail') || message.contains('error') ||
        message.contains('invalid') || message.contains('disabling');
    return failure && (message.contains('shader') || message.contains('glsl') ||
        message.contains('hook'));
  }

  void _onShaderLog(BackendLogEntry entry) {
    if (!isShaderRendererFailure(entry)) return;
    final revision = _shaderRevision;
    unawaited(_serialize(() async {
      if (revision != _shaderRevision || _shaders.isEmpty) return;
      final message = entry.message.replaceAll('\\', '/').toLowerCase();
      final named = _shaders.keys.where((path) =>
          message.contains(p.basename(path).toLowerCase())).toList();
      if (named.isEmpty) {
        // libplacebo can report a failed combined program with no source name.
        _warn(_shaderProperty, 'renderer-rejected-shader-list');
        await _clearShaders();
        return;
      }
      for (final path in named) {
        _warn(_shaderProperty, 'renderer-rejected-shader', shaderIndex: _shaders.remove(path));
        try {
          await _backend.sendEngineCommand(['change-list', _shaderProperty, 'remove', path]);
        } catch (_) {
          await _clearShaders();
          break;
        }
      }
    }));
  }

  void dispose() => unawaited(_shaderLogs?.cancel());

  Map<String, String> get _safeDefaults => {
    ...MpvPostProcessConfig.identity.toMpvProperties(),
    ..._scalerDefaults,
  };

  Future<String?> _readBaseline(String property) async {
    try {
      final value = await _backend.getEngineProperty(property);
      if (value != null) return value;
    } catch (_) {
      // Some properties are unavailable before a VO has been created.
    }
    _warn(property, 'baseline-unavailable');
    return null;
  }

  Future<bool> _write(String property, String value) async {
    try {
      await _backend.setEngineProperty(property, value);
      return true;
    } catch (_) {
      _warn(property, 'write-failed');
      return false;
    }
  }

  Future<String?> _validatedShader(String path) async {
    final ext = p.extension(path).toLowerCase();
    if (ext != '.glsl' && ext != '.hook') return null;
    try {
      final absolute = p.normalize(p.absolute(path));
      if (await FileSystemEntity.type(absolute) == FileSystemEntityType.file) {
        return absolute.replaceAll('\\', '/');
      }
    } on FileSystemException {
      // Shaders can be removed or become inaccessible at any time.
    }
    return null;
  }

  void _warn(String property, String reason, {int? shaderIndex}) {
    _warnings.add((property: property, reason: reason, shaderIndex: shaderIndex));
  }

  Future<void> _serialize(Future<void> Function() operation) {
    final work = _pending.then((_) => operation());
    _pending = work.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return work;
  }
}
