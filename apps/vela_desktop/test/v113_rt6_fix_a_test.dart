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
  const slug = 'sword-art-online-alicization';
  const phrase = '$slug-war-of-underworld';
  const search = 'https://example.com/search?';
  // 28 Base64 characters, three repeated pairs, 4.59 bits per character.
  const base64 = 'Gv3Sz2R87xZ4aQ0P91bhmU8x/Jk3';

  test('P1-R6-01 search keeps slug with unsafe=0', () {
    final rule = k1.imported(k1.rule()).compiled!;
    int? unsafe;
    final items = adapter.parseSearchResponse(
      rule,
      const StreamRuleTransportResponse(
        statusCode: 200,
        bodyText: '<article><a href="/work?slug=$slug">SAO</a></article>',
      ),
      onStats: (stats) => unsafe = stats.unsafe,
    );
    expect(unsafe, 0);
    expect(items.single.url, Uri.parse('${k1.origin}/work?slug=$slug'));
  });

  test('P1-R6-01 search template preserves ordinary phrases', () {
    final rule = k1.imported({...k1.rule(), 'searchURL': '/search?wd={keyword}'}).compiled!;
    for (final keyword in [phrase, 'Frieren Beyond Journeys End', '葬送的芙莉莲 2023']) {
      final request = adapter.buildSearchRequest(rule, keyword: keyword);
      expect(request.uri.queryParameters['wd'], keyword);
    }
  });

  test('P0-01 all legal Cookie octets survive extraction', () {
    final missed = <int>[];
    for (var unit = 0x21; unit <= 0x7e; unit++) {
      if (const {0x22, 0x2c, 0x3b, 0x5c}.contains(unit)) continue;
      final octet = String.fromCharCode(unit);
      if (!StreamRuleSafety.containsSecretValue('sid=$octet') ||
          !StreamRuleSafety.containsSecretValue('sid={token}$octet')) {
        missed.add(unit);
      }
    }
    expect(missed, isEmpty);
  });

  final collection = importDirectSourceRule(
    StreamSourceCollectionSnapshot.empty(),
    ruleJson: jsonEncode(k1.rule()),
  );
  late SqliteLibraryRepository db;
  setUpAll(() async {
    final root = await Directory.systemTemp.createTemp('vela-rt6-');
    addTearDown(() => root.delete(recursive: true));
    db = await SqliteLibraryRepository.open(
      VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
    );
    addTearDown(db.close);
  });

  final cases = [
    for (final octet in [']', '}', '&', '[', '{', "'", '=', ':', '#'])
      ('P0-01 octet ${octet.codeUnitAt(0)}', 'sid=${octet}V113_SENTINEL; Path=/; HttpOnly', false),
    ('P0-01 ASP', 'ASP.NET_SessionId=V113_SENTINEL', false),
    ('P0-01 custom', 'custom=]; Path=/; HttpOnly', false),
    ('P0-01 suffix', 'sid={token}suffix', false),
    ('P0-01 consecutive templates', 'sid={a}{b}', false),
    ('P0-01 malformed template', 'sid={a:b}', false),
    ('P0-01 quoted JSON', jsonEncode({'text': 'sid=}V113_SENTINEL'}), false),
    ('P0-01 empty', 'sid=; Path=/', true),
    ('P0-01 template', 'sid={token}', true),
    ('P0-01 dollar', r'sid=${token}', true),
    ('P0-01 double', 'sid={{token}}', true),
    ('P0-01 JSON template', jsonEncode(['sid={token}']), true),
    ('P0-01 query', '${search}wd={keyword}&page=1', true),
    ('P1-R6-01 slug', '/work?slug=$slug', true),
    ('P1-R6-01 long', '${search}wd=$phrase', true),
    ('P1-R6-01 category', 'https://example.com/list?category=family_animation_and_comedy', true),
    ('P1-R6-01 title', '${search}title=Sword_Art_Online_Alicization', true),
    ('P1-R6-01 Chinese', '${search}keyword=葬送的芙莉莲', true),
    ('P1-R6-01 literal percent', '${search}q=100%', true),
    ('P1-R6-01 malformed UTF-8', '${search}q=%FF', true),
    ('P1-R6-01 words', '${search}q=Frieren+Beyond+Journeys+End', true),
    ('P1-R6-01 season', '${search}name=Sword-Art-Online-Alicization-2024', true),
    ('P1-R6-01 low entropy', '${search}next=${'Ab1' * 10}', true),
    ('P2-R5-02 slash', '${search}q=$base64', false),
    ('P2-R5-02 escaped slash', '${search}q=${Uri.encodeQueryComponent(base64)}', false),
    ('P2-R5-02 plus', '${search}q=${base64.replaceFirst('/', '+')}', false),
    ('P2-R5-02 encoded plus', '${search}q=${base64.replaceFirst('/', '%2B')}', false),
    ('P2-R5-02 second field', '${search}q=$slug&next=$base64', false),
    ('P2-R5-02 encoded key', '$search%73ign=abc', false),
    ('P2-R5-02 template suffix', '${search}token={token}]', false),
    ('P2-R5-02 short hex', '${search}q=0123456789abcdef', true),
    ('P2-R5-02 padding', '${search}q=Gv3Sz2R87xZ4aQ0P91bhmU8x/Jk=', false),
    ('P2-R5-02 JWT', '${search}q=abcdefghij.klmnopqrst.uvwxyzABCD', false),
    ('P2-R5-02 Bearer', '${search}q=Bearer%20fixture', false),
    ('P2-R5-02 hex', '${search}q=${'0123456789abcdef' * 2}', false),
    for (final key in ['token', 'auth', 'cookie', 'session', 'sid', 'key',
        'secret', 'apikey', 'sign', 'sig', 'password']) ...[
      ('P2-R5-02 $key', '$search$key=abc', false),
      ('P2-R5-02 $key placeholder', '$search$key={token}', true),
    ],
  ];
  for (final (index, (name, extra, safe)) in cases.indexed) {
    final payload = {...k1.rule(), 'extra': extra};
    final doc = StreamRuleDocument(
      id: 'r', version: '1', name: 'r', enabled: true, payload: payload,
    );
    group(name, () {
      test('import', () {
        final entry = k1.imported(payload);
        expect(entry.compiled != null, safe);
        if (!safe) expect(entry.diagnostics.first.code, 'secret_field');
      });

      test('compile', () {
        final result = const StreamRuleCompiler().compile(doc);
        expect(result.compiled != null, safe);
        if (!safe) expect(result.diagnostics.first.code, 'secret_field');
      });

      test('projection', () {
        final item = collection.directItems.single.copyWith(ruleJson: jsonEncode(doc.toJson()));
        final aggregate = StreamSourceSnapshotAggregate.empty().copyWith(
          collection: collection.copyWith(directItems: [item]),
        );
        Map<String, Object?> project() => StreamSourceSnapshotCodec.encodeMap(aggregate);
        if (safe) {
          expect(project()['rules'], hasLength(1));
        } else {
          expect(project, throwsA(isA<StreamSourceCollectionException>().having(
            (e) => e.code, 'code', 'dangerous_rule',
          )));
        }
      });

      test('SQLite', () async {
        final scope = 'workspace:rt6-$index';
        final rules = {'rules': [{'document': doc.toJson()}]};
        Future<void> save() async {
          await db.saveStreamRuleSnapshot(StreamRuleSnapshot(
            snapshotId: 'rt6-$index', scopeKey: scope, ruleVersion: '1',
            digest: 'b' * 64, createdAt: DateTime.utc(2026), rules: rules,
          ));
        }
        if (safe) {
          await save();
          expect((await db.latestStreamRuleSnapshot(scope))!.rules, rules);
        } else {
          await expectLater(save(), throwsA(isA<StreamStorageRejected>().having(
            (e) => e.code, 'code', 'secret_field',
          )));
          expect(await db.latestStreamRuleSnapshot(scope), isNull);
        }
      });
    });
  }
}
