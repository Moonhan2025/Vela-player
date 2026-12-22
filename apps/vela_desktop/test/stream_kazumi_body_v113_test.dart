import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'stream_k1_v112_test.dart' show rule, imported;

void main() {
  const adapter = StreamRuleAdapter();
  entry(String type, Object? body, [String method = 'POST']) => imported({
    ...rule(),
    'searchMode': 'api',
    'searchApiConfig': {
      'request': {
        'method': method, 'url': '/q?p=a&p=b', 'bodyType': type, 'body': body,
      },
      'listPath': 'list', 'namePath': 'name', 'sourcePath': 'id',
    },
  });
  StreamRuleTransportRequest build(String type, Object? body, [String method = 'POST']) =>
      adapter.buildSearchRequest(entry(type, body, method).compiled!, keyword: '中+');
  test('none preserves query and omits entity including empty GET', () {
    for (final method in ['POST', 'GET']) {
      final request = build('none', '', method);
      expect(request.body, isNull);
      expect(request.uri.queryParametersAll['p'], ['a', 'b']);
      expect(entry('none', 'x', method).compiled, isNull);
    }
    expect(entry('text', 'x', 'GET').diagnostics.first.code, 'body_requires_post');
  });
  test('raw stays UTF8, legacy aliases keep repeated values', () {
    for (final type in ['raw', 'text', 'text/plain; charset=utf-8']) {
      final req = build(type, '{keyword}');
      expect(req.bodyText, '中+');
      expect(req.headers['Content-Type'], 'text/plain; charset=utf-8');
    }
    for (final type in ['form', 'urlencoded', 'form-urlencoded', 'application/x-www-form-urlencoded']) {
      expect(build(type, {'a': [1, 2]}).bodyText, 'a=1&a=2');
    }
    for (final type in ['json', 'application/json']) {
      expect(build(type, {'a': 1}).bodyText, '{"a":1}');
    }
    expect(entry('text', {}).compiled, isNull);
    expect(entry('raw; charset=gbk', 'x').compiled, isNull);
    expect(entry('text', 'Bearer abc.def').compiled, isNull);
  });
  test('multipart fresh boundary, scalar fields only, bounded encoding', () {
    const type = 'multipart/form-data';
    final req = build(type, {'q': '{keyword}', 'n': 2});
    final boundary = req.headers['Content-Type']!.split('boundary=').last;
    expect(boundary.length, greaterThanOrEqualTo(22));
    expect(req.bodyText, contains('name="q"\r\n\r\n中+\r\n'));
    expect(req.bodyText, endsWith('--$boundary--\r\n'));
    expect(build(type, {'q': 'x'}).bodyText, isNot(contains(boundary)));
    for (final body in [
      {'filename': 'x'}, {'a': <String, Object?>{}}, {'a': <Object?>[]}, {'a': '/tmp/a'}, {'a': 'dir/sub/file'},
      {'a': 'x\r\ny'}, {'a\nb': 1}, {'a': 'x' * 65536},
      {for (var i = 0; i < 65; i++) 'a$i': i},
    ]) {
      expect(entry(type, body).compiled, isNull);
    }
    expect(entry('$type; boundary=x', {'x': 1}).compiled, isNull);
    expect(() => build(type, {'a': 'x' * 65500}), throwsFormatException);
  });

  test('chapter and play apply the same text, multipart and dynamic value checks', () {
    final payload = {
      ...rule({'url': '/p', 'method': 'POST', 'bodyType': 'multipart/form-data',
        'body': {'id': '{id}'}, 'urlPath': 'u'}),
      'chapterMode': 'api',
      'chapterApiConfig': {
        'request': {'url': '/chapters', 'method': 'POST', 'bodyType': 'text', 'body': '{source}'},
        'episodesPath': 'eps', 'episodeNamePath': 'n', 'episodeUrlPath': 'url',
      },
    };
    final compiled = imported(payload).compiled!;
    expect(adapter.buildChapterRequest(compiled, source: 'abc').bodyText, 'abc');
    expect(() => adapter.buildChapterRequest(compiled, source: 'Bearer fixture'), throwsFormatException);
    final stage = compiled.stages[StreamRuleStageKind.play]!;
    expect(stage.bodyType, StreamRuleBodyType.multipart);
    expect(stage.formBody, isFalse);
    expect(adapter.buildStageRequest(compiled, stage, {'id': '2'}).bodyText, contains('name="id"'));
    for (final bad in ['a\nb', 'Bearer fixture', '/local']) {
      expect(() => adapter.buildStageRequest(compiled, stage, {'id': bad}), throwsFormatException);
    }
    final refused = entry('unknown', {}).diagnostics.first;
    expect(refused.field, 'search.request.bodyType');
  });
}
