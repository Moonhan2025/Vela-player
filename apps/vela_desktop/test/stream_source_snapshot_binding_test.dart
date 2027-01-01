import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_repository_index.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/media/stream_source_collection.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/store.dart'
    show normalizeLegacyRuleSnapshotForStorage;

final DateTime _t0 = DateTime.utc(2026, 12, 17, 12);
final DateTime _t1 = _t0.add(const Duration(minutes: 1));
final DateTime _t2 = _t0.add(const Duration(minutes: 2));
const String _baseA = 'https://repo-a.sample.invalid/rules/';

final class _Fetcher implements StreamRepositoryFetcher {
  _Fetcher(this.routes);

  final Map<String, String> routes;

  @override
  Future<StreamRepositoryFetchResponse> fetch(
    Uri uri, {
    required int maxBytes,
    StreamRequestCancellation? cancellation,
  }) async {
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

Future<StreamRepositoryIndexSnapshot> _loadIndexSnapshot(String indexJson) async {
  final fetcher = _Fetcher(<String, String>{'${_baseA}index.json': indexJson});
  final client = StreamRepositoryClient(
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
  return client.loadIndex(_baseA);
}

Map<String, Object?> _declarativeRule({
  required String id,
  required String name,
  String baseUrl = 'https://alpha.example.test',
  bool enabled = true,
}) =>
    <String, Object?>{
      'id': id,
      'name': name,
      'baseUrl': baseUrl,
      'description': 'local fixture',
      'enabled': enabled,
      'search': <String, Object?>{
        'url': '$baseUrl/search?q={keyword}',
        'list': "//li[@class='hit']",
        'name': ".//span[@class='name']/text()",
        'result': ".//a/@href",
      },
      'detail': <String, Object?>{
        'url': '$baseUrl/detail{detailPath}',
        'name': '//h1/text()',
      },
      'chapter': <String, Object?>{
        'url': '$baseUrl/chapters{detailPath}',
        'list': "//ul[@id='chapters']/li",
        'name': './/a/text()',
        'result': './/a/@href',
      },
      'play': <String, Object?>{
        'url': '$baseUrl/play{chapterPath}',
        'list': '//source',
        'name': './@label',
        'result': './@src',
      },
    };

({StreamRuleStoredRule rule, StreamRuleDocument document, CompiledStreamRule compiled})
    _nativeRule({
  required String id,
  required String name,
  String baseUrl = 'https://alpha.example.test',
  bool enabled = true,
}) {
  final entry = const StreamRuleImporter()
      .importPayload(
        _declarativeRule(id: id, name: name, baseUrl: baseUrl, enabled: enabled),
      )
      .entries
      .single;
  expect(entry.disposition, StreamRuleImportDisposition.added);
  expect(entry.rule, isNotNull);
  expect(entry.compiled, isNotNull);
  return (
    rule: StreamRuleStoredRule(
      document: entry.rule!,
      enabled: enabled,
      compiled: entry.compiled!,
    ),
    document: entry.rule!,
    compiled: entry.compiled!,
  );
}

Map<String, Object?> _k1RuleJson(
  String name, {
  String version = '1',
  bool webview = false,
}) =>
    <String, Object?>{
      'name': name,
      'version': version,
      'api': '10',
      'type': 'anime',
      'baseURL': 'https://$name.sample.invalid/',
      'muliSources': true,
      'useWebview': webview,
      'useNativePlayer': true,
      'searchURL': 'https://$name.sample.invalid/find?q=@keyword',
      'searchList': '//article',
      'searchName': '//a',
      'searchResult': '//a',
      'chapterRoads': '//section',
      'chapterResult': '//a',
      'userAgent': '',
    };

Map<String, Object?> _dangerousRuleJson() => <String, Object?>{
      ..._k1RuleJson('danger-source'),
      'search': <String, Object?>{
        'url': 'https://danger.sample.invalid/search?q={keyword}',
        'list': '//article',
        'name': '//a',
        'result': '//a',
        'headers': <String, Object?>{
          'Authorization': 'Bearer fixture-secret-token-12345',
        },
      },
    };

List<Map<String, Object?>> _entries() => <Map<String, Object?>>[
      for (var i = 1; i <= 13; i++)
        <String, Object?>{
          'name': 'source${i.toString().padLeft(2, '0')}',
          'version': '1',
          'useNativePlayer': i != 3,
          'antiCrawlerEnabled': i == 2,
          'author': 'Tester',
          'lastUpdate': '2026-01-01',
        },
    ];

Map<String, String> _bodiesFor(
  List<Map<String, Object?>> entries, {
  String? version,
}) =>
    <String, String>{
      for (final entry in entries)
        '${entry['name']}.json': jsonEncode(
          _k1RuleJson(
            entry['name'] as String,
            version: version ?? entry['version'] as String,
          ),
        ),
    };

StreamSourceCollectionSnapshot _seedRepository({
  String repositoryId = 'repo-a',
  String collectionId = 'col-a',
  String repositoryName = 'Same Repo',
  String collectionName = 'Shared Collection',
}) {
  var snapshot = StreamSourceCollectionSnapshot.empty();
  snapshot = addSourceRepository(
    snapshot,
    repositoryId: repositoryId,
    upstreamId: 'up-$repositoryId',
    name: repositoryName,
  );
  return addSourceCollection(
    snapshot,
    repositoryId: repositoryId,
    collectionId: collectionId,
    upstreamId: 'default',
    name: collectionName,
  );
}

Future<StreamSourceCollectionSnapshot> _applyEntries({
  required StreamSourceCollectionSnapshot snapshot,
  required String repositoryId,
  required String collectionId,
  required List<Map<String, Object?>> entries,
  required DateTime now,
}) async {
  final indexJson = jsonEncode(entries);
  final index = await _loadIndexSnapshot(indexJson);
  final bodies = _bodiesFor(entries);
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

StreamSourceSnapshotPreview _previewOf(
  StreamSourceSnapshotBinding binding,
  StreamSourceSnapshotDocument? base,
  StreamSourceSnapshotAggregate aggregate,
) =>
    binding.previewFrom(base, aggregate);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late VelaDataDir data;
  late SqliteLibraryRepository repo;
  late StreamSourceSnapshotBinding binding;
  var now = _t0;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('vela-source-snapshot-');
    data = VelaDataDir.resolve(<String, String>{
      'LOCALAPPDATA': root.path,
    });
    now = _t0;
    repo = await SqliteLibraryRepository.open(data);
    binding = StreamSourceSnapshotBinding(
      repositoryResolver: () async => repo,
      clock: () => now,
    );
    addTearDown(() async {
      await repo.close();
      if (await root.exists()) await root.delete(recursive: true);
    });
  });

  Future<StreamRuleSnapshotSaveResult> commit(
    StreamSourceSnapshotAggregate aggregate, {
    StreamSourceSnapshotDocument? base,
    DateTime? at,
  }) async {
    if (at != null) now = at;
    final result = await binding.confirm(
      _previewOf(binding, base, aggregate),
    );
    expect(result.outcome, StreamRuleSnapshotSaveOutcome.added);
    return result;
  }

  StreamRuleStoredRule nativeFlag(String key, Object value, String version) {
    final raw = _k1RuleJson('flags', version: version)..remove('useWebview');
    raw[key] = value;
    final entry = const StreamRuleImporter().importPayload(raw).entries.single;
    expect(entry.disposition, StreamRuleImportDisposition.added);
    return StreamRuleStoredRule(
      document: entry.rule!, enabled: true, compiled: entry.compiled!,
    );
  }

  for (final key in ['useWebview', 'useWebView']) {
    test('workspace import retains $key across a reopen and preference save', () async {
      final original = nativeFlag(key, false, '2');
      final normalized = normalizeLegacyRuleSnapshotForStorage(
        StreamRuleBindingSnapshot(rules: [original]).toJsonString(),
      );
      expect(normalized, isNotNull);
      final expected = StreamRuleBindingSnapshot.parseSnapshot(normalized).rules.single;
      expect(expected.document.payload.containsKey(key), key != 'useWebview');
      await binding.readRuleSnapshot();
      expect(await binding.writeRuleSnapshot(normalized!), isTrue);
      await repo.close();
      repo = await SqliteLibraryRepository.open(data);
      final reopened = StreamSourceSnapshotBinding(repositoryResolver: () async => repo);
      final base = (await reopened.read())!;
      expect(base.aggregate.ruleBinding.enabledSources, hasLength(1));
      final saved = await reopened.confirm(reopened.previewFrom(
        base, base.aggregate.copyWith(workPreferences: {'workPreferredRule:test': expected.ruleId}),
      ));
      expect(saved.outcome, StreamRuleSnapshotSaveOutcome.added);
      final snapshot = (await reopened.read())!;
      expect(snapshot.aggregate.workPreferences['workPreferredRule:test'], expected.ruleId);
      final rule = snapshot.top!.rules.single;
      expect(rule.toJson(), expected.toJson());
      expect(rule.compiled.requiresWebview, isFalse);
    });
  }

  for (final flag in [false, '0', 1, true]) {
    test('native snapshot keeps flag $flag and revision metadata', () async {
      final rule = nativeFlag('useWebview', flag, '2');
      final before = StreamRuleBindingSnapshot(rules: [rule]);
      await commit(StreamSourceSnapshotAggregate.empty().copyWith(ruleBinding: before));
      final raw = (await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey))!;
      final top = StreamRuleBindingSnapshot.parseMap(raw.rules);
      expect(top.enabledSources, hasLength(1));
      expect(top.rules.single.toJson(), rule.toJson());
      expect(top.rules.single.compiled.requiresWebview, rule.compiled.requiresWebview);
      final persistedFlag = top.rules.single.document.payload['useWebview'];
      expect(persistedFlag, flag);
      expect(persistedFlag == true, flag == true);
      expect(top.rules.single.compiled.requiresWebview, flag == true || flag == 1);
      final aggregate = (await binding.read())!.aggregate;
      expect(aggregate.ruleBinding.rules.single.toJson(), rule.toJson());
    });
  }

