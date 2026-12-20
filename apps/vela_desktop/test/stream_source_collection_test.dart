import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_repository_index.dart';
import 'package:vela_desktop/src/media/stream_source_collection.dart';

const String _baseA = 'https://repo-a.sample.invalid/rules/';
const String _baseB = 'https://repo-b.sample.invalid/rules/';

String _ruleJson(
  String name, {
  String version = '1',
  String search = 'find',
  bool webview = false,
  String? host,
}) {
  final targetHost = host ?? '${name.toLowerCase()}.sample.invalid';
  final base = 'https://$targetHost/';
  return jsonEncode(<String, Object?>{
    'name': name,
    'version': version,
    'api': '10',
    'type': 'anime',
    'baseURL': base,
    'muliSources': true,
    'useWebview': webview,
    'useNativePlayer': true,
    'searchURL': '${base}search?q=@keyword&v=$search',
    'searchList': '//article',
    'searchName': '//a',
    'searchResult': '//a',
    'chapterRoads': '//section',
    'chapterResult': '//a',
    'userAgent': '',
  });
}

List<Map<String, Object?>> _baseEntries() => <Map<String, Object?>>[
  for (var i = 1; i <= 13; i++)
    <String, Object?>{
      'name': 'Source${i.toString().padLeft(2, '0')}',
      'version': '1',
      'useNativePlayer': i != 3,
      'antiCrawlerEnabled': false,
      'author': 'Tester',
      'lastUpdate': '2026-01-01',
    },
];

Map<String, String> _bodiesFor(List<Map<String, Object?>> entries) =>
    <String, String>{
      for (final entry in entries)
        '${entry['name'] as String}.json': _ruleJson(
          entry['name'] as String,
          version: entry['version'] as String,
        ),
    };

String _indexJson(List<Map<String, Object?>> entries) => jsonEncode(entries);

final class _Fetcher implements StreamRepositoryFetcher {
  _Fetcher(this.routes);
  final Map<String, String> routes;
  final List<Uri> requests = <Uri>[];

  @override
  Future<StreamRepositoryFetchResponse> fetch(
    Uri uri, {
    required int maxBytes,
    StreamRequestCancellation? cancellation,
  }) async {
    requests.add(uri);
    final body = routes[uri.toString()];
    if (body == null) {
      return StreamRepositoryFetchResponse.failure(
        'httpError',
        '服务器返回错误状态',
        statusCode: 404,
      );
    }
    final bytes = Uint8List.fromList(utf8.encode(body));
    if (bytes.length > maxBytes) {
      return StreamRepositoryFetchResponse.failure(
        'responseTooLarge',
        '响应内容超过大小限制',
      );
    }
    return StreamRepositoryFetchResponse.success(
      statusCode: 200,
      headers: const <String, String>{'content-type': 'application/json'},
      bodyBytes: bytes,
      uri: uri,
    );
  }
}

StreamRepositoryClient _client(_Fetcher fetcher) => StreamRepositoryClient(
  fetcher: fetcher,
  capabilities: const StreamRepositoryCapabilities(
    supported: <String>{
      'nativeplayer',
      'xpath',
      'api',
      'mulisources',
      'webview',
      'anticrawler',
    },
    knownUnsupported: <String>{},
  ),
);

Future<StreamRepositoryIndexSnapshot> _loadSnapshot(
  String indexJson, {
  String base = _baseA,
}) async {
  final fetcher = _Fetcher(<String, String>{
    '${base}index.json': indexJson,
  });
  return _client(fetcher).loadIndex(base);
}

StreamSourceCollectionSnapshot _seed({
  String repositoryId = 'repo-a',
  String collectionId = 'col-a',
  String upstreamId = 'default',
  String? sourceOrigin,
}) {
  var snapshot = StreamSourceCollectionSnapshot.empty();
  snapshot = addSourceRepository(
    snapshot,
    repositoryId: repositoryId,
    upstreamId: 'up-a',
    sourceOrigin: sourceOrigin,
    name: 'Repository $repositoryId',
  );
  return addSourceCollection(
    snapshot,
    repositoryId: repositoryId,
    collectionId: collectionId,
    upstreamId: upstreamId,
    name: 'Collection $collectionId',
  );
}

Future<StreamSourceCollectionSnapshot> _applyAll({
  required StreamSourceCollectionSnapshot snapshot,
  required String indexJson,
  required Map<String, String> bodies,
  required DateTime now,
  String repositoryId = 'repo-a',
  String collectionId = 'col-a',
  String base = _baseA,
}) async {
  final index = await _loadSnapshot(indexJson, base: base);
  final preview = previewSourceUpdates(
    snapshot,
    repositoryId: repositoryId,
    collectionId: collectionId,
    index: index,
    ruleJsonByFile: bodies,
  );
  final ticket = createSourceUpdateTicket(
    preview,
    selectedKeys: preview.applicableKeys,
    now: now,
    ttl: const Duration(minutes: 10),
  );
  final result = applySourceUpdate(
    snapshot,
    ticket,
    index: index,
    ruleJsonByFile: bodies,
    now: now.add(const Duration(seconds: 30)),
  );
  expect(result.applied, isTrue, reason: result.message);
  return result.snapshot;
}

Future<({
  StreamRepositoryIndexSnapshot index,
  StreamRepositoryDownloadBatch batch,
  StreamSourceAuthorizationSummary authorization,
})> _r1Install({
  required String repositoryId,
  String upstreamId = 'up-a',
  String base = _baseA,
  required List<Map<String, Object?>> entries,
  required Map<String, String> bodies,
  Set<String>? allowedDomains,
  Map<String, String>? digestOverrides,
  bool confirm = true,
}) async {
  final routes = <String, String>{'${base}index.json': _indexJson(entries)};
  for (final entry in entries) {
    final file = '${entry['name'] as String}.json';
    final body = bodies[file];
    if (body != null) routes['$base$file'] = body;
  }
  final fetcher = _Fetcher(routes);
  final client = _client(fetcher);
  final index = await client.loadIndex(base);
  final downloads = await client.downloadRules(index);
  final digests = <String, String>{
    for (final result in downloads.results)
      if (result.digest != null) result.entry.key: result.digest!,
    ...?digestOverrides,
  };
  final domains = allowedDomains ??
      <String>{
        for (final entry in entries)
          if (bodies['${entry['name'] as String}.json'] != null)
            '${(entry['name'] as String).toLowerCase()}.sample.invalid',
      };
  final auth = createSourceAuthorizationSummary(
    repositoryId: repositoryId,
    upstreamId: upstreamId,
    origin: index.origin,
    indexDigest: index.indexDigest,
    allowedDomains: domains,
    ruleDigests: digests,
  );
  final batch = confirm
      ? client.confirmBatch(index, downloads, expectedDigests: digests)
      : downloads;
  return (index: index, batch: batch, authorization: auth);
}

