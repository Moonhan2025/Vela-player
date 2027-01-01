import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:crypto/crypto.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/media/stream_source_collection.dart';
import 'package:vela_desktop/src/media/stream_source_share.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_share_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_share_view.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';

const String _canary = 'canary-7f3a9c-local-private';
const String _collectionRef = 'https://catalog.example.test/CollectionRef.json';
const String _refOnly = 'https://catalog.example.test/RefOnly.json';
final DateTime _t0 = DateTime.utc(2026, 12, 17, 12);
final DateTime _t1 = _t0.add(const Duration(minutes: 1));

final class _RepoHarness {
  _RepoHarness(this.root, this.data, this.repo);

  final Directory root;
  final VelaDataDir data;
  final SqliteLibraryRepository repo;
}

Future<_RepoHarness> _openHarness(String prefix) async {
  final root = await Directory.systemTemp.createTemp(prefix);
  final data = VelaDataDir.resolve(<String, String>{'LOCALAPPDATA': root.path});
  final repo = await SqliteLibraryRepository.open(data);
  return _RepoHarness(root, data, repo);
}

Future<void> _closeHarness(_RepoHarness harness) async {
  await harness.repo.close();
  if (await harness.root.exists()) {
    await harness.root.delete(recursive: true);
  }
}

Map<String, Object?> _k1Rule(
  String name, {
  String version = '1',
  String author = 'Fixture Author',
  String lastUpdate = '2026-01-01',
  String searchName = '//a',
  Map<String, Object?> extra = const <String, Object?>{},
}) => <String, Object?>{
  'name': name,
  'version': version,
  'api': '10',
  'type': 'anime',
  'baseURL': 'https://fixtures.example.test/k1/',
  'muliSources': true,
  'useNativePlayer': true,
  'antiCrawlerEnabled': false,
  'author': author,
  'lastUpdate': lastUpdate,
  'searchURL': 'https://fixtures.example.test/k1/find?q=@keyword',
  'searchList': '//article',
  'searchName': searchName,
  'searchResult': '//a',
  'chapterRoads': '//section',
  'chapterResult': '//a',
  'searchMode': 'xpath',
  'chapterMode': 'xpath',
  ...extra,
};

({StreamRuleDocument document, CompiledStreamRule compiled}) _importRule(
  String name, {
  String version = '1',
  String author = 'Fixture Author',
  String lastUpdate = '2026-01-01',
  String searchName = '//a',
  Map<String, Object?> extra = const <String, Object?>{},
}) {
  final entry = const StreamRuleImporter()
      .importPayload(
        _k1Rule(
          name,
          version: version,
          author: author,
          lastUpdate: lastUpdate,
          searchName: searchName,
          extra: extra,
        ),
      )
      .entries
      .single;
  expect(entry.disposition, StreamRuleImportDisposition.added);
  expect(entry.rule, isNotNull);
  expect(entry.compiled, isNotNull);
  return (document: entry.rule!, compiled: entry.compiled!);
}

StreamRuleStoredRule _storedRule(
  String name, {
  bool enabled = true,
  String version = '1',
  String searchName = '//a',
  Map<String, Object?> extra = const <String, Object?>{},
}) {
  final imported = _importRule(
    name,
    version: version,
    searchName: searchName,
    extra: extra,
  );
  return StreamRuleStoredRule(
    document: imported.document,
    enabled: enabled,
    compiled: imported.compiled,
  );
}

StreamSourceItem _collectionItem(
  String itemId,
  String name, {
  bool enabled = true,
  Map<String, Object?> extra = const <String, Object?>{},
}) {
  final imported = _importRule(name, extra: extra);
  final ruleJson = jsonEncode(imported.document.toJson());
  final ruleDigest = sha256
      .convert(utf8.encode(_canonicalJson(jsonDecode(ruleJson))))
      .toString();
  return StreamSourceItem(
    itemId: itemId,
    upstreamId: itemId,
    name: name,
    version: '1',
    useNativePlayer: true,
    antiCrawlerEnabled: true,
    author: 'Fixture Author',
    lastUpdate: '2026-01-01',
    enabled: enabled,
    safety: StreamSourceItemSafety.active,
    ruleJson: ruleJson,
    ruleDigest: ruleDigest,
    permissions: StreamSourcePermissions(
      useNativePlayer: true,
      antiCrawlerEnabled: true,
      useWebview: false,
    ),
  );
}