  test('native history retains exact versions and recent playback without granting access', () async {
    final current = nativeFlag('useWebview', true, '3');
    final old = nativeFlag('useWebView', false, '2');
    final id = current.ruleId;
    final stored = current.copyWith(enabled: false, history: [
      StreamRuleStoredVersion(document: old.document, enabled: true, compiled: old.compiled),
    ]);
    final before = StreamRuleBindingSnapshot(rules: [stored], recentPlayback: {
      id: {old.version: _t0, current.version: _t1},
    });
    await commit(StreamSourceSnapshotAggregate.empty().copyWith(ruleBinding: before));
    await repo.close();
    repo = await SqliteLibraryRepository.open(data);
    final read = StreamSourceSnapshotBinding(repositoryResolver: () async => repo);
    final snapshot = (await read.read())!;
    for (final restored in [snapshot.top!, snapshot.aggregate.ruleBinding]) {
      expect(restored.enabledSources, isEmpty);
      expect(restored.rules.single.toJson(), stored.toJson());
      expect(restored.rules.single.history.single.compiled.requiresWebview, isFalse);
      expect(restored.recentPlayback, before.recentPlayback);
    }
  });

  test('a missing declaration cannot inherit a stored version or its recent playback', () {
    final rule = nativeFlag('useWebView', false, '2');
    final raw = jsonDecode(StreamRuleBindingSnapshot(rules: [rule], recentPlayback: {
      rule.ruleId: {rule.version: _t0},
    }).toJsonString()) as Map;
    (raw['rules'][0]['document']['rule'] as Map).remove('useWebView');
    final read = StreamRuleBindingSnapshot.parseMap(raw);
    expect(read.rules, isEmpty);
    expect(read.recentPlayback, isEmpty);
  });

  test('native and managed WebView states survive reopen and preference save', () async {
    final native = nativeFlag('useWebview', 1, '2');
    const grants = {'allowed': true, 'denied': false};
    var collection = StreamSourceCollectionSnapshot.empty();
    for (final grant in grants.entries) {
      collection = importDirectSourceRule(
        collection, itemId: grant.key,
        ruleJson: jsonEncode(_k1RuleJson(grant.key, webview: grant.value)),
      );
    }
    const key = 'workPreferredRule:test';
    final preferred = StreamSourceSnapshotCodec.projectedDirectRuleId('denied');
    await commit(StreamSourceSnapshotAggregate(
      ruleBinding: StreamRuleBindingSnapshot(rules: [native]),
      collection: collection, workPreferences: {key: native.ruleId},
    ));
    for (final wanted in [native.ruleId, preferred]) {
      await repo.close();
      repo = await SqliteLibraryRepository.open(data);
      final doc = (await binding.read())!;
      expect(doc.aggregate.workPreferences[key], wanted);
      expect(doc.aggregate.ruleBinding.rules.single.toJson(), native.toJson());
      final top = doc.top!.rules;
      expect(top, hasLength(3));
      expect(top.singleWhere((r) => r.ruleId == native.ruleId).toJson(), native.toJson());
      for (final grant in grants.entries) {
        final items = doc.aggregate.collection.directItems;
        final item = items.singleWhere((i) => i.itemId == grant.key);
        expect(item.permissions.useWebview, grant.value);
        final id = StreamSourceSnapshotCodec.projectedDirectRuleId(item.itemId);
        final rule = top.singleWhere((r) => r.ruleId == id);
        expect(rule.enabled, isTrue);
        expect(rule.document.payload.containsKey('useWebview'), grant.value);
        expect(rule.compiled.requiresWebview, grant.value);
      }
      if (wanted == native.ruleId) {
        await commit(doc.aggregate.copyWith(workPreferences: {key: preferred}), base: doc, at: _t1);
      }
    }
  });

  for (final where in ['current', 'history']) {
    test('storage rejects sensitive native $where and keeps the prior snapshot', () async {
      final current = nativeFlag('useWebview', false, '2');
      final old = nativeFlag('useWebview', false, '1');
      final valid = StreamSourceSnapshotAggregate.empty().copyWith(
        ruleBinding: StreamRuleBindingSnapshot(rules: [current]),
      );
      final first = await commit(valid);
      final source = where == 'current' ? current : old;
      final sensitive = StreamRuleDocument(
        id: source.ruleId, version: source.version, name: source.document.name,
        enabled: true, payload: _dangerousRuleJson(),
      );
      final invalid = current.copyWith(
        document: where == 'current' ? sensitive : current.document,
        history: [StreamRuleStoredVersion(
          document: where == 'history' ? sensitive : old.document,
          enabled: true, compiled: old.compiled,
        )],
      );
      final bad = valid.copyWith(ruleBinding: StreamRuleBindingSnapshot(rules: [invalid]));
      await expectLater(
        binding.confirm(binding.previewFrom(await binding.read(), bad)),
        throwsA(isA<StreamStorageRejected>().having((e) => e.code, 'code', 'secret_field')),
      );
      expect((await binding.read())!.snapshotId, first.snapshot!.snapshotId);
      expect(await repo.listStreamRuleSnapshots(kStreamSourceSnapshotScopeKey), hasLength(1));
    });
  }