DateTime _now() => DateTime.utc(2026, 1, 2, 4, 0, 0);

void main() {
  group('R1 repository index consumption', () {
    test('consumes R1 snapshot and scoped collection entries without duplicate parser', () async {
      final snapshot = StreamSourceCollectionSnapshot.empty()
          ..toString();
      var seeded = addSourceRepository(
        snapshot,
        repositoryId: 'repo-a',
        upstreamId: 'up-a',
        name: 'Repo A',
      );
      seeded = addSourceCollection(
        seeded,
        repositoryId: 'repo-a',
        collectionId: 'col-main',
        upstreamId: 'main',
        name: 'Main',
      );
      seeded = addSourceCollection(
        seeded,
        repositoryId: 'repo-a',
        collectionId: 'col-extra',
        upstreamId: 'extra',
        name: 'Extra',
      );
      final entry = <String, Object?>{
        'name': 'shared-name',
        'version': '1',
        'useNativePlayer': true,
        'antiCrawlerEnabled': false,
        'author': 'Tester',
        'lastUpdate': '2026-01-01',
      };
      final indexJson = jsonEncode(<String, Object?>{
        'collections': <String, Object?>{
          'main': <Object?>[entry],
          'extra': <Object?>[
            <String, Object?>{...entry, 'version': '2'},
          ],
        },
      });
      final index = await _loadSnapshot(indexJson);
      expect(index.collections.map((c) => c.name), ['main', 'extra']);
      final mainPreview = previewSourceUpdates(
        seeded,
        repositoryId: 'repo-a',
        collectionId: 'col-main',
        index: index,
        ruleJsonByFile: <String, String>{
          'shared-name.json': _ruleJson('shared-name', version: '1'),
        },
      );
      expect(mainPreview.changes.single.kind, StreamSourceUpdateKind.added);
      expect(mainPreview.changes.single.newVersion, '1');
      final extraPreview = previewSourceUpdates(
        seeded,
        repositoryId: 'repo-a',
        collectionId: 'col-extra',
        index: index,
        ruleJsonByFile: <String, String>{
          'shared-name.json': _ruleJson('shared-name', version: '2'),
        },
      );
      expect(extraPreview.changes.single.newVersion, '2');
      await expectLater(
        _loadSnapshot('[{"name":"x"}]'),
        throwsA(isA<StreamRepositoryException>()),
      );
    });

    test('allocates stable local IDs, preserves direct imports and keeps same names isolated across repos', () async {
      var snapshot = StreamSourceCollectionSnapshot.empty();
      snapshot = addSourceRepository(snapshot, name: 'Same Name');
      expect(snapshot.repositories.single.repositoryId, 'repo-1');
      snapshot = addSourceRepository(snapshot, name: 'Same Name');
      expect(snapshot.repositories.map((r) => r.repositoryId), ['repo-1', 'repo-2']);
      snapshot = addSourceCollection(snapshot, repositoryId: 'repo-1', name: 'Shared');
      snapshot = addSourceCollection(snapshot, repositoryId: 'repo-2', name: 'Shared');
      expect(snapshot.repositories[0].collections.single.collectionId, 'collection-1');
      expect(snapshot.repositories[1].collections.single.collectionId, 'collection-1');
      snapshot = importDirectSourceRule(
        snapshot,
        itemId: 'direct-custom',
        ruleJson: _ruleJson('Direct'),
      );
      expect(snapshot.directItems.single.itemId, 'direct-custom');
      var repoA = _seed(repositoryId: 'repo-a');
      var repoB = _seed(repositoryId: 'repo-b', sourceOrigin: _origin(_baseB));
      final entries = _baseEntries();
      final bodies = _bodiesFor(entries);
      repoA = await _applyAll(snapshot: repoA, indexJson: _indexJson(entries), bodies: bodies, now: _now());
      repoB = await _applyAll(
        snapshot: repoB,
        indexJson: _indexJson(entries),
        bodies: bodies,
        now: _now(),
        repositoryId: 'repo-b',
        base: _baseB,
      );
      expect(
        repoA.collectionOrNull('repo-a', 'col-a')!.items.firstWhere((i) => i.upstreamId == 'Source01').itemId,
        'item-1',
      );
      expect(
        repoB.collectionOrNull('repo-b', 'col-a')!.items.firstWhere((i) => i.upstreamId == 'Source01').itemId,
        'item-1',
      );
      final rolled = rollbackSourceRepository(repoA, repositoryId: 'repo-a');
      expect(rolled.applied, isTrue);
      final rebased = await _loadSnapshot(_indexJson(entries));
      expect(rebased.entries, isNotEmpty);
      final withDirect = importDirectSourceRule(rolled.snapshot, ruleJson: _ruleJson('Direct'));
      final removed = removeSourceRepository(
        withDirect,
        repositoryId: 'repo-a',
        choice: StreamSourceRemovalChoice.removeInstalled,
      );
      expect(removed.repositories, isEmpty);
      expect(removed.directItems.single.name, 'Direct');
    });
  });

  group('update preview and CAS', () {
    test('rename is not guessed by name and update preview reports all diff kinds', () async {
      final entries = _baseEntries();
      var snapshot = _seed();
      snapshot = await _applyAll(
        snapshot: snapshot,
        indexJson: _indexJson(entries),
        bodies: _bodiesFor(entries),
        now: _now(),
      );
      final next = _baseEntries();
      final nextBodies = _bodiesFor(next);
      nextBodies['Source01.json'] = _ruleJson('Source01', search: 'changed');
      next[1]['version'] = '2';
      nextBodies['Source02.json'] = _ruleJson('Source02', version: '2');
      next[2]['useNativePlayer'] = true;
      next[3]['author'] = 'New Author';
      nextBodies.remove('Source06.json');
      nextBodies['Source07.json'] = jsonEncode(<String, Object?>{
        'name': 'Source07',
        'version': '1',
        'baseURL': 'https://source07.sample.invalid/',
        'searchURL': 'https://source07.sample.invalid/find',
        'script': 'alert(1)',
      });
      next[7]['name'] = 'Source14';
      nextBodies.remove('Source08.json');
      nextBodies['Source14.json'] = _ruleJson('Source14');
      nextBodies['Source09.json'] = '{not valid json';
      final nextIndex = await _loadSnapshot(_indexJson(next));
      final preview = previewSourceUpdates(
        snapshot,
        repositoryId: 'repo-a',
        collectionId: 'col-a',
        index: nextIndex,
        ruleJsonByFile: nextBodies,
      );
      expect(preview.localRevision, snapshot.revision);
      final byKey = {for (final change in preview.changes) change.key: change};
      expect(byKey['Source01']!.kind, StreamSourceUpdateKind.contentChanged);
      expect(byKey['Source01']!.sameVersionContentChanged, isTrue);
      expect(byKey['Source02']!.kind, StreamSourceUpdateKind.versionChanged);
      expect(byKey['Source03']!.kind, StreamSourceUpdateKind.permissionExpanded);
      expect(byKey['Source03']!.permissionExpanded, isTrue);
      expect(byKey['Source04']!.kind, StreamSourceUpdateKind.metadataChanged);
      expect(byKey['Source06']!.kind, StreamSourceUpdateKind.lost);
      expect(byKey['Source06']!.canApply, isFalse);
      expect(byKey['Source07']!.kind, StreamSourceUpdateKind.dangerous);
      expect(byKey['Source09']!.kind, StreamSourceUpdateKind.invalid);
      expect(byKey['Source08']!.kind, StreamSourceUpdateKind.delisted);
      expect(byKey['Source14']!.kind, StreamSourceUpdateKind.added);
      expect(preview.failedKeys, containsAll(['Source06', 'Source07', 'Source09']));
      expect(preview.applicableKeys, containsAll(['Source01', 'Source02', 'Source03', 'Source14']));

      final renamed = _baseEntries();
      renamed[0]['name'] = 'Renamed01';
      final renamedIndex = await _loadSnapshot(_indexJson(renamed));
      final renamedPreview = previewSourceUpdates(
        snapshot,
        repositoryId: 'repo-a',
        collectionId: 'col-a',
        index: renamedIndex,
        ruleJsonByFile: _bodiesFor(renamed),
      );
      expect(renamedPreview.changeFor('Renamed01')!.kind, StreamSourceUpdateKind.added);
      expect(renamedPreview.changeFor('Source01')!.kind, StreamSourceUpdateKind.delisted);
    });

    test('ticket binds local revision, index, body, permissions and rejects stale/expired/old responses', () async {
      final entries = _baseEntries();
      var snapshot = _seed();
      snapshot = await _applyAll(
        snapshot: snapshot,
        indexJson: _indexJson(entries),
        bodies: _bodiesFor(entries),
        now: _now(),
      );
      final target = snapshot
          .collectionOrNull('repo-a', 'col-a')!
          .items
          .firstWhere((i) => i.upstreamId == 'Source01');
      snapshot = setSourceItemEnabled(snapshot, 'repo-a', 'col-a', target.itemId, false);
      final next = _baseEntries();
      final nextBodies = _bodiesFor(next);
      next[0]['version'] = '2';
      nextBodies['Source01.json'] = _ruleJson('Source01', version: '2');
      next[1]['version'] = '2';
      nextBodies['Source02.json'] = _ruleJson('Source02', version: '2');
      final index = await _loadSnapshot(_indexJson(next));
      final preview = previewSourceUpdates(
        snapshot,
        repositoryId: 'repo-a',
        collectionId: 'col-a',
        index: index,
        ruleJsonByFile: nextBodies,
      );
      final ticket = createSourceUpdateTicket(
        preview,
        selectedKeys: const {'Source01', 'Source02'},
        now: _now(),
        ttl: const Duration(minutes: 5),
      );
      expect(ticket.localRevision, snapshot.revision);
      expect(ticket.indexDigest, index.indexDigest);
      expect(ticket.bodyDigests['Source01'], hasLength(64));
      expect(ticket.permissions['Source01']!.domains, {'source01.sample.invalid'});
      final before = snapshot.toJsonString();
      final changedPermissions = Map<String, String>.from(nextBodies);
      changedPermissions['Source01.json'] = _ruleJson('Source01', version: '2', webview: true);
      final permissionRejected = applySourceUpdate(
        snapshot,
        ticket,
        index: index,
        ruleJsonByFile: changedPermissions,
        now: _now().add(const Duration(seconds: 10)),
      );
      expect(permissionRejected.applied, isFalse);
      expect(permissionRejected.code, 'permission_changed');
      expect(permissionRejected.failedKeys, {'Source01'});
      expect(permissionRejected.snapshot.toJsonString(), before);
      final changedBody = Map<String, String>.from(nextBodies);
      changedBody['Source02.json'] = _ruleJson('Source02', version: '2', search: 'other');
      final bodyRejected = applySourceUpdate(
        snapshot,
        ticket,
        index: index,
        ruleJsonByFile: changedBody,
        now: _now().add(const Duration(seconds: 10)),
      );
      expect(bodyRejected.applied, isFalse);
      expect(bodyRejected.code, 'body_changed');
      expect(bodyRejected.failedKeys, {'Source02'});
      final otherEntries = _baseEntries();
      otherEntries[0]['version'] = '2';
      otherEntries[0]['author'] = 'Other';
      final oldIndex = await _loadSnapshot(_indexJson(otherEntries));
      final oldIndexResult = applySourceUpdate(
        snapshot,
        ticket,
        index: oldIndex,
        ruleJsonByFile: nextBodies,
        now: _now().add(const Duration(seconds: 10)),
      );
      expect(oldIndexResult.applied, isFalse);
      expect(oldIndexResult.code, 'index_changed');
      final expired = applySourceUpdate(
        snapshot,
        ticket,
        index: index,
        ruleJsonByFile: nextBodies,
        now: _now().add(const Duration(minutes: 5)),
      );
      expect(expired.applied, isFalse);
      expect(expired.code, 'ticket_expired');
      final staleSnapshot = setRepositoryEnabled(snapshot, 'repo-a', true);
      final stale = applySourceUpdate(
        staleSnapshot,
        ticket,
        index: index,
        ruleJsonByFile: nextBodies,
        now: _now().add(const Duration(seconds: 10)),
      );
      expect(stale.applied, isFalse);
      expect(stale.code, 'stale_revision');
      final ok = applySourceUpdate(
        snapshot,
        ticket,
        index: index,
        ruleJsonByFile: nextBodies,
        now: _now().add(const Duration(seconds: 10)),
      );
      expect(ok.applied, isTrue);
      final changed = ok.snapshot
          .collectionOrNull('repo-a', 'col-a')!
          .items
          .firstWhere((i) => i.upstreamId == 'Source01');
      expect(changed.version, '2');
      expect(changed.enabled, isFalse);
      expect(ok.snapshot.repositoryOrNull('repo-a')!.sourceOrigin, index.origin);
    });

    test('retry only failed keys, rollback and removal policies remain intact', () async {
      final entries = _baseEntries();
      var snapshot = _seed();
      snapshot = await _applyAll(
        snapshot: snapshot,
        indexJson: _indexJson(entries),
        bodies: _bodiesFor(entries),
        now: _now(),
      );
      final before = snapshot.collectionOrNull('repo-a', 'col-a')!;
      final next = _baseEntries();
      next[0]['version'] = '2';
      next[1]['version'] = '2';
      final nextBodies = _bodiesFor(next);
      final index = await _loadSnapshot(_indexJson(next));
      final preview = previewSourceUpdates(
        snapshot,
        repositoryId: 'repo-a',
        collectionId: 'col-a',
        index: index,
        ruleJsonByFile: nextBodies,
      );
      final ticket = createSourceUpdateTicket(
        preview,
        selectedKeys: const {'Source01'},
        now: _now(),
        ttl: const Duration(minutes: 5),
      );
      final applied = applySourceUpdate(
        snapshot,
        ticket,
        index: index,
        ruleJsonByFile: nextBodies,
        now: _now().add(const Duration(seconds: 10)),
      );
      expect(applied.applied, isTrue);
      snapshot = applied.snapshot;
      final later = _baseEntries();
      later[0]['version'] = '2';
      later[1]['version'] = '2';
      later[2]['version'] = '2';
      final laterBodies = _bodiesFor(later);
      final laterIndex = await _loadSnapshot(_indexJson(later));
      final retryPreview = previewSourceUpdates(
        snapshot,
        repositoryId: 'repo-a',
        collectionId: 'col-a',
        index: laterIndex,
        ruleJsonByFile: laterBodies,
        onlyKeys: const {'Source03'},
      );
      expect(retryPreview.changes.map((c) => c.key), ['Source03']);
      final retryTicket = createSourceUpdateTicket(
        retryPreview,
        selectedKeys: retryPreview.applicableKeys,
        now: _now().add(const Duration(minutes: 1)),
        ttl: const Duration(minutes: 5),
      );
      final retry = applySourceUpdate(
        snapshot,
        retryTicket,
        index: laterIndex,
        ruleJsonByFile: laterBodies,
        now: _now().add(const Duration(minutes: 1, seconds: 10)),
      );
      expect(retry.applied, isTrue);
      expect(
        retry.snapshot
            .collectionOrNull('repo-a', 'col-a')!
            .items
            .firstWhere((i) => i.upstreamId == 'Source03')
            .version,
        '2',
      );

      final item = retry.snapshot
          .collectionOrNull('repo-a', 'col-a')!
          .items
          .firstWhere((i) => i.upstreamId == 'Source01');
      final blocked = blockSourceItem(
        retry.snapshot,
        repositoryId: 'repo-a',
        collectionId: 'col-a',
        itemId: item.itemId,
        safety: StreamSourceItemSafety.dangerous,
        reason: 'dangerous_rule',
      );
      expect(
        () => setSourceItemEnabled(blocked, 'repo-a', 'col-a', item.itemId, true),
        throwsA(isA<StreamSourceCollectionException>()),
      );
      expect(blocked.collectionOrNull('repo-a', 'col-a')!.preferredItemIds,
          isNot(contains(item.itemId)));
      final rolled = rollbackSourceRepository(blocked, repositoryId: 'repo-a');
      expect(rolled.applied, isTrue);
      final restored = rolled.snapshot
          .collectionOrNull('repo-a', 'col-a')!
          .items
          .firstWhere((i) => i.upstreamId == 'Source01');
      expect(restored.safety, StreamSourceItemSafety.dangerous);
      expect(restored.enabled, isFalse);
      final disabled = removeSourceRepository(
        rolled.snapshot,
        repositoryId: 'repo-a',
        choice: StreamSourceRemovalChoice.disable,
      );
      expect(disabled.repositoryOrNull('repo-a')!.enabled, isFalse);
      expect(disabled.repositoryOrNull('repo-a')!.updatesStopped, isTrue);
      expect(disabled.repositoryOrNull('repo-a')!.collections.single.items,
          isNotEmpty);
      final kept = removeSourceRepository(
        rolled.snapshot,
        repositoryId: 'repo-a',
        choice: StreamSourceRemovalChoice.keep,
      );
      expect(kept.repositoryOrNull('repo-a')!.detached, isTrue);
      expect(kept.repositoryOrNull('repo-a')!.updatesStopped, isTrue);
      final removed = removeSourceRepository(
        rolled.snapshot,
        repositoryId: 'repo-a',
        choice: StreamSourceRemovalChoice.removeInstalled,
      );
      expect(removed.repositories, isEmpty);
      final beforeDigest = before.items.firstWhere((i) => i.upstreamId == 'Source01').ruleDigest;
      final parsed = StreamSourceCollectionSnapshot.parseSnapshot(blocked.toJsonString());
      expect(parsed.repositories.single.collections.single.items.length, 13);
      expect(parsed.toJsonString(), blocked.toJsonString());
      expect(beforeDigest, hasLength(64));
    });
  });

  group('R1 -> R2 install preview and authorization', () {
    test('converts R1 confirmed flat unsigned downloads to user-confirmable install preview', () async {
      final entries = _baseEntries();
      final bodies = _bodiesFor(entries);
      final prepared = await _r1Install(
        repositoryId: 'repo-a',
        entries: entries,
        bodies: bodies,
      );
      final snapshot = _seed();
      final preview = buildSourceCollectionInstallPreview(
        snapshot,
        repositoryId: 'repo-a',
        collectionId: 'col-a',
        index: prepared.index,
        downloads: prepared.batch,
        authorization: prepared.authorization,
      );
      expect(preview.bindingValid, isTrue);
      expect(preview.bindingCode, 'bound');
      expect(preview.authorizationStatus, StreamSourceAuthorizationStatus.unreviewed);
      expect(preview.authorizationLabel, '未核准');
      expect(preview.authorizationMessage, contains('未获 Vela 审核'));
      expect(
        preview.entries.where((e) => e.kind == StreamSourceInstallPreviewKind.added).length,
        13,
      );
      expect(preview.entries.every((e) => !e.permissionExpansion), isTrue);
      expect(preview.entries.first.selfDeclaredAuthor, 'Tester');
      expect(preview.hasPermissionExpansion, isFalse);
      expect(preview.requiresPermissionConfirmation, isTrue);
      expect(preview.requiresConfirmation, isTrue);
      expect(preview.canInstall, isFalse);
      expect(preview.installableEntries, hasLength(13));
      final confirmed = confirmSourceCollectionInstallPermissions(preview, confirmed: true);
      expect(confirmed.canInstall, isTrue);
      expect(confirmed.requiresConfirmation, isFalse);
      final json = confirmed.toJson();
      expect(json['schema'], 'vela.stream_source_install_preview.v1');
      expect(json['authorizationStatus'], 'unreviewed');
      expect(json['authorizationLabel'], '未核准');
      expect(json.containsKey('authorizationSignature'), isFalse);
      expect(json.containsKey('maintainerId'), isFalse);
      expect(prepared.authorization.toJson().containsKey('signature'), isFalse);
      expect(snapshot.repositories.single.collections.single.items, isEmpty);
    });

    test('digest summary only prevents drift without signatures or keys', () async {
      final entries = _baseEntries();
      final bodies = _bodiesFor(entries);
      final prepared = await _r1Install(
        repositoryId: 'repo-a',
        entries: entries,
        bodies: bodies,
        digestOverrides: <String, String>{'default/Source01': 'a' * 64},
      );
      final snapshot = _seed();
      final driftPreview = buildSourceCollectionInstallPreview(
        snapshot,
        repositoryId: 'repo-a',
        collectionId: 'col-a',
        index: prepared.index,
        downloads: prepared.batch,
        authorization: prepared.authorization,
      );
      expect(driftPreview.bindingValid, isTrue);
      final drifted = driftPreview.entries.firstWhere((e) => e.name == 'Source01');
      expect(drifted.kind, StreamSourceInstallPreviewKind.excluded);
      expect(drifted.reasonCode, 'digest_drift');
      expect(driftPreview.entries.where((e) => e.kind == StreamSourceInstallPreviewKind.added).length, 12);

      final wrongIndexSummary = createSourceAuthorizationSummary(
        repositoryId: prepared.authorization.repositoryId,
        upstreamId: prepared.authorization.upstreamId,
        origin: prepared.authorization.origin,
        indexDigest: 'b' * 64,
        allowedDomains: prepared.authorization.allowedDomains,
        ruleDigests: prepared.authorization.ruleDigests,
      );
      final indexDrift = buildSourceCollectionInstallPreview(
        snapshot,
        repositoryId: 'repo-a',
        collectionId: 'col-a',
        index: prepared.index,
        downloads: prepared.batch,
        authorization: wrongIndexSummary,
      );
      expect(indexDrift.bindingValid, isFalse);
      expect(indexDrift.bindingCode, 'digest_drift');
      expect(indexDrift.canInstall, isFalse);
      expect(indexDrift.entries.every((e) => e.kind == StreamSourceInstallPreviewKind.excluded), isTrue);
    });

    test('checks domain set beyond useWebview and flags cross-domain expansion', () async {
      final entries = _baseEntries();
      final bodies = _bodiesFor(entries);
      var snapshot = _seed();
      snapshot = await _applyAll(
        snapshot: snapshot,
        indexJson: _indexJson(entries),
        bodies: bodies,
        now: _now(),
      );
      final changedBodies = Map<String, String>.from(bodies);
      changedBodies['Source01.json'] = _ruleJson(
        'Source01',
        version: '1',
        search: 'changed',
        host: 'other.sample.invalid',
      );
      final oldDomains = <String>{
        for (final entry in entries.skip(1))
          '${(entry['name'] as String).toLowerCase()}.sample.invalid',
        'source01.sample.invalid',
      };
      final blocked = await _r1Install(
        repositoryId: 'repo-a',
        entries: entries,
        bodies: changedBodies,
        allowedDomains: oldDomains,
      );
      final blockedPreview = buildSourceCollectionInstallPreview(
        snapshot,
        repositoryId: 'repo-a',
        collectionId: 'col-a',
        index: blocked.index,
        downloads: blocked.batch,
        authorization: blocked.authorization,
      );
      expect(blockedPreview.bindingValid, isTrue);
      final denied = blockedPreview.entries.firstWhere((e) => e.name == 'Source01');
      expect(denied.kind, StreamSourceInstallPreviewKind.excluded);
      expect(denied.reasonCode, 'domain_not_authorized');
      expect(denied.permissionExpansion, isFalse);

      final allowed = await _r1Install(
        repositoryId: 'repo-a',
        entries: entries,
        bodies: changedBodies,
        allowedDomains: <String>{...oldDomains, 'other.sample.invalid'},
      );
      final allowedPreview = buildSourceCollectionInstallPreview(
        snapshot,
        repositoryId: 'repo-a',
        collectionId: 'col-a',
        index: allowed.index,
        downloads: allowed.batch,
        authorization: allowed.authorization,
      );
      expect(allowedPreview.bindingValid, isTrue);
      expect(allowedPreview.hasPermissionExpansion, isTrue);
      expect(allowedPreview.requiresPermissionConfirmation, isTrue);
      expect(allowedPreview.requiresConfirmation, isTrue);
      expect(allowedPreview.canInstall, isFalse);
      final allowedConfirmed = confirmSourceCollectionInstallPermissions(
        allowedPreview,
        confirmed: true,
      );
      expect(allowedConfirmed.canInstall, isTrue);
      final expanded = allowedPreview.entries.firstWhere((e) => e.name == 'Source01');
      expect(expanded.kind, StreamSourceInstallPreviewKind.updated);
      expect(expanded.permissionExpansion, isTrue);
      expect(expanded.domains, contains('other.sample.invalid'));
      expect(expanded.previousDomains, contains('source01.sample.invalid'));
      expect(snapshot.collectionOrNull('repo-a', 'col-a')!.items.firstWhere((i) => i.upstreamId == 'Source01').permissions.domains,
          {'source01.sample.invalid'});
    });

    test('does not revive disabled or blocked items and rejects cross-repo same-name takeover', () async {
      final entries = _baseEntries();
      final bodies = _bodiesFor(entries);
      var snapshot = _seed(sourceOrigin: _origin(_baseA));
      snapshot = await _applyAll(
        snapshot: snapshot,
        indexJson: _indexJson(entries),
        bodies: bodies,
        now: _now(),
      );
      final item1 = snapshot
          .collectionOrNull('repo-a', 'col-a')!
          .items
          .firstWhere((i) => i.upstreamId == 'Source01');
      final item2 = snapshot
          .collectionOrNull('repo-a', 'col-a')!
          .items
          .firstWhere((i) => i.upstreamId == 'Source02');
      snapshot = setSourceItemEnabled(snapshot, 'repo-a', 'col-a', item1.itemId, false);
      snapshot = blockSourceItem(
        snapshot,
        repositoryId: 'repo-a',
        collectionId: 'col-a',
        itemId: item2.itemId,
        safety: StreamSourceItemSafety.revoked,
        reason: 'revoked',
      );
      final next = _baseEntries();
      next[0]['version'] = '2';
      next[1]['version'] = '2';
      final nextBodies = _bodiesFor(next);
      final prepared = await _r1Install(
        repositoryId: 'repo-a',
        entries: next,
        bodies: nextBodies,
      );
      final preview = buildSourceCollectionInstallPreview(
        snapshot,
        repositoryId: 'repo-a',
        collectionId: 'col-a',
        index: prepared.index,
        downloads: prepared.batch,
        authorization: prepared.authorization,
      );
      final disabledEntry = preview.entries.firstWhere((e) => e.name == 'Source01');
      expect(disabledEntry.kind, StreamSourceInstallPreviewKind.updated);
      expect(disabledEntry.preservesDisabled, isTrue);
      final blockedEntry = preview.entries.firstWhere((e) => e.name == 'Source02');
      expect(blockedEntry.kind, StreamSourceInstallPreviewKind.excluded);
      expect(blockedEntry.reasonCode, 'blocked_item');
      expect(blockedEntry.preservesDisabled, isTrue);
      final confirmed = confirmSourceCollectionInstallPermissions(preview, confirmed: true);
      expect(
        confirmed.entries.firstWhere((e) => e.name == 'Source02').kind,
        StreamSourceInstallPreviewKind.excluded,
      );
      expect(
        confirmed.entries.firstWhere((e) => e.name == 'Source01').preservesDisabled,
        isTrue,
      );

      final repoB = await _applyAll(
        snapshot: _seed(repositoryId: 'repo-b', sourceOrigin: _origin(_baseB)),
        indexJson: _indexJson(entries),
        bodies: bodies,
        now: _now(),
        repositoryId: 'repo-b',
        base: _baseB,
      );
      final combined = _mergeTwoRepositories(snapshot, repoB);
      final before = combined.toJsonString();
      final crossAuth = await _r1Install(
        repositoryId: 'repo-a',
        entries: entries,
        bodies: bodies,
        base: _baseB,
      );
      final captured = buildSourceCollectionInstallPreview(
        combined,
        repositoryId: 'repo-b',
        collectionId: 'col-a',
        index: crossAuth.index,
        downloads: crossAuth.batch,
        authorization: crossAuth.authorization,
      );
      expect(captured.bindingValid, isFalse);
      expect(captured.bindingCode, 'cross_repo_takeover');
      expect(combined.toJsonString(), before);
      final otherRepoItem = combined
          .collectionOrNull('repo-b', 'col-a')!
          .items
          .firstWhere((i) => i.upstreamId == 'Source01');
      final repoAItem = combined
          .collectionOrNull('repo-a', 'col-a')!
          .items
          .firstWhere((i) => i.upstreamId == 'Source01');
      expect(otherRepoItem.itemId, repoAItem.itemId);
      expect(identical(otherRepoItem, repoAItem), isFalse);
      final sameOriginButB = await _r1Install(
        repositoryId: 'repo-b',
        entries: entries,
        bodies: bodies,
        base: _baseA,
      );
      final staleTarget = buildSourceCollectionInstallPreview(
        combined,
        repositoryId: 'repo-b',
        collectionId: 'col-a',
        index: sameOriginButB.index,
        downloads: sameOriginButB.batch,
        authorization: sameOriginButB.authorization,
      );
      expect(staleTarget.bindingValid, isFalse);
      expect(staleTarget.bindingCode, 'origin_mismatch');
    });
  });

  test('R1 flat index preserves 13 entries order and root rule file names', () async {
    final entries = _baseEntries().reversed.toList();
    final index = await _loadSnapshot(_indexJson(entries));
    expect(index.entries, hasLength(13));
    expect(index.entries.first.name, 'Source13');
    expect(index.entries.last.name, 'Source01');
    expect(index.location.ruleUriFor(index.entries.first.name).toString(),
        '${_baseA}Source13.json');
    expect(index.entries.first.version, '1');
    expect(index.entries.first.useNativePlayer, isTrue);
    expect(index.entries.first.antiCrawlerEnabled, isFalse);
    expect(index.entries.first.author, 'Tester');
    expect(index.entries.first.lastUpdate, '2026-01-01');
  });

  test('R1 rejects non-index and unsafe entries and never treats ranking as playability', () async {
    expect(
      () => const StreamRepositoryIndexParser().parseJson('{}'),
      throwsA(isA<StreamRepositoryException>()),
    );
    final ranked = _baseEntries();
    ranked[0]['popularity'] = 999;
    ranked[1]['popularity'] = 1;
    final index = await _loadSnapshot(_indexJson(ranked));
    expect(index.entries.first.name, 'Source01');
    expect(index.entries[1].name, 'Source02');
    expect(index.entries.first.extra['popularity'], 999);
    final unsafe = _baseEntries();
    unsafe[0]['name'] = '../escape';
    final unsafeIndex = const StreamRepositoryIndexParser().parseJson(
      _indexJson(unsafe),
    );
    expect(unsafeIndex.entries.any((e) => e.name == '../escape'), isFalse);
    expect(unsafeIndex.rejectedEntries.single.code, 'unsafeRuleName');
    final dangerous = _baseEntries();
    dangerous[0]['script'] = 'alert(1)';
    final dangerousIndex = const StreamRepositoryIndexParser().parseJson(
      _indexJson(dangerous),
    );
    expect(dangerousIndex.rejectedEntries.single.code, 'dangerousMetadata');
    final badType = _baseEntries();
    badType[0]['useNativePlayer'] = 'yes';
    final badTypeIndex = const StreamRepositoryIndexParser().parseJson(
      _indexJson(badType),
    );
    expect(badTypeIndex.rejectedEntries.single.code, 'invalidField');
  });

  test('repository stop, collection pause and item disable are independent', () async {
    final entries = _baseEntries();
    final bodies = _bodiesFor(entries);
    var snapshot = _seed();
    snapshot = addSourceCollection(
      snapshot,
      repositoryId: 'repo-a',
      collectionId: 'col-b',
      upstreamId: 'extra',
      name: 'Second',
    );
    snapshot = await _applyAll(
      snapshot: snapshot,
      indexJson: _indexJson(entries),
      bodies: bodies,
      now: _now(),
    );
    final item = snapshot
        .collectionOrNull('repo-a', 'col-a')!
        .items
        .firstWhere((i) => i.upstreamId == 'Source01');
    snapshot = setRepositoryUpdatesStopped(snapshot, 'repo-a', true);
    expect(snapshot.repositoryOrNull('repo-a')!.updatesStopped, isTrue);
    expect(snapshot.repositoryOrNull('repo-a')!.enabled, isTrue);
    expect(snapshot.collectionOrNull('repo-a', 'col-a')!.paused, isFalse);
    expect(isSourceItemActive(snapshot, 'repo-a', 'col-a', item.itemId), isTrue);
    final stoppedIndex = await _loadSnapshot(_indexJson(entries));
    final stoppedPreview = previewSourceUpdates(
      snapshot,
      repositoryId: 'repo-a',
      collectionId: 'col-a',
      index: stoppedIndex,
      ruleJsonByFile: bodies,
    );
    expect(stoppedPreview.updatesStopped, isTrue);
    expect(stoppedPreview.changes, isEmpty);
    snapshot = setRepositoryUpdatesStopped(snapshot, 'repo-a', false);
    snapshot = setCollectionPaused(snapshot, 'repo-a', 'col-a', true);
    expect(snapshot.collectionOrNull('repo-a', 'col-a')!.paused, isTrue);
    expect(snapshot.collectionOrNull('repo-a', 'col-b')!.paused, isFalse);
    expect(activeItemsInCollection(snapshot, 'repo-a', 'col-a'), isEmpty);
    expect(isSourceItemActive(snapshot, 'repo-a', 'col-a', item.itemId), isFalse);
    snapshot = setCollectionPaused(snapshot, 'repo-a', 'col-a', false);
    snapshot = setSourceItemEnabled(snapshot, 'repo-a', 'col-a', item.itemId, false);
    expect(snapshot.repositoryOrNull('repo-a')!.updatesStopped, isFalse);
    expect(snapshot.collectionOrNull('repo-a', 'col-a')!.paused, isFalse);
    expect(isSourceItemActive(snapshot, 'repo-a', 'col-a', item.itemId), isFalse);
    final next = _baseEntries();
    next[0]['version'] = '2';
    final nextIndex = await _loadSnapshot(_indexJson(next));
    final preview = previewSourceUpdates(
      snapshot,
      repositoryId: 'repo-a',
      collectionId: 'col-a',
      index: nextIndex,
      ruleJsonByFile: _bodiesFor(next),
    );
    expect(preview.changes.any((c) => c.key == 'Source01'), isTrue);
  });

  test('order and preference are local and blocked items never revive', () async {
    final entries = _baseEntries();
    var snapshot = _seed();
    snapshot = await _applyAll(
      snapshot: snapshot,
      indexJson: _indexJson(entries),
      bodies: _bodiesFor(entries),
      now: _now(),
    );
    final next = _baseEntries();
    next[1]['version'] = '2';
    snapshot = await _applyAll(
      snapshot: snapshot,
      indexJson: _indexJson(next),
      bodies: _bodiesFor(next),
      now: _now().add(const Duration(minutes: 1)),
    );
    final collection = snapshot.collectionOrNull('repo-a', 'col-a')!;
    final orderedIds = collection.items.reversed.map((i) => i.itemId).toList();
    snapshot = reorderSourceCollection(snapshot, 'repo-a', 'col-a', orderedIds);
    expect(
      snapshot.collectionOrNull('repo-a', 'col-a')!.orderedItems.map((i) => i.itemId),
      orderedIds,
    );
    final firstItem = collection.items.firstWhere((i) => i.upstreamId == 'Source01');
    snapshot = setSourceItemPreferred(
      snapshot,
      'repo-a',
      'col-a',
      firstItem.itemId,
      true,
    );
    expect(snapshot.collectionOrNull('repo-a', 'col-a')!.preferredItemIds,
        [firstItem.itemId]);
    snapshot = blockSourceItem(
      snapshot,
      repositoryId: 'repo-a',
      collectionId: 'col-a',
      itemId: firstItem.itemId,
      safety: StreamSourceItemSafety.revoked,
      reason: 'license_removed',
    );
    final blockedItem = snapshot
        .collectionOrNull('repo-a', 'col-a')!
        .items
        .firstWhere((i) => i.itemId == firstItem.itemId);
    expect(blockedItem.safety, StreamSourceItemSafety.revoked);
    expect(blockedItem.enabled, isFalse);
    expect(snapshot.collectionOrNull('repo-a', 'col-a')!.preferredItemIds,
        isNot(contains(firstItem.itemId)));
    expect(
      () => setSourceItemEnabled(snapshot, 'repo-a', 'col-a', firstItem.itemId, true),
      throwsA(isA<StreamSourceCollectionException>()),
    );
    expect(
      () => setSourceItemPreferred(snapshot, 'repo-a', 'col-a', firstItem.itemId, true),
      throwsA(isA<StreamSourceCollectionException>()),
    );
    final updated = _baseEntries();
    updated[0]['version'] = '2';
    final updatedIndex = await _loadSnapshot(_indexJson(updated));
    final preview = previewSourceUpdates(
      snapshot,
      repositoryId: 'repo-a',
      collectionId: 'col-a',
      index: updatedIndex,
      ruleJsonByFile: _bodiesFor(updated),
    );
    final blockedChange = preview.changeFor('Source01')!;
    expect(blockedChange.kind, StreamSourceUpdateKind.blocked);
    expect(blockedChange.canApply, isFalse);
    final rollback = rollbackSourceRepository(snapshot, repositoryId: 'repo-a');
    expect(rollback.applied, isTrue);
    final restored = rollback.snapshot
        .collectionOrNull('repo-a', 'col-a')!
        .items
        .firstWhere((i) => i.itemId == firstItem.itemId);
    expect(restored.safety, StreamSourceItemSafety.revoked);
    expect(restored.enabled, isFalse);
  });

  test('applies selected subset atomically and preserves same-name user direct rules', () async {
    final entries = _baseEntries();
    var snapshot = _seed();
    snapshot = importDirectSourceRule(
      snapshot,
      itemId: 'user-direct-source01',
      ruleJson: _ruleJson('Source01', search: 'user-authored'),
    );
    final directDigest = snapshot.directItems.single.ruleDigest;
    final directSnapshot = await _applyAll(
      snapshot: snapshot,
      indexJson: _indexJson(entries),
      bodies: _bodiesFor(entries),
      now: _now(),
    );
    final directAfter = directSnapshot.directItems.single;
    expect(directAfter.itemId, 'user-direct-source01');
    expect(directAfter.name, 'Source01');
    expect(directAfter.ruleDigest, directDigest);
    final repoItem = directSnapshot
        .collectionOrNull('repo-a', 'col-a')!
        .items
        .firstWhere((i) => i.upstreamId == 'Source01');
    expect(repoItem.itemId, isNot('user-direct-source01'));
    final prepared = await _r1Install(
      repositoryId: 'repo-a',
      entries: entries,
      bodies: _bodiesFor(entries),
    );
    final preview = buildSourceCollectionInstallPreview(
      directSnapshot,
      repositoryId: 'repo-a',
      collectionId: 'col-a',
      index: prepared.index,
      downloads: prepared.batch,
      authorization: prepared.authorization,
    );
    expect(preview.bindingValid, isTrue);
    expect(
      preview.entries.where((e) => e.name == 'Source01').single.kind,
      StreamSourceInstallPreviewKind.duplicate,
    );
    expect(directSnapshot.directItems.single.ruleDigest, directDigest);

    final next = _baseEntries();
    next[0]['version'] = '2';
    next[1]['version'] = '2';
    final nextIndex = await _loadSnapshot(_indexJson(next));
    final nextBodies = _bodiesFor(next);
    final nextPreview = previewSourceUpdates(
      directSnapshot,
      repositoryId: 'repo-a',
      collectionId: 'col-a',
      index: nextIndex,
      ruleJsonByFile: nextBodies,
    );
    final ticket = createSourceUpdateTicket(
      nextPreview,
      selectedKeys: const {'Source01'},
      now: _now(),
      ttl: const Duration(minutes: 5),
    );
    final applied = applySourceUpdate(
      directSnapshot,
      ticket,
      index: nextIndex,
      ruleJsonByFile: nextBodies,
      now: _now().add(const Duration(seconds: 10)),
    );
    expect(applied.applied, isTrue);
    expect(
      applied.snapshot
          .collectionOrNull('repo-a', 'col-a')!
          .items
          .firstWhere((i) => i.upstreamId == 'Source01')
          .version,
      '2',
    );
    expect(
      applied.snapshot
          .collectionOrNull('repo-a', 'col-a')!
          .items
          .firstWhere((i) => i.upstreamId == 'Source02')
          .version,
      '1',
    );
    expect(applied.snapshot.directItems.single.ruleDigest, directDigest);
  });

  test('malformed or non-index responses never produce a ticket or write', () async {
    final entries = _baseEntries();
    var snapshot = _seed();
    snapshot = await _applyAll(
      snapshot: snapshot,
      indexJson: _indexJson(entries),
      bodies: _bodiesFor(entries),
      now: _now(),
    );
    final before = snapshot.toJsonString();
    await expectLater(
      _loadSnapshot('{}'),
      throwsA(isA<StreamRepositoryException>()),
    );
    await expectLater(
      _loadSnapshot('<!doctype html><html></html>'),
      throwsA(isA<StreamRepositoryException>()),
    );
    expect(snapshot.toJsonString(), before);
  });

  test('blank snapshot contains no default repository or recommendation', () {
    final snapshot = StreamSourceCollectionSnapshot.empty();
    expect(snapshot.repositories, isEmpty);
    expect(snapshot.directItems, isEmpty);
    expect(snapshot.blockRecords, isEmpty);
    final json = jsonDecode(snapshot.toJsonString()) as Map<String, Object?>;
    expect(json['schema'], streamSourceCollectionSchema);
    expect(json.containsKey('recommendations'), isFalse);
    expect(json.containsKey('popularity'), isFalse);
    expect(snapshot.revision, 0);
  });
}

String _origin(String base) => Uri.parse(base).origin;

StreamSourceCollectionSnapshot _mergeTwoRepositories(
  StreamSourceCollectionSnapshot a,
  StreamSourceCollectionSnapshot b,
) => StreamSourceCollectionSnapshot(
  revision: a.revision,
  repositories: <StreamSourceRepository>[
    for (final repo in a.repositories)
      if (repo.repositoryId == 'repo-a') repo,
    for (final repo in b.repositories)
      if (repo.repositoryId == 'repo-b') repo,
  ],
  directItems: a.directItems,
  blockRecords: a.blockRecords,
);
