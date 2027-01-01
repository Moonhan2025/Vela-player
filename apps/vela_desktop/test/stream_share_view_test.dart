import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/media/stream_source_collection.dart';
import 'package:vela_desktop/src/media/stream_source_share.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_share_view.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';

const String _catalogOrigin = 'https://catalog.example.test';
const String _referenceAlpha = '$_catalogOrigin/AlphaSource.json';

Map<String, Object?> _k1Rule(
  String name, {
  String version = '1',
  String author = 'Fixture Author',
  String lastUpdate = '2026-01-01',
  String searchName = '//a',
}) => <String, Object?>{
  'name': name,
  'version': version,
  'api': '10',
  'type': 'anime',
  'baseURL': 'https://fixtures.example.test/k1/',
  'muliSources': true,
  'useWebview': false,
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
};

({StreamRuleDocument document, CompiledStreamRule compiled}) _importRule(
  String name, {
  String version = '1',
  String author = 'Fixture Author',
  String lastUpdate = '2026-01-01',
  String searchName = '//a',
}) {
  final entry = const StreamRuleImporter().importPayload(
    _k1Rule(
      name,
      version: version,
      author: author,
      lastUpdate: lastUpdate,
      searchName: searchName,
    ),
  ).entries.single;
  expect(entry.disposition, StreamRuleImportDisposition.added);
  expect(entry.rule, isNotNull);
  expect(entry.compiled, isNotNull);
  return (document: entry.rule!, compiled: entry.compiled!);
}

StreamRuleStoredRule _storedRule(
  String name, {
  bool enabled = true,
  String version = '1',
  String author = 'Fixture Author',
  String lastUpdate = '2026-01-01',
  String searchName = '//a',
}) {
  final imported = _importRule(
    name,
    version: version,
    author: author,
    lastUpdate: lastUpdate,
    searchName: searchName,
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
  required bool enabled,
  String version = '1',
  String author = 'Fixture Author',
  String lastUpdate = '2026-01-01',
}) {
  final imported = _importRule(name, version: version, author: author);
  return StreamSourceItem(
    itemId: itemId,
    upstreamId: itemId,
    name: name,
    version: version,
    useNativePlayer: true,
    antiCrawlerEnabled: false,
    author: author,
    lastUpdate: lastUpdate,
    enabled: enabled,
    safety: StreamSourceItemSafety.active,
    ruleJson: jsonEncode(imported.document.toJson()),
    ruleDigest: '0' * 64,
    permissions: StreamSourcePermissions(
      useNativePlayer: true,
      antiCrawlerEnabled: false,
      useWebview: false,
    ),
  );
}

StreamSourceSnapshotAggregate _installedAggregate({
  List<StreamRuleStoredRule>? extraRules,
}) {
  final beta = _collectionItem(
    'beta',
    'BetaSource',
    enabled: false,
    author: 'Author Beta',
  );
  final gamma = _collectionItem(
    'gamma',
    'GammaSource',
    enabled: true,
    author: 'Author Gamma',
  );
  // Items are stored out of order: orderedItems must drive visible/share order.
  final collection = StreamSourceCollection(
    collectionId: 'col-main',
    upstreamId: 'up-col',
    name: 'Main Collection',
    paused: false,
    itemOrder: const <String>['beta', 'gamma'],
    items: <StreamSourceItem>[gamma, beta],
  );
  final repository = StreamSourceRepository(
    repositoryId: 'repo-main',
    upstreamId: 'up-repo',
    sourceOrigin: 'https://repo.example.test/rules/',
    name: 'Main Repository',
    kind: StreamSourceRepositoryKind.local,
    enabled: true,
    updatesStopped: false,
    detached: false,
    collections: <StreamSourceCollection>[collection],
  );
  final delta = _collectionItem(
    'delta',
    'DeltaSource',
    enabled: true,
    author: 'Author Delta',
  );
  return StreamSourceSnapshotAggregate(
    ruleBinding: StreamRuleBindingSnapshot(
      rules: <StreamRuleStoredRule>[
        _storedRule(
          'AlphaSource',
          enabled: true,
          author: 'Author Alpha',
        ),
        ...?extraRules,
      ],
      autoSelectSource: false,
    ),
    collection: StreamSourceCollectionSnapshot(
      repositories: <StreamSourceRepository>[repository],
      directItems: <StreamSourceItem>[delta],
    ),
  );
}