  test('manual collection order survives a database reopen and a reversed upstream update', () async {
    var collection = await _applyEntries(
      snapshot: _seedRepository(),
      repositoryId: 'repo-a',
      collectionId: 'col-a',
      entries: _entries(),
      now: _t0,
    );
    final group = collection.collectionOrNull('repo-a', 'col-a')!;
    final order = group.orderedItems.map((item) => item.itemId).toList();
    order.insert(0, order.removeAt(7));
    order.add(order.removeAt(3));
    collection = reorderSourceCollection(collection, 'repo-a', 'col-a', order);
    await commit(
      StreamSourceSnapshotAggregate.empty().copyWith(collection: collection),
    );
    await repo.close();
    repo = await SqliteLibraryRepository.open(data);
    final base = (await binding.read())!;
    expect(
      base.aggregate.collection.collectionOrNull('repo-a', 'col-a')!.itemOrder,
      order,
    );
    final updated = await _applyEntries(
      snapshot: base.aggregate.collection,
      repositoryId: 'repo-a',
      collectionId: 'col-a',
      entries: [
        for (final entry in _entries().reversed) {...entry, 'version': '2'},
      ],
      now: _t1,
    );
    await commit(
      base.aggregate.copyWith(collection: updated),
      base: base,
      at: _t1,
    );
    final saved = (await binding.read())!.aggregate.collection.collectionOrNull(
      'repo-a',
      'col-a',
    )!;
    expect(saved.orderedItems.map((item) => item.itemId), order);
    expect(saved.orderedItems.map((item) => item.version), everyElement('2'));
  });

  test('reads legacy v4 U2 snapshot losslessly and keeps top-level rules readable', () async {
    final oldRule = _nativeRule(id: 'alpha-rule', name: 'Alpha Old');
    final newRule = _nativeRule(id: 'alpha-rule', name: 'Alpha New');
    final stored = StreamRuleStoredRule(
      document: newRule.document,
      enabled: false,
      compiled: newRule.compiled,
      history: <StreamRuleStoredVersion>[
        StreamRuleStoredVersion(
          document: oldRule.document,
          enabled: true,
          compiled: oldRule.compiled,
        ),
      ],
    );
    final oldBinding = StreamRuleBindingSnapshot(
      rules: <StreamRuleStoredRule>[stored],
      autoSelectSource: false,
      recentPlayback: <String, Map<String, DateTime>>{
        'alpha-rule': <String, DateTime>{
          oldRule.document.version: _t0,
        },
      },
    );
    final legacyRaw = oldBinding.toJsonString();
    final legacyResult = await repo.saveStreamRuleSnapshot(
      StreamRuleSnapshot(
        snapshotId: 'legacy-u2-snapshot',
        scopeKey: kStreamSourceSnapshotScopeKey,
        ruleVersion: 'legacy-u2-v1',
        digest: 'legacy-u2-digest',
        rules: Map<String, Object?>.from(
          jsonDecode(legacyRaw) as Map<Object?, Object?>,
        ),
        sourceLabel: 'legacy',
        observedAt: _t0,
        createdAt: _t0,
      ),
    );
    expect(legacyResult.outcome, StreamRuleSnapshotSaveOutcome.added);
    expect(kStreamSourceSnapshotScopeKey, 'workspace:stream_rules');

    final document = await binding.read();
    expect(document, isNotNull);
    expect(document!.snapshotId, 'legacy-u2-snapshot');
    final aggregate = document.aggregate;
    expect(aggregate.collection.repositories, isEmpty);
    expect(aggregate.collection.directItems, isEmpty);
    expect(aggregate.workPreferences, isEmpty);
    expect(aggregate.ruleBinding.autoSelectSource, isFalse);
    final restoredRule = aggregate.ruleBinding.rules.single;
    expect(restoredRule.enabled, isFalse);
    expect(restoredRule.document.version, newRule.document.version);
    expect(restoredRule.history.single.document.version, oldRule.document.version);
    expect(restoredRule.history.single.enabled, isTrue);
    expect(
      aggregate.ruleBinding.recentPlayback['alpha-rule']![oldRule.document.version],
      _t0,
    );

    final encoded = StreamSourceSnapshotCodec.encode(aggregate);
    final top = StreamRuleBindingSnapshot.parseSnapshot(encoded);
    expect(top.rules, hasLength(1));
    expect(top.rules.single.document.id, 'alpha-rule');
    expect(top.rules.single.history.single.document.version, oldRule.document.version);
    expect(top.autoSelectSource, isFalse);
    expect(top.recentPlayback['alpha-rule']![oldRule.document.version], _t0);

    final confirmed = await commit(
      aggregate.copyWith(
        workPreferences: <String, Object?>{
          'work:1': <String, Object?>{'preferred': 'sample'},
        },
      ),
      base: document,
      at: _t1,
    );
    expect(confirmed.snapshot!.snapshotId, isNot(document.snapshotId));
    final latest = await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
    final latestTop = StreamRuleBindingSnapshot.parseSnapshot(
      jsonEncode(latest!.rules),
    );
    expect(latestTop.rules.single.document.id, 'alpha-rule');
    expect(latestTop.rules.single.enabled, isFalse);
    expect(latestTop.rules.single.history, hasLength(1));
    expect(latestTop.autoSelectSource, isFalse);
    expect(latestTop.recentPlayback['alpha-rule']![oldRule.document.version], _t0);
    expect((await repo.listStreamRuleSnapshots(kStreamSourceSnapshotScopeKey)).length, 2);
  });

  test('persists valid HTTPS K1 collection, declarations, direct items and work preferences across restart', () async {
    final entries = _entries();
    var collection = _seedRepository();
    collection = await _applyEntries(
      snapshot: collection,
      repositoryId: 'repo-a',
      collectionId: 'col-a',
      entries: entries,
      now: _t0,
    );
    collection = importDirectSourceRule(
      collection,
      ruleJson: jsonEncode(_k1RuleJson('DirectOne')),
      itemId: 'direct-one',
    );
    final native = _nativeRule(id: 'native-rule', name: 'Native Rule');
    final aggregate = StreamSourceSnapshotAggregate(
      ruleBinding: StreamRuleBindingSnapshot(
        rules: <StreamRuleStoredRule>[native.rule],
        autoSelectSource: false,
      ),
      collection: collection,
      workPreferences: <String, Object?>{
        'work:1': <String, Object?>{'preferred': 'source02', 'note': 'fixture'},
      },
    );
    final saved = await commit(aggregate);
    final snapshotId = saved.snapshot!.snapshotId;

    await repo.close();
    repo = await SqliteLibraryRepository.open(data);
    expect(repo.schemaVersion, 5);
    final restored = await binding.read();
    expect(restored!.snapshotId, snapshotId);
    final restoredAggregate = restored.aggregate;
    expect(restoredAggregate.ruleBinding.autoSelectSource, isFalse);
    expect(
      restoredAggregate.ruleBinding.rules.single.document.id,
      'native-rule',
    );
    expect(restoredAggregate.workPreferences, <String, Object?>{
      'work:1': <String, Object?>{'preferred': 'source02', 'note': 'fixture'},
    });
    final repository = restoredAggregate.collection.repositories.single;
    expect(repository.repositoryId, 'repo-a');
    expect(repository.collections.single.collectionId, 'col-a');
    expect(repository.collections.single.items, hasLength(13));
    expect(
      repository.collections.single.items.map((item) => item.name),
      entries.map((entry) => entry['name']).toList(),
    );
    final firstItem = repository.collections.single.items.first;
    expect(firstItem.ruleDigest, isNotEmpty);
    expect(firstItem.ruleJson, contains('https://source01.sample.invalid/'));
    expect(firstItem.permissions.useNativePlayer, isTrue);
    expect(firstItem.permissions.antiCrawlerEnabled, isFalse);
    expect(firstItem.permissions.useWebview, isFalse);
    expect(
      repository.collections.single.items[1].permissions.antiCrawlerEnabled,
      isTrue,
    );
    expect(restoredAggregate.collection.directItems.single.itemId, 'direct-one');

    final latest = await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
    final top = StreamRuleBindingSnapshot.parseSnapshot(jsonEncode(latest!.rules));
    expect(top.rules, hasLength(15));
    expect(top.autoSelectSource, isFalse);
    expect(top.rules.where((rule) => rule.document.name == 'source01'), hasLength(1));
    expect(top.rules.where((rule) => rule.document.name == 'DirectOne'), hasLength(1));
    expect(top.rules.where((rule) => rule.document.id == 'native-rule'), hasLength(1));
    final projectedFirst =
        top.rules.firstWhere((rule) => rule.document.name == 'source01');
    expect(projectedFirst.document.id, startsWith('srcp_'));
    expect(projectedFirst.document.payload['useNativePlayer'], isTrue);
    expect(projectedFirst.document.payload['antiCrawlerEnabled'], isFalse);
    expect(projectedFirst.enabled, isTrue);
  });

