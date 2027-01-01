import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_repository_index.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/media/stream_source_collection.dart';
import 'package:vela_desktop/src/media/stream_source_share.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository/binding_state.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository_view.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';

const _baseA = 'https://repo-a.example.invalid/rules/';

Map<String, Object?> _ruleJson(
  String name, {
  String version = '1',
  bool share = false,
}) =>
    <String, Object?>{
      'name': name,
      'version': version,
      'api': '10',
      'type': 'anime',
      'baseURL': 'https://$name.example.invalid/',
      'muliSources': true,
      'useNativePlayer': true,
      'author': 'fixture-author',
      'lastUpdate': '2026-01-01',
      'searchURL': 'https://$name.example.invalid/find?q=@keyword',
      'searchList': '//article',
      'searchName': '//a',
      'searchResult': '//a',
      'chapterRoads': '//section',
      'chapterResult': '//a',
      if (share) ...<String, Object?>{
        'redistributable': true,
        'verified': true,
        'licenseName': 'MIT',
        'licenseNotice': 'fixture',
      },
    };

List<Map<String, Object?>> _entries() => <Map<String, Object?>>[
  for (var i = 1; i <= 13; i++)
    <String, Object?>{
      'name': 'source${i.toString().padLeft(2, '0')}',
      'version': '1',
      'useNativePlayer': true,
      'antiCrawlerEnabled': false,
      'author': 'fixture-author-$i',
      'lastUpdate': '2026-01-01',
    },
];

Map<String, String> _routes(String base) {
  final entries = _entries();
  return <String, String>{
    '${base}index.json': jsonEncode(entries),
    for (final entry in entries)
      '$base${entry['name']}.json': jsonEncode(
        _ruleJson(entry['name']! as String),
      ),
  };
}

Map<String, Object?> _directRuleJson(
  String name, {
  String? id,
  String? version,
  bool? useNativePlayer,
  bool? antiCrawlerEnabled,
  bool? useWebview,
  Map<String, Object?> extra = const <String, Object?>{},
  String searchName = ".//span[@class='name']/text()",
}) {
  const baseUrl = 'https://direct.example.invalid';
  return <String, Object?>{
    'id': ?id,
    'name': name,
    'version': ?version,
    'baseUrl': baseUrl,
    'description': 'local declarative fixture',
    'enabled': true,
    'useNativePlayer': ?useNativePlayer,
    'antiCrawlerEnabled': ?antiCrawlerEnabled,
    'useWebview': ?useWebview,
    'search': <String, Object?>{
      'url': '$baseUrl/search?q={keyword}',
      'list': "//li[@class='hit']",
      'name': searchName,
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
    ...extra,
  };
}

StreamRuleStoredRule _storedDirectRule(
  String name, {
  String? id,
  String? version,
  bool? useNativePlayer,
  bool? antiCrawlerEnabled,
  bool? useWebview,
  Map<String, Object?> extra = const <String, Object?>{},
  String searchName = ".//span[@class='name']/text()",
  bool enabled = true,
}) {
  final batch = const StreamRuleImporter().importPayload(
    _directRuleJson(
      name,
      id: id,
      version: version,
      useNativePlayer: useNativePlayer,
      antiCrawlerEnabled: antiCrawlerEnabled,
      useWebview: useWebview,
      extra: extra,
      searchName: searchName,
    ),
  );
  final entry = batch.entries.single;
  expect(entry.disposition, StreamRuleImportDisposition.added);
  return StreamRuleStoredRule(
    document: entry.rule!,
    enabled: enabled,
    compiled: entry.compiled!,
  );
}

Future<void> _seedSnapshot(
  _Harness harness,
  StreamSourceSnapshotAggregate aggregate,
) async {
  final binding = StreamSourceSnapshotBinding(
    repositoryResolver: () async => harness.repo,
    clock: () => DateTime.utc(2026, 12, 17, 12),
  );
  final base = await binding.read();
  final result = await binding.confirm(binding.previewFrom(base, aggregate));
  expect(result.outcome, StreamRuleSnapshotSaveOutcome.added);
}

String _incomingShareText(String name, {bool licensed = true}) {
  final content = _ruleJson(name);
  final candidate = StreamSourceShareCandidate(
    name: name,
    version: '1',
    useNativePlayer: false,
    antiCrawlerEnabled: false,
    author: 'Inbound Author',
    lastUpdate: '2026-12-17',
    content: content,
    redistributable: licensed,
    verified: licensed,
    licenseName: licensed ? 'MIT' : null,
    licenseNotice: licensed ? 'fixture' : null,
  );
  final result = const StreamSourceShareExporter().export(
    candidates: <StreamSourceShareCandidate>[candidate],
  );
  return result.fileText!;
}

StreamRuleStoredRule _storedK1Rule(
  String name, {
  bool share = false,
  String? searchName,
  bool enabled = true,
}) {
  final payload = _ruleJson(name, share: share);
  if (searchName != null) payload['searchName'] = searchName;
  final batch = const StreamRuleImporter().importPayload(payload);
  final entry = batch.entries.single;
  expect(entry.disposition, StreamRuleImportDisposition.added);
  return StreamRuleStoredRule(
    document: entry.rule!,
    enabled: enabled,
    compiled: entry.compiled!,
  );
}

const String _v3Origin = 'https://vela-fixture.invalid';
const String _v3Base = '$_v3Origin/repos/a/';
const List<String> _v3EntryOrderA1 = <String>[
  'xpath-miss',
  'xpath-miss',
  'api-hit',
  'api-xpath-miss',
  'api-nested-hit',
  'rename-old',
  'delisted',
  'expand',
  'extended',
  'unsupported-mode',
  'broken-json',
  'missing-file',
  '../escape',
];

const Map<String, int> _v3RuleKinds = <String, int>{
  'xpath-miss': 1,
  'api-hit': 4,
  'api-xpath-miss': 3,
  'api-nested-hit': 5,
  'rename-old': 2,
  'delisted': 1,
  'expand': 1,
  'extended': 3,
  'unsupported-mode': 3,
  'broken-json': 1,
  'missing-file': 1,
};

Map<String, Object?> _v3Entry(
  String name, {
  Map<String, Object?> overrides = const <String, Object?>{},
}) => <String, Object?>{
  'name': name,
  'version': '1',
  'useNativePlayer': true,
  'antiCrawlerEnabled': false,
  'author': 'Vela Lab',
  'lastUpdate': '2026-01-02T00:00:00Z',
  ...overrides,
};

Map<String, Object?> _v3RulePayload(
  String name,
  int kind, {
  String version = '1',
  bool useNativePlayer = true,
  bool antiCrawlerEnabled = false,
  bool useWebview = false,
  String author = 'Vela Lab',
  String lastUpdate = '2026-01-02T00:00:00Z',
  String userAgent = '',
  String? description,
}) {
  final baseURL = '$_v3Origin/k$kind/';
  final rule = <String, Object?>{
    'name': name,
    'version': version,
    'api': '10',
    'type': 'anime',
    'baseURL': baseURL,
    'muliSources': true,
    'useWebview': useWebview,
    'useNativePlayer': useNativePlayer,
    'antiCrawlerEnabled': antiCrawlerEnabled,
    'author': author,
    'lastUpdate': lastUpdate,
    'searchURL': '${baseURL}find?q=@keyword',
    'searchList': '//article',
    'searchName': '//a',
    'searchResult': '//a',
    'chapterRoads': '//section',
    'chapterResult': '//a',
    'userAgent': userAgent,
  };
  if (description != null) rule['description'] = description;
  if (kind >= 2) {
    rule['searchMode'] = kind == 2 ? 'xpath' : 'api';
    rule['chapterMode'] = kind >= 4 ? 'api' : 'xpath';
  }
  if (kind >= 3) {
    rule['searchApiConfig'] = <String, Object?>{
      'request': <String, Object?>{
        'method': kind == 5 ? 'POST' : 'GET',
        'url': '${baseURL}find',
        if (kind == 5)
          'bodyType': 'json'
        else
          'query': <String, Object?>{'q': '@keyword'},
        if (kind == 5) 'body': <String, Object?>{'keyword': '@keyword'},
      },
      'listPath': r'$.list[*]',
      'namePath': r'$.name',
      'sourcePath': r'$.id',
      'sourceTemplate': kind == 3 ? '${baseURL}detail/@source' : '',
    };
  }
  if (kind >= 4) {
    rule['chapterApiConfig'] = <String, Object?>{
      'request': <String, Object?>{
        'method': 'GET',
        'url': '${baseURL}detail/@source',
      },
      'episodePage': <String, Object?>{
        'url': '${baseURL}play/@source/@roadNumber/@episodeUrl',
        'query': const <String, Object?>{},
      },
      ...kind == 4
          ? <String, Object?>{
              'format': 'delimited',
              'roadNamesPath': r'$.data.vod_play_from',
              'roadEpisodesPath': r'$.data.vod_play_url',
              'roadSeparator': r'$$$',
              'episodeSeparator': '#',
              'fieldSeparator': r'$',
            }
          : <String, Object?>{
              'format': 'nested',
              'roadsPath': r'$.roads[*]',
              'roadNamePath': r'$.name',
              'episodesPath': r'$.eps[*]',
              'episodeNamePath': r'$.num',
              'episodeUrlPath': r'$.key',
            },
    };
  }
  return rule;
}

Map<String, String> _v3Routes({
  List<String> order = _v3EntryOrderA1,
  Map<String, Map<String, Object?>> entryOverrides =
      const <String, Map<String, Object?>>{},
  Set<String> omitRules = const <String>{},
  Map<String, String> ruleOverrides = const <String, String>{},
}) {
  final routes = <String, String>{
    '${_v3Base}index.json': jsonEncode(<Map<String, Object?>>[
      for (final name in order)
        _v3Entry(name, overrides: entryOverrides[name] ?? const <String, Object?>{}),
    ]),
  };
  for (final entry in _v3RuleKinds.entries) {
    final name = entry.key;
    final uri = '$_v3Base$name.json';
    if (omitRules.contains(name)) continue;
    if (name == 'missing-file' && !ruleOverrides.containsKey(uri)) continue;
    final String body;
    if (ruleOverrides.containsKey(uri)) {
      body = ruleOverrides[uri]!;
    } else if (name == 'broken-json') {
      body = '{"name":"broken-json","version":"1",';
    } else if (name == 'unsupported-mode') {
      body = jsonEncode(
        _v3RulePayload(name, entry.value, userAgent: '')
          ..['searchMode'] = 'graphql',
      );
    } else {
      body = jsonEncode(_v3RulePayload(name, entry.value));
    }
    routes['$_v3Base$name.json'] = body;
  }
  for (final entry in ruleOverrides.entries) {
    routes.putIfAbsent(entry.key, () => entry.value);
  }
  return routes;
}

const Set<String> _v3QualifiedNames = <String>{
  'xpath-miss',
  'api-hit',
  'api-xpath-miss',
  'api-nested-hit',
  'rename-old',
  'delisted',
  'expand',
  'extended',
};

final class _FakeFetcher implements StreamRepositoryFetcher {
  _FakeFetcher(this.routes);
  final Map<String, String> routes;
  final List<Uri> requests = <Uri>[];
  final Set<String> failOnce = <String>{};
  bool failAll = false;

  @override
  Future<StreamRepositoryFetchResponse> fetch(
    Uri uri, {
    required int maxBytes,
    StreamRequestCancellation? cancellation,
  }) async {
    requests.add(uri);
    final key = uri.toString();
    if (failAll || failOnce.remove(key)) {
      return StreamRepositoryFetchResponse.failure('unreachable', 'fixture failure');
    }
    final body = routes[key];
    if (body == null) {
      return StreamRepositoryFetchResponse.failure(
        'httpError',
        'fixture not found',
        statusCode: 404,
      );
    }
    final bytes = utf8.encode(body);
    return StreamRepositoryFetchResponse.success(
      statusCode: 200,
      headers: const <String, String>{'content-type': 'application/json'},
      bodyBytes: bytes,
      uri: uri,
    );
  }
}

class _Harness {
  _Harness(this.root, this.data, this.repo);
  final Directory root;
  final VelaDataDir data;
  final SqliteLibraryRepository repo;
}

Future<_Harness> _openHarness() async {
  final root = await Directory.systemTemp.createTemp('vela-src-u2-');
  final data = VelaDataDir.resolve(<String, String>{'LOCALAPPDATA': root.path});
  final repo = await SqliteLibraryRepository.open(data);
  return _Harness(root, data, repo);
}

Future<void> _pumpBinding(
  WidgetTester tester,
  _Harness harness,
  _FakeFetcher fetcher, {
  Key? key,
  Future<int> Function(Uri, StreamRequestCancellation)? healthRequest,
  StreamRepositoryTab initialTab = StreamRepositoryTab.discover,
  Future<List<String>?> Function()? pickDirectRuleFiles,
  Future<String?> Function()? pasteDirectRuleText,
  ValueChanged<String>? shareEntry,
  VoidCallback? onSaved,
  VoidCallback? onContinueOriginalIntent,
  DateTime Function()? clock,
  Future<SqliteLibraryRepository?> Function()? repositoryResolver,
}) async {
  await tester.binding.setSurfaceSize(const Size(1200, 1500));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      home: VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
        child: Scaffold(
          body: StreamRepositoryBindingView(
            key: key,
            repositoryResolver: repositoryResolver ?? () async => harness.repo,
            repositoryFetcher: fetcher,
            healthRequestForTesting: healthRequest,
            repositoryCapabilities: const StreamRepositoryCapabilities(
              supported: <String>{
                'nativeplayer',
                'xpath',
                'api',
                'mulisources',
              },
              knownUnsupported: <String>{},
            ),
            pickDirectRuleFiles: pickDirectRuleFiles,
            pasteDirectRuleText: pasteDirectRuleText,
            shareEntry: shareEntry,
            onSaved: onSaved,
            onContinueOriginalIntent: onContinueOriginalIntent,
            clock: clock,
            initialTab: initialTab,
          ),
        ),
      ),
    ),
  );
  await _settle(tester);
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 50; i++) {
    await tester.pump(const Duration(milliseconds: 40));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 4)),
    );
  }
  await tester.pump();
}

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump(const Duration(milliseconds: 200));
  await tester.tap(finder);
  await _settle(tester);
}