Map<String, StreamShareSourcePolicy> _policies() => <String, StreamShareSourcePolicy>{
  StreamShareEntryKeys.nativeRule('rule_alpha'): const StreamShareSourcePolicy(),
  StreamShareEntryKeys.collectionItem('repo-main', 'col-main', 'beta'):
      const StreamShareSourcePolicy(
        redistributable: true,
        verified: true,
        licenseName: 'MIT',
        licenseNotice: 'Copyright Author Beta',
      ),
  StreamShareEntryKeys.collectionItem('repo-main', 'col-main', 'gamma'):
      const StreamShareSourcePolicy(),
  StreamShareEntryKeys.directItem('delta'): const StreamShareSourcePolicy(
    reference: 'https://10.0.0.9/DeltaSource.json',
  ),
};

Map<String, StreamShareSourcePolicy> _sendPolicies(StreamSourceSnapshotAggregate installed) {
  final alpha = installed.ruleBinding.rules
      .firstWhere((rule) => rule.document.name == 'AlphaSource')
      .document;
  final policies = _policies()
    ..[StreamShareEntryKeys.nativeRule(alpha.id)] =
        const StreamShareSourcePolicy(
          reference: _referenceAlpha,
          redistributable: true,
          verified: true,
          licenseName: 'MIT',
          licenseNotice: 'Copyright Author Alpha',
        );
  return policies;
}

final class _ShareFakes {
  final List<String> clipboardWrites = <String>[];
  int clipboardReads = 0;
  String? clipboardReadResult;
  int filePicks = 0;
  String? pickedFileText;
  final List<({String name, String content})> exportedFiles =
      <({String name, String content})>[];
  bool exportResult = true;
  final List<StreamShareReceiveRequest> receiveRequests =
      <StreamShareReceiveRequest>[];
  bool receiveResult = true;

  Future<bool> writeClipboard(String text) async {
    clipboardWrites.add(text);
    return true;
  }

  Future<String?> readClipboard() async {
    clipboardReads += 1;
    return clipboardReadResult;
  }

  Future<String?> pickImportFile() async {
    filePicks += 1;
    return pickedFileText;
  }

  Future<bool> exportFile(String name, String content) async {
    exportedFiles.add((name: name, content: content));
    return exportResult;
  }

  Future<bool> confirmReceive(StreamShareReceiveRequest request) async {
    receiveRequests.add(request);
    return receiveResult;
  }
}

