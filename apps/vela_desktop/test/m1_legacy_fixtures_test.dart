import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

import 'control_center_ui_test.dart'
    show ControlCenterFakeDanmakuPipeline, ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend, ControlCenterFakeQualityEngine;

const _root = 'test/fixtures/m1_legacy';
const _state = 'vela_state.v2.json';
const _bindings = 'vela_danmaku_bindings.json';
const _profile = 'portable.vela-profile';
const _renderers = <String, Object?>{
  'string': 'mpv',
  'null': null,
  'bool': true,
  'object': {'mode': 'mpv'},
  'array': ['mpv'],
  'int': 1,
};

String _read(String name) => File(p.join(_root, name)).readAsStringSync();

Map<String, Object?> _json(String name) =>
    jsonDecode(_read(name)) as Map<String, Object?>;

File _scratch(String name) {
  final dir = Directory.systemTemp.createTempSync('vela-m1-');
  addTearDown(() => dir.deleteSync(recursive: true));
  return File(p.join(dir.path, name));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('all legacy documents are JSON objects without local paths or secrets', () {
    final files = Directory(_root).listSync(recursive: true).whereType<File>();
    expect(files.map((f) => p.relative(f.path, from: _root)), unorderedEquals([
      _state, _bindings, _profile,
      for (final kind in _renderers.keys) 'vela_runtime.$kind.json',
    ]));
    final forbidden = RegExp(
      r'(?<![a-z])[a-z]:[\\/]|[/\\](users|home)[/\\]|cookie|authorization|bearer |'
      r'password|secret|token|api[_-]?key|username|access[_-]?key',
      caseSensitive: false,
    );
    expect('X' r':\fixture', matches(forbidden));
    expect('Y' ':/fixture', matches(forbidden));
    for (final file in files) {
      final raw = file.readAsStringSync();
      final decoded = jsonDecode(raw) as Map<String, Object?>;
      expect(decoded, isNotEmpty);
      // Re-encode to expose JSON unicode escapes and escaped slashes.
      expect('$raw\n${jsonEncode(decoded)}', isNot(matches(forbidden)),
          reason: file.path);
    }
  });

  test('state v2 retains pending_watch evidence before the old store filters it', () async {
    final raw = _read(_state);
    final envelope = decodeVersionedJsonEnvelope(raw, currentSchemaVersion: 2);
    expect(envelope.status, EnvelopeDecodeStatus.ok);
    expect(envelope.schemaVersion, 2);
    final rows = envelope.payload!['recent'] as List<Object?>;
    expect(rows, hasLength(2));
    final pending = rows.last as Map<String, Object?>;
    expect(pending.containsKey('locator'), isFalse);
    expect(pending['episodeKey'], 'orbit-02');
    expect(pending['lastPositionMs'], 45000);
    expect(RecentWatchEntry.fromJson(pending), isNull);

    final file = _scratch('vela_state.json')..writeAsStringSync(raw);
    final store = LocalWatchHistoryStore(stateFilePath: file.path);
    await store.load();
    expect(store.entries.single.locator, 'media/orbit-01.mkv');
    expect(store.entries.single.lastPosition, const Duration(seconds: 30));
    expect(store.displayOverrides, {'orbit-01': 'Orbit Pilot'});
    final manual = store.manualBangumiBindings['orbit']!;
    expect(manual.bangumiSubjectId, 121);
    expect(manual.bangumiOriginalTitle, 'Orbit');
    expect(file.readAsStringSync(), raw);
  });

  test('unwrapped v1 bindings decode at episode and series scope', () async {
    final doc = _json(_bindings);
    expect(doc['version'], 1);
    expect(doc.containsKey('schemaVersion'), isFalse);
    final episode = (doc['bindings'] as List<Object?>).single as Map<String, Object?>;
    final series = (doc['seriesBindings'] as List<Object?>).single as Map<String, Object?>;
    expect(DanmakuEpisodeBinding.fromJson(episode)!.toJson(), episode);
    expect(DanmakuSeriesBinding.fromJson(series)!.toJson(), series);

    // The disk store evicts old bindings. Refresh only the scratch copy.
    final now = DateTime.now().toUtc().toIso8601String();
    episode['updatedAt'] = now;
    series['updatedAt'] = now;
    final file = _scratch(_bindings)..writeAsStringSync(jsonEncode(doc));
    final store = DiskDanmakuBindingStore(filePath: file.path);
    await store.load();
    const key = DanmakuBindingKey(mediaCanonicalId: 'orbit', episodeKey: 'orbit-01');
    expect(store.get(key)?.episodeId, 401);
    expect(store.getSeries('orbit')?.bangumiId, 301);
  });

  test('portable v1 passes validation and sanitized re-export', () {
    final result = VelaProfileBackup.decodeAndValidate(_read(_profile));
    expect(result.isValid, isTrue, reason: result.errorMessage);
    final profile = result.profile!;
    expect(profile.schemaVersion, 1);
    expect(profile.recentWatch.single['lastPositionMs'], 30000);
    expect(profile.recentWatch.single.containsKey('locator'), isFalse);
    expect(jsonDecode(profile.encodePrettyJson()), _json(_profile));
  });

  for (final entry in _renderers.entries) {
    test('v0.10.8 ignored renderer: ${entry.key}', () async {
      final raw = _read('vela_runtime.${entry.key}.json');
      final doc = jsonDecode(raw) as Map<String, Object?>;
      expect(doc.containsKey('danmakuRenderer'), isTrue);
      expect(doc['danmakuRenderer'], entry.value);
      final file = _scratch('vela_runtime.json')..writeAsStringSync(raw);
      VelaRuntimeConfig load() => VelaRuntimeConfig.load(
        resolvedExecutable: p.join(file.parent.path, 'fixture.exe'),
        workingDirectory: file.parent.path,
      );

      final before = file.readAsBytesSync();
      final config = load();
      expect(config.mpvTargetPeak, 250);
      final player = VelaPlayerController(
        runtimeConfig: config,
        playerBackend: ControlCenterFakePlayerBackend(),
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: ControlCenterFakeMediaProvider(),
        identityResolver: ControlCenterFakeMediaProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      addTearDown(player.dispose);
      await player.initialize();
      expect(player.formatDiagnosticsReport(60), contains('danmakuRenderer = flutter overlay'));
      expect(player.danmakuVisible, isTrue);
      player.toggleDanmakuVisible();
      expect(player.danmakuVisible, isFalse);
      expect(file.readAsBytesSync(), before);
    });
  }
}
