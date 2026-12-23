import 'dart:async';
import 'dart:convert';

import 'package:vela_desktop/src/ui/workspace/stream_rule_snapshot_worker.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';

const _alphaBaseUrl = 'https://alpha.example.test';

Map<String, Object?> _rule({
  String? id,
  String name = 'Alpha Rule',
  String baseUrl = _alphaBaseUrl,
  bool enabled = true,
  bool webview = false,
}) => <String, Object?>{
  'id': ?id,
  'name': name,
  'baseUrl': baseUrl,
  'description': 'local fixture',
  'enabled': enabled,
  if (webview) 'useWebview': true,
  'search': <String, Object?>{
    'url': '$baseUrl/search?q={keyword}',
    'list': "//li[@class='hit']",
    'name': ".//span[@class='name']/text()",
    'result': ".//a/@href",
  },
  'detail': <String, Object?>{
    'url': '$baseUrl/detail{detailPath}',
    'name': "//h1/text()",
  },
  'chapter': <String, Object?>{
    'url': '$baseUrl/chapters{detailPath}',
    'list': "//ul[@id='chapters']/li",
    'name': ".//a/text()",
    'result': ".//a/@href",
  },
  'play': <String, Object?>{
    'url': '$baseUrl/play{chapterPath}',
    'list': '//source',
    'name': './@label',
    'result': './@src',
  },
};

void main() {
  test('stale read cannot overwrite a later successful load', () async {
    final gate = Completer<String?>();
    int calls = 0;
    final c = StreamRuleBindingController(
      readSnapshot: () => calls++ == 0
          ? gate.future
          : Future.value(jsonEncode({'autoSelectSource': false})),
      writeSnapshot: (_) async => false,
    );
    addTearDown(c.dispose);
    final stale = c.initialize();
    c.cancelLoading();
    await c.initialize();
    gate.complete(jsonEncode({'autoSelectSource': true}));
    await stale;
    expect(c.snapshot.autoSelectSource, isFalse);
  });
  test('legacy embedded string and map produce the same native rule', () async {
    final cache = RuleSnapshotCache();
    addTearDown(cache.dispose);
    final native = {
      'rules': [
        {
          'document': {'rule': _rule(id: 'alpha')},
        },
      ],
    };
    for (final value in [native, jsonEncode(native)]) {
      final result = await cache.load(
        null,
        stored: {
          'sourceSnapshot': {'nativeRuleBinding': value},
        },
      );
      expect(result.top.rules.single.ruleId, 'alpha');
    }
  });

  test('in-flight coalescing, API payload, profile separation and two-version eviction', () async {
    final cache = RuleSnapshotCache();
    addTearDown(cache.dispose);
    final api = _rule(id: 'api')
      ..['search'] = {
        'url': '$_alphaBaseUrl/api/search',
        'requestType': 'api',
        'responseType': 'api',
        'method': 'POST',
        'list': 'data.items[]',
        'fields': {'name': '.meta.title', 'url': '.links[0].href'},
      };
    final raw = jsonEncode({
      'rules': [
        {
          'document': {'rule': api},
        },
      ],
    });
    final first = cache.load(raw);
    expect(cache.load(raw), same(first));
    final result = await first;
    expect(result.top.rules.single.compiled.compatible, isTrue);
    expect(await cache.load(raw, scope: 'profile2'), isNot(same(result)));
    expect(await cache.load(raw), same(result));
    await cache.load(raw, id: 'next');
    await cache.load(raw, id: 'last');
    expect(await cache.load(raw), isNot(same(result)));
  });

  test('same content reuses compiled XPath and WebView history, equal length edits invalidate', () async {
    String name = 'Alpha';
    bool enabled = true;
    String raw() => jsonEncode({
      'rules': [
        {
          'enabled': enabled,
          'document': {'rule': _rule(id: 'alpha', name: name)},
          'history': [
            {
              'document': {
                'rule': _rule(id: 'alpha', name: 'Older', webview: true),
              },
            },
          ],
        },
      ],
    });
    final c = StreamRuleBindingController(
      readSnapshot: () async => raw(),
      writeSnapshot: (_) async => true,
    );
    addTearDown(c.dispose);
    await c.initialize();
    final first = c.snapshot.rules.single;
    expect(first.history.single.compiled.requiresWebview, isTrue);
    await c.initialize();
    expect(c.snapshot.rules.single, same(first));
    final count = c.snapshotCache.compilations;
    enabled = false;
    await c.initialize();
    expect(c.snapshot.rules.single.enabled, isFalse);
    expect(c.snapshotCache.compilations, count);
    name = 'Bravo';
    await c.initialize();
    expect(c.snapshot.rules.single.document.name, 'Bravo');
  });
}