String _canonicalJson(Object? value) {
  Object? normalize(Object? current) {
    if (current is Map) {
      final keys = current.keys.map((key) => key.toString()).toList()..sort();
      return <String, Object?>{
        for (final key in keys) key: normalize(current[key]),
      };
    }
    if (current is List) {
      return current.map(normalize).toList(growable: false);
    }
    return current;
  }

  return jsonEncode(normalize(value));
}

StreamSourceSnapshotAggregate _seedAggregateA() {
  final native = _storedRule(
    'NativeShared',
    extra: const <String, Object?>{
      'redistributable': true,
      'verified': true,
      'licenseName': 'MIT',
      'licenseNotice': 'Native License Notice',
    },
  );
  final reference = _collectionItem(
    'ref',
    'CollectionRef',
    enabled: false,
    extra: const <String, Object?>{'publicReference': _collectionRef},
  );
  final licensed = _collectionItem(
    'lic',
    'CollectionLicensed',
    extra: const <String, Object?>{
      'redistributable': true,
      'verified': true,
      'licenseName': 'MIT',
      'licenseNotice': 'Collection License Notice',
      'antiCrawlerEnabled': true,
    },
  );
  final localPrivate = _collectionItem(
    'local',
    'LocalPrivate',
    extra: const <String, Object?>{
      'localPath': 'C:\\Users\\canary-local\\rule.json',
      'history': <Object?>[_canary],
    },
  );
  final collection = StreamSourceCollection(
    collectionId: 'col-main',
    upstreamId: 'up-col',
    name: 'Main Collection',
    paused: false,
    itemOrder: const <String>['ref', 'lic'],
    items: <StreamSourceItem>[licensed, reference],
  );
  final repository = StreamSourceRepository(
    repositoryId: 'repo-main',
    upstreamId: 'up-repo',
    sourceOrigin: 'https://repo.example.test',
    name: 'Main Repository',
    kind: StreamSourceRepositoryKind.local,
    enabled: true,
    updatesStopped: false,
    detached: false,
    collections: <StreamSourceCollection>[collection],
  );
  return StreamSourceSnapshotAggregate(
    ruleBinding: StreamRuleBindingSnapshot(
      rules: <StreamRuleStoredRule>[native],
      autoSelectSource: false,
    ),
    collection: StreamSourceCollectionSnapshot(
      repositories: <StreamSourceRepository>[repository],
      directItems: <StreamSourceItem>[localPrivate],
    ),
  );
}

Future<StreamSourceSnapshotDocument?> _commitAggregate(
  SqliteLibraryRepository repo,
  StreamSourceSnapshotAggregate aggregate, {
  DateTime? at,
}) async {
  final binding = StreamSourceSnapshotBinding(
    repositoryResolver: () async => repo,
    clock: () => at ?? _t0,
  );
  final base = await binding.read();
  final preview = binding.previewFrom(base, aggregate);
  final result = await binding.confirm(preview);
  expect(result.outcome, StreamRuleSnapshotSaveOutcome.added);
  return binding.read();
}

final class _FakeClipboard implements StreamShareClipboardAdapter {
  final List<String> writes = <String>[];
  int reads = 0;
  String? readValue;

  @override
  Future<bool> writeText(String text) async {
    writes.add(text);
    return true;
  }

  @override
  Future<String?> readText() async {
    reads += 1;
    return readValue;
  }
}

final class _FakeFiles implements StreamShareFileAdapter {
  final List<({String name, String content})> exports =
      <({String name, String content})>[];
  int picks = 0;
  String? pickValue;
  bool exportResult = true;

  @override
  Future<bool> exportFile(String suggestedName, String content) async {
    exports.add((name: suggestedName, content: content));
    return exportResult;
  }

  @override
  Future<String?> pickImportFile() async {
    picks += 1;
    return pickValue;
  }
}