Future<void> _pumpView(
  WidgetTester tester, {
  required StreamSourceSnapshotAggregate installed,
  required Map<String, StreamShareSourcePolicy> policies,
  required _ShareFakes fakes,
  Set<String> approvedPublicReferences = const <String>{_referenceAlpha},
  Map<String, String> existingRevisions = const <String, String>{},
  Iterable<StreamRuleDocument> existingRules = const <StreamRuleDocument>[],
  StreamShareTab initialTab = StreamShareTab.send,
}) async {
  await tester.binding.setSurfaceSize(const Size(1200, 1800));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      home: VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(
          AppearancePreferences.defaults,
        ),
        child: Scaffold(
          body: StreamShareView(
            installed: installed,
            policies: policies,
            approvedPublicReferences: approvedPublicReferences,
            existingRevisions: existingRevisions,
            existingRules: existingRules,
            initialTab: initialTab,
            onWriteClipboard: fakes.writeClipboard,
            onReadClipboard: fakes.readClipboard,
            onPickImportFile: fakes.pickImportFile,
            onExportFile: fakes.exportFile,
            onConfirmReceive: fakes.confirmReceive,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tapKey(WidgetTester tester, Key key) async {
  final finder = find.byKey(key);
  expect(finder, findsOneWidget);
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

String _textOf(WidgetTester tester, Key key) =>
    tester.widget<Text>(find.byKey(key)).data ?? '';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('send side dialog', () {
    testWidgets(
      'shows installed order, full/selected scope, optional enabled, license attribution, exclusions, and only acts on explicit copy/export',
      (tester) async {
        final installed = _installedAggregate();
        final policies = _sendPolicies(installed);
        final fakes = _ShareFakes();
        await _pumpView(
          tester,
          installed: installed,
          policies: policies,
          fakes: fakes,
        );

        expect(fakes.clipboardWrites, isEmpty);
        expect(fakes.exportedFiles, isEmpty);
        expect(fakes.clipboardReads, 0);
        expect(fakes.filePicks, 0);
        expect(fakes.receiveRequests, isEmpty);

        final order = <String>[
          for (var i = 0; i < 4; i++)
            _textOf(tester, ValueKey<String>('stream-share-installed-name-$i')),
        ];
        expect(order, <String>[
          'AlphaSource',
          'BetaSource',
          'GammaSource',
          'DeltaSource',
        ]);

        expect(_textOf(tester, const ValueKey<String>('stream-share-export-name-0')),
            'AlphaSource');
        expect(_textOf(tester, const ValueKey<String>('stream-share-export-name-1')),
            'BetaSource');
        expect(find.textContaining(_referenceAlpha), findsOneWidget);
        expect(find.textContaining('MIT'), findsWidgets);
        expect(find.textContaining('Copyright Author Beta'), findsWidgets);
        expect(find.textContaining('Author Beta'), findsWidgets);
        final excludedText = _textOf(
          tester,
          const ValueKey<String>('stream-share-export-excluded'),
        );
        expect(excludedText, contains('排除项'));
        expect(excludedText, contains('GammaSource'));
        expect(excludedText, contains('不允许再分发'));
        expect(excludedText, contains('尚未验证'));
        expect(excludedText, contains('缺少许可署名'));
        expect(excludedText, contains('DeltaSource'));
        expect(excludedText, contains('引用失效'));
        expect(excludedText, contains('私服或内网地址'));

        await _tapKey(
          tester,
          const ValueKey<String>('stream-share-include-enabled'),
        );
        expect(
          _textOf(tester, const ValueKey<String>('stream-share-export-enabled-0')),
          contains('启用'),
        );
        expect(
          _textOf(tester, const ValueKey<String>('stream-share-export-enabled-1')),
          contains('停用'),
        );

        await _tapKey(
          tester,
          const ValueKey<String>('stream-share-copy-vela'),
        );
        expect(fakes.clipboardWrites, hasLength(1));
        final velaLink = fakes.clipboardWrites.single;
        expect(velaLink, startsWith('vela://'));
        final encodedDoc = utf8.decode(
          base64Decode(velaLink.substring('vela://'.length)),
        );
        final doc = jsonDecode(encodedDoc) as Map<String, Object?>;
        final rawItems = doc['items']! as List<Object?>;
        expect(rawItems, hasLength(2));
        expect((rawItems[0] as Map<Object?, Object?>)['reference'], _referenceAlpha);
        expect((rawItems[0] as Map<Object?, Object?>)['enabled'], true);
        expect((rawItems[1] as Map<Object?, Object?>)['enabled'], false);
        expect(fakes.exportedFiles, isEmpty);

        await _tapKey(
          tester,
          const ValueKey<String>('stream-share-copy-kazumi'),
        );
        expect(fakes.clipboardWrites, hasLength(2));
        expect(fakes.clipboardWrites[1], startsWith('kazumi://'));
        final kazumiJson = jsonDecode(
          utf8.decode(
            base64Decode(
              fakes.clipboardWrites[1].substring('kazumi://'.length),
            ),
          ),
        );
        expect(
          (kazumiJson as Map<Object?, Object?>)['name'],
          'BetaSource',
        );

        await _tapKey(
          tester,
          const ValueKey<String>('stream-share-export-file'),
        );
        expect(fakes.exportedFiles, hasLength(1));
        expect(fakes.exportedFiles.single.name, 'vela-stream-share.json');
        expect(fakes.exportedFiles.single.content, encodedDoc);
        expect(
          find.textContaining('已导出'),
          findsOneWidget,
        );

        await _tapKey(
          tester,
          const ValueKey<String>('stream-share-scope-selected'),
        );
        final alphaKey = StreamShareEntryKeys.nativeRule(
          installed.ruleBinding.rules.first.document.id,
        );
        await _tapKey(
          tester,
          ValueKey<String>('stream-share-select-$alphaKey'),
        );
        await _tapKey(
          tester,
          ValueKey<String>('stream-share-select-${StreamShareEntryKeys.directItem('delta')}'),
        );
        expect(
          _textOf(tester, const ValueKey<String>('stream-share-export-name-0')),
          'BetaSource',
        );
        expect(
          find.byKey(const ValueKey<String>('stream-share-export-name-1')),
          findsNothing,
        );
        final selectedExcluded = _textOf(
          tester,
          const ValueKey<String>('stream-share-export-excluded'),
        );
        expect(selectedExcluded, contains('GammaSource'));
        expect(selectedExcluded, contains('缺少许可署名'));
        expect(selectedExcluded.contains('AlphaSource'), isFalse);
        expect(selectedExcluded.contains('DeltaSource'), isFalse);
      },
    );
  });

  group('receive side dialog and authorization gate', () {
    testWidgets(
      'previews pasted text, mandates drift/reauth display, and calls receiver only after explicit reauthorization',
      (tester) async {
        final existing = _installedAggregate(
          extraRules: <StreamRuleStoredRule>[
            _storedRule(
              'IncomingSource',
              version: '2',
              searchName: '//changed',
            ),
          ],
        );
        final incoming = const StreamSourceShareExporter().export(
          candidates: const <StreamSourceShareCandidate>[
            StreamSourceShareCandidate(
              name: 'IncomingSource',
              version: '1',
              useNativePlayer: true,
              antiCrawlerEnabled: false,
              author: 'Incoming Author',
              lastUpdate: '2026-01-01',
              content: null,
              redistributable: true,
              verified: true,
              licenseName: 'MIT',
              licenseNotice: 'Incoming Notice',
            ),
          ],
        );
        expect(incoming.items, isEmpty);
        final incomingRule = _importRule(
          'IncomingSource',
          version: '1',
          author: 'Incoming Author',
        ).document.payload;
        final exported = const StreamSourceShareExporter().export(
          candidates: <StreamSourceShareCandidate>[
            StreamSourceShareCandidate(
              name: 'IncomingSource',
              version: '1',
              useNativePlayer: true,
              antiCrawlerEnabled: false,
              author: 'Incoming Author',
              lastUpdate: '2026-01-01',
              content: incomingRule,
              redistributable: true,
              verified: true,
              licenseName: 'MIT',
              licenseNotice: 'Incoming Notice',
            ),
          ],
        );
        expect(exported.fileText, isNotNull);

        final fakes = _ShareFakes();
        await _pumpView(
          tester,
          installed: existing,
          policies: _sendPolicies(existing),
          fakes: fakes,
          initialTab: StreamShareTab.receive,
        );
        expect(fakes.receiveRequests, isEmpty);

        await tester.enterText(
          find.byKey(const ValueKey<String>('stream-share-receive-input')),
          exported.fileText!,
        );
        await _tapKey(
          tester,
          const ValueKey<String>('stream-share-preview-text'),
        );
        expect(
          find.byKey(const ValueKey<String>('stream-share-receive-preview')),
          findsOneWidget,
        );
        expect(find.textContaining('仅预览'), findsWidgets);
        expect(find.textContaining('不会自动联网或启用'), findsWidgets);
        expect(
          _textOf(tester, const ValueKey<String>('stream-share-receive-name-0')),
          'IncomingSource',
        );
        final warnings = _textOf(
          tester,
          const ValueKey<String>('stream-share-receive-warnings-0'),
        );
        expect(warnings, contains('修订漂移'));
        expect(warnings, contains('需要重新授权'));

        final confirmFinder = find.byKey(
          const ValueKey<String>('stream-share-confirm-receive'),
        );
        expect(tester.widget<FilledButton>(confirmFinder).onPressed, isNull);
        await tester.ensureVisible(confirmFinder);
        await tester.tap(confirmFinder, warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(fakes.receiveRequests, isEmpty);

        await _tapKey(
          tester,
          const ValueKey<String>('stream-share-reauthorize-checkbox'),
        );
        expect(tester.widget<FilledButton>(confirmFinder).onPressed, isNotNull);
        await _tapKey(
          tester,
          const ValueKey<String>('stream-share-confirm-receive'),
        );
        expect(fakes.receiveRequests, hasLength(1));
        final request = fakes.receiveRequests.single;
        expect(request.explicitlyReauthorized, isTrue);
        expect(request.reauthorizedNames, <String>{'IncomingSource'});
        expect(request.preview.previewOnly, isTrue);
        expect(request.preview.automaticExecutionAllowed, isFalse);
        expect(request.preview.networkAccessAllowed, isFalse);
        expect(find.textContaining('接收回调'), findsWidgets);
      },
    );

    testWidgets(
      'shows reference invalid, license attribution, warnings, and preview-only labels for vela link input',
      (tester) async {
        final installed = _installedAggregate();
        final doc = <String, Object?>{
          'schema': 'vela.stream_source_share.v1',
          'items': <Object?>[
            <String, Object?>{
              'name': 'RefSource',
              'version': '1',
              'useNativePlayer': true,
              'antiCrawlerEnabled': false,
              'author': 'Author Ref',
              'lastUpdate': '2026-01-01',
              'reference': 'https://10.0.0.9/RefSource.json',
              'revision': '0' * 64,
            },
            <String, Object?>{
              'name': 'LicensedSource',
              'version': '1',
              'useNativePlayer': true,
              'antiCrawlerEnabled': false,
              'author': 'Author Lic',
              'lastUpdate': '2026-01-01',
              'license': <String, Object?>{
                'name': 'MIT',
                'notice': 'Fixture License Notice',
              },
              'content': _k1Rule('LicensedSource', author: 'Author Lic'),
            },
          ],
        };
        final velaLink =
            'vela://${base64Encode(utf8.encode(jsonEncode(doc)))}';
        final fakes = _ShareFakes()..clipboardReadResult = velaLink;
        await _pumpView(
          tester,
          installed: installed,
          policies: _sendPolicies(installed),
          fakes: fakes,
          initialTab: StreamShareTab.receive,
        );

        await _tapKey(
          tester,
          const ValueKey<String>('stream-share-paste-clipboard'),
        );
        expect(fakes.clipboardReads, 1);
        expect(fakes.clipboardWrites, isEmpty);
        expect(fakes.filePicks, 0);
        expect(fakes.receiveRequests, isEmpty);
        expect(find.textContaining('vela:// 链接'), findsWidgets);
        expect(find.textContaining('仅预览'), findsWidgets);
        expect(find.textContaining('引用失效'), findsWidgets);
        expect(find.textContaining('修订漂移'), findsWidgets);
        expect(find.textContaining('需要重新授权'), findsWidgets);
        expect(find.textContaining('MIT'), findsWidgets);
        expect(find.textContaining('Fixture License Notice'), findsWidgets);
        expect(
          _textOf(tester, const ValueKey<String>('stream-share-receive-name-0')),
          'RefSource',
        );
        expect(
          _textOf(tester, const ValueKey<String>('stream-share-receive-name-1')),
          'LicensedSource',
        );
        final confirm = tester.widget<FilledButton>(
          find.byKey(const ValueKey<String>('stream-share-confirm-receive')),
        );
        expect(confirm.onPressed, isNull);
      },
    );

    testWidgets(
      'kazumi link and picked file only preview; self-reported authorization is rejected and never auto-applied',
      (tester) async {
        final installed = _installedAggregate();
        final rule = _k1Rule('KazumiSource', author: 'Author Kazumi');
        final kazumiLink =
            'kazumi://${base64Encode(utf8.encode(jsonEncode(rule)))}';
        final fakes = _ShareFakes()..pickedFileText = kazumiLink;
        await _pumpView(
          tester,
          installed: installed,
          policies: _sendPolicies(installed),
          fakes: fakes,
          initialTab: StreamShareTab.receive,
        );

        await _tapKey(
          tester,
          const ValueKey<String>('stream-share-pick-file'),
        );
        expect(fakes.filePicks, 1);
        expect(fakes.clipboardWrites, isEmpty);
        expect(fakes.clipboardReads, 0);
        expect(fakes.receiveRequests, isEmpty);
        expect(find.textContaining('kazumi:// 链接'), findsWidgets);
        expect(find.textContaining('缺少许可署名'), findsWidgets);
        expect(find.textContaining('需要重新授权'), findsWidgets);
        expect(
          tester
              .widget<FilledButton>(
                find.byKey(
                  const ValueKey<String>('stream-share-confirm-receive'),
                ),
              )
              .onPressed,
          isNull,
        );

        final claimed = <String, Object?>{
          ..._k1Rule('SelfClaimed', author: 'Author Claimed'),
          'authorized': true,
          'verified': true,
          'redistributable': true,
        };
        final claimedLink =
            'kazumi://${base64Encode(utf8.encode(jsonEncode(claimed)))}';
        fakes.clipboardReadResult = claimedLink;
        await _tapKey(
          tester,
          const ValueKey<String>('stream-share-paste-clipboard'),
        );
        expect(fakes.clipboardReads, 1);
        expect(fakes.receiveRequests, isEmpty);
        final excluded = _textOf(
          tester,
          const ValueKey<String>('stream-share-receive-excluded'),
        );
        expect(excluded, contains('排除项'));
        expect(excluded, contains('含未知字段'));
        expect(
          find.byKey(const ValueKey<String>('stream-share-receive-item-0')),
          findsNothing,
        );
        expect(
          tester
              .widget<FilledButton>(
                find.byKey(
                  const ValueKey<String>('stream-share-confirm-receive'),
                ),
              )
              .onPressed,
          isNull,
        );
      },
    );
  });

  group('attachment signature and dialog helper', () {
    testWidgets('opens the real share dialog shell without automatic actions',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final installed = _installedAggregate();
      final fakes = _ShareFakes();
      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(
              AppearancePreferences.defaults,
            ),
            child: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  key: const ValueKey<String>('open-share-dialog'),
                  onPressed: () {
                    showStreamShareDialog(
                      context,
                      installed: installed,
                      policies: _sendPolicies(installed),
                      approvedPublicReferences: const <String>{_referenceAlpha},
                      onWriteClipboard: fakes.writeClipboard,
                      onReadClipboard: fakes.readClipboard,
                      onPickImportFile: fakes.pickImportFile,
                      onExportFile: fakes.exportFile,
                      onConfirmReceive: fakes.confirmReceive,
                    );
                  },
                  child: const Text('分享来源'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey<String>('open-share-dialog')));
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsOneWidget);
      expect(find.byType(StreamShareView), findsOneWidget);
      expect(fakes.clipboardWrites, isEmpty);
      expect(fakes.exportedFiles, isEmpty);
      expect(fakes.receiveRequests, isEmpty);
      final entries = streamShareInstalledEntriesFromSnapshot(
        installed,
        policies: _sendPolicies(installed),
      );
      expect(entries, hasLength(4));
      expect(entries.map((entry) => entry.name).toList(), <String>[
        'AlphaSource',
        'BetaSource',
        'GammaSource',
        'DeltaSource',
      ]);
    });
  });
}