void _expectNoInternalTerms(WidgetTester tester) {
  for (final widget in tester.widgetList<Text>(find.byType(Text))) {
    final text = widget.data ?? widget.textSpan?.toPlainText() ?? '';
    expect(text.contains('U2'), isFalse, reason: text);
    expect(text.contains('快照'), isFalse, reason: text);
  }
}

Future<String> _commitExternalPreference(_Harness harness) async {
  await harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
  final binding = StreamSourceSnapshotBinding(
    repositoryResolver: () async => harness.repo,
    clock: () => DateTime.utc(2026, 12, 17, 12),
  );
  final base = await binding.read();
  final aggregate = base?.aggregate ?? StreamSourceSnapshotAggregate.empty();
  final prefs = Map<String, Object?>.from(aggregate.workPreferences);
  prefs['external_revision'] =
      ((prefs['external_revision'] as int?) ?? 0) + 1;
  final result = await binding.confirm(
    binding.previewFrom(base, aggregate.copyWith(workPreferences: prefs)),
  );
  expect(result.outcome, StreamRuleSnapshotSaveOutcome.added);
  return (await binding.read())!.snapshotId;
}

enum _ShareAction { receive, conflict, cancelAfterExternalWrite }

Future<List<StreamRuleSnapshot>> _closeShare(
  WidgetTester tester,
  _Harness harness, {
  Completer<void>? releaseAfterDismissal,
}) async {
  Navigator.of(tester.element(find.byType(Dialog))).pop();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  if (releaseAfterDismissal != null) {
    await tester.pump();
    expect(find.byType(Dialog), findsNothing);
    releaseAfterDismissal.complete();
    await _settle(tester);
  }
  final state = tester.state<RepositoryBindingState>(
    find.byType(StreamRepositoryBindingView),
  );
  // Queue a real-time read behind the widget's reload so teardown can close
  // SQLite after the fake clock stops. Keep pumping until both reads finish.
  List<StreamRuleSnapshot>? rows;
  await tester.runAsync(() async {
    final query = harness.repo.listStreamRuleSnapshots(
      kStreamSourceSnapshotScopeKey,
    );
    unawaited(query.then((value) => rows = value));
  });
  for (var i = 0; i < 50; i++) {
    final latest = rows?.firstOrNull;
    if (latest != null && state.repoDocument?.snapshotId == latest.snapshotId) {
      break;
    }
    await tester.pump(const Duration(milliseconds: 10));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 4)),
    );
  }
  await tester.pump();
  expect(find.byType(Dialog), findsNothing);
  expect(rows, isNotEmpty);
  expect(state.repoDocument?.snapshotId, rows!.first.snapshotId);
  return rows!;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  EditableText.debugDeterministicCursor = true;

  testWidgets(
    'remote JSON shows HTTP and format errors then previews one rule before saving',
    (tester) async {
      final h = (await tester.runAsync(_openHarness))!;
      addTearDown(() async {
        await h.repo.close();
        await h.root.delete(recursive: true);
      });
      const url = '${_baseA}v1/foo.json';
      final f = _FakeFetcher({});
      await _pumpBinding(tester, h, f, initialTab: StreamRepositoryTab.manage);
      await tester.enterText(
        find.byKey(const ValueKey('repository-https-field')),
        url,
      );
      Future<void> review() async {
        await _tapVisible(
          tester,
          find.byKey(const ValueKey('repository-https-review')),
        );
        expect(find.textContaining('请求文件：$url'), findsOneWidget);
        await _tapVisible(
          tester,
          find.byKey(const ValueKey('repository-network-confirm')),
        );
        expect(f.requests.last.toString(), url);
        expect(
          find.byKey(const ValueKey('repository-source-state-networkFailure')),
          findsNothing,
        );
      }

      await review();
      expect(find.textContaining('HTTP 404'), findsOneWidget);
      f.routes[url] = '{"schemaVersion":1,"mediaSources":[]}';
      await review();
      expect(find.textContaining('仅支持 Kazumi'), findsOneWidget);
      f.routes[url] = jsonEncode(_ruleJson('single'));
      await review();
      expect(
        find.byKey(const ValueKey('repository-direct-preview')),
        findsOneWidget,
      );
      expect(
        await tester.runAsync(
          () => h.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
        ),
        isNull,
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('repository-direct-confirm')),
      );
      final saved = await tester.runAsync(
        () => h.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
      );
      final aggregate = StreamSourceSnapshotCodec.decode(
        jsonEncode(saved!.rules),
      );
      expect(aggregate.ruleBinding.rules.single.document.name, 'single');
      expect(aggregate.collection.repositories, isEmpty);
      expect(f.requests, hasLength(3));
    },
  );

  testWidgets(
    'custom index keeps order, one snapshot per move and health across sorting',
    (tester) async {
      final h = (await tester.runAsync(_openHarness))!;
      addTearDown(() async {
        await h.repo.close();
        await h.root.delete(recursive: true);
      });
      const url = '${_baseA}custom.json';
      final entries = _entries().take(3).toList();
      final f = _FakeFetcher(_routes(_baseA)..remove('${_baseA}index.json'));
      f.routes[url] = jsonEncode(entries);
      await _pumpBinding(tester, h, f);
      await tester.enterText(
        find.byKey(const ValueKey('repository-https-field')),
        url,
      );
      Future<void> tap(String key) =>
          _tapVisible(tester, find.byKey(ValueKey(key)));
      for (final key in [
        'https-review',
        'network-confirm',
        'select-all-eligible',
        'preview-selected',
        'confirm-preview',
      ]) {
        await tap('repository-$key');
      }
      Future<StreamSourceCollection> saved(int count) async {
        final snapshots = await tester.runAsync(
          () => h.repo.listStreamRuleSnapshots(kStreamSourceSnapshotScopeKey),
        );
        expect(snapshots, hasLength(count));
        final latest = await tester.runAsync(
          () => h.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
        );
        final repo = StreamSourceSnapshotCodec.decode(jsonEncode(latest!.rules))
            .collection
            .repositories
            .single;
        expect(repo.upstreamId, url);
        return repo.collections.single;
      }

      final original = (await saved(1)).orderedItems;
      Future<void> restart(String key) => _pumpBinding(
        tester,
        h,
        f,
        key: ValueKey(key),
        initialTab: StreamRepositoryTab.installed,
        healthRequest: (_, _) async => 200,
      );
      await restart('installed');
      await _tapVisible(tester, find.text('一键本地测活'));
      expect(find.textContaining('可用 ·'), findsNWidgets(3));
      const group = 'repo-1::collection-1';
      await tap('repository-installed-top-$group::${original.last.itemId}');
      expect((await saved(2)).orderedItems.first.name, 'source03');
      expect(find.textContaining('可用 ·'), findsNWidgets(3));
      await tap('repository-installed-bottom-$group::${original.first.itemId}');
      const expected = ['source03', 'source02', 'source01'];
      expect((await saved(3)).orderedItems.map((e) => e.name), expected);
      expect(find.textContaining('可用 ·'), findsNWidgets(3));
      await restart('reloaded');
      expect(
        tester.getTopLeft(find.text('source03')).dy,
        lessThan(tester.getTopLeft(find.text('source02')).dy),
      );
      for (final entry in entries) {
        entry['version'] = '2';
        final name = entry['name']! as String;
        f.routes['$_baseA$name.json'] = jsonEncode(
          _ruleJson(name, version: '2'),
        );
      }
      f.routes[url] = jsonEncode(entries);
      await tap('repository-collection-update-$group');
      await tap('repository-network-confirm');
      await tap('repository-confirm-preview');
      final updated = (await saved(4)).orderedItems;
      expect(updated.map((e) => e.name), expected);
      expect(updated.map((e) => e.version), everyElement('2'));
      expect(
        f.requests.where((uri) => uri.toString() == url).length,
        greaterThanOrEqualTo(4),
      );
    },
    timeout: const Timeout(Duration(seconds: 75)),
  );

  testWidgets('R1 health disables only dead sources in shared snapshot', (
    tester,
  ) async {
    final h = (await tester.runAsync(_openHarness))!;
    addTearDown(() async {
      await h.repo.close();
      await h.root.delete(recursive: true);
    });
    final rules = StreamRuleBindingSnapshot(
      rules: [_storedDirectRule('Dead'), _storedDirectRule('Limited')],
    );
    await tester.runAsync(
      () => _seedSnapshot(
        h,
        StreamSourceSnapshotAggregate.empty().copyWith(
          ruleBinding: rules,
          collection: importDirectSourceRule(
            StreamSourceCollectionSnapshot.empty(),
            ruleJson: jsonEncode(_ruleJson('Legacy')),
          ),
        ),
      ),
    );
    var calls = 0;
    var hold = true;
    await _pumpBinding(
      tester,
      h,
      _FakeFetcher({}),
      initialTab: StreamRepositoryTab.installed,
      healthRequest: (url, token) async {
        if (hold) await token.whenCancelled;
        return url.host.startsWith('legacy.') || calls++ == 0 ? 410 : 403;
      },
    );
    await tester.tap(find.text('一键本地测活'));
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    await tester.tap(find.text('取消测活'));
    await tester.pump();
    expect(find.text('停用全部失效来源'), findsNothing);
    hold = false;
    calls = 0;
    await _tapVisible(tester, find.byKey(const ValueKey('repository-tab-manage')));
    await _tapVisible(tester, find.text('一键本地测活'));
    expect(find.textContaining('受限 ·'), findsOneWidget);
    expect(find.textContaining('失效 ·'), findsNWidgets(2));

    await _tapVisible(tester, find.byKey(const ValueKey('repository-tab-installed')));
    expect(find.text('一键本地测活'), findsOneWidget);
    expect(find.textContaining('受限 ·'), findsOneWidget);
    expect(find.textContaining('失效 ·'), findsOneWidget);
    await _tapVisible(tester, find.text('停用全部失效来源'));
    final saved = await tester.runAsync(
      () => h.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
    );
    final after = StreamSourceSnapshotCodec.decode(jsonEncode(saved!.rules));
    expect(after.ruleBinding.rules.map((r) => r.enabled), [false, true]);
    expect(after.collection.directItems.single.enabled, isFalse);
  });

  test('R1 template roundtrip and digest rejection', () async {
    const root = '../../docs/templates/vela-rules-repo';
    final index = File('$root/index.json.example').readAsStringSync();
    final rule = File('$root/rules/example_rule.json').readAsStringSync();
    final f = _FakeFetcher({
      '${_baseA}index.json': index,
      '${_baseA}example_rule.json': rule,
    });
    final client = StreamRepositoryClient(fetcher: f);
    final snapshot = await client.loadIndex(_baseA);
    final result = (await client.downloadRules(snapshot)).results.single;
    expect(
      result.status,
      StreamRepositoryRuleStatus.pendingConfirmation,
      reason: result.message,
    );
    f.routes['${_baseA}example_rule.json'] = '$rule ';
    expect(
      (await client.downloadRules(snapshot)).results.single.code,
      'digestMismatch',
    );
  });

  testWidgets(
    'R1 two subscriptions deduplicate, restore after frame and isolate failures',
    (tester) async {
      final h = (await tester.runAsync(_openHarness))!;
      addTearDown(() async {
        await h.repo.close();
        await h.root.delete(recursive: true);
      });
      const b = 'https://rules.example.invalid/b/';
      final f = _FakeFetcher({..._routes(_baseA), ..._routes(b)});
      await _pumpBinding(tester, h, f, initialTab: StreamRepositoryTab.manage);
      Future<void> add(String url) async {
        await tester.enterText(
          find.byKey(const ValueKey('repository-https-field')),
          url,
        );
        await _tapVisible(tester, find.text('添加订阅'));
      }

      for (final url in [_baseA, b]) {
        await add(url);
        await _tapVisible(
          tester,
          find.byKey(const ValueKey('repository-network-confirm')),
        );
      }
      await add('${_baseA}index.json');
      expect(f.requests, hasLength(2));
      expect(find.textContaining('已添加这个仓库'), findsWidgets);
      f.requests.clear();
      f.failOnce.add('${_baseA}index.json');
      await _pumpBinding(
        tester,
        h,
        f,
        key: const ValueKey('restart'),
        initialTab: StreamRepositoryTab.manage,
      );
      expect(f.requests, isEmpty);
      expect(find.text('编辑订阅'), findsNWidgets(2));
      await tester.pump(const Duration(seconds: 6));
      await tester.pump();
      expect(f.requests, hasLength(2));
      expect(find.textContaining('fixture failure'), findsNothing);
      expect(find.textContaining('已检查'), findsOneWidget);
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('repository-toggle-repo-1')),
      );
      f.requests.clear();
      await _pumpBinding(
        tester,
        h,
        f,
        key: const ValueKey('again'),
        initialTab: StreamRepositoryTab.manage,
      );
      await tester.pump(const Duration(seconds: 6));
      expect(f.requests.single.toString(), '${b}index.json');
      const moved = 'https://rules.example.invalid/new/';
      f.routes.addAll(_routes(moved));
      await _tapVisible(tester, find.text('编辑订阅').last);
      await tester.enterText(find.byType(TextFormField), moved);
      await _tapVisible(tester, find.text('继续'));
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('repository-network-confirm')),
      );
      expect(f.requests.last.toString(), '${moved}index.json');
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('repository-remove-repo-1')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('repository-remove-all')),
      );
      final saved = await tester.runAsync(
        () => h.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
      );
      final after = StreamSourceSnapshotCodec.decode(jsonEncode(saved!.rules));
      expect(after.collection.repositories.single.upstreamId, moved);
      expect(after.workPreferences.containsKey('subscription.repo-1'), false);
    },
  );

  testWidgets(
    'HTTPS input requires explicit scope confirmation, previews selected rules, confirms with CAS, persists and restarts',
    (tester) async {
      final harness = (await tester.runAsync(_openHarness))!;
      addTearDown(() async {
        await harness.repo.close();
        if (await harness.root.exists()) await harness.root.delete(recursive: true);
      });
      final fetcher = _FakeFetcher(_routes(_baseA));
      var continueCalls = 0;
      final clipboardWrites = <String>[];
      await _pumpBinding(
        tester,
        harness,
        fetcher,
        shareEntry: clipboardWrites.add,
        onContinueOriginalIntent: () => continueCalls += 1,
      );

      expect(find.byKey(const ValueKey<String>('repository-https-field')), findsOneWidget);
      expect(fetcher.requests, isEmpty);
      await tester.enterText(
        find.byKey(const ValueKey<String>('repository-https-field')),
        _baseA,
      );
      await tester.pump();
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-https-review')));
      expect(find.text('确认网络访问范围'), findsOneWidget);
      expect(fetcher.requests, isEmpty);
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-network-cancel')));
      expect(fetcher.requests, isEmpty);
      expect(
        await tester.runAsync(() => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey)),
        isNull,
      );

      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-https-review')));
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-network-confirm')));
      expect(
        fetcher.requests.map((uri) => uri.toString()),
        contains('${_baseA}index.json'),
      );
      expect(find.textContaining('索引不代表可播放'), findsWidgets);
      expect(find.byKey(const ValueKey<String>('repository-candidate-repo-1::collection-1::source01')), findsOneWidget);
      expect(
        await tester.runAsync(() => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey)),
        isNull,
      );

      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-select-all-eligible')));
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-preview-selected')));
      expect(find.text('新增 13'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('repository-install-preview')), findsOneWidget);
      expect(
        await tester.runAsync(() => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey)),
        isNull,
      );

      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-confirm-preview')));
      final saved = await tester.runAsync(() => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey));
      expect(saved, isNotNull);
      final aggregate = StreamSourceSnapshotCodec.decode(jsonEncode(saved!.rules));
      expect(aggregate.collection.repositories, hasLength(1));
      expect(
        aggregate.collection.repositories.single.collections.single.items,
        hasLength(13),
      );
      final u2 = StreamRuleBindingSnapshot.parseSnapshot(
        jsonEncode(saved.rules),
      );
      expect(u2.rules.where((rule) => rule.document.name == 'source01'), hasLength(1));
      expect(continueCalls, 0);
      expect(clipboardWrites, isEmpty);
      expect(find.byKey(const ValueKey<String>('repository-result-stage')), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('repository-result-add-and-continue')),
        findsNothing,
      );
      expect(find.text('添加并继续'), findsNothing);

      await _pumpBinding(
        tester,
        harness,
        _FakeFetcher(<String, String>{}),
        key: const ValueKey<String>('restarted'),
        initialTab: StreamRepositoryTab.installed,
        shareEntry: clipboardWrites.add,
        onContinueOriginalIntent: () => continueCalls += 1,
      );
      expect(find.text('source01'), findsOneWidget);
      expect(find.textContaining('集合：默认集合'), findsWidgets);
      expect(
        find.byKey(const ValueKey<String>('repository-collection-repo-1::collection-1')),
        findsOneWidget,
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-collection-toggle-repo-1::collection-1')),
      );
      final paused = StreamSourceSnapshotCodec.decode(
        jsonEncode((await tester.runAsync(() => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey)))!.rules),
      );
      expect(
        paused.collection.collectionOrNull('repo-1', 'collection-1')!.paused,
        isTrue,
      );
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  testWidgets('failure retry, stale index confirmation rejection, cancel and leave never write', (tester) async {
    final harness = (await tester.runAsync(_openHarness))!;
    addTearDown(() async {
      await harness.repo.close();
      if (await harness.root.exists()) await harness.root.delete(recursive: true);
    });
    final fetcher = _FakeFetcher(_routes(_baseA));
    fetcher.failOnce.add('${_baseA}source01.json');
    // Drive the controller through the widget first.
    await _pumpBinding(tester, harness, fetcher, key: const ValueKey<String>('retry'));
    await tester.enterText(
      find.byKey(const ValueKey<String>('repository-https-field')),
      _baseA,
    );
    await tester.pump();
    await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-https-review')));
    await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-network-confirm')));
    await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-select-all-eligible')));
    await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-preview-selected')));
    expect(find.text('失败 1'), findsOneWidget);
    expect(find.text('新增 12'), findsOneWidget);
    expect(
      await tester.runAsync(() => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey)),
      isNull,
    );
    await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-preview-retry-0')));
    expect(find.text('失败 0'), findsOneWidget);
    expect(
      await tester.runAsync(() => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey)),
      isNull,
    );
    // Cancel preview leaves no write.
    await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-cancel-preview')));
    expect(
      await tester.runAsync(() => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey)),
      isNull,
    );
    // Re-preview then mutate index on server before confirm -> reject.
    await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-select-all-eligible')));
    await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-preview-selected')));
    final changedEntries = _entries();
    changedEntries[0]['version'] = '2';
    fetcher.routes['${_baseA}index.json'] = jsonEncode(changedEntries);
    fetcher.routes['${_baseA}source01.json'] = jsonEncode(_ruleJson('source01', version: '2'));
    await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-confirm-preview')));
    expect(find.textContaining('索引正文已变化'), findsOneWidget);
    expect(
      await tester.runAsync(() => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey)),
      isNull,
    );
  }, timeout: const Timeout(Duration(seconds: 60)));

  testWidgets(
    'direct paste import previews then writes shared snapshot, keeps U2 interop, and missing-source cancel does not continue',
    (tester) async {
      final harness = (await tester.runAsync(_openHarness))!;
      addTearDown(() async {
        await harness.repo.close();
        if (await harness.root.exists()) await harness.root.delete(recursive: true);
      });
      final snapshotBinding = StreamSourceSnapshotBinding(
        repositoryResolver: () async => harness.repo,
        clock: () => DateTime.utc(2026, 12, 17, 12),
      );
      var collection = StreamSourceCollectionSnapshot.empty();
      collection = addSourceRepository(
        collection,
        repositoryId: 'repo-empty',
        upstreamId: 'https://repo-empty.example.invalid/rules/',
        sourceOrigin: 'https://repo-empty.example.invalid',
        name: 'Empty Repo',
      );
      collection = addSourceCollection(
        collection,
        repositoryId: 'repo-empty',
        collectionId: 'collection-1',
        upstreamId: 'default',
        name: '默认集合',
      );
      final prepared = snapshotBinding.previewFrom(
        null,
        StreamSourceSnapshotAggregate(
          ruleBinding: StreamRuleBindingSnapshot.empty(),
          collection: collection,
        ),
      );
      expect((await tester.runAsync(() => snapshotBinding.confirm(prepared)))!.outcome, StreamRuleSnapshotSaveOutcome.added);

      var pasteCalls = 0;
      var continueCalls = 0;
      final fetcher = _FakeFetcher(<String, String>{});
      await _pumpBinding(
        tester,
        harness,
        fetcher,
        key: const ValueKey<String>('direct'),
        pasteDirectRuleText: () async {
          pasteCalls += 1;
          return jsonEncode(_directRuleJson('DirectOne'));
        },
        onContinueOriginalIntent: () => continueCalls += 1,
      );
      expect(pasteCalls, 0);
      expect(find.textContaining('本集暂无可用来源'), findsOneWidget);
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-cancel-missing')));
      expect(continueCalls, 0);
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-add-and-continue')));
      expect(find.textContaining('请添加'), findsOneWidget);
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-direct-paste')));
      expect(pasteCalls, 1);
      expect(find.text('直导播放来源确认'), findsOneWidget);
      final before = await tester.runAsync(() => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey));
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-direct-confirm')));
      expect(continueCalls, 0);
      expect(find.byKey(const ValueKey<String>('repository-result-stage')), findsOneWidget);
      final resultContinue = find.byKey(
        const ValueKey<String>('repository-result-add-and-continue'),
      );
      expect(resultContinue, findsOneWidget);
      await tester.tap(resultContinue);
      await _settle(tester);
      expect(continueCalls, 1);
      final after = await tester.runAsync(() => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey));
      expect(after!.snapshotId, isNot(before!.snapshotId));
      final raw = (await tester.runAsync(snapshotBinding.readRuleSnapshot))!;
      final rules = StreamRuleBindingSnapshot.parseSnapshot(raw);
      expect(rules.rules.any((rule) => rule.document.name == 'DirectOne'), isTrue);
      final decoded = StreamSourceSnapshotCodec.decode(jsonEncode(after.rules));
      expect(decoded.collection.repositories.single.repositoryId, 'repo-empty');
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  testWidgets(
    'confirm re-fetches selected bodies and rejects same-version body changes on a nested index path',
    (tester) async {
      final harness = (await tester.runAsync(_openHarness))!;
      addTearDown(() async {
        await harness.repo.close();
        if (await harness.root.exists()) await harness.root.delete(recursive: true);
      });
      const base = 'https://repo-a.example.invalid/nested/mirror/v1/';
      final fetcher = _FakeFetcher(_routes(base));
      await _pumpBinding(tester, harness, fetcher);
      await tester.enterText(
        find.byKey(const ValueKey<String>('repository-https-field')),
        base,
      );
      await tester.pump();
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-https-review')));
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-network-confirm')));
      const candidateKey = 'repo-1::collection-1::source01';
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-select-$candidateKey')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-preview-selected')),
      );
      expect(find.text('新增 1'), findsOneWidget);
      final indexUri = '${base}index.json';
      final ruleUri = '${base}source01.json';
      int countOf(String uri) =>
          fetcher.requests.where((item) => item.toString() == uri).length;
      expect(countOf(indexUri), 1);
      expect(countOf(ruleUri), 1);

      final changed = _ruleJson('source01');
      changed['searchName'] = '//changed';
      fetcher.routes[ruleUri] = jsonEncode(changed);
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-confirm-preview')),
      );
      expect(find.textContaining('正文'), findsOneWidget);
      expect(countOf(indexUri), greaterThanOrEqualTo(2));
      expect(countOf(ruleUri), greaterThanOrEqualTo(2));
      expect(
        await tester.runAsync(
          () => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
        ),
        isNull,
      );

      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-preview-selected')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-confirm-preview')),
      );
      final saved = await tester.runAsync(
        () => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
      );
      expect(saved, isNotNull);
      expect(countOf(ruleUri), greaterThanOrEqualTo(3));
      expect(countOf(indexUri), greaterThanOrEqualTo(3));
      final aggregate = StreamSourceSnapshotCodec.decode(jsonEncode(saved!.rules));
      final item = aggregate.collection.repositories.single.collections.single.items.single;
      expect(item.ruleJson, contains('//changed'));
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  testWidgets(
    'disabled repository or paused collection stops pending install before network and leaves snapshot untouched',
    (tester) async {
      final harness = (await tester.runAsync(_openHarness))!;
      addTearDown(() async {
        await harness.repo.close();
        if (await harness.root.exists()) await harness.root.delete(recursive: true);
      });
      final fetcher = _FakeFetcher(_routes(_baseA));
      var seededCollection = StreamSourceCollectionSnapshot.empty();
      seededCollection = addSourceRepository(
        seededCollection,
        repositoryId: 'repo-1',
        upstreamId: _baseA,
        sourceOrigin: 'https://repo-a.example.invalid',
        name: 'Repo A',
      );
      seededCollection = addSourceCollection(
        seededCollection,
        repositoryId: 'repo-1',
        collectionId: 'collection-1',
        upstreamId: 'default',
        name: '默认集合',
      );
      await tester.runAsync(
        () => _seedSnapshot(
          harness,
          StreamSourceSnapshotAggregate(
            ruleBinding: StreamRuleBindingSnapshot.empty(),
            collection: seededCollection,
          ),
        ),
      );
      await _pumpBinding(
        tester,
        harness,
        fetcher,
        initialTab: StreamRepositoryTab.manage,
      );
      await tester.enterText(
        find.byKey(const ValueKey<String>('repository-https-field')),
        _baseA,
      );
      await tester.pump();
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-https-review')));
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-network-confirm')));
      const candidateKey = 'repo-1::collection-1::source01';
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-select-$candidateKey')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-preview-selected')),
      );
      expect(find.text('新增 1'), findsOneWidget);

      final externalId = await tester.runAsync(() async {
        final binding = StreamSourceSnapshotBinding(
          repositoryResolver: () async => harness.repo,
          clock: () => DateTime.utc(2026, 12, 17, 12),
        );
        await harness.repo.latestStreamRuleSnapshot(
          kStreamSourceSnapshotScopeKey,
        );
        final base = (await binding.read())!;
        final nextCollection = setRepositoryEnabled(
          base.aggregate.collection,
          'repo-1',
          false,
        );
        final result = await binding.confirm(
          binding.previewFrom(
            base,
            base.aggregate.copyWith(collection: nextCollection),
          ),
        );
        expect(result.outcome, StreamRuleSnapshotSaveOutcome.added);
        return (await binding.read())!.snapshotId;
      });
      final requestsBefore = fetcher.requests.length;
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-confirm-preview')),
      );
      expect(find.textContaining('已停止更新'), findsOneWidget);
      expect(fetcher.requests.length, requestsBefore);
      final latest = await tester.runAsync(
        () => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
      );
      expect(latest!.snapshotId, externalId);
      final decoded = StreamSourceSnapshotCodec.decode(jsonEncode(latest.rules));
      expect(decoded.collection.repositories.single.collections.single.items, isEmpty);
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  testWidgets(
    'direct conflict shows differences and permission expansion, requires explicit ack, preserves history and cancel never writes',
    (tester) async {
      final harness = (await tester.runAsync(_openHarness))!;
      addTearDown(() async {
        await harness.repo.close();
        if (await harness.root.exists()) await harness.root.delete(recursive: true);
      });
      final oldRule = _storedDirectRule(
        'DirectOld',
        id: 'direct-rule-1',
        version: '1',
      );
      await tester.runAsync(
        () => _seedSnapshot(
          harness,
          StreamSourceSnapshotAggregate(
            ruleBinding: StreamRuleBindingSnapshot(
              rules: <StreamRuleStoredRule>[oldRule],
            ),
            collection: StreamSourceCollectionSnapshot.empty(),
          ),
        ),
      );
      final seeded = await tester.runAsync(
        () => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
      );
      final fetcher = _FakeFetcher(<String, String>{});
      await _pumpBinding(
        tester,
        harness,
        fetcher,
        initialTab: StreamRepositoryTab.manage,
        pasteDirectRuleText: () async => jsonEncode(
          _directRuleJson(
            'DirectNew',
            id: 'direct-rule-1',
            version: '2',
            useNativePlayer: true,
            antiCrawlerEnabled: true,
          ),
        ),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-direct-paste')),
      );
      expect(find.byKey(const ValueKey<String>('repository-direct-preview')), findsOneWidget);
      expect(find.textContaining('DirectOld'), findsWidgets);
      expect(find.textContaining('DirectNew'), findsWidgets);
      expect(find.textContaining('冲突'), findsWidgets);
      expect(find.textContaining('权限扩大'), findsWidgets);
      expect(find.textContaining('原生播放器'), findsWidgets);
      _expectNoInternalTerms(tester);
      final confirmFinder = find.byKey(const ValueKey<String>('repository-direct-confirm'));
      expect(tester.widget<FilledButton>(confirmFinder).onPressed, isNull);
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-direct-confirm-ack')),
      );
      expect(tester.widget<FilledButton>(confirmFinder).onPressed, isNotNull);
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-direct-cancel')),
      );
      final afterCancel = await tester.runAsync(
        () => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
      );
      expect(afterCancel!.snapshotId, seeded!.snapshotId);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-direct-paste')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-direct-confirm-ack')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-direct-confirm')),
      );
      final afterConfirm = await tester.runAsync(
        () => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
      );
      expect(afterConfirm!.snapshotId, isNot(seeded.snapshotId));
      final top = StreamRuleBindingSnapshot.parseSnapshot(
        jsonEncode(afterConfirm.rules),
      );
      final rule = top.rules.firstWhere((item) => item.document.id == 'direct-rule-1');
      expect(rule.document.name, 'DirectNew');
      expect(rule.history.any((item) => item.document.name == 'DirectOld'), isTrue);
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  testWidgets(
    'direct CAS failure demands re-preview and leaving during preview never writes late',
    (tester) async {
      final harness = (await tester.runAsync(_openHarness))!;
      addTearDown(() async {
        await harness.repo.close();
        if (await harness.root.exists()) await harness.root.delete(recursive: true);
      });
      final fetcher = _FakeFetcher(<String, String>{});
      await _pumpBinding(
        tester,
        harness,
        fetcher,
        initialTab: StreamRepositoryTab.manage,
        pasteDirectRuleText: () async => jsonEncode(
          _directRuleJson('DirectOne', id: 'direct-one', version: '1'),
        ),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-direct-paste')),
      );
      expect(find.byKey(const ValueKey<String>('repository-direct-preview')), findsOneWidget);
      final externalId = (await tester.runAsync(() => _commitExternalPreference(harness)))!;
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-direct-confirm')),
      );
      expect(find.textContaining('重新预览'), findsOneWidget);
      final afterStale = await tester.runAsync(
        () => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
      );
      expect(afterStale!.snapshotId, externalId);
      final topStale = StreamRuleBindingSnapshot.parseSnapshot(
        jsonEncode(afterStale.rules),
      );
      expect(topStale.rules.any((rule) => rule.document.name == 'DirectOne'), isFalse);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-direct-paste')),
      );
      expect(find.byKey(const ValueKey<String>('repository-direct-preview')), findsOneWidget);
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: Text('left-page'))),
      );
      await _settle(tester);
      final afterLeave = await tester.runAsync(
        () => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
      );
      expect(afterLeave!.snapshotId, externalId);
      final topLeave = StreamRuleBindingSnapshot.parseSnapshot(
        jsonEncode(afterLeave.rules),
      );
      expect(topLeave.rules.any((rule) => rule.document.name == 'DirectOne'), isFalse);
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  testWidgets(
    'unified U4 share dialog opens without auto clipboard, excludes unlicensed body, and rejects stale receive CAS',
    (tester) async {
      final harness = (await tester.runAsync(_openHarness))!;
      addTearDown(() async {
        await harness.repo.close();
        if (await harness.root.exists()) await harness.root.delete(recursive: true);
      });
      final licensed = _storedK1Rule('ShareLicensed', share: true);
      final unlicensed = _storedK1Rule(
        'ShareUnlicensed',
        searchName: '//canary-share-secret',
      );
      await tester.runAsync(
        () => _seedSnapshot(
          harness,
          StreamSourceSnapshotAggregate(
            ruleBinding: StreamRuleBindingSnapshot(
              rules: <StreamRuleStoredRule>[licensed, unlicensed],
            ),
            collection: StreamSourceCollectionSnapshot.empty(),
          ),
        ),
      );
      final shareWrites = <String>[];
      final fetcher = _FakeFetcher(<String, String>{});
      var saves = 0;
      await _pumpBinding(
        tester,
        harness,
        fetcher,
        initialTab: StreamRepositoryTab.manage,
        shareEntry: shareWrites.add,
        onSaved: () => saves++,
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-export-share')),
      );
      expect(
        find.byKey(const ValueKey<String>('stream-share-export-preview')),
        findsOneWidget,
      );
      expect(shareWrites, isEmpty);
      final excluded = tester
          .widget<Text>(find.byKey(const ValueKey<String>('stream-share-export-excluded')))
          .data!;
      expect(excluded, contains('ShareUnlicensed'));
      expect(excluded, contains('不允许再分发'));
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-share-scope-selected')),
      );
      expect(shareWrites, isEmpty);
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-share-scope-full')),
      );
      expect(shareWrites, isEmpty);
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-share-copy-vela')),
      );
      expect(shareWrites, hasLength(1));
      final copied = utf8.decode(
        base64Decode(shareWrites.single.substring('vela://'.length)),
      );
      expect(copied, contains('ShareLicensed'));
      expect(copied.contains('canary-share-secret'), isFalse);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-share-tab-receive')),
      );
      await tester.enterText(
        find.byKey(const ValueKey<String>('stream-share-receive-input')),
        _incomingShareText('IncomingOne'),
      );
      await tester.pump();
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-share-preview-text')),
      );
      expect(
        find.byKey(const ValueKey<String>('stream-share-receive-preview')),
        findsOneWidget,
      );
      final externalId = (await tester.runAsync(() => _commitExternalPreference(harness)))!;
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-share-reauthorize-checkbox')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-share-confirm-receive')),
      );
      expect(find.byKey(const ValueKey<String>('stream-share-binding-error')), findsOneWidget);
      expect(find.textContaining('重新预览'), findsWidgets);
      final latest = await tester.runAsync(
        () => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
      );
      expect(latest!.snapshotId, externalId);
      final top = StreamRuleBindingSnapshot.parseSnapshot(
        jsonEncode(latest.rules),
      );
      expect(top.rules.any((rule) => rule.document.name == 'IncomingOne'), isFalse);
      expect(saves, 0);
      await _closeShare(tester, harness);
      final state = tester.state<RepositoryBindingState>(
        find.byType(StreamRepositoryBindingView),
      );
      expect(state.repoDocument?.snapshotId, externalId);
      expect(saves, 0);
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  for (final action in _ShareAction.values) {
    testWidgets('share dialog ${action.name} reports only applied saves', (
      tester,
    ) async {
      final harness = (await tester.runAsync(_openHarness))!;
      addTearDown(() async {
        await harness.repo.close();
        await harness.root.delete(recursive: true);
      });
      var saves = 0;
      String? externalId;
      var confirming = false;
      var resolves = 0;
      await _pumpBinding(
        tester,
        harness,
        _FakeFetcher({}),
        initialTab: StreamRepositoryTab.manage,
        repositoryResolver: () async {
          // The first resolve verifies the preview. Race the subsequent CAS.
          if (confirming &&
              action == _ShareAction.conflict &&
              ++resolves == 2) {
            externalId = await _commitExternalPreference(harness);
          }
          return harness.repo;
        },
        onSaved: () => saves++,
      );
      Future<void> tap(String key) =>
          _tapVisible(tester, find.byKey(ValueKey(key)));
      await tap('repository-export-share');
      await tap('stream-share-tab-receive');
      await tester.enterText(
        find.byKey(const ValueKey('stream-share-receive-input')),
        _incomingShareText('IncomingOne'),
      );
      await tester.pump();
      await tap('stream-share-preview-text');
      expect(
        find.byKey(const ValueKey('stream-share-receive-preview')),
        findsOneWidget,
      );
      if (action == _ShareAction.cancelAfterExternalWrite) {
        externalId = await tester.runAsync(
          () => _commitExternalPreference(harness),
        );
      } else {
        await tap('stream-share-reauthorize-checkbox');
        confirming = true;
        await tap('stream-share-confirm-receive');
        confirming = false;
      }
      expect(saves, 0);
      if (action == _ShareAction.receive) {
        expect(find.textContaining('已接收 1 条规则'), findsOneWidget);
      } else if (action == _ShareAction.conflict) {
        expect(find.textContaining('保存冲突'), findsOneWidget);
      }
      final rows = await _closeShare(tester, harness);
      final stored = StreamSourceSnapshotCodec.decodeMap(rows.single.rules);
      if (action == _ShareAction.receive) {
        expect(stored.collection.directItems.single.name, 'IncomingOne');
        expect(saves, 1);
      } else {
        expect(rows.single.snapshotId, externalId);
        expect(stored.collection.directItems, isEmpty);
        expect(saves, 0);
      }
    });
  }

  for (final afterCommit in [true, false]) {
    final stage = afterCommit ? 'post-CAS reload' : 'CAS dispatch';
    testWidgets('share dismissal during $stage reports the durable save once', (
      tester,
    ) async {
      final harness = (await tester.runAsync(_openHarness))!;
      final release = Completer<void>();
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await harness.repo.close();
        await harness.root.delete(recursive: true);
      });
      var confirming = false;
      var resolves = 0;
      var blocked = false;
      var saves = 0;
      await _pumpBinding(
        tester,
        harness,
        _FakeFetcher({}),
        initialTab: StreamRepositoryTab.manage,
        repositoryResolver: () async {
          // Receive resolves the preview base, then the CAS, then its reload.
          if (confirming && ++resolves == (afterCommit ? 3 : 2)) {
            blocked = true;
            await release.future;
          }
          return harness.repo;
        },
        onSaved: () => saves++,
      );
      Future<void> tap(String key) =>
          _tapVisible(tester, find.byKey(ValueKey(key)));
      await tap('repository-export-share');
      await tap('stream-share-tab-receive');
      await tester.enterText(
        find.byKey(const ValueKey('stream-share-receive-input')),
        _incomingShareText('IncomingOne'),
      );
      await tester.pump();
      await tap('stream-share-preview-text');
      await tap('stream-share-reauthorize-checkbox');
      confirming = true;
      await tap('stream-share-confirm-receive');
      confirming = false;
      expect(blocked, isTrue);
      expect(release.isCompleted, isFalse);
      final beforeClose = await tester.runAsync(
        () => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
      );
      if (afterCommit) {
        expect(beforeClose, isNotNull);
      } else {
        expect(beforeClose, isNull);
      }
      expect(saves, 0);
      final rows = await _closeShare(
        tester,
        harness,
        releaseAfterDismissal: release,
      );
      final latest = rows.single;
      if (afterCommit) expect(latest.snapshotId, beforeClose!.snapshotId);
      final stored = StreamSourceSnapshotCodec.decodeMap(latest.rules);
      expect(stored.collection.directItems.single.name, 'IncomingOne');
      final state = tester.state<RepositoryBindingState>(
        find.byType(StreamRepositoryBindingView),
      );
      expect(state.repoDocument?.snapshotId, latest.snapshotId);
      expect(saves, 1);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'explicit add-and-continue works with a real eligible remote source, does not auto-play or touch clipboard, and cancel does not continue',
    (tester) async {
      final harness = (await tester.runAsync(_openHarness))!;
      addTearDown(() async {
        await harness.repo.close();
        if (await harness.root.exists()) await harness.root.delete(recursive: true);
      });
      var collection = StreamSourceCollectionSnapshot.empty();
      collection = addSourceRepository(
        collection,
        repositoryId: 'repo-1',
        upstreamId: 'https://repo-empty.example.invalid/rules/',
        sourceOrigin: 'https://repo-empty.example.invalid',
        name: 'Empty Repo',
      );
      collection = addSourceCollection(
        collection,
        repositoryId: 'repo-1',
        collectionId: 'collection-1',
        upstreamId: 'default',
        name: '默认集合',
      );
      await tester.runAsync(
        () => _seedSnapshot(
          harness,
          StreamSourceSnapshotAggregate(
            ruleBinding: StreamRuleBindingSnapshot.empty(),
            collection: collection,
          ),
        ),
      );
      var continueCalls = 0;
      final shareWrites = <String>[];
      final fetcher = _FakeFetcher(_routes(_baseA));
      await _pumpBinding(
        tester,
        harness,
        fetcher,
        shareEntry: shareWrites.add,
        onContinueOriginalIntent: () => continueCalls += 1,
      );
      expect(
        find.byKey(const ValueKey<String>('repository-source-state-noEpisodeSource')),
        findsOneWidget,
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-cancel-missing')),
      );
      expect(continueCalls, 0);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-add-and-continue')),
      );
      expect(find.textContaining('请添加'), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey<String>('repository-https-field')),
        _baseA,
      );
      await tester.pump();
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-https-review')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-network-confirm')),
      );
      const candidateKey = 'repo-2::collection-1::source01';
      final authCell = find.byKey(
        const ValueKey<String>('repository-authorized-$candidateKey'),
      );
      expect(authCell, findsOneWidget);
      expect(
        find.descendant(of: authCell, matching: find.text('未核准')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<Checkbox>(
              find.byKey(const ValueKey<String>('repository-select-$candidateKey')),
            )
            .onChanged,
        isNotNull,
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-select-$candidateKey')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-preview-selected')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-confirm-preview')),
      );
      expect(continueCalls, 0);
      expect(find.byKey(const ValueKey<String>('repository-result-stage')), findsOneWidget);
      final resultContinue = find.byKey(
        const ValueKey<String>('repository-result-add-and-continue'),
      );
      expect(resultContinue, findsOneWidget);
      await tester.tap(resultContinue);
      await _settle(tester);
      expect(continueCalls, 1);
      expect(shareWrites, isEmpty);
      final latest = await tester.runAsync(
        () => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
      );
      final aggregate = StreamSourceSnapshotCodec.decode(jsonEncode(latest!.rules));
      final repo = aggregate.collection.repositoryOrNull('repo-2');
      expect(repo, isNotNull);
      expect(
        repo!.collections.single.items.where((item) => item.name == 'source01'),
        hasLength(1),
      );
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  testWidgets(
    'SRC-V3 mixed 13-item all-select installs default qualified 8 once, keeps local source, restarts SQLite, and continues explicitly',
    (tester) async {
      final harness = (await tester.runAsync(_openHarness))!;
      addTearDown(() async {
        await harness.repo.close();
        if (await harness.root.exists()) await harness.root.delete(recursive: true);
      });
      var collection = StreamSourceCollectionSnapshot.empty();
      collection = addSourceRepository(
        collection,
        repositoryId: 'repo-1',
        upstreamId: 'https://local-empty.example.invalid/rules/',
        sourceOrigin: 'https://local-empty.example.invalid',
        name: 'Local Empty',
      );
      collection = addSourceCollection(
        collection,
        repositoryId: 'repo-1',
        collectionId: 'collection-1',
        upstreamId: 'default',
        name: '默认集合',
      );
      final localRule = _storedK1Rule('LocalDisabled', enabled: false);
      await tester.runAsync(
        () => _seedSnapshot(
          harness,
          StreamSourceSnapshotAggregate(
            ruleBinding: StreamRuleBindingSnapshot(
              rules: <StreamRuleStoredRule>[localRule],
            ),
            collection: collection,
          ),
        ),
      );
      var continueCalls = 0;
      final clipboardWrites = <String>[];
      final fetcher = _FakeFetcher(_v3Routes());
      await _pumpBinding(
        tester,
        harness,
        fetcher,
        shareEntry: clipboardWrites.add,
        onContinueOriginalIntent: () => continueCalls += 1,
      );
      expect(
        find.byKey(const ValueKey<String>('repository-source-state-noEpisodeSource')),
        findsOneWidget,
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-add-and-continue')),
      );
      await tester.enterText(
        find.byKey(const ValueKey<String>('repository-https-field')),
        _v3Base,
      );
      await tester.pump();
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-https-review')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-network-confirm')),
      );
      expect(
        find.byKey(
          const ValueKey<String>(
            'repository-candidate-repo-2::collection-1::api-hit',
          ),
        ),
        findsOneWidget,
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-select-all-eligible')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-preview-selected')),
      );
      expect(
        find.byKey(const ValueKey<String>('repository-preview-stage')),
        findsOneWidget,
      );
      expect(find.text('合格 8'), findsOneWidget);
      expect(find.text('新增 8'), findsOneWidget);
      expect(find.text('失败 3'), findsOneWidget);
      expect(find.text('冲突 1'), findsOneWidget);
      expect(find.text('排除 1'), findsOneWidget);
      expect(find.textContaining('8 项合格播放来源'), findsOneWidget);
      await tester.drag(
        find.byKey(const ValueKey<String>('repository-preview-list')),
        const Offset(0, -900),
      );
      await _settle(tester);
      expect(find.textContaining('missing-file'), findsWidgets);
      expect(find.textContaining('broken-json'), findsWidgets);
      expect(find.textContaining('unsupported-mode'), findsWidgets);

      final indexUri = '${_v3Base}index.json';
      int countOf(String uri) =>
          fetcher.requests.where((item) => item.toString() == uri).length;
      expect(countOf(indexUri), 1);
      for (final name in _v3QualifiedNames) {
        expect(countOf('$_v3Base$name.json'), 1);
      }
      expect(countOf('${_v3Base}broken-json.json'), 1);
      expect(countOf('${_v3Base}missing-file.json'), 1);
      expect(countOf('${_v3Base}unsupported-mode.json'), 1);

      final confirmFinder = find.byKey(
        const ValueKey<String>('repository-confirm-preview'),
      );
      expect(confirmFinder.hitTestable(), findsOneWidget);
      await tester.tap(confirmFinder);
      await _settle(tester);
      expect(
        find.byKey(const ValueKey<String>('repository-result-stage')),
        findsOneWidget,
      );
      expect(continueCalls, 0);
      expect(find.text('成功 8'), findsOneWidget);
      expect(find.text('新增 8'), findsOneWidget);
      expect(find.text('失败 3'), findsOneWidget);
      expect(find.text('冲突 1'), findsOneWidget);
      expect(find.text('排除 1'), findsOneWidget);
      expect(find.text('下架 0'), findsOneWidget);
      expect(countOf(indexUri), greaterThanOrEqualTo(2));
      for (final name in _v3QualifiedNames) {
        expect(countOf('$_v3Base$name.json'), greaterThanOrEqualTo(2));
      }
      expect(countOf('${_v3Base}broken-json.json'), 1);
      expect(countOf('${_v3Base}missing-file.json'), 1);
      expect(countOf('${_v3Base}unsupported-mode.json'), 1);
      final resultContinue = find.byKey(
        const ValueKey<String>('repository-result-add-and-continue'),
      );
      expect(resultContinue.hitTestable(), findsOneWidget);
      await tester.tap(resultContinue);
      await _settle(tester);
      expect(continueCalls, 1);
      expect(clipboardWrites, isEmpty);

      final saved = await tester.runAsync(
        () => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
      );
      expect(saved, isNotNull);
      final aggregate = StreamSourceSnapshotCodec.decode(
        jsonEncode(saved!.rules),
      );
      final repo = aggregate.collection.repositoryOrNull('repo-2');
      expect(repo, isNotNull);
      expect(
        repo!.collections.single.items.map((item) => item.name).toSet(),
        _v3QualifiedNames,
      );
      expect(aggregate.collection.repositoryOrNull('repo-1'), isNotNull);
      final local = aggregate.ruleBinding.rules
          .where((rule) => rule.document.name == 'LocalDisabled')
          .toList();
      expect(local, hasLength(1));
      expect(local.single.enabled, isFalse);
      expect(aggregate.projectedRecentPlayback, isEmpty);
      expect(aggregate.ruleBinding.recentPlayback, isEmpty);

      late SqliteLibraryRepository reopened;
      await tester.runAsync(() async {
        await harness.repo.close();
        reopened = await SqliteLibraryRepository.open(harness.data);
      });
      addTearDown(() async {
        await reopened.close();
      });
      await _pumpBinding(
        tester,
        _Harness(harness.root, harness.data, reopened),
        _FakeFetcher(<String, String>{}),
        key: const ValueKey<String>('u7-restart'),
        initialTab: StreamRepositoryTab.installed,
        repositoryResolver: () async => reopened,
      );
      expect(find.text('api-hit'), findsWidgets);
      expect(find.text('LocalDisabled'), findsOneWidget);
      expect(find.textContaining('暂无实播'), findsWidgets);
      final reopenedSaved = await tester.runAsync(
        () => reopened.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
      );
      expect(reopenedSaved!.snapshotId, saved.snapshotId);
      final reopenedAggregate = StreamSourceSnapshotCodec.decode(
        jsonEncode(reopenedSaved.rules),
      );
      expect(
        reopenedAggregate.collection
            .repositoryOrNull('repo-2')!
            .collections
            .single
            .items
            .map((item) => item.name)
            .toSet(),
        _v3QualifiedNames,
      );
      expect(reopenedAggregate.projectedRecentPlayback, isEmpty);
      expect(reopenedAggregate.ruleBinding.recentPlayback, isEmpty);
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  testWidgets(
    'zero qualified preview disables confirmation, keeps reasons and cancel writes nothing',
    (tester) async {
      final harness = (await tester.runAsync(_openHarness))!;
      addTearDown(() async {
        await harness.repo.close();
        if (await harness.root.exists()) await harness.root.delete(recursive: true);
      });
      final fetcher = _FakeFetcher(_v3Routes());
      await _pumpBinding(tester, harness, fetcher);
      await tester.enterText(
        find.byKey(const ValueKey<String>('repository-https-field')),
        _v3Base,
      );
      await tester.pump();
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-https-review')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-network-confirm')),
      );
      for (final name in <String>[
        'unsupported-mode',
        'broken-json',
        'missing-file',
      ]) {
        await _tapVisible(
          tester,
          find.byKey(
            ValueKey<String>('repository-select-repo-1::collection-1::$name'),
          ),
        );
      }
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-preview-selected')),
      );
      expect(find.text('合格 0'), findsOneWidget);
      expect(find.textContaining('没有可应用'), findsOneWidget);
      final confirm = tester.widget<FilledButton>(
        find.byKey(const ValueKey<String>('repository-confirm-preview')),
      );
      expect(confirm.onPressed, isNull);
      await tester.tap(
        find.byKey(const ValueKey<String>('repository-cancel-preview')),
      );
      await _settle(tester);
      expect(
        find.byKey(const ValueKey<String>('repository-preview-stage')),
        findsNothing,
      );
      expect(
        await tester.runAsync(
          () => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
        ),
        isNull,
      );
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  testWidgets(
    'single retry of missing-file adds it to the qualified subset and one confirm installs 9',
    (tester) async {
      final harness = (await tester.runAsync(_openHarness))!;
      addTearDown(() async {
        await harness.repo.close();
        if (await harness.root.exists()) await harness.root.delete(recursive: true);
      });
      final fetcher = _FakeFetcher(_v3Routes());
      await _pumpBinding(tester, harness, fetcher);
      await tester.enterText(
        find.byKey(const ValueKey<String>('repository-https-field')),
        _v3Base,
      );
      await tester.pump();
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-https-review')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-network-confirm')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-select-all-eligible')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-preview-selected')),
      );
      expect(find.text('合格 8'), findsOneWidget);
      expect(find.text('失败 3'), findsOneWidget);
      fetcher.routes['${_v3Base}missing-file.json'] = jsonEncode(
        _v3RulePayload('missing-file', 1),
      );
      await tester.drag(
        find.byKey(const ValueKey<String>('repository-preview-list')),
        const Offset(0, -1200),
      );
      await _settle(tester);
      final retryFinder = find.byKey(
        const ValueKey<String>('repository-preview-retry-10'),
      );
      expect(retryFinder.hitTestable(), findsOneWidget);
      await tester.tap(retryFinder);
      await _settle(tester);
      expect(find.text('合格 9'), findsOneWidget);
      expect(find.text('新增 9'), findsOneWidget);
      expect(find.text('失败 2'), findsOneWidget);
      final confirmFinder = find.byKey(
        const ValueKey<String>('repository-confirm-preview'),
      );
      expect(confirmFinder.hitTestable(), findsOneWidget);
      await tester.tap(confirmFinder);
      await _settle(tester);
      expect(find.text('成功 9'), findsOneWidget);
      final saved = await tester.runAsync(
        () => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
      );
      final aggregate = StreamSourceSnapshotCodec.decode(
        jsonEncode(saved!.rules),
      );
      final names = aggregate.collection
          .repositoryOrNull('repo-1')!
          .collections
          .single
          .items
          .map((item) => item.name)
          .toSet();
      expect(names, <String>{..._v3QualifiedNames, 'missing-file'});
      final requests = fetcher.requests.map((item) => item.toString()).toList();
      expect(
        requests.where((uri) => uri == '${_v3Base}missing-file.json').length,
        greaterThanOrEqualTo(2),
      );
      expect(
        requests.where((uri) => uri == '${_v3Base}broken-json.json').length,
        1,
      );
      expect(
        requests.where((uri) => uri == '${_v3Base}unsupported-mode.json').length,
        1,
      );
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  testWidgets(
    'confirm re-fetch failure of a qualified body rejects the whole transaction without partial writes',
    (tester) async {
      final harness = (await tester.runAsync(_openHarness))!;
      addTearDown(() async {
        await harness.repo.close();
        if (await harness.root.exists()) await harness.root.delete(recursive: true);
      });
      final fetcher = _FakeFetcher(_v3Routes());
      await _pumpBinding(tester, harness, fetcher);
      await tester.enterText(
        find.byKey(const ValueKey<String>('repository-https-field')),
        _v3Base,
      );
      await tester.pump();
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-https-review')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-network-confirm')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-select-all-eligible')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-preview-selected')),
      );
      expect(find.text('合格 8'), findsOneWidget);
      fetcher.failOnce.add('${_v3Base}api-hit.json');
      final confirmFinder = find.byKey(
        const ValueKey<String>('repository-confirm-preview'),
      );
      expect(confirmFinder.hitTestable(), findsOneWidget);
      await tester.tap(confirmFinder);
      await _settle(tester);
      expect(find.textContaining('复核失败'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('repository-result-stage')),
        findsNothing,
      );
      expect(
        await tester.runAsync(
          () => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
        ),
        isNull,
      );
      expect(
        fetcher.requests
            .where((uri) => uri.toString() == '${_v3Base}api-hit.json')
            .length,
        greaterThanOrEqualTo(2),
      );
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  testWidgets(
    'update failure and removed index item apply only qualified update, preserve failed and delisted old items, and cancel writes nothing',
    (tester) async {
      final harness = (await tester.runAsync(_openHarness))!;
      addTearDown(() async {
        await harness.repo.close();
        if (await harness.root.exists()) await harness.root.delete(recursive: true);
      });
      final fetcher = _FakeFetcher(_v3Routes());
      await _pumpBinding(tester, harness, fetcher);
      await tester.enterText(
        find.byKey(const ValueKey<String>('repository-https-field')),
        _v3Base,
      );
      await tester.pump();
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-https-review')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-network-confirm')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-select-all-eligible')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-preview-selected')),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('repository-confirm-preview')),
      );
      await _settle(tester);
      expect(
        find.byKey(const ValueKey<String>('repository-result-stage')),
        findsOneWidget,
      );
      final installed = await tester.runAsync(
        () => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
      );
      final installedId = installed!.snapshotId;
      await tester.tap(
        find.byKey(const ValueKey<String>('repository-result-done')),
      );
      await _settle(tester);

      final rev2 = _v3Routes(
        order: _v3EntryOrderA1
            .where((name) => name != 'delisted')
            .toList(growable: false),
        entryOverrides: const <String, Map<String, Object?>>{
          'extended': <String, Object?>{'version': '2'},
        },
        omitRules: const <String>{'api-hit'},
        ruleOverrides: <String, String>{
          '${_v3Base}extended.json': jsonEncode(
            _v3RulePayload('extended', 3, version: '2'),
          ),
        },
      );
      fetcher.routes
        ..clear()
        ..addAll(rev2);
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-tab-manage')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-refresh-repo-1')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-network-confirm')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-tab-discover')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-select-all-eligible')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-preview-selected')),
      );
      expect(find.text('合格 1'), findsOneWidget);
      expect(find.text('变化 1'), findsOneWidget);
      expect(find.text('失败 4'), findsOneWidget);
      expect(find.text('下架 1'), findsOneWidget);
      expect(find.textContaining('不会随本次确认自动下架'), findsWidgets);
      await tester.tap(
        find.byKey(const ValueKey<String>('repository-cancel-preview')),
      );
      await _settle(tester);
      final afterCancel = await tester.runAsync(
        () => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
      );
      expect(afterCancel!.snapshotId, installedId);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-preview-selected')),
      );
      expect(find.text('合格 1'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey<String>('repository-confirm-preview')),
      );
      await _settle(tester);
      expect(find.text('成功 1'), findsOneWidget);
      expect(find.text('下架 0'), findsOneWidget);
      final afterUpdate = await tester.runAsync(
        () => harness.repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey),
      );
      expect(afterUpdate!.snapshotId, isNot(installedId));
      final aggregate = StreamSourceSnapshotCodec.decode(
        jsonEncode(afterUpdate.rules),
      );
      final items = aggregate.collection
          .repositoryOrNull('repo-1')!
          .collections
          .single
          .items;
      expect(items.map((item) => item.name).toSet(), _v3QualifiedNames);
      final apiHit = items.firstWhere((item) => item.name == 'api-hit');
      expect(apiHit.version, '1');
      final delisted = items.firstWhere((item) => item.name == 'delisted');
      expect(delisted.version, '1');
      final extended = items.firstWhere((item) => item.name == 'extended');
      expect(extended.version, '2');
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );
}