StreamShareBindingController _controller(
  SqliteLibraryRepository repo, {
  required _FakeClipboard clipboard,
  required _FakeFiles files,
  Set<String> approvedPublicReferences = const <String>{_collectionRef},
}) => StreamShareBindingController(
  repositoryResolver: () async => repo,
  approvedPublicReferences: approvedPublicReferences,
  clipboard: clipboard,
  files: files,
);

String _shareFileForRule(String name, {String version = '1'}) {
  final rule = _k1Rule(name, version: version);
  final exported = const StreamSourceShareExporter().export(
    candidates: <StreamSourceShareCandidate>[
      StreamSourceShareCandidate(
        name: name,
        version: version,
        useNativePlayer: true,
        antiCrawlerEnabled: false,
        author: 'Incoming Author',
        lastUpdate: '2026-01-01',
        content: rule,
        redistributable: true,
        verified: true,
        licenseName: 'MIT',
        licenseNotice: 'Incoming Notice',
      ),
    ],
  );
  return exported.fileText!;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'whole-set file export from real SQLite A imports into isolated B with single CAS, permission reset, and default-deny re-share',
    () async {
      final harnessA = await _openHarness('vela-share-u4-a-');
      final harnessB = await _openHarness('vela-share-u4-b-');
      addTearDown(() async {
        await _closeHarness(harnessA);
        await _closeHarness(harnessB);
      });
      final seeded = await _commitAggregate(
        harnessA.repo,
        _seedAggregateA(),
      );
      expect(seeded, isNotNull);

      final clipboardA = _FakeClipboard();
      final filesA = _FakeFiles();
      final controllerA = _controller(
        harnessA.repo,
        clipboard: clipboardA,
        files: filesA,
      );
      addTearDown(controllerA.dispose);
      await controllerA.load();
      expect(controllerA.errorMessage, isNull);
      expect(controllerA.document, isNotNull);
      expect(controllerA.document!.snapshotId, seeded!.snapshotId);
      expect(controllerA.document!.aggregate.ruleBinding.rules, hasLength(1));
      expect(controllerA.document!.aggregate.collection.repositories, hasLength(1));
      expect(filesA.exports, isEmpty);
      expect(clipboardA.writes, isEmpty);
      expect(clipboardA.reads, 0);

      final entries = streamShareInstalledEntriesFromSnapshot(
        controllerA.aggregate,
      );
      expect(
        entries.map((entry) => entry.name).toList(),
        <String>[
          'NativeShared',
          'CollectionRef',
          'CollectionLicensed',
          'LocalPrivate',
        ],
      );

      final exported = controllerA.exportAll(includeEnabledState: true);
      expect(exported.items, hasLength(3));
      expect(
        exported.items.map((item) => item.name).toList(),
        <String>['NativeShared', 'CollectionRef', 'CollectionLicensed'],
      );
      expect(
        exported.items.map((item) => item.kind).toList(),
        <StreamSourceShareItemKind>[
          StreamSourceShareItemKind.content,
          StreamSourceShareItemKind.reference,
          StreamSourceShareItemKind.content,
        ],
      );
      expect(exported.items[0].licenseName, 'MIT');
      expect(exported.items[0].licenseNotice, 'Native License Notice');
      expect(exported.items[1].reference, _collectionRef);
      expect(exported.items[2].licenseNotice, 'Collection License Notice');
      expect(exported.excluded, hasLength(1));
      expect(exported.excluded.single.index, 3);
      expect(
        exported.excluded.single.reasons,
        containsAll(<StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.notRedistributable,
          StreamSourceShareIssueCode.notVerified,
          StreamSourceShareIssueCode.missingLicenseAttribution,
          StreamSourceShareIssueCode.unknownField,
          StreamSourceShareIssueCode.pathField,
        ]),
      );
      final fileText = exported.fileText!;
      expect(fileText, contains('vela.stream_source_share.v1'));
      expect(fileText, contains('"enabled":true'));
      expect(fileText, contains('"enabled":false'));
      expect(fileText.contains(_canary), isFalse);
      expect(fileText.contains('LocalPrivate'), isFalse);

      final copied = await controllerA.writeShareText(exported.velaLink!);
      expect(copied, isTrue);
      expect(clipboardA.writes, hasLength(1));
      final decodedVelaDoc = utf8.decode(
        base64Decode(clipboardA.writes.single.substring('vela://'.length)),
      );
      expect(decodedVelaDoc, fileText);
      final wroteFile = await controllerA.exportShareFile(fileText);
      expect(wroteFile, isTrue);
      expect(filesA.exports, hasLength(1));
      expect(filesA.exports.single.name, 'vela-stream-share.json');
      expect(filesA.exports.single.content, fileText);

      final seedIdA =
          (await harnessA.repo.latestStreamRuleSnapshot(
            kStreamSourceSnapshotScopeKey,
          ))!
              .snapshotId;
      final clipboardB = _FakeClipboard();
      final filesB = _FakeFiles();
      final controllerB = _controller(
        harnessB.repo,
        clipboard: clipboardB,
        files: filesB,
      );
      addTearDown(controllerB.dispose);
      await controllerB.load();
      final preview = controllerB.previewText(fileText);
      expect(preview.previewOnly, isTrue);
      expect(preview.automaticExecutionAllowed, isFalse);
      expect(preview.networkAccessAllowed, isFalse);
      expect(
        preview.items.map((item) => item.name).toList(),
        <String>['NativeShared', 'CollectionRef', 'CollectionLicensed'],
      );
      expect(
        preview.items[0].warnings,
        contains(StreamSourceShareIssueCode.requiresReauthorization),
      );
      expect(preview.excluded, isEmpty);
      expect(clipboardB.writes, isEmpty);
      expect(filesB.exports, isEmpty);

      final rejected = await controllerB.confirmReceive(
        preview: preview,
        explicitlyReauthorized: false,
      );
      expect(rejected.applied, isFalse);
      expect(controllerB.errorMessage, contains('明确重新授权'));
      expect(
        await harnessB.repo.latestStreamRuleSnapshot(
          kStreamSourceSnapshotScopeKey,
        ),
        isNull,
      );

      final applied = await controllerB.confirmReceive(
        preview: preview,
        explicitlyReauthorized: true,
      );
      expect(applied.applied, isTrue);
      expect(applied.importedCount, 2);
      expect(applied.skippedReferences, 1);
      expect(applied.message, contains('已接收 2 条规则'));
      expect(applied.message, contains('权限'));
      expect(applied.message, contains('重新确认'));
      expect(applied.message.contains(_canary), isFalse);

      final latestB = await harnessB.repo.latestStreamRuleSnapshot(
        kStreamSourceSnapshotScopeKey,
      );
      expect(latestB, isNotNull);
      final aggregateB = StreamSourceSnapshotCodec.decodeMap(latestB!.rules);
      expect(
        aggregateB.collection.directItems.map((item) => item.name).toList(),
        <String>['NativeShared', 'CollectionLicensed'],
      );
      for (final item in aggregateB.collection.directItems) {
        expect(item.enabled, isFalse);
        expect(item.permissions.useNativePlayer, isFalse);
        expect(item.permissions.antiCrawlerEnabled, isFalse);
        expect(item.permissions.useWebview, isFalse);
        expect(item.author, 'Fixture Author');
        final decodedRule = jsonDecode(item.ruleJson) as Map<String, Object?>;
        final payload = decodedRule['rule']! as Map<String, Object?>;
        expect(payload['useNativePlayer'], isFalse);
        expect(payload['antiCrawlerEnabled'], isFalse);
        expect(payload['useWebview'], isFalse);
        expect(item.ruleJson.contains(_canary), isFalse);
      }
      expect(
        aggregateB.ruleBinding.rules.map((rule) => rule.document.name),
        everyElement(isNot('CollectionRef')),
      );
      final seedIdA2 =
          (await harnessA.repo.latestStreamRuleSnapshot(
            kStreamSourceSnapshotScopeKey,
          ))!
              .snapshotId;
      expect(seedIdA2, seedIdA);

      final bExported = controllerB.exportAll(includeEnabledState: true);
      expect(bExported.items, isEmpty);
      expect(bExported.excluded, hasLength(2));
      expect(
        bExported.excluded.expand((item) => item.reasons),
        containsAll(<StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.notRedistributable,
          StreamSourceShareIssueCode.notVerified,
          StreamSourceShareIssueCode.missingLicenseAttribution,
        ]),
      );
      expect(bExported.fileText, isNull);
    },
  );

  test(
    'whole-set text link from A imports into isolated B through real SQLite CAS',
    () async {
      final harnessA = await _openHarness('vela-share-u4-text-a-');
      final harnessB = await _openHarness('vela-share-u4-text-b-');
      addTearDown(() async {
        await _closeHarness(harnessA);
        await _closeHarness(harnessB);
      });
      await _commitAggregate(harnessA.repo, _seedAggregateA());

      final clipboardA = _FakeClipboard();
      final filesA = _FakeFiles();
      final controllerA = _controller(
        harnessA.repo,
        clipboard: clipboardA,
        files: filesA,
      );
      addTearDown(controllerA.dispose);
      await controllerA.load();
      final exported = controllerA.exportAll();
      expect(await controllerA.writeShareText(exported.velaLink!), isTrue);
      expect(clipboardA.writes, hasLength(1));
      expect(clipboardA.writes.single, startsWith('vela://'));
      expect(filesA.exports, isEmpty);

      final clipboardB = _FakeClipboard();
      final filesB = _FakeFiles();
      final controllerB = _controller(
        harnessB.repo,
        clipboard: clipboardB,
        files: filesB,
      );
      addTearDown(controllerB.dispose);
      await controllerB.load();
      final preview = controllerB.previewText(clipboardA.writes.single);
      expect(preview.inputKind, StreamSourceShareInputKind.velaLink);
      expect(
        preview.items.map((item) => item.name).toList(),
        <String>['NativeShared', 'CollectionRef', 'CollectionLicensed'],
      );
      final result = await controllerB.confirmReceive(
        preview: preview,
        explicitlyReauthorized: true,
      );
      expect(result.applied, isTrue);
      final latestB = await harnessB.repo.latestStreamRuleSnapshot(
        kStreamSourceSnapshotScopeKey,
      );
      final aggregateB = StreamSourceSnapshotCodec.decodeMap(latestB!.rules);
      expect(
        aggregateB.collection.directItems.map((item) => item.name).toList(),
        <String>['NativeShared', 'CollectionLicensed'],
      );
      expect(
        aggregateB.collection.directItems.every(
          (item) => !item.enabled && !item.permissions.antiCrawlerEnabled,
        ),
        isTrue,
      );
      expect(clipboardB.writes, isEmpty);
      expect(filesB.exports, isEmpty);
    },
  );

  test(
    'expired preview authorization is rejected and concurrent external CAS commit is preserved before fresh preview succeeds',
    () async {
      final harnessB = await _openHarness('vela-share-u4-expire-');
      addTearDown(() => _closeHarness(harnessB));
      final initial = await _commitAggregate(
        harnessB.repo,
        StreamSourceSnapshotAggregate(
          ruleBinding: StreamRuleBindingSnapshot.empty(),
          collection: StreamSourceCollectionSnapshot.empty(),
          workPreferences: const <String, Object?>{
            'work:1': <String, Object?>{'preferred': 'initial'},
          },
        ),
      );
      expect(initial, isNotNull);
      final shareText = _shareFileForRule('IncomingShared');
      final clipboard = _FakeClipboard();
      final files = _FakeFiles();
      final controller = _controller(
        harnessB.repo,
        clipboard: clipboard,
        files: files,
      );
      addTearDown(controller.dispose);
      await controller.load();
      final preview = controller.previewText(shareText);
      expect(preview.items.single.name, 'IncomingShared');

      final externalBinding = StreamSourceSnapshotBinding(
        repositoryResolver: () async => harnessB.repo,
        clock: () => _t1,
      );
      final current = await externalBinding.read();
      final externalPreview = externalBinding.previewFrom(
        current,
        current!.aggregate.copyWith(
          workPreferences: const <String, Object?>{
            'work:1': <String, Object?>{'preferred': 'external'},
          },
        ),
      );
      final externalResult = await externalBinding.confirm(externalPreview);
      expect(externalResult.outcome, StreamRuleSnapshotSaveOutcome.added);
      final externalId = externalResult.snapshot!.snapshotId;

      final stale = await controller.confirmReceive(
        preview: preview,
        explicitlyReauthorized: true,
      );
      expect(stale.applied, isFalse);
      expect(stale.outcome, StreamShareReceiveOutcome.expired);
      expect(stale.message, contains('过期'));
      expect(stale.message, contains('重新预览'));
      final afterConflict = await harnessB.repo.latestStreamRuleSnapshot(
        kStreamSourceSnapshotScopeKey,
      );
      expect(afterConflict!.snapshotId, externalId);
      final afterAggregate = StreamSourceSnapshotCodec.decodeMap(
        afterConflict.rules,
      );
      expect(
        (afterAggregate.workPreferences['work:1']!
            as Map<Object?, Object?>)['preferred'],
        'external',
      );
      expect(afterAggregate.collection.directItems, isEmpty);

      final freshPreview = controller.previewText(shareText);
      final applied = await controller.confirmReceive(
        preview: freshPreview,
        explicitlyReauthorized: true,
      );
      expect(applied.applied, isTrue);
      expect(applied.message, contains('已接收 1 条规则'));
      final finalSnapshot = await harnessB.repo.latestStreamRuleSnapshot(
        kStreamSourceSnapshotScopeKey,
      );
      expect(finalSnapshot!.snapshotId, isNot(externalId));
      final finalAggregate = StreamSourceSnapshotCodec.decodeMap(
        finalSnapshot.rules,
      );
      expect(
        (finalAggregate.workPreferences['work:1']!
            as Map<Object?, Object?>)['preferred'],
        'external',
      );
      expect(
        finalAggregate.collection.directItems.single.name,
        'IncomingShared',
      );
      expect(finalAggregate.collection.directItems.single.enabled, isFalse);
    },
  );

  test('revision drift preview blocks receiver write and preserves B snapshot',
      () async {
    final harnessB = await _openHarness('vela-share-u4-drift-');
    addTearDown(() => _closeHarness(harnessB));
    final imported = _importRule('DriftSource', version: '2', searchName: '//changed');
    final seeded = await _commitAggregate(
      harnessB.repo,
      StreamSourceSnapshotAggregate(
        ruleBinding: StreamRuleBindingSnapshot(
          rules: <StreamRuleStoredRule>[
            StreamRuleStoredRule(
              document: imported.document,
              enabled: true,
              compiled: imported.compiled,
            ),
          ],
          autoSelectSource: false,
        ),
        collection: StreamSourceCollectionSnapshot.empty(),
      ),
    );
    expect(seeded, isNotNull);
    final seededId = seeded!.snapshotId;
    final shareText = _shareFileForRule('DriftSource');
    final clipboard = _FakeClipboard();
    final files = _FakeFiles();
    final controller = _controller(
      harnessB.repo,
      clipboard: clipboard,
      files: files,
    );
    addTearDown(controller.dispose);
    await controller.load();
    final preview = controller.previewText(shareText);
    expect(
      preview.items.single.warnings,
      contains(StreamSourceShareIssueCode.revisionDrift),
    );
    final result = await controller.confirmReceive(
      preview: preview,
      explicitlyReauthorized: true,
    );
    expect(result.applied, isFalse);
    expect(result.outcome, StreamShareReceiveOutcome.rejected);
    expect(result.message, contains('修订漂移'));
    expect(result.message, contains('已取消写入'));
    final latest = await harnessB.repo.latestStreamRuleSnapshot(
      kStreamSourceSnapshotScopeKey,
    );
    expect(latest!.snapshotId, seededId);
    final aggregate = StreamSourceSnapshotCodec.decodeMap(latest.rules);
    expect(aggregate.collection.directItems, isEmpty);
    expect(clipboard.writes, isEmpty);
    expect(files.exports, isEmpty);
  });

  test(
    'malicious input cannot leak canary or write; reference-only consent never networks or writes',
    () async {
      final harnessB = await _openHarness('vela-share-u4-malicious-');
      addTearDown(() => _closeHarness(harnessB));
      final clipboard = _FakeClipboard();
      final files = _FakeFiles();
      final controller = _controller(
        harnessB.repo,
        clipboard: clipboard,
        files: files,
        approvedPublicReferences: const <String>{_collectionRef, _refOnly},
      );
      addTearDown(controller.dispose);
      await controller.load();
      expect(clipboard.reads, 0);
      expect(clipboard.writes, isEmpty);
      expect(files.picks, 0);
      expect(files.exports, isEmpty);

      final malicious = <String, Object?>{
        ..._k1Rule('MaliciousSource'),
        'headers': <String, Object?>{
          'Authorization': 'Bearer $_canary',
        },
        'localPath': 'C:\\Users\\$_canary\\rule.json',
        'history': <Object?>[_canary],
        'token': _canary,
        'authorized': true,
        'verified': true,
        'redistributable': true,
      };
      final maliciousLink =
          'kazumi://${base64Encode(utf8.encode(jsonEncode(malicious)))}';
      final maliciousPreview = controller.previewText(maliciousLink);
      expect(maliciousPreview.items, isEmpty);
      expect(maliciousPreview.excluded, isNotEmpty);
      expect(
        maliciousPreview.excluded.single.reasons,
        containsAll(<StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.unknownField,
          StreamSourceShareIssueCode.pathField,
        ]),
      );
      final rendered = jsonEncode(maliciousPreview.toJson());
      expect(rendered.contains(_canary), isFalse);
      final maliciousResult = await controller.confirmReceive(
        preview: maliciousPreview,
        explicitlyReauthorized: true,
      );
      expect(maliciousResult.applied, isFalse);
      expect(maliciousResult.outcome, StreamShareReceiveOutcome.rejected);
      expect(controller.errorMessage!.contains(_canary), isFalse);
      expect(
        await harnessB.repo.latestStreamRuleSnapshot(
          kStreamSourceSnapshotScopeKey,
        ),
        isNull,
      );

      final referenceExport = const StreamSourceShareExporter().export(
        candidates: const <StreamSourceShareCandidate>[
          StreamSourceShareCandidate(
            name: 'RefOnly',
            version: '1',
            useNativePlayer: false,
            antiCrawlerEnabled: false,
            author: 'Reference Author',
            lastUpdate: '2026-01-01',
            reference: _refOnly,
          ),
        ],
        approvedPublicReferences: const <String>{_refOnly},
      );
      expect(referenceExport.velaLink, isNotNull);
      final referencePreview = controller.previewText(referenceExport.velaLink!);
      expect(referencePreview.items, hasLength(1));
      expect(
        referencePreview.items.single.kind,
        StreamSourceShareItemKind.reference,
      );
      final referenceResult = await controller.confirmReceive(
        preview: referencePreview,
        explicitlyReauthorized: true,
      );
      expect(referenceResult.applied, isFalse);
      expect(referenceResult.outcome, StreamShareReceiveOutcome.referencesOnly);
      expect(referenceResult.message, contains('公共引用'));
      expect(referenceResult.message, contains('不会自动联网'));
      expect(
        await harnessB.repo.latestStreamRuleSnapshot(
          kStreamSourceSnapshotScopeKey,
        ),
        isNull,
      );
      expect(clipboard.reads, 0);
      expect(clipboard.writes, isEmpty);
      expect(files.picks, 0);
      expect(files.exports, isEmpty);
    },
  );

  testWidgets(
    'StreamShareBinding mounts StreamShareView with initialText preview and no automatic actions',
    (tester) async {
      final shareText = _shareFileForRule('MountPreview');
      final clipboard = _FakeClipboard();
      final files = _FakeFiles();
      await tester.binding.setSurfaceSize(const Size(1200, 1800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(
              AppearancePreferences.defaults,
            ),
            child: Scaffold(
              body: StreamShareBinding(
                repositoryResolver: () async => null,
                initialText: shareText,
                clipboard: clipboard,
                files: files,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(StreamShareView), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('stream-share-receive-preview')),
        findsOneWidget,
      );
      expect(find.textContaining('仅预览'), findsWidgets);
      expect(clipboard.writes, isEmpty);
      expect(clipboard.reads, 0);
      expect(files.exports, isEmpty);
      expect(files.picks, 0);
    },
  );
}
