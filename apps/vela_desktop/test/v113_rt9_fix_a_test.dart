import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_source_collection.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';

import 'stream_k1_v112_test.dart' as k1;

void main() {
  const adapter = StreamRuleAdapter();
  final html = k1.imported(k1.rule()).compiled!;
  final api = k1.imported({
    ...k1.rule(),
    'searchMode': 'api',
    'searchApiConfig': {
      'request': {
        'url': '/search',
        'query': {'q': '{keyword}'},
      },
      'listPath': r'$.list',
      'namePath': r'$.name',
      'sourcePath': 'id',
    },
  }).compiled!;
  final collection = importDirectSourceRule(
    StreamSourceCollectionSnapshot.empty(),
    ruleJson: jsonEncode(k1.rule()),
  );
  late SqliteLibraryRepository db;
  setUpAll(() async {
    final root = await Directory.systemTemp.createTemp('vela-rt9-');
    addTearDown(() => root.delete(recursive: true));
    db = await SqliteLibraryRepository.open(
      VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
    );
    addTearDown(db.close);
  });

  const titles = [
    'DemonSlayer KimetsuNoYaiba 2019',
    'BokuNoHeroAcademia Season 2 2017',
    'TheGardenOfWords Movie 2013',
    'AliceInWonderland 2nd Movie BluRay 2016',
    'TheMelancholyOfHaruhi Season2 2009',
    'TheJourneyToAnotherWorld BluRay DVD 2017',
  ];
  for (final (index, title) in titles.indexed) {
    for (final form in [true, false]) {
      final query = form ? Uri.encodeQueryComponent(title) : Uri.encodeComponent(title);
      final link = '/search?q=$query';
      test('RT9 search $link', () {
        final request = adapter.buildSearchRequest(form ? api : html, keyword: title);
        expect(request.uri.query, 'q=$query');
        int? unsafe;
        final items = adapter.parseSearchResponse(
          html,
          StreamRuleTransportResponse(
            statusCode: 200,
            bodyText: '<article><a href="$link">Title</a></article>',
          ),
          onStats: (stats) => unsafe = stats.unsafe,
        );
        expect(unsafe, 0);
        expect(items.single.url, Uri.parse('${k1.origin}$link'));
      });

      test('RT9 four layers $link', () async {
        final payload = {...k1.rule(), 'extra': link};
        final doc = StreamRuleDocument(
          id: 'r', version: '1', name: 'r', enabled: true, payload: payload,
        );
        expect(k1.imported(payload).compiled, isNotNull);
        expect(const StreamRuleCompiler().compile(doc).compiled, isNotNull);
        final item = collection.directItems.single.copyWith(
          ruleJson: jsonEncode(doc.toJson()),
        );
        final aggregate = StreamSourceSnapshotAggregate.empty().copyWith(
          collection: collection.copyWith(directItems: [item]),
        );
        expect(StreamSourceSnapshotCodec.encodeMap(aggregate)['rules'], hasLength(1));
        final id = 'rt9-$index-$form';
        final scope = 'workspace:$id';
        final rules = {'rules': [{'document': doc.toJson()}]};
        await db.saveStreamRuleSnapshot(StreamRuleSnapshot(
          snapshotId: id, scopeKey: scope, ruleVersion: '1',
          digest: 'b' * 64, createdAt: DateTime.utc(2026), rules: rules,
        ));
        expect((await db.latestStreamRuleSnapshot(scope))!.rules, rules);
      });
    }
  }
}
