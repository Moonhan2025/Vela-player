import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'stream_k1_v112_test.dart' show rule, imported;
import 'package:vela_desktop/src/media/stream_rule_import.dart';

import 'package:vela_desktop/src/storage/stream_repository/validation.dart';

void main() {
  final secret = throwsA(isA<StreamStorageRejected>().having((e) => e.code, 'code', 'secret_field'));
  for (final key in ['cf_clearance', '__cf_bm', '__cfduid', 'sessionId', 'PHPSESSID',
      'jsessionid', 'SID', 'csrfToken', 'Set-Cookie']) {
    test('P0-01 structured credential $key', () {
      for (final extra in <Map<String, Object?>>[
        {key: 'fixture'}, {'extra': {key: null}}, {'items': [{key: 'fixture'}]},
        {'extra': {'name': key, 'value': 'fixture'}},
        {'extra': [[key, 'fixture']]},
        {'extra': '{"name":"$key","value":"fixture"}'},
        {'extra': '["$key","fixture"]'},
      ]) {
        final payload = {...rule(), ...extra};
        final doc = StreamRuleDocument(id: 'r', version: '1', name: 'r', enabled: true, payload: payload);
        expect(imported(payload).diagnostics.firstOrNull?.code, 'secret_field');
        expect(const StreamRuleCompiler().compile(doc).diagnostics.first.code, 'secret_field');
        expect(() => streamValidatedTemplate({'rule': payload}), secret);
      }
    });
  }
  for (final field in ['name', 'author', 'description']) {
    test('P0-01 reject cookie assignments in $field', () {
      for (final value in ['Set-Cookie: fixture=x; Secure', 'Cookie: fixture=x',
          'cf_clearance=sentinel', '__cf_bm=sentinel']) {
        final entry = imported({...rule(), field: value});
        expect(entry.rule, isNull);
        expect(entry.diagnostics.first.code, 'secret_field');
        expect(entry.toJson().toString(), isNot(contains(value)));
        expect(() => streamValidatedTemplate({field: value}), secret);
      }
      streamValidatedTemplate({field: 'Cookie Bearer password'});
    });
  }
  test('P0-02 storage checks keys before container types', () {
    for (final bad in [
      {'js': <String, Object?>{}}, {'customJS': <Object?>[]}, {'j_s': <String, Object?>{}}, {'Js': null}, {'JS': false},
      {'antiCrawlerConfig': {'captchaScript': <String, Object?>{}}},
      {'nested': [{'customJS': <Object?>[]}]},
    ]) {
      expect(() => streamValidatedTemplate({'rule': bad}), throwsA(
          isA<StreamStorageRejected>().having((e) => e.code, 'code', 'dangerous_field')));
    }
    streamValidatedTemplate({'rule': {'antiCrawlerConfig': {'captchaScript': ''}}});
  });
  test('P1-09 contextual fields survive storage', () {
    final safe = imported({...rule({'url': '/p', 'urlPath': 'u', 'tokenPath': r'$.token'}),
        'auth': {'enabled': false}});
    expect(safe.compiled, isNotNull);
    final doc = streamValidatedTemplate(safe.rule!.toJson());
    expect(const StreamRuleImporter().importPersisted(doc).persistedRules, hasLength(1));
    expect(() => streamValidatedTemplate({'tokenPath': r'$.token'}), secret);
  });
  test('only inert auth and known selector positions are accepted', () {
    for (final auth in [null, {'enabled': false}]) {
      expect(imported({...rule(), 'auth': auth}).compiled, isNotNull);
    }
    expect(StreamRuleSafety.isSensitiveKey('tokenPath'), isTrue);
    expect(imported(rule({'url': '/p', 'urlPath': 'u',
      'tokenPath': r'$.token', 'signatureField': 'sig'})).compiled, isNotNull);
    expect(imported({...rule(), 'tokenPath': 'abc'}).compiled, isNull);
    final entry = imported({...rule(), 'auth': {'enabled': true}});
    expect(entry.disposition, StreamRuleImportDisposition.unsupported);
    expect(entry.diagnostics.first.code, 'auth_required');
    expect(entry.rule, isNull);
  });
  test('dangerous outranks secret outranks capability regardless of depth', () {
    for (final enabled in [true, false]) {
      final data = {...rule(), 'auth': {'enabled': enabled, 'password': 'fixture'}};
      expect(imported(data).diagnostics.first.code, 'secret_field');
      for (final key in ['script', 'custom_Script', 'JavaScript', 'j_s', 'JS']) {
        expect(imported({...data, 'nested': [{'k': {key: null}}]})
            .diagnostics.first.code, 'dangerous_field');
      }
    }
    for (final value in ['Bearer abc', 'Basic YWJjZA==', '-----BEGIN PRIVATE KEY-----',
      'eyJhbGciOiJKV1QifQ.eyJzdWIiOiIxIn0.abcdef', 'Cookie: sid=fixture',
      'https://user:pass@example.invalid/', 'https://example.invalid/?secret=fixture']) {
      final entry = imported({...rule(), 'description': value});
      expect(entry.diagnostics.first.code, 'secret_field');
      expect(entry.disposition, StreamRuleImportDisposition.invalid);
      expect(entry.toJson().toString(), isNot(contains(value)));
    }
  });

  test('direct compiler, persisted envelope and contextual classification agree', () {
    classify(Object value) => StreamRuleSafety.classifyRuleField('auth', value,
        headerContext: false, credentialContext: false, selectorContext: false);
    expect(classify({'enabled': true, 'password': 'abc'}), RuleFieldDisposition.secret);
    expect(classify({'enabled': true, 'password': 'abc', 'nested': {'js': ''}}),
        RuleFieldDisposition.dangerous);
    const importer = StreamRuleImporter();
    final safe = imported({...rule(), 'auth': {'enabled': false},
        'antiCrawlerConfig': {'captchaScript': ''}});
    expect(importer.importPersisted(safe.rule!.toJson()).persistedRules, hasLength(1));
    final mixed = {...safe.rule!.toJson(), 'auth': {'enabled': true},
      'rule': {...rule(), 'extra': {'js': false}}};
    expect(importer.importPersisted(mixed).entries.single.diagnostics.first.code, 'dangerous_field');
    for (final extra in [
      {'auth': {'enabled': false, 'secret': 'abc'}},
      {'description': 'https://example.invalid/?%74oken=fixture'},
      {'headers': {'tokenPath': r'$.token'}},
      {'description': '{"password":"abc"}'},
    ]) {
      final payload = {...rule(), ...extra};
      final doc = StreamRuleDocument(id: 'fixture', version: '1', name: 'fixture',
          enabled: true, payload: payload);
      expect(const StreamRuleCompiler().compile(doc).diagnostics.first.code, 'secret_field');
      expect(imported(payload).rule, isNull);
    }
  });
}
