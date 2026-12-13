import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

final endpoint = MediaSourceEndpoint(
  endpointId: 'community:1',
  displayName: 'Orbit',
  kind: MediaSourceKind.communityExtension,
  baseUri: Uri.parse('https://example.org/library'),
  supportsSearch: true,
  credentialRef: 'vault:1',
);

void main() {
  test('old const MediaIdentity calls and all old IDs remain valid', () {
    const minimal = MediaIdentity(canonicalId: 'id', title: 'name');
    const full = MediaIdentity(
      canonicalId: 'id',
      title: 'name',
      bangumiId: 1,
      seriesKey: 'series',
      tmdbId: 2,
      dandanAnimeId: 3,
      coverUri: 'cover',
    );
    const linked = MediaIdentity(
      canonicalId: 'id',
      title: 'name',
      librarySeriesId: 'lib',
      externalIds: {'other': '42'},
    );
    expect(minimal.librarySeriesId, isNull);
    expect(full.externalIds, isEmpty);
    expect(full.externalIds.clear, throwsUnsupportedError);
    expect([full.bangumiId, full.tmdbId, full.dandanAnimeId], [1, 2, 3]);
    expect(linked.librarySeriesId, 'lib');
    expect(linked.externalIds, {'other': '42'});
  });

  test('endpoint round trips existing kinds, local URI and capabilities', () {
    final restored = MediaSourceEndpoint.fromJson(jsonDecode(jsonEncode(endpoint)));
    expect(restored.toJson(), endpoint.toJson());
    expect(restored.kind, MediaSourceKind.communityExtension);
    expect(restored.readOnly, isTrue);
    final local = MediaSourceEndpoint(
      endpointId: 'disk',
      displayName: 'Local',
      kind: MediaSourceKind.localFile,
      baseUri: Uri.parse('file:///media/Orbit%20TV'),
    );
    expect(MediaSourceEndpoint.fromJson(local.toJson()).baseUri, local.baseUri);
    expect(local.toJson().containsKey('credentialRef'), isFalse);
    expect(MediaSourceEndpoint.fromJson({
      ...endpoint.toJson(), 'baseUri': 'https://nas.local/series',
    }).baseUri.host, 'nas.local');
  });

  test('closed JSON shape rejects sensitive keys and nested credential payloads', () {
    for (final key in [
      'password', 'client_secret', 'token', 'accessToken', 'Cookie',
      'X-API-Key', 'authorization', 'headers', 'credentials', 'PaSsWoRd',
      'credentialRef', 'supportsBrowse', 'baseUri', 'displayName',
    ]) {
      expect(() => MediaSourceEndpoint.fromJson({
        ...endpoint.toJson(), key: {'cookie': 'marker'},
      }), throwsFormatException, reason: key);
    }
    for (final key in ['password', 'secret', 'token', 'cookie']) {
      expect(() => MediaSourceEndpoint.fromJson({
        ...endpoint.toJson(), key: 'marker',
      }), throwsFormatException);
    }
  });

  test('endpoint rejects embedded credentials without echoing them', () {
    for (final url in [
      'https://user:marker@example.org/root',
      'https://example.org/?token=marker',
      'https://example.org/#cookie=marker',
      'https://example.org/password%3Dmarker',
      'https://example.org/cookie=marker',
      'https://example.org/token%253Dmarker',
      'https://example.org/api%3Faccess_token%3Dmarker',
    ]) {
      final rejects = throwsA(isA<FormatException>().having(
        (error) => error.toString(), 'message', isNot(contains('marker')),
      ));
      expect(() => MediaSourceEndpoint.fromJson({
        ...endpoint.toJson(), 'baseUri': url,
      }), rejects, reason: url);
      expect(() => MediaSourceEndpoint(
        endpointId: 'id', displayName: 'source',
        kind: MediaSourceKind.privateCloud, baseUri: Uri.parse(url),
      ), rejects);
    }
    for (final field in ['displayName', 'credentialRef', 'endpointId']) {
      expect(() => MediaSourceEndpoint.fromJson({
        ...endpoint.toJson(), field: 'Bearer marker',
      }), throwsFormatException);
      expect(() => MediaSourceEndpoint.fromJson({
        ...endpoint.toJson(), field: 'password:marker',
      }), throwsFormatException);
    }
  });

  test('remote contract keeps locator optional and headers transient', () async {
    final RemoteMediaSourceAdapter adapter = _Remote(endpoint);
    final MediaSourceProvider provider = adapter;
    final ref = SourceItemRef(
      endpointId: endpoint.endpointId,
      providerItemId: 'ep-2',
      kind: endpoint.kind,
    );
    expect(ref.locator, isNull);
    expect(await adapter.testConnection(), isTrue);
    final request = await adapter.resolveSource(ref);
    expect(request.headers, {'X-Example': 'marker'});
    expect(jsonEncode(adapter.endpoint), isNot(contains('marker')));
    expect(provider.kind, MediaSourceKind.communityExtension);
    expect((await provider.resolvePlayable(MediaItem(
      id: ref.providerItemId,
      providerId: provider.providerId,
      kind: provider.kind,
      displayTitle: 'Orbit',
      locator: 'catalog:2',
    ))).headers, request.headers);
  });

  test('custom, numeric-looking and built-in slot strings survive JSON', () {
    for (final slot in ['0', '003', 'managed:s2:chain_1', 'custom:夜景-4K']) {
      final value = SeriesPreference(
        audioLanguage: 'ja',
        subtitleLanguage: 'zh-Hans',
        subtitleDelayMs: -250,
        subtitleScale: 1.25,
        danmakuEnabled: false,
        danmakuFilter: const DanmakuFilterConfig(opacity: 0.7),
        slotRef: slot,
      );
      final restored = SeriesPreference.fromJson(jsonDecode(jsonEncode(value)));
      final String? restoredSlot = restored.slotRef;
      expect(restoredSlot, slot);
      expect(restored.toJson(), value.toJson());
    }
  });

  test('legacy integer slots migrate once, including zero and lastSlot', () {
    for (final field in ['slotRef', 'lastSlot']) {
      for (final value in [0, 1, 5, 100]) {
        final migrated = SeriesPreference.fromJson({field: value});
        expect(migrated.toJson(), {'slotRef': value.toString()});
        expect(SeriesPreference.fromJson(migrated.toJson()).slotRef, '$value');
      }
    }
    expect(SeriesPreference.fromJson({
      'slotRef': 'custom:1', 'lastSlot': 2,
    }).slotRef, 'custom:1');
  });

  test('invalid preferences inherit independently and scale uses core limits', () {
    for (final bad in [null, -1, false, ' ', 1.2, <int>[], {'id': 'x'}]) {
      expect(SeriesPreference.fromJson({'slotRef': bad}).slotRef, isNull);
    }
    expect(SeriesPreference.fromJson(false).toJson(), isEmpty);
    expect(SeriesPreference.fromJson({
      'subtitleDelayMs': double.nan, 'subtitleScale': double.infinity,
      'danmakuFilter': 'bad', 'danmakuEnabled': 1, 'audioLanguage': ' ja ',
    }).toJson(), {'audioLanguage': 'ja'});
    expect(SeriesPreference.fromJson({'subtitleScale': 9}).subtitleScale,
        SubtitlePresentationConfig.maxScale);
  });
}

class _Remote implements RemoteMediaSourceAdapter {
  _Remote(this.endpoint);

  @override
  final MediaSourceEndpoint endpoint;
  @override
  String get providerId => endpoint.endpointId;
  @override
  MediaSourceKind get kind => endpoint.kind;
  @override
  Future<bool> testConnection() async => endpoint.credentialRef == 'vault:1';

  @override
  Future<T> withEndpointCredential<T>(
    FutureOr<T> Function(Uint8List? bytes) action,
  ) async {
    final bytes = Uint8List.fromList(utf8.encode('marker'));
    try {
      return await action(bytes);
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  @override
  Future<MediaOpenRequest> resolveSource(SourceItemRef item) =>
      withEndpointCredential((bytes) => MediaOpenRequest(
        uri: endpoint.baseUri.resolve(item.providerItemId).toString(),
        headers: {'X-Example': utf8.decode(bytes!)},
      ));

  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) =>
      resolveSource(SourceItemRef(
        endpointId: providerId, providerItemId: item.id, kind: kind,
      ));

  @override
  Never noSuchMethod(Invocation invocation) => throw UnimplementedError();
}
