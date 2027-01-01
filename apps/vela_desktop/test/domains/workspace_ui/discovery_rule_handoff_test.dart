import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart';
import 'package:vela_desktop/src/config/index.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_source_probe_pool.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

import '../playback_orchestrator/fixtures/direct_probe.dart'
    show directProbeFixtures;

void main() {
  test(
    'undated schedule titles remain searchable without acquiring an identity',
    () async {
      final saved = VelaNetworkSettingsStore.instance;
      VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
        persistToDisk: false,
      );
      addTearDown(() => VelaNetworkSettingsStore.instance = saved);
      final root = Directory.systemTemp.createTempSync('schedule_titles_');
      addTearDown(() => root.deleteSync(recursive: true));
      final date = DateTime(2026, 10, 6);
      final cache = File('${root.path}/offline.json');
      await cache.writeAsString(
        '{"items":[{"type":"tv","begin":"2026-10-01","title":"Orbit"}]}',
      );
      await cache.setLastModified(date);
      final source = BangumiDataFallbackClient(
        cache: cache,
        download: () async => fail('local schedule is current'),
      );
      final store = BangumiDiscoveryStore(
        client: HttpBangumiSearchClient(
          client: MockClient(
            (_) async => throw TimeoutException('unavailable'),
          ),
        ),
      );
      for (final section in [
        StreamDiscoverySection.calendar,
        StreamDiscoverySection.currentSeason,
      ]) {
        final load = section == StreamDiscoverySection.calendar
            ? store.calendarLoader(now: date, fallback: source)
            : store.currentSeasonLoader(now: date, fallback: source);
        final page = await load(
          StreamDiscoveryPageRequest(
            section: section,
            page: 0,
            pageSize: 20,
            query: '',
            refresh: true,
            abortTrigger: Completer<void>().future,
          ),
        );
        expect(page.offline, isTrue);
        expect(page.items.single.name, 'Orbit');
        expect(page.items.single.id, 0);
        expect(page.calendarDays, isEmpty);
        expect(page.hasMore, isFalse);
        expect(page.localCaption, contains('离线放送表'));
        if (section == StreamDiscoverySection.calendar) {
          expect(page.localCaption, contains('本周排期未知'));
        }
      }
      expect((await source.localSchedule()).subjects, isEmpty);
    },
  );

  testWidgets(
    'only a current, explicit choice with no subject ID can launch a verified chapter',
    (t) async {
      await t.binding.setSurfaceSize(const Size(1380, 1000));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final previous = VelaNetworkSettingsStore.instance;
      VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
        persistToDisk: false,
      );
      addTearDown(() => VelaNetworkSettingsStore.instance = previous);
      final dir = Directory.systemTemp.createTempSync('vela_no_subject_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final memory = directProbeFixtures.store();
      final importer = StreamRuleBindingController(
        readSnapshot: memory.readRuleSnapshot,
        writeSnapshot: memory.writeRuleSnapshot,
      );
      await importer.initialize();
      importer.previewImport([
        jsonEncode(directProbeFixtures.rule(name: 'Fixture', host: 'alpha')),
        jsonEncode(
          directProbeFixtures.rule(name: 'Other', host: 'beta')
            ..['enabled'] = false,
        ),
      ]);
      expect(await importer.confirmImport(), isTrue);
      importer.dispose();
      final paths = <Uri>[];
      final probe = directProbeFixtures.client((r) async {
        paths.add(r.uri);
        final body = r.uri.path.endsWith('/search')
            ? '<root><li class="hit"><span class="name">Polar Night</span><a href="/series">go</a></li></root>'
            : '<root><div class="road"><a href="/one">1</a><a href="/two">2</a></div></root>';
        return StreamRuleHttpResult.success(
          StreamRuleTransportResponse(
            statusCode: 200,
            bodyText: body,
            finalUri: r.uri,
          ),
        );
      });
      final controller = StreamWorkspaceController();
      final opened = <StreamPlayIntent>[];
      var metadata = 0;
      final store = BangumiDiscoveryStore(
        client: HttpBangumiSearchClient(
          fallback: BangumiDataFallbackClient(
            cache: File.fromUri(dir.uri.resolve('empty.json')),
            bundled: true,
            download: () async => fail('catalog search cannot update the CDN'),
          ),
          client: MockClient((_) async {
            metadata++;
            return http.Response('', 503);
          }),
        ),
      );
      addTearDown(store.client.close);
      await t.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(
              const AppearancePreferences(reduceMotion: true),
            ),
            child: Scaffold(
              body: StreamWorkspace(
                controller: controller,
                initialDiscoverySection: StreamDiscoverySection.search,
                workspaceStore: memory,
                repositoryResolver: () async => null,
                storeFactory: () => store,
                sourceProbePool: StreamSourceProbePool(httpClient: probe),
                onPlayIntent: (intent) async => opened.add(intent),
              ),
            ),
          ),
        ),
      );
      Future<void> until(bool Function() ready) async {
        for (var i = 0; i < 90 && !ready(); i++) {
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)),
          );
          await t.pump(const Duration(milliseconds: 80));
        }
        expect(ready(), isTrue);
        await t.pump(const Duration(milliseconds: 400));
      }

      final field = find.byKey(const ValueKey('stream-discovery-search-field'));
      await until(() => field.evaluate().isNotEmpty);
      await t.enterText(field, 'Polar Night');
      await t.pump();
      expect(metadata, 0);
      expect(paths, isEmpty);
      await controller.searchSources('Old', () => false, () => fail('expired'));
      expect(paths, isEmpty);
      await t.tap(find.byKey(const ValueKey('stream-discovery-search-submit')));
      final action = find.text('在已启用的 1 个播放来源中查找');
      await until(() => action.evaluate().isNotEmpty);
      expect(metadata, greaterThan(0));
      expect(paths, isEmpty);
      await t.ensureVisible(action);
      await t.pump();
      await t.tap(action);
      await until(
        () =>
            paths.isNotEmpty && find.text('Polar Night').evaluate().length >= 2,
      );
      await t.tap(find.text('Polar Night').last);
      final chapter = find.byKey(const ValueKey('work-detail-chapter-ep2'));
      await until(() => chapter.evaluate().isNotEmpty);
      final model = t.widget<WorkDetailView>(find.byType(WorkDetailView)).model;
      expect(model.workId, isNot(startsWith('bangumi:')));
      expect(model.allChapters.map((c) => c.chapterKey), ['ep1', 'ep2']);
      expect(opened, isEmpty);
      await t.ensureVisible(chapter);
      await t.pump();
      await t.tap(chapter);
      await until(() => opened.isNotEmpty);
      expect(opened.single.manualWorkItem?.name, 'Polar Night');
      expect(opened.single.manualWorkKeyword, 'Polar Night');
      expect(opened.single.selectedEpisode.episodeKey, 'ep2');
      expect(paths.map((uri) => uri.host).toSet(), {'alpha.example.test'});
      expect(paths.first.queryParameters['q'], 'Polar Night');
      await t.pumpWidget(const SizedBox());
    },
  );
}
