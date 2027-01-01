import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_source_collection.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';

import '../../stream_k1_v112_test.dart' as k1;

void main() {
  group('search encoding round 7', () {
    const slugs = [
      'sword-art-online-alicization',
      'Mobile-Suit-Gundam-The-Witch-from-Mercury-Season-2',
      'Mobile-Suit-Gundam-The-Witch-from-Mercury-Season2',
      'The-Melancholy-of-Haruhi-Suzumiya-2nd-Season',
      'The_Melancholy_of_Haruhi_Suzumiya_2nd_Season',
      'Dragon-Ball-Z-Resurrection-F-2015',
      'Re-Zero-Starting-Life-in-Another-World-Season2-Part2',
      'Fate-stay-night-Heaven-s-Feel-III',
      'ABC_Series-3rd_Part1_2026',
    ];
    final titles = {
      for (final slug in slugs) slug.replaceAll(RegExp('[-_]'), ' '),
      'Mobile Suit Gundam Season2',
      'The Melancholy of Haruhi 2nd Season',
      'Dragon Ball Z 2015',
      'Mobile Suit Gundam The Witch from Mercury S02E07',
      'MyAnime Mobile Suit Gundam The Witch from Mercury Season2',
    };
    final links = [
      for (final slug in slugs) '/work?slug=$slug',
      for (final title in titles) ...[
        '/search?wd=${Uri.encodeQueryComponent(title)}',
        '/search?q=${Uri.encodeComponent(title)}',
      ],
    ];
    const adapter = StreamRuleAdapter();
    final html = k1.imported(k1.rule()).compiled!;
    final api = k1.imported({
      ...k1.rule(),
      'searchMode': 'api',
      'searchApiConfig': {
        'request': {
          'url': '/search',
          'query': {'wd': '{keyword}'},
        },
        'listPath': r'$.list',
        'namePath': r'$.name',
        'sourcePath': 'id',
      },
    }).compiled!;

    for (final link in links) {
      test('P1-R6-01 search result $link', () {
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
    }
    for (final keyword in [...slugs, ...titles]) {
      test('P1-R6-01 request $keyword', () {
        final url = adapter.buildSearchRequest(html, keyword: keyword).uri;
        final form = adapter.buildSearchRequest(api, keyword: keyword).uri;
        expect(url.query, 'q=${Uri.encodeComponent(keyword)}');
        expect(form.query, 'wd=${Uri.encodeQueryComponent(keyword)}');
      });
    }

    final collection = importDirectSourceRule(
      StreamSourceCollectionSnapshot.empty(),
      ruleJson: jsonEncode(k1.rule()),
    );
    late SqliteLibraryRepository db;
    setUpAll(() async {
      final root = await Directory.systemTemp.createTemp('vela-rt7-');
      addTearDown(() => root.delete(recursive: true));
      db = await SqliteLibraryRepository.open(
        VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
      );
      addTearDown(db.close);
    });

    const random = 'Gv3Sz2R87xZ4aQ0P91bhmU8x';
    const fragment = 'Gv3Sz2R87xZ4aQ0P';
    const jwt = 'abcdefghij.klmnopqrst.uvwxyzABCD';
    const hex = '0123456789abcdef0123456789abcdef';
    final cookieOctets = [
      for (var unit = 0x21; unit <= 0x7e; unit++)
        if (!const {0x22, 0x2c, 0x3b, 0x5c}.contains(unit))
          String.fromCharCode(unit),
    ];
    final rejected = [
      for (final value in [
        random, jwt, hex, 'Bearer+fixture', 'Bearer%20fixture',
        for (final sep in ['/', '%2F', '%2f', '+', '%2B', '%2b']) ...[
          '$random${sep}Jk3',
          'Gv3Sz2R87xZ4${sep}aQ0P91bhmU8',
        ],
        'Gv3Sz2R87xZ4aQ0P91bhmU8=',
        'Gv3Sz2R87xZ4aQ0P91bhmU8%3D',
        'sk_live_$fragment', 'id-$fragment', '$fragment-Season2',
        'series_${random}_Part1', 'Title+$random', 'Title%20$random',
        'Title+$fragment', 'Title%20$hex', 'Title+$jwt',
      ]) '/search?q=$value',
      '/search?wd=Mobile+Suit+Gundam+Season2&next=$random',
      '/search?q=${slugs.last}&token=${slugs.first}',
      '/search?sid=Dragon+Ball+Z+2015',
      for (final ch in cookieOctets) ...[
        'sid=$ch',
        'sid={token}$ch',
        'sid=${ch}V113_SENTINEL; Path=/; HttpOnly',
      ],
    ];

    for (final (index, extra) in [...links, ...rejected].indexed) {
      final safe = index < links.length;
      test('RT7 import, compile, projection, SQLite $index safe=$safe $extra', () async {
        final payload = {...k1.rule(), 'extra': extra};
        final doc = StreamRuleDocument(
          id: 'r', version: '1', name: 'r', enabled: true, payload: payload,
        );
        final entry = k1.imported(payload);
        final result = const StreamRuleCompiler().compile(doc);
        expect(entry.compiled != null, safe);
        expect(result.compiled != null, safe);
        final item = collection.directItems.single.copyWith(ruleJson: jsonEncode(doc.toJson()));
        final aggregate = StreamSourceSnapshotAggregate.empty().copyWith(
          collection: collection.copyWith(directItems: [item]),
        );
        Map<String, Object?> project() => StreamSourceSnapshotCodec.encodeMap(aggregate);
        final scope = 'workspace:rt7-$index';
        final rules = {'rules': [{'document': doc.toJson()}]};
        Future<void> save() async {
          await db.saveStreamRuleSnapshot(StreamRuleSnapshot(
            snapshotId: 'rt7-$index', scopeKey: scope, ruleVersion: '1',
            digest: 'b' * 64, createdAt: DateTime.utc(2026), rules: rules,
          ));
        }
        if (safe) {
          expect(project()['rules'], hasLength(1));
          await save();
          expect((await db.latestStreamRuleSnapshot(scope))!.rules, rules);
        } else {
          expect(entry.diagnostics.first.code, 'secret_field');
          expect(result.diagnostics.first.code, 'secret_field');
          expect(project, throwsA(isA<StreamSourceCollectionException>().having(
            (e) => e.code, 'code', 'dangerous_rule',
          )));
          await expectLater(save(),
              throwsA(isA<StreamStorageRejected>().having(
                (e) => e.code, 'code', 'secret_field',
              )));
          expect(await db.latestStreamRuleSnapshot(scope), isNull);
        }
      });
    }
  });

  group('search encoding round 8', () {
    const titles = [
      'DragonBallZ Resurrection F 2015',
      'AttackOnTitan FinalSeason Part3',
      'ReZero Season2 Part2',
      'SwordArtOnline Alicization 2nd Season',
      'DragonBallZ 剧场版 复活的F 2015',
      'MyHeroAcademiaSeason Quick Fox 2015',
    ];
    final links = [
      for (final title in titles) ...[
        '/search?q=${Uri.encodeQueryComponent(title)}',
        '/search?q=${Uri.encodeComponent(title)}',
      ],
    ];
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
    for (final title in titles) {
      test('RT8 request encoding $title', () {
        final form = adapter.buildSearchRequest(api, keyword: title).uri;
        final url = adapter.buildSearchRequest(html, keyword: title).uri;
        expect(form.query, 'q=${Uri.encodeQueryComponent(title)}');
        expect(url.query, 'q=${Uri.encodeComponent(title)}');
      });
    }
    for (final link in links) {
      test('RT8 search result $link', () {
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
    }

    const random = 'aB3dE5fG7hI9jK1lM3nO5pQ7';
    const fragment = 'aB3dE5fG7hI9jK1l';
    const jwt = 'abcdefghij.klmnopqrst.uvwxyzABCD';
    const hex = '0123456789abcdef0123456789abcdef';
    final rejected = [
      '/search?q=aBcDeFgHiJkL+mNoPqRsTuVwX',
      for (final sep in ['+', '%2B', '%2b', '/', '%2F', '%2f']) ...[
        '/search?q=$random${sep}rS9',
        '/search?q=Gv3Sz2R87xZ4${sep}aQ0P91bhmU8',
      ],
      for (final pad in ['=', '%3D']) '/search?q=${random}rS9$pad',
      for (final space in ['+', '%20']) ...[
        for (final token in ['${random}rS', fragment, jwt, hex])
          '/search?q=DragonBallZ$space$token',
        '/search?q=Bearer${space}V113_SENTINEL',
      ],
      '/search?q=DragonBallZ&token=V113_SENTINEL',
      '/search?q=DragonBallZ+Resurrection+F+2015&sid=V113_SENTINEL',
      'sid={token}V113_SENTINEL; Path=/; HttpOnly',
    ];

    final collection = importDirectSourceRule(
      StreamSourceCollectionSnapshot.empty(),
      ruleJson: jsonEncode(k1.rule()),
    );
    late SqliteLibraryRepository db;
    setUpAll(() async {
      final root = await Directory.systemTemp.createTemp('vela-rt8-');
      addTearDown(() => root.delete(recursive: true));
      db = await SqliteLibraryRepository.open(
        VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
      );
      addTearDown(db.close);
    });

    for (final (index, extra) in [...links, ...rejected].indexed) {
      final safe = index < links.length;
      test('RT8 four layers safe=$safe $extra', () async {
        final payload = {...k1.rule(), 'extra': extra};
        final doc = StreamRuleDocument(
          id: 'r', version: '1', name: 'r', enabled: true, payload: payload,
        );
        final entry = k1.imported(payload);
        final result = const StreamRuleCompiler().compile(doc);
        expect(entry.compiled != null, safe);
        expect(result.compiled != null, safe);
        final item = collection.directItems.single.copyWith(
          ruleJson: jsonEncode(doc.toJson()),
        );
        final aggregate = StreamSourceSnapshotAggregate.empty().copyWith(
          collection: collection.copyWith(directItems: [item]),
        );
        Map<String, Object?> project() => StreamSourceSnapshotCodec.encodeMap(aggregate);
        final scope = 'workspace:rt8-$index';
        final rules = {'rules': [{'document': doc.toJson()}]};
        Future<void> save() async {
          await db.saveStreamRuleSnapshot(StreamRuleSnapshot(
            snapshotId: 'rt8-$index', scopeKey: scope, ruleVersion: '1',
            digest: 'b' * 64, createdAt: DateTime.utc(2026), rules: rules,
          ));
        }
        if (safe) {
          expect(project()['rules'], hasLength(1));
          await save();
          expect((await db.latestStreamRuleSnapshot(scope))!.rules, rules);
        } else {
          expect(entry.diagnostics.first.code, 'secret_field');
          expect(result.diagnostics.first.code, 'secret_field');
          expect(project, throwsA(isA<StreamSourceCollectionException>().having(
            (e) => e.code, 'code', 'dangerous_rule',
          )));
          await expectLater(save(), throwsA(isA<StreamStorageRejected>().having(
            (e) => e.code, 'code', 'secret_field',
          )));
          expect(await db.latestStreamRuleSnapshot(scope), isNull);
        }
      });
    }
  });

  group('search encoding round 9', () {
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
  });
}