  test('keeps same-name repositories and rules in independent namespaces', () async {
    final entries = _entries();
    var collection = _seedRepository(
      repositoryId: 'repo-a',
      collectionId: 'col-shared',
      repositoryName: 'Same Repo',
    );
    collection = await _applyEntries(
      snapshot: collection,
      repositoryId: 'repo-a',
      collectionId: 'col-shared',
      entries: entries,
      now: _t0,
    );
    collection = addSourceRepository(
      collection,
      repositoryId: 'repo-b',
      upstreamId: 'up-repo-b',
      name: 'Same Repo',
    );
    collection = addSourceCollection(
      collection,
      repositoryId: 'repo-b',
      collectionId: 'col-shared',
      upstreamId: 'default',
      name: 'Shared Collection',
    );
    collection = await _applyEntries(
      snapshot: collection,
      repositoryId: 'repo-b',
      collectionId: 'col-shared',
      entries: entries,
      now: _t1,
    );
    await commit(
      StreamSourceSnapshotAggregate(
        ruleBinding: StreamRuleBindingSnapshot.empty(),
        collection: collection,
      ),
    );
    final document = await binding.read();
    expect(
      document!.aggregate.collection.repositories.map((item) => item.name),
      <String>['Same Repo', 'Same Repo'],
    );
    expect(
      document.aggregate.collection.repositories
          .map((item) => item.collections.single.items.length),
      <int>[13, 13],
    );
    final latest = await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
    final top = StreamRuleBindingSnapshot.parseSnapshot(jsonEncode(latest!.rules));
    final sameName =
        top.rules.where((rule) => rule.document.name == 'source01').toList();
    expect(sameName, hasLength(2));
    expect(sameName.map((rule) => rule.document.id).toSet(), hasLength(2));
    expect(sameName.every((rule) => rule.document.id.startsWith('srcp_')), isTrue);
    expect(sameName[0].document.id, isNot(sameName[1].document.id));

    final raw = await binding.readRuleSnapshot();
    final oldBinding = StreamRuleBindingSnapshot.parseSnapshot(raw);
    expect(
      await binding.writeRuleSnapshot(
        oldBinding.copyWith(autoSelectSource: false).toJsonString(),
      ),
      isTrue,
    );
    final afterWrite = await binding.read();
    expect(afterWrite!.aggregate.collection.repositories, hasLength(2));
    expect(
      afterWrite.aggregate.collection.repositories
          .every((item) => item.collections.single.items.length == 13),
      isTrue,
    );
    final latestAfter = await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
    final topAfter = StreamRuleBindingSnapshot.parseSnapshot(
      jsonEncode(latestAfter!.rules),
    );
    expect(
      topAfter.rules.where((rule) => rule.document.name == 'source01'),
      hasLength(2),
    );
  });

  test('preserves ordering, permissions, preferences, disable and revoke state', () async {
    final entries = _entries();
    var collection = _seedRepository();
    collection = await _applyEntries(
      snapshot: collection,
      repositoryId: 'repo-a',
      collectionId: 'col-a',
      entries: entries,
      now: _t0,
    );
    var sourceCollection = collection.collectionOrNull('repo-a', 'col-a')!;
    final source01Id =
        sourceCollection.items.firstWhere((item) => item.name == 'source01').itemId;
    final source02Id =
        sourceCollection.items.firstWhere((item) => item.name == 'source02').itemId;
    final source03Id =
        sourceCollection.items.firstWhere((item) => item.name == 'source03').itemId;
    final reversed = sourceCollection.items.reversed
        .map((item) => item.itemId)
        .toList();
    collection = reorderSourceCollection(
      collection,
      'repo-a',
      'col-a',
      reversed,
    );
    collection = setSourceItemPreferred(
      collection,
      'repo-a',
      'col-a',
      source02Id,
      true,
    );
    collection = setSourceItemEnabled(
      collection,
      'repo-a',
      'col-a',
      source03Id,
      false,
    );
    collection = blockSourceItem(
      collection,
      repositoryId: 'repo-a',
      collectionId: 'col-a',
      itemId: source01Id,
      safety: StreamSourceItemSafety.revoked,
      reason: 'fixture revoke',
    );
    collection = setRepositoryEnabled(collection, 'repo-a', true);
    await commit(
      StreamSourceSnapshotAggregate(
        ruleBinding: StreamRuleBindingSnapshot.empty(),
        collection: collection,
        workPreferences: <String, Object?>{
          'work:1': <String, Object?>{'preferredItemId': source02Id},
        },
      ),
    );
    final document = await binding.read();
    final restored = document!.aggregate;
    sourceCollection = restored.collection.collectionOrNull('repo-a', 'col-a')!;
    expect(
      sourceCollection.orderedItems.map((item) => item.name).first,
      'source13',
    );
    expect(
      sourceCollection.orderedItems.map((item) => item.name).last,
      'source01',
    );
    expect(sourceCollection.preferredItemIds, <String>[source02Id]);
    final blocked = sourceCollection.itemOrNull(source01Id)!;
    expect(blocked.safety, StreamSourceItemSafety.revoked);
    expect(blocked.enabled, isFalse);
    expect(sourceCollection.itemOrNull(source03Id)!.enabled, isFalse);
    expect(sourceCollection.itemOrNull(source02Id)!.enabled, isTrue);
    expect(restored.collection.blockRecords.single.safety, StreamSourceItemSafety.revoked);
    expect(restored.collection.blockRecords.single.reason, 'fixture revoke');
    expect(restored.workPreferences, <String, Object?>{
      'work:1': <String, Object?>{'preferredItemId': source02Id},
    });

    final latest = await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
    final top = StreamRuleBindingSnapshot.parseSnapshot(jsonEncode(latest!.rules));
    expect(
      top.rules.map((rule) => rule.document.name).toList(),
      sourceCollection.orderedItems.map((item) => item.name).toList(),
    );
    final byName = <String, StreamRuleStoredRule>{
      for (final rule in top.rules) rule.document.name: rule,
    };
    expect(byName['source01']!.enabled, isFalse);
    expect(byName['source03']!.enabled, isFalse);
    expect(byName['source02']!.enabled, isTrue);
    expect(byName['source02']!.document.payload['antiCrawlerEnabled'], isTrue);
    expect(byName['source02']!.document.payload['useNativePlayer'], isTrue);
    expect(
      () => setSourceItemEnabled(collection, 'repo-a', 'col-a', source01Id, true),
      throwsA(isA<StreamSourceCollectionException>()),
    );
  });

