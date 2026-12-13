import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

import 'control_center_ui_test.dart'
    show ControlCenterFakeDanmakuPipeline, ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend, ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('remote queue entries retain locator, kind and metadata across switches', () async {
    final backend = ControlCenterFakePlayerBackend();
    final player = VelaPlayerController(
      runtimeConfig: kTestRuntimeConfig,
      playerBackend: backend,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: ControlCenterFakeMediaProvider(),
      identityResolver: ControlCenterFakeMediaProvider(),
      historyStore: LocalWatchHistoryStore(persistToDisk: false),
    );
    addTearDown(player.dispose);
    await player.initialize();
    final entries = [
      for (final id in ['Ab', 'ab'])
        PlaybackQueueEntry(
          item: MediaItem(
            id: id, providerId: 'cloud', kind: MediaSourceKind.privateCloud,
            displayTitle: 'Episode $id', locator: 'https://example.invalid/$id',
          ),
          duration: const Duration(minutes: 24),
        ),
    ];
    final queue = PlaybackQueue(entries: entries, currentIndex: 0);
    await player.openMediaItem(entries.first.item);
    player.playbackQueueCoordinator.setQueue(queue, entries.first.item.locator);
    expect(player.queueListenable.value.current, same(entries.first));
    await player.playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
    expect(player.recentEntryForLocator(entries.first.item.locator)?.locator,
        entries.first.item.locator);
    expect(player.localQueueSnapshot().next, same(entries.last));
    expect(player.nextLocalEpisodeTitle, entries.last.item.displayTitle);
    await player.playLocalQueueIndex(1);
    expect(player.currentItem, same(entries.last.item));
    expect(backend.currentState.currentUri, entries.last.item.locator);
    expect(player.localQueueSnapshot().currentIndex, 1);
    await player.playPreviousLocalEpisode();
    expect(player.currentItem, same(entries.first.item));
  });

  VelaRuntimeConfig load(Map<String, Object?> data) {
    final dir = Directory.systemTemp.createTempSync('vela-w3b-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/vela_runtime.json')..writeAsStringSync(jsonEncode(data));
    final config = VelaRuntimeConfig.load(
      resolvedExecutable: '${dir.path}/fixture.exe',
      workingDirectory: dir.path,
    );
    expect(file.readAsStringSync(), jsonEncode(data));
    return config;
  }

  test('local sidecar is the sole default and unknown fields are inert', () {
    final config = load({'legacy': [{'api_server': true}]});
    const sidecar = DanmakuSourcePreset.localSidecar();
    expect(config.danmakuSourcePresets.single, sidecar);
    expect(config.danmuServers.single, (url: config.danmuApiEndpoint, label: sidecar.name));
    if ((Platform.environment['VELA_DANMU_API_ENDPOINT'] ?? '').trim().isEmpty) {
      expect(config.danmuApiEndpoint, sidecar.endpointUrl);
    }
  });

  test('runtime primary override, disabled rows, deduplication and legacy lists', () {
    final config = load({
      'danmuApiEndpoint': 'https://primary.invalid/',
      'danmuApiServers': [
        'https://primary.invalid|duplicate',
        'https://extra.invalid/|Extra',
        {'id': 'off', 'name': 'Off', 'enabled': false, 'endpointUrl': 'https://off.invalid'},
        {'id': 'on', 'name': 'On', 'endpointUrl': 'https://on.invalid'},
        {'id': 'danmu_api', 'name': 'Fake', 'endpointUrl': 'https://fake.invalid'},
      ],
    });
    expect(config.danmakuSourcePresets.where((p) => p.isDefault).single,
        const DanmakuSourcePreset.localSidecar());
    expect(config.danmakuSourcePresets.singleWhere((p) => p.id == 'off').enabled, isFalse);
    expect(config.danmuServers, [
      (url: 'https://primary.invalid', label: 'danmu_api'),
      (url: 'https://extra.invalid', label: 'Extra'),
      (url: 'https://on.invalid', label: 'On'),
    ]);
    final csv = load({'danmuApiServers': 'https://a.invalid|A,https://b.invalid|B'});
    expect(csv.danmuServers.map((server) => server.label), ['danmu_api', 'A', 'B']);
  });

  test('portable runtime keeps only relative paths and the hidden launcher', () {
    final doc = jsonDecode(File('../../packaging/portable_runtime.json').readAsStringSync());
    expect(doc.containsKey('danmakuRenderer'), isFalse);
    expect(doc['danmuApiLauncherPath'], 'danmu_api/start_hidden.vbs');
    for (final field in ['ajiRuntimeRoot', 'animejanaiConfPath', 'defaultMediaDir', 'mpvLogFile']) {
      expect(doc[field], isEmpty);
    }
  });
}
