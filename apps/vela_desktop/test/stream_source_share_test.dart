import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/media/stream_source_share.dart';

const String _catalogOrigin = 'https://catalog.example.test';
const String _ruleOrigin = 'https://fixtures.example.test';
const String _canary = 'canary-7f3a9c-secret-value';
const String _jwtCanary =
    'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJjYW5hcnkifQ.c2VjcmV0LXNpZ25hdHVyZQ';

List<Map<String, Object?>> _frozenIndex() {
  return <Map<String, Object?>>[
    for (var i = 1; i <= 13; i++)
      <String, Object?>{
        'name': 'fixture-${i.toString().padLeft(2, '0')}',
        'version': '1',
        'useNativePlayer': i.isOdd,
        'antiCrawlerEnabled': i % 3 == 0,
        'author': 'fixture-author-${i.toString().padLeft(2, '0')}',
        'lastUpdate': '2026-01-${i.toString().padLeft(2, '0')}',
      },
  ];
}

Map<String, Object?> _k1Rule(String name, {String version = '1'}) =>
    <String, Object?>{
      'name': name,
      'version': version,
      'api': '10',
      'type': 'anime',
      'baseURL': '$_ruleOrigin/k1/',
      'muliSources': true,
      'useWebview': false,
      'useNativePlayer': true,
      'searchURL': '$_ruleOrigin/k1/find?q=@keyword',
      'searchList': '//article',
      'searchName': '//a',
      'searchResult': '//a',
      'chapterRoads': '//section',
      'chapterResult': '//a',
      'searchMode': 'xpath',
      'chapterMode': 'xpath',
    };

StreamSourceShareCandidate _candidate(
  Map<String, Object?> indexEntry, {
  String? reference,
  Object? content,
  bool redistributable = false,
  bool verified = false,
  String? licenseName,
  String? licenseNotice,
  bool? enabled,
}) => StreamSourceShareCandidate(
  name: indexEntry['name']! as String,
  version: indexEntry['version']! as String,
  useNativePlayer: indexEntry['useNativePlayer']! as bool,
  antiCrawlerEnabled: indexEntry['antiCrawlerEnabled']! as bool,
  author: indexEntry['author']! as String,
  lastUpdate: indexEntry['lastUpdate']! as String,
  enabled: enabled ?? false,
  reference: reference,
  content: content,
  redistributable: redistributable,
  verified: verified,
  licenseName: licenseName,
  licenseNotice: licenseNotice,
);

String _encodedLink(String scheme, Object? jsonValue) =>
    '$scheme${base64Encode(utf8.encode(jsonEncode(jsonValue)))}';

String _referenceFor(String name) => '$_catalogOrigin/$name.json';

final class _CountingCancellation implements StreamSourceShareCancellation {
  _CountingCancellation(this._cancelAtCheck);

  final int _cancelAtCheck;
  int checks = 0;

  @override
  bool get isCancelled {
    checks += 1;
    return checks >= _cancelAtCheck;
  }
}

Map<String, Object?> _shareItemJsonByName(
  String fileText,
  String name,
) {
  final root = jsonDecode(fileText) as Map<String, Object?>;
  final items = root['items']! as List<Object?>;
  return items
      .cast<Map<String, Object?>>()
      .firstWhere((item) => item['name'] == name);
}

