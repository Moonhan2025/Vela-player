import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/profile_backup_recovery_adapter.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/config/vela_profile_backup_service.dart';
import 'package:vela_desktop/src/config/versioned_file_store.dart';
import 'package:vela_desktop/src/startup/local_startup_service.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

void main() {
  const legacyFixtures = 'test/fixtures/m1_legacy';
  late Directory tempDir;
  late VelaDataDir data;
  late SqliteLibraryRepository db;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('vela-m3-w3b-');
    data = VelaDataDir.resolve({'LOCALAPPDATA': tempDir.path});
    await Directory(data.rootPath).create(recursive: true);
    db = await SqliteLibraryRepository.open(data);
    addTearDown(() async {
      await db.close();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });
  });

  File dataFile(String name) => File(p.join(data.rootPath, name));

  Future<Map<String, List<int>?>> snapshotFiles(List<String> names) async {
    final map = <String, List<int>?>{};
    for (final name in names) {
      final f = dataFile(name);
      map[name] = await f.exists() ? await f.readAsBytes() : null;
    }
    return map;
  }

  Future<void> expectFilesExact(Map<String, List<int>?> expected) async {
    for (final entry in expected.entries) {
      final f = dataFile(entry.key);
      if (entry.value == null) {
        expect(
          await f.exists(),
          isFalse,
          reason: '${entry.key} should not exist after rollback',
        );
      } else {
        expect(
          await f.exists(),
          isTrue,
          reason: '${entry.key} should exist after rollback',
        );
        expect(
          await f.readAsBytes(),
          equals(entry.value),
          reason: '${entry.key} bytes differed after rollback',
        );
      }
    }
  }

  Future<Map<String, Object?>> captureDbDigest(
    SqliteLibraryRepository repo,
  ) async => repo.readM3Snapshot((v) async {
    final watch = await v.watchHistory()
      ..sort((a, b) => a.recordId.compareTo(b.recordId));
    final pendingActive = (await v.pendingWatch())
        .where((p) => p.status == PendingWatchStatus.pending)
        .toList()
      ..sort((a, b) => a.watch.recordId.compareTo(b.watch.recordId));
    final epBindings = await v.episodeBindings()
      ..sort((a, b) => a.key.storageKey.compareTo(b.key.storageKey));
    final seriesBindings = await v.seriesBindings()
      ..sort((a, b) => a.seriesKey.compareTo(b.seriesKey));
    final manual = await v.manualBangumiBindings();
    final prefs = await v.allPreferences();
    final overrides = (await v.overrides())
        .where((o) => o.revertedAt == null)
        .toList()
      ..sort((a, b) => a.sequence.compareTo(b.sequence));
    final endpoints = await v.endpoints()
      ..sort((a, b) => a.endpointId.compareTo(b.endpointId));
    String sourceKeyStr(SourceItemKey k) => '${k.endpointId}::${k.providerItemId}';
    final sourceItems = await v.sourceItems()
      ..sort((a, b) => sourceKeyStr(a.key).compareTo(sourceKeyStr(b.key)));
    final offline = await v.allOfflineIndexEntries()
      ..sort((a, b) => a.sha256.compareTo(b.sha256));

    return <String, Object?>{
      'watch': [for (final w in watch) w.toHistoryRow()],
      'pendingActive': [for (final p in pendingActive) p.watch.toHistoryRow()],
      'epBindings': [for (final b in epBindings) b.toJson()],
      'seriesBindings': [for (final b in seriesBindings) b.toJson()],
      'manual': {
        for (final k in (manual.keys.toList()..sort())) k: manual[k]!.toJson(),
      },
      'prefs': {
        for (final k in (prefs.keys.toList()..sort())) k: prefs[k]!.toJson(),
      },
      'activeOverrides': [
        for (final o in overrides)
          {
            'kind': o.kind.name,
            'from': o.fromSeriesId,
            'to': o.toSeriesId,
            'sourceKey': o.sourceKey == null ? null : sourceKeyStr(o.sourceKey!),
          },
      ],
      'endpoints': [for (final e in endpoints) e.toJson()],
      'sourceItems': [for (final i in sourceItems) sourceKeyStr(i.key)],
      'offline': [for (final o in offline) o.sha256],
    };
  });

  group('Schema v2 export, whitelist sanitization, and ruling 3A LAN checks', () {
    test('exports schema v2 with 6 partitions, filters non-portable keys/paths/credentials, and detects LAN endpoints', () async {
      await VersionedFileStore(
        directory: Directory(data.rootPath),
        fileName: 'vela_shortcuts.json',
        schemaVersion: ShortcutConfig.currentSchemaVersion,
      ).write(ShortcutConfig.defaults.toJson());

      await VersionedFileStore(
        directory: Directory(data.rootPath),
        fileName: 'vela_enhancement.json',
        schemaVersion: EnhancementPreferences.schemaVersion,
        writeEnvelope: false,
      ).write({
        ...EnhancementPreferences.defaults.toJson(),
        'enabled': true,
        'preset': EnhancementPreset.s2AjiBalanced.name,
        'customSlots': [
          const CustomEnhancementSlot(
            id: 'custom-slot-1',
            name: 'My 4K Slot',
            postProcess: MpvPostProcessConfig(
              glslShaderPaths: <String>[r'Z:\mock-shaders\anime4k.glsl'],
            ),
          ).toJson(),
        ],
      });

      await VersionedFileStore(
        directory: Directory(data.rootPath),
        fileName: 'vela_settings.json',
        schemaVersion: 1,
        writeEnvelope: false,
      ).write({
        'version': 1,
        'playback': PlaybackPreferences.defaults.toJson(),
        'runtime': {
          ...AppRuntimePreferences.defaults.toJson(),
          'downloadSource': 'https://private-mirror.example.com',
          'proxyUrl': 'http://127.0.0.1:7890',
        },
      });

      final vaultFile = await File(
        p.join(data.rootPath, 'vault', 'dpapi-cred-secret.bin'),
      ).create(recursive: true);
      await vaultFile.writeAsString('DPAPI_SECRET_TOKEN_XYZ');

      await db.m3Transaction((tx) async {
        await tx.setManualBangumiBinding(
          'series:bgm:1234',
          const ManualBangumiSeriesBinding(
            seriesScopeKey: 'series:bgm:1234',
            bangumiSubjectId: 1234,
            bangumiChineseTitle: '葬送的芙莉莲',
            bangumiOriginalTitle: '葬送のフリーレン',
            bangumiCoverUrl: 'https://lain.bgm.tv/pic/cover/l/cover-secret.jpg',
            updatedAtUtcIso: '2026-12-01T10:00:00Z',
          ),
        );
        await tx.setManualBangumiBinding(
          r'folder:Z:\MockAnime\Frieren',
          const ManualBangumiSeriesBinding(
            seriesScopeKey: r'folder:Z:\MockAnime\Frieren',
            bangumiSubjectId: 1234,
            bangumiChineseTitle: 'Local Folder Only',
            bangumiOriginalTitle: 'Local',
            updatedAtUtcIso: '2026-12-01T10:00:00Z',
          ),
        );
        await tx.setManualBangumiBinding(
          'item:ep1:X:/MockAnime/ep01.mkv',
          const ManualBangumiSeriesBinding(
            seriesScopeKey: 'item:ep1:X:/MockAnime/ep01.mkv',
            bangumiSubjectId: 1234,
            bangumiChineseTitle: 'Item Scope Only',
            bangumiOriginalTitle: 'Item',
            updatedAtUtcIso: '2026-12-01T10:00:00Z',
          ),
        );

        await tx.setPreference(
          'bgm:100',
          const SeriesPreference(
            audioLanguage: 'jpn',
            subtitleLanguage: 'chi',
            subtitleDelayMs: -150,
            subtitleScale: 1.15,
            danmakuEnabled: true,
            danmakuOffsetMs: 400,
            danmakuFilter: DanmakuFilterConfig(
              blockedKeywords: ['spoiler', 'http://127.0.0.1:7890'],
            ),
            slotRef: 'custom-slot-1',
          ),
        );

        await tx.appendOverride(
          IdentityOverride(
            overrideId: 'ov-1',
            sequence: 1,
            kind: IdentityOverrideKind.merge,
            fromSeriesId: 's-old',
            toSeriesId: 's-target',
            createdAt: DateTime.utc(2026, 12, 1),
          ),
        );
        await tx.appendOverride(
          IdentityOverride(
            overrideId: 'ov-2',
            sequence: 2,
            kind: IdentityOverrideKind.split,
            fromSeriesId: 's-target',
            toSeriesId: 's-split',
            sourceKey: (
              endpointId: 'ep-emby',
              providerItemId: 'emby-99',
            ),
            createdAt: DateTime.utc(2026, 12, 2),
          ),
        );
        await tx.appendOverride(
          IdentityOverride(
            overrideId: 'ov-reverted',
            sequence: 3,
            kind: IdentityOverrideKind.merge,
            fromSeriesId: 's-x',
            toSeriesId: 's-y',
            createdAt: DateTime.utc(2026, 12, 2),
            revertedAt: DateTime.utc(2026, 12, 3),
          ),
        );
        await tx.appendOverride(
          IdentityOverride(
            overrideId: 'ov-path-split',
            sequence: 4,
            kind: IdentityOverrideKind.split,
            fromSeriesId: 's-target',
            toSeriesId: 's-local-split',
            sourceKey: (
              endpointId: 'local-dir',
              providerItemId: r'X:\MockAnime\ep02.mkv',
            ),
            createdAt: DateTime.utc(2026, 12, 4),
          ),
        );

        await tx.putEndpoint(
          MediaSourceEndpoint(
            endpointId: 'local-dir',
            kind: MediaSourceKind.localFile,
            displayName: 'Local Mock Drive',
            baseUri: Uri.file(r'X:\MockAnime'),
            protocol: MediaSourceProtocol.localDirectory,
            readOnly: true,
          ),
        );
        await tx.putEndpoint(
          MediaSourceEndpoint(
            endpointId: 'ep-emby',
            kind: MediaSourceKind.privateCloud,
            displayName: 'Home Emby',
            baseUri: Uri.parse('http://192.168.1.10:8096'),
            protocol: MediaSourceProtocol.emby,
            readOnly: true,
            enabled: true,
            credentialRef: 'dpapi:emby-secret-token-999',
            lastScannedAt: DateTime.utc(2026, 12, 5),
          ),
        );
        await tx.putEndpoint(
          MediaSourceEndpoint(
            endpointId: 'ep-webdav',
            kind: MediaSourceKind.privateCloud,
            displayName: 'NAS WebDAV',
            baseUri: Uri.parse('http://nas.local:5244/dav'),
            protocol: MediaSourceProtocol.webdav,
            readOnly: false,
            enabled: true,
            credentialRef: 'dpapi:webdav-pass-token-888',
            lastScannedAt: DateTime.utc(2026, 12, 6),
          ),
        );

        await tx.putOfflineIndex(
          OfflineDanmakuIndexEntry(
            episode: const DanmakuBindingKey(
              mediaCanonicalId: 'bgm:100',
              episodeKey: 'ep01',
            ),
            sourceId: 'danmu_api',
            sha256:
                'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
            byteCount: 512,
            archivedAt: DateTime.utc(2026, 12, 7),
          ),
        );
      });

      final service = VelaProfileBackupService(
        directory: Directory(data.rootPath),
        repository: db,
        readWorkspacePreferences: () => const ProfileWorkspacePreferences(
          libraryFilter: 'webdav',
          librarySort: 'title',
          libraryViewMode: 'list',
        ),
        readDanmakuSourceStates: () => const [
          DanmakuSourceStateEntry(sourceKey: 'dandan', enabled: true),
          DanmakuSourceStateEntry(sourceKey: 'bilibili', enabled: false),
        ],
      );

      final inspection = await service.inspectExport();
      expect(inspection.containsLanEndpoints, isTrue);
      expect(inspection.lanEndpointNames, hasLength(2));
      expect(inspection.warningMessage, isNotNull);

      final exportFile = dataFile('export-v2.vela-profile');
      final exportResult = await service.exportToFile(exportFile);
      expect(exportResult.success, isTrue);
      expect(exportResult.containsLanEndpoints, isTrue);
      expect(exportResult.warnings, isNotEmpty);

      final raw = await exportFile.readAsString();
      expect(VelaProfileBackup.scanForbiddenSecretsOrPaths(raw), isEmpty);
      for (final forbidden in [
        'dpapi',
        'emby-secret-token-999',
        'webdav-pass-token-888',
        '127.0.0.1:7890',
        'private-mirror.example.com',
        r'Z:\MockAnime',
        'X:/MockAnime',
        r'Z:\mock-shaders',
        'cover-secret.jpg',
        'bangumiCoverUrl',
        'credentialRef',
        'lastScannedAt',
        'local-dir',
        'ov-reverted',
        'ov-path-split',
        'aaaaaaaaaaaaaaaa',
      ]) {
        expect(raw, isNot(contains(forbidden)));
      }

      final parsed = VelaProfileBackup.decodeAndValidate(raw);
      expect(parsed.isValid, isTrue);
      final p2 = parsed.profile!;
      expect(p2.schemaVersion, VelaProfileBackup.v2SchemaVersion);
      expect(p2.manualBangumiBindings!.single.seriesScopeKey, 'series:bgm:1234');
      expect(p2.seriesPreferences!.single.slotRef, 'custom-slot-1');
      expect(
        p2.seriesPreferences!.single.danmakuFilter?.blockedKeywords,
        equals(['spoiler']),
      );
      expect(
        p2.identityOverrides!.map((o) => o.overrideId),
        equals(['ov-1', 'ov-2']),
      );
      expect(
        p2.workspacePreferences,
        const ProfileWorkspacePreferences(
          libraryFilter: 'webdav',
          librarySort: 'title',
          libraryViewMode: 'list',
        ),
      );
      expect(
        p2.danmakuSourceStates,
        const [
          DanmakuSourceStateEntry(sourceKey: 'dandan', enabled: true),
          DanmakuSourceStateEntry(sourceKey: 'bilibili', enabled: false),
        ],
      );
      expect(p2.remoteEndpoints, hasLength(2));
      expect(p2.hasLanRemoteEndpoints, isTrue);
    });

    test('non-LAN https remote endpoint reports containsLanEndpoints == false', () async {
      await db.m3Transaction((tx) async {
        await tx.putEndpoint(
          MediaSourceEndpoint(
            endpointId: 'ep-public',
            kind: MediaSourceKind.privateCloud,
            displayName: 'Public Emby',
            baseUri: Uri.parse('https://media.example.com:8096'),
            protocol: MediaSourceProtocol.emby,
          ),
        );
      });
      final service = VelaProfileBackupService(
        directory: Directory(data.rootPath),
        repository: db,
      );
      final inspection = await service.inspectExport();
      expect(inspection.containsLanEndpoints, isFalse);
      expect(inspection.lanEndpointNames, isEmpty);
      expect(inspection.warningMessage, isNull);

      final file = dataFile('public.vela-profile');
      final res = await service.exportToFile(file);
      expect(res.success, isTrue);
      expect(res.containsLanEndpoints, isFalse);
    });
  });

  group('v1 legacy compat, v2 semantics, 3A isolation & preflight', () {
    test('imports real m1_legacy portable.vela-profile without touching existing v2 partitions or local credentials', () async {
      await db.m3Transaction((tx) async {
        await tx.setManualBangumiBinding(
          'series:bgm:keep',
          const ManualBangumiSeriesBinding(
            seriesScopeKey: 'series:bgm:keep',
            bangumiSubjectId: 99,
            bangumiChineseTitle: 'Keep Series',
            bangumiOriginalTitle: 'Keep Series',
            updatedAtUtcIso: '2026-12-01T00:00:00Z',
          ),
        );
        await tx.setPreference(
          'series-keep',
          const SeriesPreference(slotRef: 's2AjiBalanced'),
        );
        await tx.putEndpoint(
          MediaSourceEndpoint(
            endpointId: 'ep-local-cred',
            kind: MediaSourceKind.privateCloud,
            displayName: 'Existing NAS',
            baseUri: Uri.parse('http://192.168.1.20:8096'),
            protocol: MediaSourceProtocol.emby,
            credentialRef: 'dpapi:keep-existing',
          ),
        );
        await tx.putOfflineIndex(
          OfflineDanmakuIndexEntry(
            episode: const DanmakuBindingKey(
              mediaCanonicalId: 'bgm:keep',
              episodeKey: 'ep01',
            ),
            sourceId: 'danmu_api',
            sha256:
                'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
            byteCount: 128,
            archivedAt: DateTime.utc(2026, 12, 1),
          ),
        );
      });

      final legacyProfile = File('$legacyFixtures/portable.vela-profile');
      final service = VelaProfileBackupService(
        directory: Directory(data.rootPath),
        repository: db,
      );
      final result = await service.importFromFile(legacyProfile);
      expect(result.success, isTrue);

      await db.readM3Snapshot((v) async {
        final pending = await v.pendingWatch();
        expect(pending.single.watch.displayTitle, 'Orbit 01');
        expect((await v.manualBangumiBindings())['series:bgm:keep'], isNotNull);
        expect((await v.preference('series-keep'))?.slotRef, 's2AjiBalanced');
        expect(
          (await v.endpoints()).single.credentialRef,
          'dpapi:keep-existing',
        );
        expect(await v.allOfflineIndexEntries(), hasLength(1));
      });
      final danmakuJson = jsonDecode(
        await dataFile('vela_danmaku_bindings.json').readAsString(),
      ) as Map<String, Object?>;
      expect(
        (danmakuJson['danmakuPreferences'] as Map)['opacity'],
        0.6,
      );
    });

    test('distinguishes null vs empty [], never probes network, preserves existing credentials & valid slotRef on missing slot, and honors 3A reversible overrides', () async {
      // Write a real custom slot into enhancement JSON.
      await VersionedFileStore(
        directory: Directory(data.rootPath),
        fileName: 'vela_enhancement.json',
        schemaVersion: EnhancementPreferences.schemaVersion,
        writeEnvelope: false,
      ).write({
        ...EnhancementPreferences.defaults.toJson(),
        'enabled': true,
        'preset': EnhancementPreset.s2AjiBalanced.name,
        'customSlots': [
          const CustomEnhancementSlot(
            id: 'local-custom-slot',
            name: 'Local Valid Slot',
          ).toJson(),
        ],
      });

      final vaultFile = await dataFile('dpapi_secrets.bin').create();
      await vaultFile.writeAsString('SUPER_SECRET_LOCAL_CRED');

      await db.m3Transaction((tx) async {
        await tx.putEndpoint(
          MediaSourceEndpoint(
            endpointId: 'local-dir',
            kind: MediaSourceKind.localFile,
            displayName: 'Local Dir',
            baseUri: Uri.file(r'Y:\MockMedia'),
            protocol: MediaSourceProtocol.localDirectory,
          ),
        );
        await tx.putEndpoint(
          MediaSourceEndpoint(
            endpointId: 'ep-existing',
            kind: MediaSourceKind.privateCloud,
            displayName: 'Old Emby Name',
            baseUri: Uri.parse('http://192.168.1.10:8096'),
            protocol: MediaSourceProtocol.emby,
            credentialRef: 'dpapi:local-emby-cred',
            lastScannedAt: DateTime.utc(2026, 11, 1),
          ),
        );
        await tx.setManualBangumiBinding(
          r'folder:Y:\MockMedia\ShowA',
          const ManualBangumiSeriesBinding(
            seriesScopeKey: r'folder:Y:\MockMedia\ShowA',
            bangumiSubjectId: 55,
            bangumiChineseTitle: 'Folder Local',
            bangumiOriginalTitle: 'Folder Local',
            updatedAtUtcIso: '2026-12-01T00:00:00Z',
          ),
        );
        await tx.setManualBangumiBinding(
          'series:bgm:55',
          const ManualBangumiSeriesBinding(
            seriesScopeKey: 'series:bgm:55',
            bangumiSubjectId: 55,
            bangumiChineseTitle: 'Portable Before',
            bangumiOriginalTitle: 'Portable Before',
            updatedAtUtcIso: '2026-12-01T00:00:00Z',
          ),
        );
        await tx.setPreference(
          's-target',
          const SeriesPreference(
            audioLanguage: 'chi',
            slotRef: 'local-custom-slot',
          ),
        );
        await tx.putOfflineIndex(
          OfflineDanmakuIndexEntry(
            episode: const DanmakuBindingKey(
              mediaCanonicalId: 's-target',
              episodeKey: 'ep01',
            ),
            sourceId: 'danmu_api',
            sha256:
                'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc',
            byteCount: 256,
            archivedAt: DateTime.utc(2026, 12, 1),
          ),
        );
      });

      ProfileWorkspacePreferences? appliedWorkspace;
      List<DanmakuSourceStateEntry>? appliedSources;
      final service = VelaProfileBackupService(
        directory: Directory(data.rootPath),
        repository: db,
        onWorkspacePreferencesApplied: (w) => appliedWorkspace = w,
        onDanmakuSourceStatesApplied: (s) => appliedSources = s,
      );

      final importFile = dataFile('v2-in.vela-profile');
      // 1) Import profile with missing manualBangumiBindings (null), unknown slotRef,
      //    one existing endpoint, one new endpoint, and target+source prefs + merge override.
      final p1 = VelaProfileBackup.sanitized(
        schemaVersion: VelaProfileBackup.v2SchemaVersion,
        exportedAtUtcIso: '2026-12-12T00:00:00Z',
        appVersion: '1.0.0',
        // manualBangumiBindings omitted (null) -> local portable binding preserved!
        seriesPreferences: const [
          ProfileSeriesPreferenceEntry(
            seriesId: 's-target',
            audioLanguage: 'jpn',
            slotRef: 'nonexistent-custom-slot',
          ),
          ProfileSeriesPreferenceEntry(
            seriesId: 's-source',
            subtitleLanguage: 'eng',
            slotRef: 's2AjiBalanced',
          ),
        ],
        identityOverrides: const [
          ProfileIdentityOverrideEntry(
            overrideId: 'ov-m3-merge',
            sequence: 1,
            kind: 'merge',
            fromId: 's-source',
            toId: 's-target',
            createdAt: '2026-12-10T00:00:00Z',
          ),
        ],
        workspacePreferences: const ProfileWorkspacePreferences(
          libraryFilter: 'local',
          librarySort: 'recentlyAdded',
          libraryViewMode: 'list',
        ),
        danmakuSourceStates: const [
          DanmakuSourceStateEntry(sourceKey: 'dandan', enabled: false),
        ],
        remoteEndpoints: const [
          ProfileRemoteEndpointEntry(
            endpointId: 'ep-existing',
            protocol: 'emby',
            displayName: 'Updated Emby Name',
            baseUri: 'http://192.168.1.10:8096',
          ),
          ProfileRemoteEndpointEntry(
            endpointId: 'ep-new-nas',
            protocol: 'webdav',
            displayName: 'New LAN NAS',
            baseUri: 'http://nas.local:5244/dav',
          ),
        ],
      );
      await importFile.writeAsString(p1.encodePrettyJson());

      var networkCalled = false;
      final res1 = await HttpOverrides.runZoned(
        () => service.importFromFile(importFile),
        createHttpClient: (_) {
          networkCalled = true;
          throw StateError('Profile import must NEVER issue HTTP requests!');
        },
      );
      expect(networkCalled, isFalse);
      expect(res1.success, isTrue);
      expect(res1.warnings.any((w) => w.contains('nonexistent-custom-slot')), isTrue);
      expect(appliedWorkspace?.libraryFilter, 'local');
      expect(appliedSources?.single.sourceKey, 'dandan');
      expect(await service.readStoredWorkspacePreferences(), p1.workspacePreferences);
      expect(await service.readStoredDanmakuSourceStates(), p1.danmakuSourceStates);

      await db.readM3Snapshot((v) async {
        // Omitted manualBangumiBindings preserved!
        expect((await v.manualBangumiBindings())['series:bgm:55'], isNotNull);
        // Existing valid slot preserved when imported slotRef didn't exist.
        final targetPref = await v.preference('s-target');
        final sourcePref = await v.preference('s-source');
        expect(targetPref?.slotRef, 'local-custom-slot');
        expect(sourcePref?.slotRef, 's2AjiBalanced');
        // M2 3A target-first preference merge + source reversibility check:
        final effective = resolveMergedSeriesPreference(
          target: targetPref,
          sources: [?sourcePref],
        );
        expect(effective.audioLanguage, 'jpn');
        expect(effective.subtitleLanguage, 'eng');
        expect(effective.slotRef, 'local-custom-slot');

        // Credential preservation on existing endpoint & credentialRef == null on new endpoint:
        final endpoints = {for (final e in await v.endpoints()) e.endpointId: e};
        expect(endpoints['ep-existing']!.displayName, 'Updated Emby Name');
        expect(endpoints['ep-existing']!.credentialRef, 'dpapi:local-emby-cred');
        expect(endpoints['ep-new-nas']!.credentialRef, isNull);
      });

      // 2) Explicit empty [] clears portable entries only, NEVER deletes
      //    credentialed endpoints, localDirectory endpoints, DPAPI vault, or offline index!
      final pEmpty = VelaProfileBackup.sanitized(
        schemaVersion: VelaProfileBackup.v2SchemaVersion,
        exportedAtUtcIso: '2026-12-13T00:00:00Z',
        appVersion: '1.0.0',
        manualBangumiBindings: const [],
        seriesPreferences: const [],
        identityOverrides: const [],
        danmakuSourceStates: const [],
        remoteEndpoints: const [],
      );
      await importFile.writeAsString(pEmpty.encodePrettyJson());
      final res2 = await service.importFromFile(importFile);
      expect(res2.success, isTrue);

      await db.readM3Snapshot((v) async {
        final manual = await v.manualBangumiBindings();
        expect(manual.containsKey('series:bgm:55'), isFalse);
        expect(manual.containsKey(r'folder:Y:\MockMedia\ShowA'), isTrue);
        expect(await v.allPreferences(), isEmpty);
        expect((await v.overrides()).where((o) => o.revertedAt == null), isEmpty);

        final endpoints = {for (final e in await v.endpoints()) e.endpointId: e};
        expect(endpoints.containsKey('ep-new-nas'), isFalse);
        expect(endpoints['ep-existing']!.credentialRef, 'dpapi:local-emby-cred');
        expect(endpoints['local-dir'], isNotNull);
        expect(await v.allOfflineIndexEntries(), hasLength(1));
      });
      expect(await vaultFile.readAsString(), 'SUPER_SECRET_LOCAL_CRED');
      expect(await service.readStoredDanmakuSourceStates(), isEmpty);
    });

    test('Stage 0 preflight rejects merge cycles and local-endpoint collisions without any disk or SQLite writes', () async {
      await VersionedFileStore(
        directory: Directory(data.rootPath),
        fileName: 'vela_shortcuts.json',
        schemaVersion: ShortcutConfig.currentSchemaVersion,
      ).write(ShortcutConfig.defaults.toJson());
      await db.m3Transaction((tx) async {
        await tx.putEndpoint(
          MediaSourceEndpoint(
            endpointId: 'local-1',
            kind: MediaSourceKind.localFile,
            displayName: 'Local',
            baseUri: Uri.file(r'X:\MockLibrary'),
            protocol: MediaSourceProtocol.localDirectory,
          ),
        );
      });

      final beforeFiles = await snapshotFiles([
        'vela_shortcuts.json',
        'vela_workspace.json',
        'library/.profile-import.json',
      ]);
      final beforeDb = await captureDbDigest(db);
      final phasesCalled = <String>[];
      final service = VelaProfileBackupService(
        directory: Directory(data.rootPath),
        repository: db,
        beforePhaseHook: phasesCalled.add,
      );

      // Case A: merge cycle sA -> sB -> sA
      final cycleProfile = VelaProfileBackup.sanitized(
        schemaVersion: VelaProfileBackup.v2SchemaVersion,
        exportedAtUtcIso: '2026-12-12T00:00:00Z',
        appVersion: '1.0.0',
        workspacePreferences: const ProfileWorkspacePreferences(
          libraryFilter: 'webdav',
          librarySort: 'title',
          libraryViewMode: 'list',
        ),
        identityOverrides: const [
          ProfileIdentityOverrideEntry(
            overrideId: 'o1',
            sequence: 1,
            kind: 'merge',
            fromId: 'sA',
            toId: 'sB',
            createdAt: '2026-12-01T00:00:00Z',
          ),
          ProfileIdentityOverrideEntry(
            overrideId: 'o2',
            sequence: 2,
            kind: 'merge',
            fromId: 'sB',
            toId: 'sA',
            createdAt: '2026-12-01T00:01:00Z',
          ),
        ],
      );
      final fCycle = dataFile('cycle.vela-profile');
      await fCycle.writeAsString(cycleProfile.encodePrettyJson());
      final rCycle = await service.importFromFile(fCycle);
      expect(rCycle.success, isFalse);
      expect(phasesCalled, isEmpty);
      await expectFilesExact(beforeFiles);
      expect(await captureDbDigest(db), equals(beforeDb));
      expect(await db.readSnapshot((v) => v.pendingImport()), isNull);

      // Case B: remote endpoint collides with localFile endpointId
      final collisionProfile = VelaProfileBackup.sanitized(
        schemaVersion: VelaProfileBackup.v2SchemaVersion,
        exportedAtUtcIso: '2026-12-12T00:00:00Z',
        appVersion: '1.0.0',
        remoteEndpoints: const [
          ProfileRemoteEndpointEntry(
            endpointId: 'local-1',
            protocol: 'webdav',
            displayName: 'Conflict',
            baseUri: 'http://192.168.1.99:5244/dav',
          ),
        ],
      );
      final fCollision = dataFile('collision.vela-profile');
      await fCollision.writeAsString(collisionProfile.encodePrettyJson());
      final rCollision = await service.importFromFile(fCollision);
      expect(rCollision.success, isFalse);
      expect(phasesCalled, isEmpty);
      await expectFilesExact(beforeFiles);
      expect(await captureDbDigest(db), equals(beforeDb));
    });
  });

  group('Five-phase atomic transaction & crash-idempotent recovery matrix', () {
    const trackedFiles = <String>[
      'vela_shortcuts.json',
      'vela_appearance.json',
      'vela_settings.json',
      'vela_workspace.json',
      'vela_danmaku_sources.json',
      'vela_danmaku_bindings.json',
      LocalStartupService.multiInstanceMarker,
    ];

    Future<File> seedBaselineAndBuildV2Import() async {
      await VersionedFileStore(
        directory: Directory(data.rootPath),
        fileName: 'vela_shortcuts.json',
        schemaVersion: ShortcutConfig.currentSchemaVersion,
      ).write(ShortcutConfig.defaults.toJson());
      // Existing 0-byte file vs existing JSON vs non-existent workspace file.
      await dataFile('vela_appearance.json').writeAsBytes(const <int>[]);
      await VersionedFileStore(
        directory: Directory(data.rootPath),
        fileName: 'vela_settings.json',
        schemaVersion: 1,
        writeEnvelope: false,
      ).write({
        'version': 1,
        'runtime': AppRuntimePreferences.defaults.toJson(),
      });
      await VersionedFileStore(
        directory: Directory(data.rootPath),
        fileName: 'vela_danmaku_sources.json',
        schemaVersion: 1,
      ).write({
        'states': [
          const DanmakuSourceStateEntry(sourceKey: 'dandan', enabled: true).toJson(),
        ],
      });

      await db.m3Transaction((tx) async {
        await tx.putWatch(
          LibraryWatchRecord(
            recordId: 'w-base',
            lastOpenedAt: DateTime.utc(2026, 12, 1),
            lastPositionMs: 12000,
            durationMs: 1400000,
            displayTitle: 'Baseline Watch',
            locator: 'baseline.mkv',
            episodeKey: 'ep01',
            seriesCanonicalId: 'series-base',
            metadata: const {'lastPositionMs': 12000, 'durationMs': 1400000},
          ),
        );
        await tx.setManualBangumiBinding(
          'series:bgm:1',
          const ManualBangumiSeriesBinding(
            seriesScopeKey: 'series:bgm:1',
            bangumiSubjectId: 1,
            bangumiChineseTitle: 'Base Binding',
            bangumiOriginalTitle: 'Base Binding',
            updatedAtUtcIso: '2026-12-01T00:00:00Z',
          ),
        );
        await tx.setPreference(
          'series-base',
          const SeriesPreference(
            danmakuOffsetMs: 100,
            slotRef: 's2AjiBalanced',
          ),
        );
        await tx.appendOverride(
          IdentityOverride(
            overrideId: 'ov-base',
            sequence: 1,
            kind: IdentityOverrideKind.merge,
            fromSeriesId: 's0',
            toSeriesId: 'series-base',
            createdAt: DateTime.utc(2026, 12, 1),
          ),
        );
        await tx.putEndpoint(
          MediaSourceEndpoint(
            endpointId: 'ep-keep',
            kind: MediaSourceKind.privateCloud,
            displayName: 'Keep Emby',
            baseUri: Uri.parse('http://192.168.1.30:8096'),
            protocol: MediaSourceProtocol.emby,
            credentialRef: 'dpapi:keep-secret',
          ),
        );
        await tx.putOfflineIndex(
          OfflineDanmakuIndexEntry(
            episode: const DanmakuBindingKey(
              mediaCanonicalId: 'series-base',
              episodeKey: 'ep01',
            ),
            sourceId: 'danmu_api',
            sha256:
                'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd',
            byteCount: 1024,
            archivedAt: DateTime.utc(2026, 12, 1),
          ),
        );
      });

      final profile = VelaProfileBackup.sanitized(
        schemaVersion: VelaProfileBackup.v2SchemaVersion,
        exportedAtUtcIso: '2026-12-14T00:00:00Z',
        appVersion: '1.0.0',
        shortcuts: ShortcutConfig.defaults.copyWith(
          mouseWheelAction: MouseWheelAction.volume,
        ),
        appearance: AppearancePreferences.defaults.copyWith(
          reduceMotion: true,
        ),
        runtime: const AppRuntimePreferences(allowMultiInstance: true),
        recentWatch: const [
          {
            'displayTitle': 'Unmatched New',
            'lastPositionMs': 99000,
            'durationMs': 1200000,
          },
        ],
        manualBangumiBindings: const [
          ProfileManualBangumiBinding(
            seriesScopeKey: 'series:bgm:2',
            bangumiSubjectId: 2,
            bangumiChineseTitle: 'New Binding',
            bangumiOriginalTitle: 'New Binding',
            updatedAtUtcIso: '2026-12-14T00:00:00Z',
          ),
        ],
        seriesPreferences: const [
          ProfileSeriesPreferenceEntry(
            seriesId: 'series-base',
            danmakuOffsetMs: -500,
            slotRef: 's1UpscaleRife',
          ),
        ],
        identityOverrides: const [
          ProfileIdentityOverrideEntry(
            overrideId: 'ov-new',
            sequence: 1,
            kind: 'merge',
            fromId: 's1',
            toId: 'series-base',
            createdAt: '2026-12-14T00:00:00Z',
          ),
        ],
        workspacePreferences: const ProfileWorkspacePreferences(
          libraryFilter: 'local',
          librarySort: 'title',
          libraryViewMode: 'list',
        ),
        danmakuSourceStates: const [
          DanmakuSourceStateEntry(sourceKey: 'dandan', enabled: false),
          DanmakuSourceStateEntry(sourceKey: 'bili', enabled: true),
        ],
        remoteEndpoints: const [
          ProfileRemoteEndpointEntry(
            endpointId: 'ep-keep',
            protocol: 'emby',
            displayName: 'Mutated Emby Name',
            baseUri: 'http://192.168.1.30:8096',
          ),
          ProfileRemoteEndpointEntry(
            endpointId: 'ep-temp',
            protocol: 'webdav',
            displayName: 'Temp NAS',
            baseUri: 'http://nas.local:5244/dav',
          ),
        ],
      );
      return dataFile('atomic-v2.vela-profile')
          .writeAsString(profile.encodePrettyJson());
    }

    for (final failStage in [
      'before_sql_commit',
      'after_sql_commit',
      'file:vela_workspace.json',
      'file:vela_danmaku_sources.json',
      'file:${LocalStartupService.multiInstanceMarker}',
      'before_committed_marker',
    ]) {
      test('rolls back files byte-for-byte & SQLite row-for-row on failure at $failStage', () async {
        final importFile = await seedBaselineAndBuildV2Import();
        final beforeFiles = await snapshotFiles(trackedFiles);
        final beforeDb = await captureDbDigest(db);
        var notifyCalls = 0;

        final service = VelaProfileBackupService(
          directory: Directory(data.rootPath),
          repository: db,
          onWorkspacePreferencesApplied: (_) => notifyCalls++,
          onDanmakuSourceStatesApplied: (_) => notifyCalls++,
          beforePhaseHook: (stage) {
            if (stage == failStage) {
              throw StateError('Injected fault at $stage');
            }
          },
        );

        final res = await service.importFromFile(importFile);
        expect(res.success, isFalse);
        expect(notifyCalls, 0);

        await expectFilesExact(beforeFiles);
        expect(await captureDbDigest(db), equals(beforeDb));
        expect(await db.readSnapshot((v) => v.pendingImport()), isNull);
        expect(dataFile(p.join('library', '.profile-import.json')).existsSync(), isFalse);

        // Idempotent recovery check after clean rollback.
        final cleanService = VelaProfileBackupService(
          directory: Directory(data.rootPath),
          repository: db,
        );
        expect((await cleanService.recoverPendingImport()).success, isTrue);
        expect((await cleanService.recoverPendingImport()).success, isTrue);
        await expectFilesExact(beforeFiles);
        expect(await captureDbDigest(db), equals(beforeDb));

        // Re-close & reopen DB cleanly to reset for next setup/tearDown.
        await db.close();
        db = await SqliteLibraryRepository.open(data);
      });
    }

    test('crash during Stage 4 rollback persists rollingBack journal and completes idempotently on restart', () async {
      final importFile = await seedBaselineAndBuildV2Import();
      final beforeFiles = await snapshotFiles(trackedFiles);
      final beforeDb = await captureDbDigest(db);

      final crashingService = VelaProfileBackupService(
        directory: Directory(data.rootPath),
        repository: db,
        beforePhaseHook: (stage) {
          if (stage == 'file:vela_danmaku_sources.json') {
            throw const FileSystemException('Disk write failed mid-files');
          }
          if (stage == 'during_rollback') {
            throw StateError('Simulated power loss mid-rollback!');
          }
        },
      );

      final res = await crashingService.importFromFile(importFile);
      expect(res.success, isFalse);

      // Durable rollingBack journal + snapshot must remain untouched.
      final pending = await db.readM3Snapshot((v) async {
        final intent = await v.pendingImport();
        final snap = intent == null
            ? null
            : await v.pendingImportRollbackSnapshot(intent.operationId);
        return (intent: intent, snap: snap);
      });
      expect(pending.intent?.phase, LibraryImportPhase.rollingBack);
      expect(pending.snap, isNotNull);
      expect(
        await dataFile(p.join('library', '.profile-import.json')).exists(),
        isTrue,
      );

      // Simulate restart with another rollback interruption first (verify still durable)!
      await db.close();
      db = await SqliteLibraryRepository.open(data);
      final interruptedRecover = VelaProfileBackupService(
        directory: Directory(data.rootPath),
        repository: db,
        beforePhaseHook: (stage) {
          if (stage == 'during_rollback') throw StateError('Second crash!');
        },
      );
      expect((await interruptedRecover.recoverPendingImport()).success, isFalse);
      expect(
        (await db.readSnapshot((v) => v.pendingImport()))?.phase,
        LibraryImportPhase.rollingBack,
      );

      // Final healthy restart completes rollback & cleans up idempotently.
      await db.close();
      db = await SqliteLibraryRepository.open(data);
      final healthyService = VelaProfileBackupService(
        directory: Directory(data.rootPath),
        repository: db,
      );
      final r1 = await healthyService.recoverPendingImport();
      expect(r1.success, isTrue);
      await expectFilesExact(beforeFiles);
      expect(await captureDbDigest(db), equals(beforeDb));
      expect(await db.readSnapshot((v) => v.pendingImport()), isNull);
      expect(
        await dataFile(p.join('library', '.profile-import.json')).exists(),
        isFalse,
      );

      // Repeated recovery calls remain 100% idempotent.
      final r2 = await healthyService.recoverPendingImport();
      final r3 = await healthyService.recoverPendingImport();
      expect(r2.success, isTrue);
      expect(r3.success, isTrue);
      expect(await captureDbDigest(db), equals(beforeDb));
    });

    test('after_committed_cleanup failure keeps committed import intact and cleans up idempotently on restart without re-importing or rolling back', () async {
      final importFile = await seedBaselineAndBuildV2Import();
      var notifyCount = 0;

      final service = VelaProfileBackupService(
        directory: Directory(data.rootPath),
        repository: db,
        onWorkspacePreferencesApplied: (_) => notifyCount++,
        beforePhaseHook: (stage) {
          if (stage == 'after_committed_cleanup') {
            throw const FileSystemException('Transient journal delete failure');
          }
        },
      );

      final res = await service.importFromFile(importFile);
      expect(res.success, isTrue);
      expect(res.warnings, isNotEmpty);
      expect(notifyCount, 1);

      // Committed marker stayed at `committed`; new data MUST already be visible!
      expect(
        (await db.readSnapshot((v) => v.pendingImport()))?.phase,
        LibraryImportPhase.committed,
      );
      expect(
        (await db.readM3Snapshot((v) => v.preference('series-base')))?.slotRef,
        's1UpscaleRife',
      );
      expect(
        await service.readStoredWorkspacePreferences(),
        const ProfileWorkspacePreferences(
          libraryFilter: 'local',
          librarySort: 'title',
          libraryViewMode: 'list',
        ),
      );
      final postCommitDigest = await captureDbDigest(db);

      // Restart -> recoverPendingImport cleans `committed` journal without rolling back or re-importing!
      await db.close();
      db = await SqliteLibraryRepository.open(data);
      final cleanService = VelaProfileBackupService(
        directory: Directory(data.rootPath),
        repository: db,
      );
      final recovery = await cleanService.recoverPendingImport();
      expect(recovery.success, isTrue);
      expect(await db.readSnapshot((v) => v.pendingImport()), isNull);
      expect(
        await dataFile(p.join('library', '.profile-import.json')).exists(),
        isFalse,
      );
      expect(await captureDbDigest(db), equals(postCommitDigest));

      // Idempotent second call.
      expect((await cleanService.recoverPendingImport()).success, isTrue);
      expect(await captureDbDigest(db), equals(postCommitDigest));
    });

    for (final version in [1, 2]) {
      for (final sqlOnly in [false, true]) {
        test('v$version rollback and reimport (sqlOnly=$sqlOnly)', () async {
          // Start with the legacy wire format, including locator-less history.
          final fixture = File('$legacyFixtures/portable.vela-profile');
          final raw = jsonDecode(await fixture.readAsString()) as Map;
          raw.remove('danmakuPreferences');
          raw['schemaVersion'] = version;
          if (version == 2) {
            raw['seriesPreferences'] = [
              {'seriesId': 'orbit', 'danmakuOffsetMs': -500},
            ];
          }
          if (!sqlOnly) {
            raw['runtime'] = {'alternatePosters': false};
            raw['appearance'] = {'reduceMotion': true};
            raw['shortcuts'] = ShortcutConfig.defaults
                .copyWith(mouseWheelAction: MouseWheelAction.seek)
                .toJson();
          }
          final input = await dataFile('legacy.vela-profile').writeAsString(jsonEncode(raw));
          await dataFile('vela_settings.json').writeAsString(
            '{"version":1,"runtime":{"alternatePosters":true}}',
          );
          await db.m3Transaction((tx) => tx.setPreference(
            'orbit', const SeriesPreference(danmakuOffsetMs: 250),
          ));
          final beforeFiles = await snapshotFiles([...trackedFiles, 'vela_state.json']);
          final beforeDb = await captureDbDigest(db);
          final dir = Directory(data.rootPath);
          final journal = dataFile(p.join('library', '.profile-import.json'));
          final crash = VelaProfileBackupService(
            directory: dir, repository: db,
            beforePhaseHook: (stage) {
              if (stage == 'before_committed_marker' || stage == 'during_rollback') {
                throw StateError(stage);
              }
            },
          );
          expect((await crash.importFromFile(input)).success, isFalse);
          final intent = (await db.readSnapshot((v) => v.pendingImport()))!;
          expect(intent.phase, LibraryImportPhase.rollingBack);
          expect(intent.profile.schemaVersion, version);
          final files = jsonDecode(await journal.readAsString())['files'] as Map;
          if (sqlOnly) {
            expect(files, isEmpty);
            await expectFilesExact(beforeFiles);
            await journal.delete(); // SQLite alone must suffice.
          } else {
            expect(intent.profile.runtime?.alternatePosters, isFalse);
            for (final name in ['vela_appearance.json', 'vela_shortcuts.json']) {
              expect(files, containsPair(name, null));
              expect(await dataFile(name).exists(), isTrue);
            }
          }
          final appliedDb = await captureDbDigest(db);
          expect(appliedDb, isNot(equals(beforeDb)));
          await db.close();
          db = await SqliteLibraryRepository.open(data);
          final service = VelaProfileBackupService(directory: dir, repository: db);
          final recovered = await service.recoverPendingImport();
          expect(recovered.success, isTrue);
          expect(recovered.needsReload, !sqlOnly);
          expect(recovered.restoredSections, sqlOnly
              ? isEmpty : unorderedEquals(['shortcuts', 'appearance', 'settings']));
          await expectFilesExact(beforeFiles);
          expect(await captureDbDigest(db), beforeDb);
          expect(await db.readSnapshot((v) => v.pendingImport()), isNull);
          expect(await journal.exists(), isFalse);

          expect((await service.importFromFile(input)).success, isTrue);
          await db.close();
          db = await SqliteLibraryRepository.open(data);
          expect(await db.readSnapshot((v) => v.pendingImport()), isNull);
          expect(await journal.exists(), isFalse);
          expect(await captureDbDigest(db), appliedDb);
          await db.readSnapshot((v) async {
            final active = (await v.pendingWatch())
                .where((row) => row.status == PendingWatchStatus.pending);
            expect(active.single.watch.displayTitle, 'Orbit 01');
            expect(active.single.watch.lastPositionMs, 30000);
            expect((await v.preference('orbit'))?.danmakuOffsetMs, version == 2 ? -500 : 250);
          });
          if (sqlOnly) {
            await expectFilesExact(beforeFiles);
          } else {
            final exported = await VelaProfileBackupService(
              directory: dir, repository: db,
            ).buildProfile();
            expect(exported.runtime?.alternatePosters, isFalse);
            expect(exported.appearance?.reduceMotion, isTrue);
            expect(exported.shortcuts?.mouseWheelAction, MouseWheelAction.seek);
          }
        });
      }
    }

    for (final fault in ['missing', 'key', 'marker', 'null', 'sql']) {
      test('rollback evidence $fault across two reopens', () async {
        final sql = fault == 'sql';
        final valid = sql || fault == 'null';
        final profile = VelaProfileBackup.sanitized(
          schemaVersion: VelaProfileBackup.v2SchemaVersion,
          exportedAtUtcIso: '2026-12-14T00:00:00Z',
          appVersion: '1.0.0',
          shortcuts: sql ? null : ShortcutConfig.defaults,
          runtime: fault == 'marker'
              ? const AppRuntimePreferences(allowMultiInstance: true)
              : null,
          manualBangumiBindings: const [
            ProfileManualBangumiBinding(
              seriesScopeKey: 'series:bgm:2', bangumiSubjectId: 2,
              bangumiChineseTitle: 'New', bangumiOriginalTitle: 'New',
              updatedAtUtcIso: '2026-12-14T00:00:00Z',
            ),
          ],
        );
        final before = await captureDbDigest(db);
        final input = await dataFile('pending.vela-profile')
            .writeAsString(profile.encodePrettyJson());
        final crash = VelaProfileBackupService(
          directory: Directory(data.rootPath), repository: db,
          beforePhaseHook: (stage) {
            if (stage == 'before_committed_marker' || stage == 'during_rollback') {
              throw StateError(stage);
            }
          },
        );
        expect((await crash.importFromFile(input)).success, isFalse);
        final changed = await captureDbDigest(db);
        expect(changed, isNot(equals(before)));
        final pending = (await db.readSnapshot((v) => v.pendingImport()))!;
        expect(pending.phase, LibraryImportPhase.rollingBack);
        final journal = dataFile(p.join('library', '.profile-import.json'));
        const key = 'vela_shortcuts.json';
        if (sql || fault == 'missing') {
          await journal.delete();
        } else {
          final doc = jsonDecode(await journal.readAsString()) as Map;
          final files = doc['files'] as Map;
          expect(files.containsKey(key), isTrue);
          expect(files[key], isNull);
          if (!valid) {
            files.remove(fault == 'key' ? key : LocalStartupService.multiInstanceMarker);
            await journal.writeAsString(jsonEncode(doc));
          }
        }
        final held = await snapshotFiles([...trackedFiles, p.join('library', '.profile-import.json')]);
        for (final first in [true, false]) {
          await db.close();
          db = await SqliteLibraryRepository.open(data);
          final result = await VelaProfileBackupService(
            directory: Directory(data.rootPath), repository: db,
          ).recoverPendingImport();
          expect(result.success, valid);
          expect(result.restoredSections, first && fault == 'null' ? ['shortcuts'] : isEmpty);
          expect(await captureDbDigest(db), valid ? before : changed);
          final intent = await db.readSnapshot((v) => v.pendingImport());
          expect(intent?.operationId, valid ? null : pending.operationId);
          if (valid) {
            expect(await dataFile(key).exists(), isFalse);
            expect(await journal.exists(), isFalse);
          } else {
            expect(result.warnings, contains('recovery_snapshot'));
            await expectFilesExact(held);
            expect(await db.readM3Snapshot(
              (v) => v.pendingImportRollbackSnapshot(pending.operationId),
            ), isNotNull);
          }
        }
      });
    }

    Future<void> recoverApplying(String fault) async {
      final importFile = await seedBaselineAndBuildV2Import();
      final beforeFiles = await snapshotFiles(trackedFiles);
      final beforeDb = await captureDbDigest(db);
      final parsedProfile = VelaProfileBackup.decodeAndValidate(
        await importFile.readAsString(),
      ).profile!;

      const adapter = ProfileBackupRecoveryAdapter();
      final beforeSnapshot = await db.readSnapshot(
        (v) => adapter.captureBeforeImage(v, parsedProfile),
      );
      final plan = adapter.buildPreflightPlan(
        profile: parsedProfile,
        before: beforeSnapshot,
        effectiveCustomSlotIds: const <String>{},
        operationId: 'hard-kill-applying',
      );

      await db.m3Transaction((tx) async {
        await tx.prepareImport('hard-kill-applying', parsedProfile);
        await tx.updateImportPhase(
          'hard-kill-applying',
          LibraryImportPhase.applying,
          rollbackSnapshotJson: beforeSnapshot.toJsonString(),
        );
        await adapter.applyV2Partitions(tx, plan, DateTime.utc(2026, 12, 14));
      });
      final journal = dataFile(p.join('library', '.profile-import.json'));
      final files = {
        for (final entry in beforeFiles.entries)
          entry.key: entry.value == null ? null : base64Encode(entry.value!),
      };
      String encode() => jsonEncode({'operationId': 'hard-kill-applying', 'files': files});
      final complete = encode();
      if (fault == 'key') files.remove('vela_shortcuts.json');
      if (fault != 'missing') await journal.writeAsString(encode());
      await dataFile('vela_workspace.json').writeAsString('{"corrupt":true}');
      await dataFile('vela_shortcuts.json').writeAsString('{"mutated":true}');
      if (fault != 'complete') {
        final held = await snapshotFiles([...trackedFiles, p.join('library', '.profile-import.json')]);
        final changed = await captureDbDigest(db);
        for (var attempt = 0; attempt < 2; attempt++) {
          await db.close();
          db = await SqliteLibraryRepository.open(data);
          final service = VelaProfileBackupService(directory: Directory(data.rootPath), repository: db);
          final denied = await service.recoverPendingImport();
          expect(denied.success, isFalse);
          expect(denied.warnings, contains('recovery_snapshot'));
          expect(denied.restoredSections, isEmpty);
          expect((await db.readSnapshot((v) => v.pendingImport()))?.phase, LibraryImportPhase.applying);
          expect(await captureDbDigest(db), changed);
          await expectFilesExact(held);
        }
        await journal.writeAsString(complete);
      }
      // Simulate restart into recoverPendingImport().
      await db.close();
      db = await SqliteLibraryRepository.open(data);
      final service = VelaProfileBackupService(directory: Directory(data.rootPath), repository: db);
      final r1 = await service.recoverPendingImport();
      expect(r1.success, isTrue);
      await expectFilesExact(beforeFiles);
      expect(await captureDbDigest(db), equals(beforeDb));
      expect(await db.readSnapshot((v) => v.pendingImport()), isNull);
      expect(await journal.exists(), isFalse);

      // Idempotent second call.
      expect((await service.recoverPendingImport()).success, isTrue);
      expect(await captureDbDigest(db), equals(beforeDb));
    }

    test('hard-kill in applying phase recovers exact SQLite and JSON before-image on restart', () => recoverApplying('complete'));
    for (final fault in ['missing', 'key']) {
      test('applying rejects $fault twice before repair', () => recoverApplying(fault));
    }
  });
}
