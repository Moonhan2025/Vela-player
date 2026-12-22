import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'stream_k1_v112_test.dart' show rule, imported;

void main() {
  const adapter = StreamRuleAdapter();
  const api = {
    'request': {'url': '/episodes'}, 'format': 'nested',
    'roadsPath': 'roads', 'episodesPath': 'rows', 'episodeNamePath': 'name',
    'episodeIdPath': 'id', 'episodeUrlTemplate': '/p/{id}?q={id}',
  };
  const response = StreamRuleTransportResponse(statusCode: 200, bodyText:
    '{"roads":[{"rows":[{"name":"A","id":"x/y&z"}]},{"rows":[]},{"rows":[{"name":"B","id":7}]}]}');
  payload(Map<String, Object?> config) => {...rule(), 'chapterMode': 'api', 'chapterApiConfig': config};
  test('nested ID templates escape components, preserve distinct roads', () {
    final compiled = imported(payload(api)).compiled!;
    final roads = adapter.parseChapterRoadsResponse(compiled, response);
    expect(roads.map((r) => r.name), ['线路 1', '线路 2']);
    final ep = roads.first.episodes.single;
    expect(ep.id, 'x/y&z');
    expect(ep.url!.pathSegments.last, ep.id);
    expect(ep.url!.queryParameters['q'], ep.id);
    expect(roads.last.episodes.single.id, '7');
  });
  test('explicit play uses IDs, conflicts and unsafe authorities fail closed', () {
    const play = {'url': '/play?id={id}', 'urlPath': 'media'};
    final config = <String, Object?>{...api, 'play': play}..remove('episodeUrlTemplate');
    final compiled = imported(payload(config)).compiled!;
    expect(compiled.preferHttpApi, isTrue);
    final ep = adapter.parseChapterRoadsResponse(compiled, response).first.episodes.single;
    expect(adapter.buildEpisodePageRequest(compiled, source: 's', chapter: ep)
        .uri.queryParameters['id'], 'x/y&z');
    expect(imported({...payload(config), 'playMode': 'api', 'playApiConfig': play})
        .diagnostics.first.code, 'invalid_play_api');
    for (final url in ['//other.invalid/{id}', 'https://{id}/', 'http://a.invalid/{id}',
      'https://127.0.0.1/{id}', '/x#{id}', 'https://2130706433/{id}']) {
      expect(imported(payload({...api, 'episodeUrlTemplate': url})).compiled, isNull);
    }
    expect(imported(payload({...api, 'roadNamePath': 'n'}..remove('roadsPath')))
        .diagnostics.first.code, 'missing_selector');
  });
  test('empty XPath road does not shift next label', () {
    final compiled = imported({...rule(), 'chapterRoadName': './b/text()'}).compiled!;
    final roads = adapter.parseChapterRoadsResponse(compiled,
      const StreamRuleTransportResponse(statusCode: 200, bodyText:
        '<section><b>empty</b></section><section><b>ok</b><a href="/e">ep</a></section>'));
    expect(roads.single.name, 'ok');
  });

  test('URL fields alone compile, retain source ordinals, and reject unsafe destinations', () {
    final config = <String, Object?>{...api, 'episodeUrlPath': 'url'}
      ..remove('episodeUrlTemplate')
      ..remove('episodeIdPath');
    final compiled = imported(payload(config)).compiled!;
    roads(String url) => adapter.parseChapterRoadsResponse(compiled,
        StreamRuleTransportResponse(statusCode: 200, bodyText:
          '{"roads":[{"rows":[]},{"rows":[{"name":"e","url":"$url"}]}]}'));
    final ep = roads('/ok').single.episodes.single;
    expect(ep.roadName, '线路 1');
    expect(ep.roadIndex, 1);
    expect(adapter.buildEpisodePageRequest(compiled, source: 's', chapter: ep).uri.path, '/ok');
    for (final url in ['http://127.1/x', '/x#fragment', '/?token=invalid']) {
      expect(() => roads(url), throwsFormatException);
    }
  });
  test('ID is a bounded scalar, never an authority or an entire play request', () {
    final compiled = imported(payload(api)).compiled!;
    for (final id in ['{}', '[]', '""', 'null']) {
      expect(() => adapter.parseChapterRoadsResponse(compiled, StreamRuleTransportResponse(
        statusCode: 200, bodyText: '{"roads":[{"rows":[{"name":"A","id":$id}]}]}')),
        throwsFormatException);
    }
    expect(imported(payload({...api, 'play': {'url': '{id}', 'urlPath': 'url'}})).compiled, isNull);
  });
}