void main() {
  const exporter = StreamSourceShareExporter();
  const receiver = StreamSourceShareReceiver();

  group('A whole-set reference-first sharing', () {
    test('shares 13 frozen index entries in relative order with optional enabled',
        () {
      final index = _frozenIndex();
      expect(index, hasLength(13));
      for (final entry in index) {
        expect(
          entry.keys.toSet(),
          <String>{
            'name',
            'version',
            'useNativePlayer',
            'antiCrawlerEnabled',
            'author',
            'lastUpdate',
          },
        );
      }
      final approvedReferences = <String>{
        for (var i = 0; i < 7; i++) _referenceFor(index[i]['name']! as String),
      };
      final candidates = <StreamSourceShareCandidate>[
        for (var i = 0; i < index.length; i++)
          _candidate(
            index[i],
            reference: i < 7
                ? _referenceFor(index[i]['name']! as String)
                : null,
            content: _k1Rule(index[i]['name']! as String),
            redistributable: true,
            verified: true,
            licenseName: 'MIT',
            licenseNotice: 'Copyright fixture-author',
            enabled: i.isEven,
          ),
      ];

      final exported = exporter.export(
        candidates: candidates,
        includeEnabledState: true,
        approvedPublicReferences: approvedReferences,
      );

      expect(exported.status, StreamSourceShareStatus.ok);
      expect(exported.excluded, isEmpty);
      expect(exported.items, hasLength(13));
      expect(
        exported.items.map((item) => item.name).toList(),
        index.map((entry) => entry['name']).toList(),
      );
      for (var i = 0; i < 7; i++) {
        final item = exported.items[i];
        expect(item.kind, StreamSourceShareItemKind.reference);
        expect(item.reference, _referenceFor(index[i]['name']! as String));
        expect(item.content, isNull);
        expect(item.enabled, i.isEven);
        expect(item.revision, matches(RegExp(r'^[0-9a-f]{64}$')));
      }
      for (var i = 7; i < 13; i++) {
        final item = exported.items[i];
        expect(item.kind, StreamSourceShareItemKind.content);
        expect(item.reference, isNull);
        expect(item.content, isNotNull);
        expect(item.content!['name'], index[i]['name']);
        expect(item.content!['author'], index[i]['author']);
        expect(item.content!['lastUpdate'], index[i]['lastUpdate']);
        expect(item.licenseName, 'MIT');
        expect(item.licenseNotice, 'Copyright fixture-author');
        expect(item.enabled, i.isEven);
      }
      expect(exported.fileText, isNotNull);
      expect(exported.payloadText, exported.fileText);
      expect(exported.velaLink, startsWith('vela://'));
      expect(exported.kazumiLink, startsWith('kazumi://'));
      final decodedDoc =
          jsonDecode(exported.fileText!) as Map<String, Object?>;
      expect(decodedDoc['schema'], 'vela.stream_source_share.v1');
      final decodedVela = utf8.decode(
        base64Decode(exported.velaLink!.substring('vela://'.length)),
      );
      expect(decodedVela, exported.fileText);

      final withoutEnabled = exporter.export(
        candidates: candidates,
        includeEnabledState: false,
        approvedPublicReferences: approvedReferences,
      );
      expect(withoutEnabled.ok, isTrue);
      final rawItems = (jsonDecode(withoutEnabled.fileText!)
              as Map<String, Object?>)['items']! as List<Object?>;
      for (final raw in rawItems.cast<Map<String, Object?>>()) {
        expect(raw.containsKey('enabled'), isFalse);
      }
    });

    test('prefers approved public reference and never embeds content with it',
        () {
      final index = _frozenIndex();
      final candidate = _candidate(
        index.first,
        reference: _referenceFor(index.first['name']! as String),
        content: <String, Object?>{
          ..._k1Rule(index.first['name']! as String),
          'headers': <String, Object?>{'Authorization': 'Bearer $_canary'},
        },
        redistributable: true,
        verified: true,
        licenseName: 'MIT',
      );
      final exported = exporter.export(
        candidates: <StreamSourceShareCandidate>[candidate],
        approvedPublicReferences: <String>{_referenceFor('fixture-01')},
        includeEnabledState: true,
      );
      expect(exported.status, StreamSourceShareStatus.ok);
      expect(exported.items.single.kind, StreamSourceShareItemKind.reference);
      expect(exported.items.single.content, isNull);
      expect(exported.fileText!.contains(_canary), isFalse);
    });
  });

  group('B selected sharing and eligibility', () {
    test('preserves original relative order for unordered selection', () {
      final index = _frozenIndex();
      final candidates = <StreamSourceShareCandidate>[
        for (var i = 0; i < index.length; i++)
          _candidate(
            index[i],
            content: _k1Rule(index[i]['name']! as String),
            redistributable: true,
            verified: true,
            licenseName: 'MIT',
            licenseNotice: 'fixture license',
            enabled: i.isOdd,
          ),
      ];
      final exported = exporter.export(
        candidates: candidates,
        selectedIndexes: <int>{11, 2, 7},
        includeEnabledState: true,
      );
      expect(exported.status, StreamSourceShareStatus.ok);
      expect(
        exported.items.map((item) => item.name).toList(),
        <String>['fixture-03', 'fixture-08', 'fixture-12'],
      );
      expect(
        exported.items.map((item) => item.enabled).toList(),
        <bool>[false, true, true],
      );
      final single = exporter.export(
        candidates: candidates,
        selectedIndexes: <int>{4},
        includeEnabledState: false,
      );
      expect(single.items.single.name, 'fixture-05');
      expect(single.items.single.enabled, isNull);
      expect(
        _shareItemJsonByName(single.fileText!, 'fixture-05').containsKey('enabled'),
        isFalse,
      );
    });

    test('embeds content only when redistributable, verified, and attributed',
        () {
      final index = _frozenIndex();
      final rule = _k1Rule(index[0]['name']! as String);
      final exported = exporter.export(
        candidates: <StreamSourceShareCandidate>[
          _candidate(index[0], content: rule),
          _candidate(
            index[1],
            content: _k1Rule(index[1]['name']! as String),
            verified: true,
            licenseName: 'MIT',
          ),
          _candidate(
            index[2],
            content: _k1Rule(index[2]['name']! as String),
            redistributable: true,
            licenseName: 'MIT',
          ),
          _candidate(
            index[3],
            content: _k1Rule(index[3]['name']! as String),
            redistributable: true,
            verified: true,
          ),
          _candidate(
            index[4],
            reference: _referenceFor(index[4]['name']! as String),
            content: _k1Rule(index[4]['name']! as String),
          ),
        ],
        approvedPublicReferences: <String>{_referenceFor('fixture-05')},
      );
      expect(exported.status, StreamSourceShareStatus.partial);
      expect(exported.items, hasLength(1));
      expect(exported.items.single.name, 'fixture-05');
      expect(exported.items.single.kind, StreamSourceShareItemKind.reference);
      expect(exported.excluded, hasLength(4));
      expect(
        exported.excluded[0].reasons,
        containsAll(<StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.notRedistributable,
          StreamSourceShareIssueCode.notVerified,
          StreamSourceShareIssueCode.missingLicenseAttribution,
        ]),
      );
      expect(
        exported.excluded[1].reasons,
        contains(StreamSourceShareIssueCode.notRedistributable),
      );
      expect(
        exported.excluded[2].reasons,
        contains(StreamSourceShareIssueCode.notVerified),
      );
      expect(
        exported.excluded[3].reasons,
        contains(StreamSourceShareIssueCode.missingLicenseAttribution),
      );
    });

    test('falls back to eligible content when reference is safe but unapproved',
        () {
      final index = _frozenIndex();
      final reference = _referenceFor(index[0]['name']! as String);
      final exported = exporter.export(
        candidates: <StreamSourceShareCandidate>[
          _candidate(
            index[0],
            reference: reference,
            content: _k1Rule(index[0]['name']! as String),
            redistributable: true,
            verified: true,
            licenseName: 'MIT',
          ),
          _candidate(
            index[1],
            reference: _referenceFor(index[1]['name']! as String),
            content: _k1Rule(index[1]['name']! as String),
          ),
        ],
        approvedPublicReferences: const <String>{},
      );
      expect(exported.status, StreamSourceShareStatus.partial);
      expect(exported.items.single.kind, StreamSourceShareItemKind.content);
      expect(exported.items.single.reference, isNull);
      expect(
        exported.excluded.single.reasons,
        contains(StreamSourceShareIssueCode.referenceNotApproved),
      );
    });
  });

  group('strict field whitelist and canary redaction', () {
    test('excludes private, credential, header, proxy, path, history, preference, unknown with parallel reasons',
        () {
      final index = _frozenIndex();
      final compromised = <String, Object?>{
        ..._k1Rule(index[0]['name']! as String),
        'baseURL': 'https://127.0.0.1/$_canary/k1/',
        'searchURL':
            'https://user:$_canary@fixtures.example.test/find?token=$_canary&q=@keyword',
        'headers': <String, Object?>{
          'Authorization': 'Bearer $_canary',
        },
        'userAgent': 'Bearer $_canary',
        'proxy': 'http://127.0.0.1:8080/$_canary',
        'localPath': 'C:\\Users\\$_canary\\rule.json',
        'history': <Object?>[_canary],
        'preferences': <String, Object?>{'recent': _canary},
        'token': _canary,
        'unknownBind': <String, Object?>{'secret': _canary},
      };
      final exported = exporter.export(
        candidates: <StreamSourceShareCandidate>[
          _candidate(
            index[0],
            content: compromised,
            redistributable: true,
            verified: true,
            licenseName: 'MIT',
          ),
          _candidate(
            index[1],
            content: _k1Rule(index[1]['name']! as String),
            redistributable: true,
            verified: true,
            licenseName: 'MIT',
          ),
        ],
      );
      expect(exported.status, StreamSourceShareStatus.partial);
      expect(exported.excluded, hasLength(1));
      final reasons = exported.excluded.single.reasons;
      expect(
        reasons,
        containsAll(<StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.unknownField,
          StreamSourceShareIssueCode.credentialField,
          StreamSourceShareIssueCode.credentialValue,
          StreamSourceShareIssueCode.signatureParameter,
          StreamSourceShareIssueCode.headerField,
          StreamSourceShareIssueCode.proxyField,
          StreamSourceShareIssueCode.pathField,
          StreamSourceShareIssueCode.historyField,
          StreamSourceShareIssueCode.preferenceField,
          StreamSourceShareIssueCode.privateOrIntranetHost,
        ]),
      );
      final rendered = <String>[
        exported.toString(),
        jsonEncode(exported.excluded.map((item) => item.toJson()).toList()),
        ...StreamSourceShareIssueCode.values.map((code) => code.message),
        exported.items.single.toJson().toString(),
      ].join('\n');
      expect(rendered.contains(_canary), isFalse);
      expect(exported.fileText!.contains(_canary), isFalse);
    });

    test('rejects insecure, private, signed, or mismatched public references',
        () {
      final index = _frozenIndex();
      final name = index[0]['name']! as String;
      final cases = <String, List<StreamSourceShareIssueCode>>{
        'http://catalog.example.test/$name.json': <StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.insecureScheme,
          StreamSourceShareIssueCode.referenceInvalid,
        ],
        'https://10.0.0.5/$name.json': <StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.privateOrIntranetHost,
          StreamSourceShareIssueCode.referenceInvalid,
        ],
        'https://catalog.example.test/other.json':
            <StreamSourceShareIssueCode>[
              StreamSourceShareIssueCode.invalidReferenceName,
              StreamSourceShareIssueCode.referenceInvalid,
            ],
        'https://catalog.example.test/$name.json?sign=$_jwtCanary':
            <StreamSourceShareIssueCode>[
              StreamSourceShareIssueCode.signatureParameter,
              StreamSourceShareIssueCode.credentialValue,
              StreamSourceShareIssueCode.referenceInvalid,
            ],
      };
      for (final entry in cases.entries) {
        final exported = exporter.export(
          candidates: <StreamSourceShareCandidate>[
            _candidate(
              index[0],
              reference: entry.key,
              content: _k1Rule(name),
              redistributable: true,
              verified: true,
              licenseName: 'MIT',
            ),
          ],
          approvedPublicReferences: <String>{entry.key},
        );
        expect(exported.status, StreamSourceShareStatus.rejected,
            reason: entry.key);
        expect(
          exported.excluded.single.reasons,
          containsAll(entry.value),
          reason: entry.key,
        );
        final rendered = <String>[
          exported.toString(),
          jsonEncode(exported.excluded.single.toJson()),
          ...entry.value.map((code) => code.message),
        ].join('\n');
        expect(rendered.contains(_canary), isFalse);
        expect(rendered.contains(_jwtCanary), isFalse);
      }
    });

    test('excludes dangerous and local-path values inside whitelisted fields',
        () {
      final index = _frozenIndex();
      final exported = exporter.export(
        candidates: <StreamSourceShareCandidate>[
          _candidate(
            index[0],
            content: <String, Object?>{
              ..._k1Rule(index[0]['name']! as String),
              'searchName': 'javascript:alert(1)',
              'chapterResult': 'C:\\Users\\private\\rule.json',
              'searchList': 'file:///tmp/rule.xpath',
            },
            redistributable: true,
            verified: true,
            licenseName: 'MIT',
          ),
        ],
      );
      expect(exported.status, StreamSourceShareStatus.rejected);
      expect(
        exported.excluded.single.reasons,
        containsAll(<StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.dangerousValue,
          StreamSourceShareIssueCode.pathField,
        ]),
      );
    });
  });

  group('receive preview: reference invalid, revision drift, reauthorization', () {
    test('previews file/vela link without auto network or execution', () {
      final index = _frozenIndex();
      final referenceName = index[0]['name']! as String;
      final contentName = index[1]['name']! as String;
      final exported = exporter.export(
        candidates: <StreamSourceShareCandidate>[
          _candidate(
            index[0],
            reference: _referenceFor(referenceName),
            enabled: true,
          ),
          _candidate(
            index[1],
            content: _k1Rule(contentName),
            redistributable: true,
            verified: true,
            licenseName: 'MIT',
            licenseNotice: 'fixture notice',
            enabled: false,
          ),
        ],
        approvedPublicReferences: <String>{_referenceFor(referenceName)},
        includeEnabledState: true,
      );
      expect(exported.status, StreamSourceShareStatus.ok);

      final preview = receiver.preview(
        exported.velaLink!,
        approvedPublicReferences: <String>{_referenceFor(referenceName)},
        authorizedNames: <String>{referenceName, contentName},
      );
      expect(preview.inputKind, StreamSourceShareInputKind.velaLink);
      expect(preview.previewOnly, isTrue);
      expect(preview.automaticExecutionAllowed, isFalse);
      expect(preview.networkAccessAllowed, isFalse);
      expect(preview.status, StreamSourceSharePreviewStatus.ok);
      expect(preview.items, hasLength(2));
      expect(preview.items[0].kind, StreamSourceShareItemKind.reference);
      expect(preview.items[0].reference, _referenceFor(referenceName));
      expect(preview.items[0].warnings, isEmpty);
      expect(preview.items[1].kind, StreamSourceShareItemKind.content);
      expect(preview.items[1].content, isNotNull);
      expect(preview.items[1].licenseName, 'MIT');
      expect(preview.items[1].warnings, isEmpty);

      final filePreview = receiver.preview(exported.fileText!);
      expect(filePreview.inputKind, StreamSourceShareInputKind.fileJson);
      expect(filePreview.previewOnly, isTrue);
      expect(filePreview.items, hasLength(2));
    });

    test('flags referenceInvalid, revisionDrift, and requiresReauthorization',
        () {
      final index = _frozenIndex();
      final referenceName = index[0]['name']! as String;
      final contentName = index[1]['name']! as String;
      final exported = exporter.export(
        candidates: <StreamSourceShareCandidate>[
          _candidate(
            index[0],
            reference: _referenceFor(referenceName),
          ),
          _candidate(
            index[1],
            content: _k1Rule(contentName),
            redistributable: true,
            verified: true,
            licenseName: 'MIT',
          ),
        ],
        approvedPublicReferences: <String>{_referenceFor(referenceName)},
      );
      final existingRule = const StreamRuleImporter()
          .importPayload(_k1Rule(contentName, version: '2')..['searchName'] = '//b')
          .entries
          .single
          .rule!;
      final preview = receiver.preview(
        exported.velaLink!,
        approvedPublicReferences: <String>{_referenceFor(referenceName)},
        authorizedNames: const <String>{},
        existingRevisions: <String, String>{referenceName: 'different-revision'},
        existingRules: <StreamRuleDocument>[existingRule],
      );
      expect(preview.status, StreamSourceSharePreviewStatus.ok);
      expect(preview.items, hasLength(2));
      expect(
        preview.items[0].warnings,
        containsAll(<StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.revisionDrift,
          StreamSourceShareIssueCode.requiresReauthorization,
        ]),
      );
      expect(
        preview.items[1].warnings,
        containsAll(<StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.revisionDrift,
          StreamSourceShareIssueCode.requiresReauthorization,
        ]),
      );

      final unapprovedReferenceDoc = <String, Object?>{
        'schema': 'vela.stream_source_share.v1',
        'items': <Object?>[
          <String, Object?>{
            'name': referenceName,
            'version': '1',
            'useNativePlayer': true,
            'antiCrawlerEnabled': false,
            'author': 'fixture-author-01',
            'lastUpdate': '2026-01-01',
            'reference': 'https://127.0.0.1/$_canary.json',
            'revision': '0' * 64,
          },
        ],
      };
      final invalid = receiver.preview(
        jsonEncode(unapprovedReferenceDoc),
        approvedPublicReferences: <String>{_referenceFor(referenceName)},
      );
      expect(invalid.status, StreamSourceSharePreviewStatus.ok);
      expect(
        invalid.items.single.warnings,
        containsAll(<StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.referenceInvalid,
          StreamSourceShareIssueCode.requiresReauthorization,
        ]),
      );
      expect(invalid.items.single.reference, isNull);
      expect(invalid.toString().contains(_canary), isFalse);
      expect(jsonEncode(invalid.toJson()).contains(_canary), isFalse);
    });
  });

  group('kazumi link compatibility single and multiple', () {
    test('decodes standard Base64 UTF-8 JSON single and list rules', () {
      final singleRule = _k1Rule('Fixture Single');
      final singlePreview = receiver.preview(
        _encodedLink('kazumi://', singleRule),
      );
      expect(singlePreview.inputKind, StreamSourceShareInputKind.kazumiLink);
      expect(singlePreview.previewOnly, isTrue);
      expect(singlePreview.status, StreamSourceSharePreviewStatus.ok);
      expect(singlePreview.items.single.name, 'Fixture Single');
      expect(singlePreview.items.single.kind,
          StreamSourceShareItemKind.content);
      expect(singlePreview.items.single.content!['name'], 'Fixture Single');
      expect(
        singlePreview.items.single.warnings,
        containsAll(<StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.missingLicenseAttribution,
          StreamSourceShareIssueCode.requiresReauthorization,
        ]),
      );

      final multiRules = <Object?>[
        _k1Rule('Fixture One'),
        _k1Rule('Fixture Two'),
        _k1Rule('Fixture One'),
      ];
      final multiPreview = receiver.preview(
        _encodedLink('kazumi://', multiRules),
      );
      expect(multiPreview.status, StreamSourceSharePreviewStatus.partial);
      expect(
        multiPreview.items.map((item) => item.name).toList(),
        <String>['Fixture One', 'Fixture Two'],
      );
      expect(multiPreview.excluded, hasLength(1));
      expect(
        multiPreview.excluded.single.reasons,
        contains(StreamSourceShareIssueCode.duplicate),
      );

      final conflictPreview = receiver.preview(
        _encodedLink('kazumi://', <Object?>[
          _k1Rule('Fixture Conflict'),
          _k1Rule('Fixture Conflict', version: '2'),
        ]),
      );
      expect(
        conflictPreview.excluded.single.reasons,
        containsAll(<StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.duplicate,
          StreamSourceShareIssueCode.revisionDrift,
        ]),
      );
    });

    test('exports kazumi link single object or array for content items', () {
      final index = _frozenIndex();
      final single = exporter.export(
        candidates: <StreamSourceShareCandidate>[
          _candidate(
            index[0],
            content: _k1Rule(index[0]['name']! as String),
            redistributable: true,
            verified: true,
            licenseName: 'MIT',
          ),
        ],
      );
      expect(single.kazumiLink, startsWith('kazumi://'));
      final singleJson = jsonDecode(
        utf8.decode(base64Decode(
          single.kazumiLink!.substring('kazumi://'.length),
        )),
      );
      expect(singleJson, isA<Map<Object?, Object?>>());
      expect(
        (singleJson as Map<Object?, Object?>)['name'],
        'fixture-01',
      );

      final multiple = exporter.export(
        candidates: <StreamSourceShareCandidate>[
          for (var i = 0; i < 2; i++)
            _candidate(
              index[i],
              content: _k1Rule(index[i]['name']! as String),
              redistributable: true,
              verified: true,
              licenseName: 'MIT',
            ),
        ],
      );
      final multipleJson = jsonDecode(
        utf8.decode(base64Decode(
          multiple.kazumiLink!.substring('kazumi://'.length),
        )),
      );
      expect(multipleJson, isA<List<Object?>>());
      expect((multipleJson as List<Object?>), hasLength(2));
    });

    test('rejects malformed base64, invalid UTF-8, and invalid JSON safely',
        () async {
      final invalidBase64 = receiver.preview('kazumi://not-base64!!');
      expect(invalidBase64.status, StreamSourceSharePreviewStatus.rejected);
      expect(
        invalidBase64.issues,
        contains(StreamSourceShareIssueCode.invalidEncoding),
      );
      final invalidUtf8 = receiver.preview(
        'kazumi://${base64Encode(<int>[0xff, 0xfe, 0xfd])}',
      );
      expect(invalidUtf8.status, StreamSourceSharePreviewStatus.rejected);
      expect(
        invalidUtf8.issues,
        contains(StreamSourceShareIssueCode.invalidEncoding),
      );
      final invalidJson = receiver.preview(
        'kazumi://${base64Encode(utf8.encode('{broken'))}',
      );
      expect(invalidJson.status, StreamSourceSharePreviewStatus.rejected);
      expect(
        invalidJson.issues,
        contains(StreamSourceShareIssueCode.invalidJson),
      );
    });
  });

  group('malicious overlength, duplicates, depth, and cancellation', () {
    test('rejects overlength input, too many items, and deep JSON', () {
      final short = StreamSourceShareReceiver(maxInputCharacters: 32);
      final oversized = short.preview(
        'kazumi://${_canary * 16}',
      );
      expect(oversized.status, StreamSourceSharePreviewStatus.rejected);
      expect(oversized.issues, contains(StreamSourceShareIssueCode.tooLarge));
      expect(oversized.toString().contains(_canary), isFalse);

      final manyReceiver = StreamSourceShareReceiver(maxItems: 2);
      final many = manyReceiver.preview(
        _encodedLink('kazumi://', <Object?>[
          _k1Rule('Fixture One'),
          _k1Rule('Fixture Two'),
          _k1Rule('Fixture Three'),
        ]),
      );
      expect(many.status, StreamSourceSharePreviewStatus.rejected);
      expect(
        many.issues,
        contains(StreamSourceShareIssueCode.tooManyItems),
      );

      final shallow = StreamSourceShareReceiver(maxDepth: 3);
      final deep = shallow.preview(
        '{"a":{"b":{"c":{"d":"x"}}}}',
      );
      expect(deep.status, StreamSourceSharePreviewStatus.rejected);
      expect(
        deep.issues,
        contains(StreamSourceShareIssueCode.contentTooDeep),
      );
    });

    test('duplicate export candidates are excluded without duplication', () {
      final index = _frozenIndex();
      final candidate = _candidate(
        index[0],
        content: _k1Rule(index[0]['name']! as String),
        redistributable: true,
        verified: true,
        licenseName: 'MIT',
      );
      final exported = exporter.export(
        candidates: <StreamSourceShareCandidate>[candidate, candidate],
      );
      expect(exported.status, StreamSourceShareStatus.partial);
      expect(exported.items, hasLength(1));
      expect(exported.excluded.single.index, 1);
      expect(
        exported.excluded.single.reasons,
        contains(StreamSourceShareIssueCode.duplicate),
      );
    });

    test('cancellation leaves no partial export or preview', () {
      final index = _frozenIndex();
      final candidates = <StreamSourceShareCandidate>[
        for (final entry in index)
          _candidate(
            entry,
            content: _k1Rule(entry['name']! as String),
            redistributable: true,
            verified: true,
            licenseName: 'MIT',
          ),
      ];
      final exportCancel = _CountingCancellation(3);
      final exported = exporter.export(
        candidates: candidates,
        cancellation: exportCancel,
      );
      expect(exportCancel.checks, greaterThanOrEqualTo(3));
      expect(exported.status, StreamSourceShareStatus.cancelled);
      expect(exported.items, isEmpty);
      expect(exported.excluded, isEmpty);
      expect(exported.fileText, isNull);
      expect(exported.velaLink, isNull);

      final previewCancel = _CountingCancellation(3);
      final preview = receiver.preview(
        _encodedLink('kazumi://', <Object?>[
          for (final entry in index) _k1Rule(entry['name']! as String),
        ]),
        cancellation: previewCancel,
      );
      expect(previewCancel.checks, greaterThanOrEqualTo(3));
      expect(preview.status, StreamSourceSharePreviewStatus.cancelled);
      expect(preview.items, isEmpty);
      expect(preview.excluded, isEmpty);
      expect(
        preview.issues,
        contains(StreamSourceShareIssueCode.cancelled),
      );
    });

    test('overlarge or deeply nested rule content is excluded safely', () {
      final index = _frozenIndex();
      const smallExporter = StreamSourceShareExporter(maxContentBytes: 512);
      final receiver = StreamSourceShareReceiver(maxContentBytes: 512);
      final largeRule = <String, Object?>{
        ..._k1Rule(index[0]['name']! as String),
        'searchName': 'x' * 1024,
      };
      final shipped = smallExporter.export(
        candidates: <StreamSourceShareCandidate>[
          _candidate(
            index[0],
            content: largeRule,
            redistributable: true,
            verified: true,
            licenseName: 'MIT',
          ),
        ],
      );
      expect(shipped.status, StreamSourceShareStatus.rejected);
      expect(
        shipped.excluded.single.reasons,
        contains(StreamSourceShareIssueCode.contentTooLarge),
      );

      final deepContent = <String, Object?>{};
      Object? cursor = deepContent;
      for (var i = 0; i < 20; i++) {
        final next = <String, Object?>{};
        (cursor as Map<String, Object?>)['x$i'] = next;
        cursor = next;
      }
      final deepRule = <String, Object?>{
        ..._k1Rule(index[1]['name']! as String),
        'unknownDeep': deepContent,
      };
      final deepShipped = exporter.export(
        candidates: <StreamSourceShareCandidate>[
          _candidate(
            index[1],
            content: deepRule,
            redistributable: true,
            verified: true,
            licenseName: 'MIT',
          ),
        ],
      );
      expect(deepShipped.status, StreamSourceShareStatus.rejected);
      expect(
        deepShipped.excluded.single.reasons,
        contains(StreamSourceShareIssueCode.contentTooDeep),
      );

      final oversizeLink = receiver.preview(
        'kazumi://${base64Encode(utf8.encode(jsonEncode(largeRule)))}',
      );
      expect(oversizeLink.status, StreamSourceSharePreviewStatus.partial);
      expect(
        oversizeLink.excluded.single.reasons,
        contains(StreamSourceShareIssueCode.contentTooLarge),
      );
    });
  });
}