  test('preview confirmation requires CAS preview ID and rollback appends new snapshots', () async {
    final entries = _entries();
    var collection = _seedRepository();
    collection = await _applyEntries(
      snapshot: collection,
      repositoryId: 'repo-a',
      collectionId: 'col-a',
      entries: entries,
      now: _t0,
    );
    final firstPreview = await binding.preview(
      (_) => StreamSourceSnapshotAggregate(
        ruleBinding: StreamRuleBindingSnapshot.empty(),
        collection: collection,
        workPreferences: <String, Object?>{
          'work:1': <String, Object?>{'who': 'initial'},
        },
      ),
    );
    expect(firstPreview, isNotNull);
    expect(firstPreview!.baseSnapshotId, isNull);
    final firstResult = await binding.confirm(firstPreview);
    expect(firstResult.outcome, StreamRuleSnapshotSaveOutcome.added);
    final snap1 = firstResult.snapshot!.snapshotId;
    final doc1 = (await binding.read())!;

    final previewA = _previewOf(
      binding,
      doc1,
      doc1.aggregate.copyWith(
        workPreferences: <String, Object?>{
          'work:1': <String, Object?>{'who': 'a'},
        },
      ),
    );
    final previewB = _previewOf(
      binding,
      doc1,
      doc1.aggregate.copyWith(
        workPreferences: <String, Object?>{
          'work:1': <String, Object?>{'who': 'b'},
        },
      ),
    );
    expect(previewA.baseSnapshotId, snap1);
    final resultB = await binding.confirm(previewB);
    expect(resultB.outcome, StreamRuleSnapshotSaveOutcome.added);
    final snap2 = resultB.snapshot!.snapshotId;
    expect(snap2, isNot(snap1));
    final resultA = await binding.confirm(previewA);
    expect(resultA.outcome, StreamRuleSnapshotSaveOutcome.conflict);
    final afterConflict = (await binding.read())!;
    expect(afterConflict.snapshotId, snap2);
    expect(afterConflict.aggregate.workPreferences, <String, Object?>{
      'work:1': <String, Object?>{'who': 'b'},
    });
    expect(
      (await repo.listStreamRuleSnapshots(kStreamSourceSnapshotScopeKey)).length,
      2,
    );

    final updatedEntries = _entries();
    for (final entry in updatedEntries) {
      entry['version'] = '2';
    }
    final updatedCollection = await _applyEntries(
      snapshot: afterConflict.aggregate.collection,
      repositoryId: 'repo-a',
      collectionId: 'col-a',
      entries: updatedEntries,
      now: _t1,
    );
    final updateResult = await commit(
      afterConflict.aggregate.copyWith(collection: updatedCollection),
      base: afterConflict,
      at: _t1,
    );
    expect(updateResult.outcome, StreamRuleSnapshotSaveOutcome.added);
    final beforeRollback = (await binding.read())!;
    final rolled = rollbackSourceRepository(
      beforeRollback.aggregate.collection,
      repositoryId: 'repo-a',
    );
    expect(rolled.applied, isTrue, reason: rolled.message);
    final rollbackResult = await commit(
      beforeRollback.aggregate.copyWith(collection: rolled.snapshot),
      base: beforeRollback,
      at: _t2,
    );
    expect(rollbackResult.outcome, StreamRuleSnapshotSaveOutcome.added);
    final afterRollback = (await binding.read())!;
    expect(afterRollback.snapshotId, isNot(beforeRollback.snapshotId));
    final allSnapshots =
        await repo.listStreamRuleSnapshots(kStreamSourceSnapshotScopeKey);
    expect(allSnapshots.length, 4);
    expect(
      allSnapshots.map((item) => item.snapshotId),
      containsAll(<String>[snap1, snap2, beforeRollback.snapshotId, afterRollback.snapshotId]),
    );
    final restoredItems = afterRollback.aggregate.collection
        .collectionOrNull('repo-a', 'col-a')!
        .items;
    expect(restoredItems, hasLength(13));
    expect(restoredItems.first.version, '1');
    expect(
      await repo.readStreamRuleSnapshot(kStreamSourceSnapshotScopeKey, snap2),
      isNotNull,
    );

    final stalePreview = _previewOf(
      binding,
      beforeRollback,
      beforeRollback.aggregate.copyWith(
        workPreferences: <String, Object?>{
          'work:1': <String, Object?>{'who': 'stale-rollback'},
        },
      ),
    );
    final staleAfterRollback = await binding.confirm(stalePreview);
    expect(staleAfterRollback.outcome, StreamRuleSnapshotSaveOutcome.conflict);
    expect((await binding.read())!.snapshotId, afterRollback.snapshotId);
  });

  test('stale preview cannot cross revocation and concurrent connections only commit one winner', () async {
    final entries = _entries();
    var collection = _seedRepository();
    collection = await _applyEntries(
      snapshot: collection,
      repositoryId: 'repo-a',
      collectionId: 'col-a',
      entries: entries,
      now: _t0,
    );
    await commit(
      StreamSourceSnapshotAggregate(
        ruleBinding: StreamRuleBindingSnapshot.empty(),
        collection: collection,
      ),
    );
    final baseDocument = (await binding.read())!;
    final source01Id = baseDocument.aggregate.collection
        .collectionOrNull('repo-a', 'col-a')!
        .items
        .firstWhere((item) => item.name == 'source01')
        .itemId;
    final stalePreview = _previewOf(
      binding,
      baseDocument,
      baseDocument.aggregate.copyWith(
        workPreferences: <String, Object?>{
          'work:1': <String, Object?>{'note': 'stale'},
        },
      ),
    );
    final blocked = blockSourceItem(
      baseDocument.aggregate.collection,
      repositoryId: 'repo-a',
      collectionId: 'col-a',
      itemId: source01Id,
      safety: StreamSourceItemSafety.revoked,
      reason: 'concurrent revoke',
    );
    final blockResult = await binding.confirm(
      _previewOf(
        binding,
        baseDocument,
        baseDocument.aggregate.copyWith(collection: blocked),
      ),
    );
    expect(blockResult.outcome, StreamRuleSnapshotSaveOutcome.added);
    final blockedSnapshot = (await binding.read())!;
    expect((await binding.confirm(stalePreview)).outcome, StreamRuleSnapshotSaveOutcome.conflict);
    expect((await binding.read())!.snapshotId, blockedSnapshot.snapshotId);
    final strippedBlocks = _previewOf(
      binding,
      blockedSnapshot,
      blockedSnapshot.aggregate.copyWith(
        collection: blockedSnapshot.aggregate.collection.copyWith(
          blockRecords: const <StreamSourceBlockRecord>[],
        ),
      ),
    );
    expect(
      (await binding.confirm(strippedBlocks)).outcome,
      StreamRuleSnapshotSaveOutcome.conflict,
    );
    expect((await binding.read())!.snapshotId, blockedSnapshot.snapshotId);

    final secondRepo = await SqliteLibraryRepository.open(data);
    try {
      final secondBinding = StreamSourceSnapshotBinding(
        repositoryResolver: () async => secondRepo,
        clock: () => _t1,
      );
      final docA = (await binding.read())!;
      final docB = (await secondBinding.read())!;
      expect(docA.snapshotId, docB.snapshotId);
      final previewA = _previewOf(
        binding,
        docA,
        docA.aggregate.copyWith(
          workPreferences: <String, Object?>{
            'work:1': <String, Object?>{'winner': 'a'},
          },
        ),
      );
      final previewB = _previewOf(
        secondBinding,
        docB,
        docB.aggregate.copyWith(
          workPreferences: <String, Object?>{
            'work:1': <String, Object?>{'winner': 'b'},
          },
        ),
      );
      final results = await Future.wait(<Future<StreamRuleSnapshotSaveResult>>[
        binding.confirm(previewA),
        secondBinding.confirm(previewB),
      ]);
      expect(
        results.where((item) => item.outcome == StreamRuleSnapshotSaveOutcome.added),
        hasLength(1),
      );
      expect(
        results.where((item) => item.outcome == StreamRuleSnapshotSaveOutcome.conflict),
        hasLength(1),
      );
      final winner = results.firstWhere(
        (item) => item.outcome == StreamRuleSnapshotSaveOutcome.added,
      );
      final latest = await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
      expect(latest!.snapshotId, winner.snapshot!.snapshotId);
      final latestDoc = await binding.read();
      expect(
        latestDoc!.aggregate.workPreferences['work:1'],
        isA<Map<String, Object?>>(),
      );
      expect(
        <String>{'a', 'b'}.contains(
          (latestDoc.aggregate.workPreferences['work:1']
                  as Map<String, Object?>)['winner'],
        ),
        isTrue,
      );
      expect(
        latestDoc.aggregate.collection
            .collectionOrNull('repo-a', 'col-a')!
            .itemOrNull(source01Id)!
            .safety,
        StreamSourceItemSafety.revoked,
      );
    } finally {
      await secondRepo.close();
    }
  });

