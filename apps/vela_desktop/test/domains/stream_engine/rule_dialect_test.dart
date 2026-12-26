import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/storage/stream_repository/validation.dart';

import '../../stream_k1_v112_test.dart' show imported, importer, rule;

void main() {
  const adapter = StreamRuleAdapter();
  const search = StreamRuleTransportResponse(
    statusCode: 200,
    bodyText: '<article class="row selected"><a href="/a">A</a></article>'
        '<article class="arrow"><a href="/b">B</a></article>'
        '<article class="row-2"><a href="/c">C</a></article>'
        '<article><a href="/d">D</a></article>',
  );
  for (final (predicate, expected) in [
    ('@class*="row"', 'ABC'),
    ('@class~="row"', 'A'),
    ('@class^="row"', 'AC'),
    ('@class~="selected" and @class*="row"', 'A'),
    ('@class~="row selected"', ''),
    ('@class*=""', ''),
    ('position()*2=4', 'B'),
    ('*[@href="/a"]', 'A'),
  ]) {
    test('search selector evaluates $predicate on real nodes', () {
      final entry = imported({...rule(), 'searchList': '//article[$predicate]'});
      expect(entry.compiled, isNotNull, reason: entry.diagnostics.toString());
      final hits = adapter.parseSearchResponse(entry.compiled!, search);
      expect(hits.map((hit) => hit.name).join(), expected);
    });
  }

  const delimited = {
    'request': {'url': '/episodes'},
    'format': 'delimited',
    'roadNamesPath': 'names',
    'roadEpisodesPath': 'episodes',
    'roadSeparator': '|',
    'episodeSeparator': '#',
    'fieldSeparator': ':',
  };
  const chapters = StreamRuleTransportResponse(
    statusCode: 200,
    bodyText: '{"names":"one|two","episodes":"a:/a|b:/b#c:/c"}',
  );
  Map<String, Object?> api(Map<String, Object?> config) => {
    ...rule(),
    'chapterMode': 'api',
    'chapterApiConfig': config,
  };

  test('delimited without page uses the selected chapter, including URL colons', () {
    final compiled = imported(api(delimited)).compiled!;
    final ep = adapter.parseChapterRoadsResponse(compiled,
      const StreamRuleTransportResponse(statusCode: 200,
        bodyText: '{"names":"one","episodes":"a:https://example.invalid/a:b"}'),
    ).single.episodes.single;
    expect(adapter.buildEpisodePageRequest(compiled, source: 's', chapter: ep)
        .uri.toString(), 'https://example.invalid/a:b');
  });

  test('hyphen separates episode variables, preserving ordinals and encoding', () {
    final compiled = imported(api({
      ...delimited,
      'episodePage': {'url': '/p/@source-@episodeNumber-@roadNumber.html'},
    })).compiled!;
    final ep = adapter.parseChapterRoadsResponse(compiled, chapters).last.episodes.last;
    expect(adapter.buildEpisodePageRequest(compiled, source: 'a/b', chapter: ep)
        .uri.pathSegments.last, 'a/b-2-2.html');
  });

  const nested = {
    'request': {'url': '/episodes'},
    'format': 'nested',
    'episodesPath': 'rows',
    'episodeNamePath': 'title',
    'episodeUrlPath': 'id',
    'episodePage': {'url': '/api/@source/@episodeUrl', 'query': {'lang': 'zh'}},
    'play': {
      'request': {'method': 'GET', 'url': '', 'query': <String, String>{}},
      'urlPath': 'media',
    },
  };
  test('page supplies the request URL and play extracts the final media', () {
    final compiled = imported(api(nested)).compiled!;
    final ep = adapter.parseChapterRoadsResponse(compiled,
      const StreamRuleTransportResponse(statusCode: 200,
          bodyText: '{"rows":[{"title":"01","id":"42"}]}'),
    ).single.episodes.single;
    final request = adapter.buildEpisodePageRequest(compiled, source: '12', chapter: ep);
    expect(request.uri.path, '/api/12/42');
    expect(request.uri.queryParameters, {'lang': 'zh'});
    final lines = adapter.parsePlayResponse(compiled,
      const StreamRuleTransportResponse(statusCode: 200,
          bodyText: '{"media":"https://example.invalid/v.mp4"}'),
    );
    expect(lines.single.url.path, '/v.mp4');
  });

  test('conflicting and unsafe combined requests stay rejected', () {
    for (final change in [
      {'play': {'request': {'url': '/different'}, 'urlPath': 'url'}},
      {'episodePage': {'url': 'https://@source/path'}},
      {'episodePage': {'url': '/ok', 'headers': {'Cookie': 'x'}}},
      {'playApiConfig': {'url': '/other', 'urlPath': 'url'}},
    ]) {
      final input = change.containsKey('playApiConfig')
          ? {...api(nested), ...change}
          : api({...nested, ...change});
      expect(imported(input).compiled, isNull);
    }
  });

  test('only a validated non-secret client label survives snapshot validation', () {
    final document = imported(api({
      ...delimited,
      'episodePage': {'url': '/watch/@episodeUrl'},
      'request': {'url': '/episodes', 'headers': {'X-Bangumi-App': 'client'}},
    })).rule!;
    final saved = streamValidatedTemplate(document.toJson());
    final restored = importer.importPersisted(saved).entries.single;
    expect(restored.compiled, isNotNull, reason: restored.diagnostics.toString());
    expect(restored.rule!.id, document.id);
    const base = 'https://example.invalid';
    for (final value in ['$base/', '$base/path']) {
      expect(streamValidatedTemplate({
        'baseURL': base,
        'headers': {'Referer': value, 'X-Unknown': 'x'},
      }), contains('headers'));
    }
    expect(() => streamValidatedTemplate({'headers': {'Referer': '$base/'}}),
        throwsA(isA<StreamStorageRejected>()));
    expect(() => streamValidatedTemplate({
      'baseURL': base,
      'headers': {'Referer': 'https://other.invalid/path'},
    }), throwsA(isA<StreamStorageRejected>()));
    for (final value in ['https://127.1/', 'https://example.invalid/?secret=x',
        'https://example.invalid/path', 'http://example.invalid/']) {
      expect(() => streamValidatedTemplate({'headers': {'Referer': value}}),
          throwsA(isA<StreamStorageRejected>()));
    }
    for (final key in ['X-Api-Key', 'Authorization', 'Cookie', 'X-Unknown']) {
      expect(() => streamValidatedTemplate({'headers': {key: 'x'}}),
          throwsA(isA<StreamStorageRejected>()));
    }
  });
}
