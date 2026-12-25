import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';

final class _MemoryWorkspaceStore implements StreamWorkspaceStore {
  final Map<String, StreamFavorite> favorites = <String, StreamFavorite>{};
  String? ruleSnapshot;

  @override
  Future<List<StreamFavorite>> listFavorites({int limit = 500}) async =>
      favorites.values.take(limit).toList(growable: false);

  @override
  Future<void> addFavorite({
    required String workId,
    required String label,
    required Map<String, Object?> payload,
  }) async {
    final now = DateTime.now().toUtc();
    final existing = favorites[workId];
    favorites[workId] = StreamFavorite(
      favoriteId: existing?.favoriteId ?? 'fav_${workId.replaceAll(':', '_')}',
      workId: workId,
      label: label,
      payload: payload,
      createdAt: existing?.createdAt ?? now,
      updatedAt: now,
    );
  }

  @override
  Future<void> removeFavorite(String workId) async {
    favorites.remove(workId);
  }

  @override
  Future<String?> readRuleSnapshot() async => ruleSnapshot;

  @override
  Future<bool> writeRuleSnapshot(String rawJson) async {
    ruleSnapshot = rawJson;
    return true;
  }
}

final class _MockProbeClient implements StreamRuleHttpClient {
  _MockProbeClient(this._handler);

  final Future<StreamRuleHttpResult> Function(StreamRuleTransportRequest) _handler;
  int callCount = 0;

  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) {
    callCount++;
    return _handler(request);
  }
}

Map<String, Object?> _rulePayload({required String name, required String host, bool webview = false}) =>
    <String, Object?>{
      ...webview ? <String, Object?>{'useWebview': true} : const <String, Object?>{},
      'name': name,
      'version': '7',
      'enabled': true,
      'baseUrl': 'https://$host.example.test',
      'searchMode': 'xpath',
      'searchURL': '/r1/search?q=@keyword',
      'searchList': "//li[@class='hit']",
      'searchName': ".//span[@class='name']/text()",
      'searchResult': './/a/@href',
      'chapterMode': 'xpath',
      'chapterRoads': "//div[@class='road']",
      'chapterResult': './a',
      'userAgent': 'VelaFixture/1.0',
    };

// Share the same in-memory workspace and probe transport with RT-13–15.
final directProbeFixtures = (
  store: _MemoryWorkspaceStore.new,
  client: _MockProbeClient.new,
  rule: _rulePayload,
);