  test('legacy U2 save merges without losing collection and rejects dangerous payloads', () async {
    final entries = _entries();
    var collection = _seedRepository();
    collection = await _applyEntries(
      snapshot: collection,
      repositoryId: 'repo-a',
      collectionId: 'col-a',
      entries: entries,
      now: _t0,
    );
    final nativeOne = _nativeRule(id: 'native-1', name: 'Native One');
    final aggregate = StreamSourceSnapshotAggregate(
      ruleBinding: StreamRuleBindingSnapshot(
        rules: <StreamRuleStoredRule>[nativeOne.rule],
        autoSelectSource: true,
      ),
      collection: collection,
      workPreferences: <String, Object?>{
        'work:1': <String, Object?>{'preferred': 'source02'},
      },
    );
    await commit(aggregate);
    final raw = await binding.readRuleSnapshot();
    expect(raw, isNotNull);
    final oldBinding = StreamRuleBindingSnapshot.parseSnapshot(raw);
    expect(
      oldBinding.rules.any((rule) => rule.document.id == 'native-1'),
      isTrue,
    );
    final nativeTwo = _nativeRule(
      id: 'native-2',
      name: 'Native Two',
      baseUrl: 'https://beta.example.test',
    );
    final updated = oldBinding.copyWith(
      rules: <StreamRuleStoredRule>[...oldBinding.rules, nativeTwo.rule],
      autoSelectSource: false,
    );
    expect(await binding.writeRuleSnapshot(updated.toJsonString()), isTrue);
    final afterSave = (await binding.read())!;
    expect(
      afterSave.aggregate.ruleBinding.rules.map((rule) => rule.document.id),
      containsAll(<String>['native-1', 'native-2']),
    );
    expect(afterSave.aggregate.ruleBinding.autoSelectSource, isFalse);
    expect(
      afterSave.aggregate.collection.repositories.single.collections.single.items,
      hasLength(13),
    );
    expect(afterSave.aggregate.workPreferences, <String, Object?>{
      'work:1': <String, Object?>{'preferred': 'source02'},
    });
    expect(
      (await repo.listStreamRuleSnapshots(kStreamSourceSnapshotScopeKey)).length,
      2,
    );
    final latest = await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
    final top = StreamRuleBindingSnapshot.parseSnapshot(jsonEncode(latest!.rules));
    expect(top.rules.where((rule) => rule.document.name == 'source01'), hasLength(1));
    expect(top.rules.where((rule) => rule.document.id == 'native-2'), hasLength(1));

    final latestBeforeDanger = latest.snapshotId;
    final malicious = jsonEncode(<String, Object?>{
      'schema': streamRuleBindingSnapshotSchema,
      'autoSelectSource': true,
      'rules': <Object?>[
        <String, Object?>{
          'enabled': true,
          'document': <String, Object?>{
            'schema': 'vela.stream_rule.v1',
            'id': 'bad',
            'version': 'v1',
            'name': 'Bad Rule',
            'enabled': true,
            'rule': <String, Object?>{
              ..._declarativeRule(
                id: 'bad',
                name: 'Bad Rule',
                baseUrl: 'https://alpha.example.test',
              ),
              'search': <String, Object?>{
                'url': 'https://alpha.example.test/search?q={keyword}',
                'list': "//li[@class='hit']",
                'name': 'x',
                'result': 'y',
                'headers': <String, Object?>{
                  'Authorization': 'Bearer fixture-secret-token-12345',
                },
              },
            },
          },
        },
      ],
    });
    expect(await binding.writeRuleSnapshot(malicious), isFalse);
    expect(
      (await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey))!.snapshotId,
      latestBeforeDanger,
    );
    expect(
      (await repo.listStreamRuleSnapshots(kStreamSourceSnapshotScopeKey)).length,
      2,
    );
    expect(
      () => importDirectSourceRule(
        StreamSourceCollectionSnapshot.empty(),
        ruleJson: jsonEncode(_dangerousRuleJson()),
      ),
      throwsA(isA<StreamSourceCollectionException>()),
    );
  });

  test('legacy playback callback only updates same-version last played and never overwrites disable or delete', () async {
    final entries = _entries();
    var collection = _seedRepository();
    collection = await _applyEntries(
      snapshot: collection,
      repositoryId: 'repo-a',
      collectionId: 'col-a',
      entries: entries,
      now: _t0,
    );
    final ruleOne = _nativeRule(id: 'native-one', name: 'Native One');
    final ruleTwo = _nativeRule(
      id: 'native-two',
      name: 'Native Two',
      baseUrl: 'https://beta.example.test',
    );
    await commit(
      StreamSourceSnapshotAggregate(
        ruleBinding: StreamRuleBindingSnapshot(
          rules: <StreamRuleStoredRule>[ruleOne.rule, ruleTwo.rule],
          autoSelectSource: true,
        ),
        collection: collection,
        workPreferences: <String, Object?>{'w': <String, Object?>{'x': 1}},
      ),
    );
    final raw = await binding.readRuleSnapshot();
    final baseBinding = StreamRuleBindingSnapshot.parseSnapshot(raw);
    final oldPlayback = recordVerifiedStreamRulePlayback(
      baseBinding,
      ruleId: ruleOne.document.id,
      ruleVersion: ruleOne.document.version,
      outputUri: Uri.parse('https://play.example.test/out.m3u8'),
      playedAt: _t1,
    );
    expect(
      oldPlayback.recentPlayback[ruleOne.document.id]![ruleOne.document.version],
      _t1,
    );

    final doc1 = (await binding.read())!;
    final disabledRules = doc1.aggregate.ruleBinding.rules
        .map(
          (rule) => rule.document.id == 'native-two'
              ? rule.copyWith(enabled: false)
              : rule,
        )
        .toList();
    final disableResult = await commit(
      doc1.aggregate.copyWith(
        ruleBinding: StreamRuleBindingSnapshot(
          rules: disabledRules,
          autoSelectSource: doc1.aggregate.ruleBinding.autoSelectSource,
          recentPlayback: doc1.aggregate.ruleBinding.recentPlayback,
        ),
      ),
      base: doc1,
      at: _t1,
    );
    final snapDisabled = disableResult.snapshot!.snapshotId;
    expect(await binding.writeRuleSnapshot(oldPlayback.toJsonString()), isTrue);
    final afterPlayback = (await binding.read())!;
    expect(afterPlayback.snapshotId, isNot(snapDisabled));
    final latestRules = afterPlayback.aggregate.ruleBinding.rules;
    expect(
      latestRules.firstWhere((rule) => rule.document.id == 'native-one').enabled,
      isTrue,
    );
    expect(
      latestRules.firstWhere((rule) => rule.document.id == 'native-two').enabled,
      isFalse,
    );
    expect(
      afterPlayback.aggregate.ruleBinding.recentPlayback['native-one']![
          ruleOne.document.version],
      _t1,
    );
    expect(afterPlayback.aggregate.workPreferences, <String, Object?>{
      'w': <String, Object?>{'x': 1},
    });
    expect(
      afterPlayback.aggregate.collection.repositories.single.collections.single.items,
      hasLength(13),
    );
    expect(
      (await repo.listStreamRuleSnapshots(kStreamSourceSnapshotScopeKey)).length,
      3,
    );

    final doc3 = afterPlayback;
    final deletedRules = doc3.aggregate.ruleBinding.rules
        .where((rule) => rule.document.id != 'native-one')
        .toList();
    final deleteResult = await commit(
      doc3.aggregate.copyWith(
        ruleBinding: StreamRuleBindingSnapshot(
          rules: deletedRules,
          autoSelectSource: doc3.aggregate.ruleBinding.autoSelectSource,
          recentPlayback: doc3.aggregate.ruleBinding.recentPlayback,
        ),
      ),
      base: doc3,
      at: _t2,
    );
    final snapDeleted = deleteResult.snapshot!.snapshotId;
    expect(
      (await binding.read())!.aggregate.ruleBinding.rules
          .any((rule) => rule.document.id == 'native-one'),
      isFalse,
    );
    final staleAfterDelete = recordVerifiedStreamRulePlayback(
      baseBinding,
      ruleId: ruleOne.document.id,
      ruleVersion: ruleOne.document.version,
      outputUri: Uri.parse('https://play.example.test/out.m3u8'),
      playedAt: _t2,
    );
    expect(await binding.writeRuleSnapshot(staleAfterDelete.toJsonString()), isFalse);
    final afterDelete = (await binding.read())!;
    expect(afterDelete.snapshotId, snapDeleted);
    expect(
      afterDelete.aggregate.ruleBinding.rules
          .any((rule) => rule.document.id == 'native-one'),
      isFalse,
    );
    expect(
      await binding.recordVerifiedPlayback(
        ruleId: ruleOne.document.id,
        ruleVersion: ruleOne.document.version,
        playedAt: _t2,
      ),
      isFalse,
    );
    expect((await binding.read())!.snapshotId, snapDeleted);

    expect(
      await binding.recordVerifiedPlayback(
        ruleId: ruleTwo.document.id,
        ruleVersion: ruleTwo.document.version,
        playedAt: _t2,
      ),
      isTrue,
    );
    final afterTwo = (await binding.read())!;
    expect(afterTwo.snapshotId, isNot(snapDeleted));
    final restoredTwo =
        afterTwo.aggregate.ruleBinding.rules.firstWhere(
      (rule) => rule.document.id == 'native-two',
    );
    expect(restoredTwo.enabled, isFalse);
    expect(
      afterTwo.aggregate.ruleBinding.recentPlayback['native-two']![
          ruleTwo.document.version],
      _t2,
    );
    expect(
      await binding.recordVerifiedPlayback(
        ruleId: ruleTwo.document.id,
        ruleVersion: 'stale-version',
        playedAt: _t2,
      ),
      isFalse,
    );
    expect(
      afterTwo.aggregate.collection.repositories.single.collections.single.items,
      hasLength(13),
    );
  });

  test('confirms attribute-boundary rule snapshot without secret_field false positive', () async {
    final entries = <Map<String, Object?>>[
      <String, Object?>{
        'name': 'attrboundary',
        'version': '1',
        'useNativePlayer': true,
        'antiCrawlerEnabled': false,
        'author': 'Tester',
        'lastUpdate': '2026-01-01',
      },
    ];
    final index = await _loadIndexSnapshot(jsonEncode(entries));
    final bodies = <String, String>{
      'attrboundary.json': jsonEncode(<String, Object?>{
        ..._k1RuleJson('attrboundary'),
        'baseURL': 'https://attrboundary.sample.invalid',
        'searchURL': 'https://attrboundary.sample.invalid/search?wd=@keyword',
        'searchList': "//li[@class='hit']",
        'searchName': "//span[@class='name']",
        'searchResult': '//a/@href',
        'chapterResult': '@href',
      }),
    };
    final seeded = _seedRepository();
    final preview = previewSourceUpdates(
      seeded,
      repositoryId: 'repo-a',
      collectionId: 'col-a',
      index: index,
      ruleJsonByFile: bodies,
    );
    expect(preview.indexReachable, isTrue);
    expect(preview.applicableKeys, contains('attrboundary'));
    final ticket = createSourceUpdateTicket(
      preview,
      selectedKeys: preview.applicableKeys,
      now: _t0,
      ttl: const Duration(minutes: 10),
    );
    final applied = applySourceUpdate(
      seeded,
      ticket,
      index: index,
      ruleJsonByFile: bodies,
      now: _t0.add(const Duration(seconds: 30)),
    );
    expect(applied.applied, isTrue, reason: applied.message);
    final aggregate = StreamSourceSnapshotAggregate(
      ruleBinding: StreamRuleBindingSnapshot.empty(),
      collection: applied.snapshot,
    );
    final result = await binding.confirm(binding.previewFrom(null, aggregate));
    expect(result.outcome, StreamRuleSnapshotSaveOutcome.added);
    final encoded = StreamSourceSnapshotCodec.encodeMap(aggregate);
    final sourceSnapshot = encoded['sourceSnapshot'] as Map<String, Object?>;
    expect(sourceSnapshot['sourceCollection'], isA<Map<String, Object?>>());
    expect(sourceSnapshot['nativeRuleBinding'], isA<Map<String, Object?>>());
    expect(sourceSnapshot['workPreferences'], isA<Map<String, Object?>>());
    final restored = (await binding.read())!;
    final item = restored.aggregate.collection
        .collectionOrNull('repo-a', 'col-a')!
        .items
        .single;
    expect(item.name, 'attrboundary');
    expect(item.ruleJson, contains('@href'));
    expect(item.ruleJson, contains("//li[@class='hit']"));
  });

  test('confirms declaration-safe antiCrawlerConfig and request headers', () async {
    final entries = <Map<String, Object?>>[
      <String, Object?>{
        'name': 'declarative-headers',
        'version': '1',
        'useNativePlayer': true,
        'antiCrawlerEnabled': false,
        'author': 'Tester',
        'lastUpdate': '2026-01-01',
      },
    ];
    final index = await _loadIndexSnapshot(jsonEncode(entries));
    final bodies = <String, String>{
      'declarative-headers.json': jsonEncode(<String, Object?>{
        'name': 'declarative-headers',
        'version': '1',
        'api': '10',
        'type': 'anime',
        'baseURL': 'https://headers.sample.invalid/',
        'useWebview': true,
        'useNativePlayer': true,
        'userAgent': '',
        'antiCrawlerConfig': <String, Object?>{
          'enabled': true,
          'captchaType': 2,
          'captchaImage': "//img[@class='captcha']",
          'captchaInput': "//input[@id='answer']",
          'captchaButton': "//button[@type='submit']",
          'captchaDetectType': 1,
          'captchaDetectValue': "//form[@class='verify']",
          'captchaScript': '',
        },
        'searchMode': 'api',
        'searchApiConfig': <String, Object?>{
          'request': <String, Object?>{
            'method': 'POST',
            'url': 'https://headers.sample.invalid/api/search',
            'headers': <String, Object?>{
              'Accept': 'application/json',
              'Content-Type': 'application/json',
            },
            'bodyType': 'json',
            'body': <String, Object?>{'keyword': '@keyword'},
          },
          'listPath': r'$.data[*]',
          'namePath': r'$.name',
          'sourcePath': r'$.id',
          'sourceTemplate': '',
        },
        'chapterMode': 'xpath',
        'chapterRoads': "//ul[@class='list']",
        'chapterResult': './/li/a',
      }),
    };
    final seeded = _seedRepository();
    final preview = previewSourceUpdates(
      seeded,
      repositoryId: 'repo-a',
      collectionId: 'col-a',
      index: index,
      ruleJsonByFile: bodies,
    );
    expect(preview.indexReachable, isTrue);
    expect(preview.applicableKeys, contains('declarative-headers'));
    final ticket = createSourceUpdateTicket(
      preview,
      selectedKeys: preview.applicableKeys,
      now: _t0,
      ttl: const Duration(minutes: 10),
    );
    final applied = applySourceUpdate(
      seeded,
      ticket,
      index: index,
      ruleJsonByFile: bodies,
      now: _t0.add(const Duration(seconds: 30)),
    );
    expect(applied.applied, isTrue, reason: applied.message);
    final aggregate = StreamSourceSnapshotAggregate(
      ruleBinding: StreamRuleBindingSnapshot.empty(),
      collection: applied.snapshot,
    );
    final result = await binding.confirm(binding.previewFrom(null, aggregate));
    expect(result.outcome, StreamRuleSnapshotSaveOutcome.added);
    final restored = (await binding.read())!;
    final item = restored.aggregate.collection
        .collectionOrNull('repo-a', 'col-a')!
        .items
        .single;
    expect(item.ruleJson, contains('antiCrawlerConfig'));
    expect(item.ruleJson, contains('"Accept"'));
  });

  test('decodes legacy snapshots with JSON-string embedded sections', () async {
    final entries = _entries().take(1).toList();
    final collection = await _applyEntries(
      snapshot: _seedRepository(),
      repositoryId: 'repo-a',
      collectionId: 'col-a',
      entries: entries,
      now: _t0,
    );
    final aggregate = StreamSourceSnapshotAggregate(
      ruleBinding: StreamRuleBindingSnapshot.empty(),
      collection: collection,
      workPreferences: <String, Object?>{
        'work:1': <String, Object?>{'preferred': 'source01'},
      },
    );
    final legacy = Map<String, Object?>.from(
      StreamSourceSnapshotCodec.encodeMap(aggregate),
    );
    final sourceMeta = Map<String, Object?>.from(
      legacy['sourceSnapshot'] as Map<Object?, Object?>,
    );
    sourceMeta['sourceCollection'] = jsonEncode(collection.toJson());
    sourceMeta['workPreferences'] = jsonEncode(aggregate.workPreferences);
    sourceMeta['nativeRuleBinding'] = jsonEncode(<String, Object?>{
      'schema': streamRuleBindingSnapshotSchema,
      'autoSelectSource': aggregate.ruleBinding.autoSelectSource,
      'rules': const <Object?>[],
      'recentPlayback': const <String, Object?>{},
    });
    legacy['sourceSnapshot'] = sourceMeta;
    final saved = await repo.saveStreamRuleSnapshot(
      StreamRuleSnapshot(
        snapshotId: 'legacy-embedded-1',
        scopeKey: kStreamSourceSnapshotScopeKey,
        ruleVersion: 'legacy-v1',
        digest: 'legacy-digest',
        rules: legacy,
        createdAt: _t0,
      ),
    );
    expect(saved.outcome, StreamRuleSnapshotSaveOutcome.added);
    final document = await binding.read();
    expect(document, isNotNull);
    final restored = document!.aggregate;
    expect(
      restored.collection.repositories.single.collections.single.items,
      hasLength(1),
    );
    expect(restored.workPreferences, <String, Object?>{
      'work:1': <String, Object?>{'preferred': 'source01'},
    });
  });

  test('rejects dangerous strings and keys in structured snapshots', () async {
    final base = StreamSourceSnapshotAggregate.empty();
    await expectLater(
      binding.confirm(
        binding.previewFrom(
          null,
          base.copyWith(
            workPreferences: <String, Object?>{
              'work:1': <String, Object?>{
                'note': 'https://user:pass@sample.invalid/a',
              },
            },
          ),
        ),
      ),
      throwsA(
        isA<StreamStorageRejected>().having(
          (error) => error.code,
          'code',
          'secret_field',
        ),
      ),
    );
    await expectLater(
      binding.confirm(
        binding.previewFrom(
          null,
          base.copyWith(
            workPreferences: <String, Object?>{
              'work:1': <String, Object?>{'script': 'alert(1)'},
            },
          ),
        ),
      ),
      throwsA(
        isA<StreamStorageRejected>().having(
          (error) => error.code,
          'code',
          'dangerous_field',
        ),
      ),
    );
    expect(await binding.read(), isNull);
  });

  test('legacy projected rule reorder updates collection and direct item order', () async {
    final entries = _entries().take(3).toList();
    var collection = _seedRepository();
    collection = await _applyEntries(
      snapshot: collection,
      repositoryId: 'repo-a',
      collectionId: 'col-a',
      entries: entries,
      now: _t0,
    );
    collection = importDirectSourceRule(
      collection,
      ruleJson: jsonEncode(_k1RuleJson('DirectOne')),
      itemId: 'direct-one',
    );
    collection = importDirectSourceRule(
      collection,
      ruleJson: jsonEncode(_k1RuleJson('DirectTwo')),
      itemId: 'direct-two',
    );
    await commit(
      StreamSourceSnapshotAggregate(
        ruleBinding: StreamRuleBindingSnapshot.empty(),
        collection: collection,
      ),
    );
    final raw = await binding.readRuleSnapshot();
    final oldBinding = StreamRuleBindingSnapshot.parseSnapshot(raw);
    final native = oldBinding.rules
        .where((rule) => !rule.document.id.startsWith('srcp_'))
        .toList();
    final projected = oldBinding.rules
        .where((rule) => rule.document.id.startsWith('srcp_'))
        .toList();
    expect(projected, hasLength(5));
    final reordered = <StreamRuleStoredRule>[
      ...native,
      ...projected.reversed,
    ];
    expect(
      await binding.writeRuleSnapshot(
        oldBinding.copyWith(rules: reordered).toJsonString(),
      ),
      isTrue,
    );
    final after = (await binding.read())!;
    expect(
      after.aggregate.collection
          .collectionOrNull('repo-a', 'col-a')!
          .orderedItems
          .map((item) => item.name)
          .toList(),
      <String>['source03', 'source02', 'source01'],
    );
    expect(
      after.aggregate.collection.directItems
          .map((item) => item.itemId)
          .toList(),
      <String>['direct-two', 'direct-one'],
    );
  });
}
