import 'package:vela_core/vela_core.dart' show LogicalEpisodeKey;

import '../stream_directory_discovery.dart';
import '../../media/remote/auth/stream_transport.dart' show StreamTransport, StreamRuleRoute, StreamAddressPolicy;
import '../../media/stream_episode_match.dart';
import '../../media/stream_repository_index.dart';
import '../../media/stream_rule_adapter.dart';
import '../../media/stream_source_probe_pool.dart';

/// Restrict repository downloads to the selected host. Expose policy facts
/// for diagnostics, without granting raw requests or access to route state.
final class RepositoryDownloadSession {
  RepositoryDownloadSession(String host)
      : _transport = StreamTransport(
          allowedHosts: {host},
          addressPolicy: const StreamAddressPolicy.production(),
        );

  final StreamTransport _transport;
  StreamRepositoryFetcher get fetcher => StreamTransportRepositoryFetcher(_transport);
  Set<String> get allowedHosts => _transport.allowedHosts;
  ({bool allowTunFakeIp, bool useSystemProxy, bool isLoopbackTest}) get addressPolicy {
    final policy = _transport.addressPolicy;
    return (allowTunFakeIp: policy.allowTunFakeIp, useSystemProxy: policy.useSystemProxy,
        isLoopbackTest: policy.isLoopbackTest);
  }
  void close() => _transport.close();
}

StreamEpisodeProbeInput directoryProbeInput({
  required StreamSourceProbePool pool,
  required List<CompiledStreamRule> rules,
  required LogicalEpisodeKey episode,
  required StreamEpisodeQuery work,
  String? manualRuleId,
  String? manualWorkKeyword,
  int? manualWorkIndex,
  StreamRuleSearchItem? manualWorkItem,
  void Function(String, List<StreamRuleChapterRoad>)? onRoads,
}) => StreamEpisodeProbeInput(
  rules: rules, work: work, episode: episode,
  manualRuleId: manualRuleId, manualWorkKeyword: manualWorkKeyword,
  manualWorkIndex: manualWorkIndex, manualWorkItem: manualWorkItem,
  httpClient: pool.httpClient,
  transport: pool.transport,
  addressPolicy: rules.length == 1 && pool.addressPolicy.useSystemProxy && pool.resolveProxyForTesting == null
      ? pool.addressPolicy.forRule(StreamRuleRoute(rules.single)) : pool.addressPolicy,
  resolveProxyForTesting: pool.resolveProxyForTesting,
  httpRequestTimeout: pool.requestTimeout,
  onRoads: onRoads,
);
