import 'package:flutter_test/flutter_test.dart';

import 'package:vela_desktop/src/quality/network_settings.dart';
import 'package:vela_desktop/src/quality/windows_proxy_resolver.dart';
import 'package:vela_desktop/src/media/stream_source_collection/validation.dart';

void main() {
  test('rule overrides round trip and participate in equality', () {
    const old = VelaNetworkSettings(streamRuleProxyMode: StreamRuleProxyMode.direct);
    final settings = old.copyWith(streamSourceRoutes: {
      'a': StreamSourceNetworkRoute.direct, 'b': StreamSourceNetworkRoute.proxy,
    });
    expect(settings, isNot(old));
    expect(settings.routeForRule('c'), StreamSourceNetworkRoute.followGlobal);
    expect(settings.routeForRule('b'), StreamSourceNetworkRoute.proxy);
    expect(settings.effectiveRouteForRule('b'), VelaProxyMode.system);
    expect(settings.effectiveRouteForRule('c'), VelaProxyMode.direct);
    final loaded = VelaNetworkSettings.fromJson(settings.toJson());
    expect(loaded, settings);
    expect(loaded.hashCode, settings.hashCode);
    expect(VelaNetworkSettings.fromJson({'streamSourceRoutes': {'a': 'bad'}}),
        VelaNetworkSettings.defaults);
  });
  test('route identity includes port and bypass boundaries', () {
    key(int port, List<String> bypass) => ResolvedProxy(source: ProxyResolutionSource.override,
      proxyUri: Uri(scheme: 'http', host: 'proxy.invalid', port: port),
      bypassHosts: bypass, displayLabel: '', diagnosticMode: DiagnosticProxyMode.custom).routeKey;
    expect(key(1, []), isNot(key(2, [])));
    expect(key(1, []), key(1, []));
    expect(key(1, []).toString(), isNot(contains('proxy.invalid')));
    final route = ResolvedProxy(source: ProxyResolutionSource.environment,
        proxyUri: Uri.parse('http://proxy.invalid'), bypassHosts: const ['bypass.invalid'],
        displayLabel: '', diagnosticMode: DiagnosticProxyMode.system);
    expect(route.routeKeyFor(Uri.parse('https://bypass.invalid')), ResolvedProxy.direct.routeKey);
    expect(route.routeKeyFor(Uri.parse('https://other.invalid')), route.routeKey);
    expect(key(1, ['a;b']), isNot(key(1, ['a', 'b'])));
  });
  test('same host grouping, upstream decisions and race policy', () {
    expect(duplicateStreamSourceHosts({
      'a': Uri.parse('https://A.invalid/1'), 'b': Uri.parse('https://a.invalid/2'),
      'c': Uri.parse('https://b.invalid/'),
    }), {'a.invalid': ['a', 'b']});
    expect(isStreamSourceDeprecated({'enabled': false}), isTrue);
    expect(isStreamSourceDeprecated({'status': 'delisted'}), isTrue);
    expect(isStreamSourceDeprecated({}), isFalse);
    for (final status in StreamSourceAvailability.values) {
      expect(status.skipAutomaticRace, ![StreamSourceAvailability.available,
        StreamSourceAvailability.playbackError].contains(status));
    }
  });

  test('settings revision fences late results, custom ports and invalid proxy', () async {
    final store = VelaNetworkSettingsStore(persistToDisk: false);
    final resolver = WindowsProxyResolver(environment: const {}, isWindowsOverride: false);
    final revision = store.revision;
    final routes = {'a': StreamSourceNetworkRoute.proxy, 'b': StreamSourceNetworkRoute.direct};
    await store.update(store.value.copyWith(streamSourceRoutes: routes));
    expect(store.revision, greaterThan(revision));
    expect((await resolver.resolveForRule('a', store.value)).hasError, isTrue);
    routes.clear();
    expect(store.value.routeForRule('a'), StreamSourceNetworkRoute.proxy);
    await store.update(store.value.copyWith(proxyMode: VelaProxyMode.custom,
        customProxyUrl: 'http://proxy.invalid:8101'));
    final previous = store.revision;
    final first = resolver.resolveForRule('a', store.value);
    await store.update(store.value.copyWith(customProxyUrl: 'http://proxy.invalid:8102'));
    expect(store.revision, greaterThan(previous));
    expect((await first).routeKey, isNot((await resolver.resolveForRule('a', store.value)).routeKey));
    expect((await resolver.resolveForRule('b', store.value)).isDirect, isTrue);
    expect((await resolver.resolveForRule('a', store.value.copyWith(customProxyUrl: 'bad')))
        .hasError, isTrue);
  });
}
