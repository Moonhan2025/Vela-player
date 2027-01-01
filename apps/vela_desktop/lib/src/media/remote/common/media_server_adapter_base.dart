import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

import '../../../storage/index.dart';
import '../auth/playback_auth_session.dart';
import '../auth/safe_redirect_guard.dart';
import '../sessions/sessions_playback_reporter.dart';
import 'direct_play_validator.dart';
import 'media_server_auth.dart';
import 'remote_credentials.dart';
import 'remote_http_transport.dart';
import 'remote_scan_batch_builder.dart';

typedef MediaServerScanResult = RemoteScanResult;

/// Shared base implementation for Emby and Jellyfin protocol adapters.
///
/// Implements [RemoteMediaSourceAdapter], [RemoteCatalogCapabilities],
/// [ExternalSubtitleProvider], and [PlaybackReporter] with strict M2-R05
/// (header-only token auth, zero secret persistence) and M2-R06 (strict Direct
/// Play enforcement, never falling back to transcoding or subtitle burn-in).
base class MediaServerAdapterBase
    implements
        RemoteMediaSourceAdapter,
        RemoteCatalogCapabilities,
        ExternalSubtitleProvider,
        PlaybackReporter {
  MediaServerAdapterBase({
    required this.endpoint,
    required this.protocol,
    this._credentialStore,
    http.Client Function()? createClient,
    this._timeout = const Duration(seconds: 8),
    this._deviceId = 'vela-desktop',
  }) : _createClient = createClient ?? http.Client.new,
       _baseHttpUri = MediaServerAuth.normalizeHttpBaseUri(endpoint.baseUri),
       _serverName = MediaServerAuth.serverNameFor(protocol) {
    if (endpoint.kind != MediaSourceKind.privateCloud ||
        endpoint.protocol != protocol) {
      throw FormatException('Invalid ${protocol.name} endpoint');
    }
    _transport = RemoteHttpTransport(
      createClient: _createClient,
      timeout: _timeout,
    );
    _reporter = SessionsPlaybackReporter(
      endpoint: endpoint,
      credentialStore: _credentialStore,
      createClient: _createClient,
      timeout: _timeout,
      deviceId: _deviceId,
    );
  }

  @override
  final MediaSourceEndpoint endpoint;
  final MediaSourceProtocol protocol;
  final CredentialStore? _credentialStore;
  final http.Client Function() _createClient;
  final Duration _timeout;
  final String _deviceId;
  final Uri _baseHttpUri;
  final String _serverName;
  late final RemoteHttpTransport _transport;
  late final SessionsPlaybackReporter _reporter;

  @override
  String get providerId => endpoint.endpointId;

  @override
  String get displayName => endpoint.displayName;

  @override
  MediaSourceKind get kind => endpoint.kind;

  @override
  bool get supportsSearch => true;

  @override
  bool get supportsIncrementalListing => true;

  @override
  Future<T> withEndpointCredential<T>(
    FutureOr<T> Function(Uint8List? bytes) action,
  ) =>
      withEndpointCredentialBytes(_credentialStore, endpoint, action);

  /// Explicitly logs in via `/Users/AuthenticateByName` and stores the issued
  /// AccessToken and UserId in [CredentialStore].
  Future<ConnectionReport> authenticate() async {
    final outcome = await runSafeCredentialOperation<void>(
      store: _credentialStore,
      endpoint: endpoint,
      serverName: _serverName,
      action: (cred) async {
        if (cred == null) {
          return (
            report: ConnectionReport(
              status: ConnectionStatus.authFailed,
              serverName: _serverName,
            ),
            value: null,
          );
        }
        final res = await MediaServerAuth.authenticateByName(
          transport: _transport,
          baseHttpUri: _baseHttpUri,
          serverName: _serverName,
          credential: cred,
          deviceId: _deviceId,
          store: _credentialStore,
          credentialRef: endpoint.credentialRef,
        );
        return (report: res.report, value: null);
      },
    );
    return outcome.report;
  }

  @override
  Future<bool> testConnection() async => (await testConnectionReport()).ok;

  @override
  Future<ConnectionReport> testConnectionReport() =>
      _reporter.testConnectionReport();

  @override
  Future<ConnectionReport> reportPlayback(PlaybackReportPayload payload) =>
      _reporter.reportPlayback(payload);

  @override
  Future<MediaCatalogPage> discoverViews({
    String? cursor,
    int limit = 50,
  }) async {
    if (limit <= 0) throw ArgumentError('limit must be positive');
    final offset = cursor == null ? 0 : (int.tryParse(cursor) ?? 0);
    final outcome = await _runAuthenticatedJson(
      buildPath: (userId) => '/Users/$userId/Views',
    );
    if (!outcome.report.ok || outcome.value == null) {
      throw PlaybackConnectionFailure(outcome.report);
    }
    final rawItems = _extractItemsList(outcome.value!);
    final mediaItems = [
      for (final raw in rawItems) _mapServerItemToMediaItem(raw),
    ];
    return _slicePage(mediaItems, offset: offset, limit: limit);
  }

  @override
  Future<MediaCatalogPage> browse({
    String? folderId,
    String? cursor,
    int limit = 50,
  }) async {
    if (limit <= 0) throw ArgumentError('limit must be positive');
    if (folderId == null || folderId.trim().isEmpty) {
      return discoverViews(cursor: cursor, limit: limit);
    }
    return _queryItemsPage(
      queryParams: {
        'ParentId': folderId.trim(),
        'Fields': 'ProviderIds,MediaSources,OriginalTitle,DateCreated',
      },
      cursor: cursor,
      limit: limit,
    );
  }

  @override
  Future<MediaCatalogPage> search(
    String query, {
    String? cursor,
    int limit = 50,
  }) async {
    if (limit <= 0) throw ArgumentError('limit must be positive');
    final trimmed = query.trim();
    if (trimmed.isEmpty) return const MediaCatalogPage(items: []);
    return _queryItemsPage(
      queryParams: {
        'SearchTerm': trimmed,
        'Recursive': 'true',
        'IncludeItemTypes': 'Series,Movie,Episode',
        'Fields': 'ProviderIds,MediaSources,OriginalTitle',
      },
      cursor: cursor,
      limit: limit,
    );
  }

  @override
  Future<MediaCatalogPage> listChanges({
    required DateTime since,
    String? folderId,
    String? cursor,
    int limit = 50,
  }) async {
    if (limit <= 0) throw ArgumentError('limit must be positive');
    return _queryItemsPage(
      queryParams: {
        'Recursive': 'true',
        'MinDateLastSaved': since.toUtc().toIso8601String(),
        'IncludeItemTypes': 'Episode,Movie',
        if (folderId != null && folderId.trim().isNotEmpty)
          'ParentId': folderId.trim(),
        'Fields': 'ProviderIds,MediaSources,OriginalTitle',
      },
      cursor: cursor,
      limit: limit,
    );
  }

  /// Scans library items into allowlisted [LibraryScanBatch]es and
  /// [LibrarySeriesRecord]s (zero 16MiB local hashes).
  Future<MediaServerScanResult> scanToBatches({
    required String scanSessionId,
    String? rootFolderId,
    int chunkSize = 100,
    void Function()? checkActive,
  }) async {
    final scan = RemoteScanBatchBuilder(checkActive);
    final root = rootFolderId?.trim() ?? '';
    final params = {
      'Recursive': 'true',
      'IncludeItemTypes': 'Series,Movie,Episode',
      if (root.isNotEmpty) 'ParentId': root,
      'Fields': 'ProviderIds,MediaSources,OriginalTitle',
    };
    (String?, String?)? principal;
    final allRaw = await scan.collectServerItems((offset, limit) async {
      var switched = false;
      try {
        return await _requestItems(params, offset, limit, allowSession: (active) {
          checkActive?.call();
          final current = (active.userId, active.serverId);
          switched = (principal ??= current) != current;
          return !switched;
        });
      } on PlaybackConnectionFailure catch (error) {
        if (offset == 0 || switched) rethrow;
        scan.incomplete(error.report.status);
        return null;
      }
    });

    final now = DateTime.now().toUtc();
    final seriesById = <String, LibrarySeriesRecord>{};
    final scanItems = <LibraryScanItem>[];

    for (final raw in allRaw) {
      final type = (raw['Type'] as String).toLowerCase();
      if (type == 'series') {
        final rawSeriesId = raw['Id'] as String;
        final name = raw['Name'] as String;
        final canonicalId = RemoteScanBatchBuilder.buildSeriesId(
          protocol: protocol,
          endpointId: endpoint.endpointId,
          stableSeriesKey: rawSeriesId,
        );
        seriesById[canonicalId] = LibrarySeriesRecord(
          canonicalId: canonicalId,
          displayTitle: name,
          originalTitle: raw['OriginalTitle'] as String?,
          coverUri: _buildPrimaryImageLocator(rawSeriesId, raw),
          externalIds: _extractExternalIds(raw['ProviderIds']),
          createdAt: now,
          updatedAt: now,
        );
      }
    }

    for (final raw in allRaw) {
      final type = (raw['Type'] as String).toLowerCase();
      if (type != 'episode' && type != 'movie') continue;
      final itemId = raw['Id'] as String;
      final name = raw['Name'] as String;

      final isMovie = type == 'movie';
      final rawSeriesId = isMovie ? itemId : ((raw['SeriesId'] as String?) ?? itemId);
      final seriesCanonicalId = RemoteScanBatchBuilder.buildSeriesId(
        protocol: protocol,
        endpointId: endpoint.endpointId,
        stableSeriesKey: rawSeriesId,
      );
      seriesById.putIfAbsent(
        seriesCanonicalId,
        () => LibrarySeriesRecord(
          canonicalId: seriesCanonicalId,
          displayTitle: isMovie
              ? name
              : ((raw['SeriesName'] as String?) ?? name),
          originalTitle: raw['OriginalTitle'] as String?,
          coverUri: _buildPrimaryImageLocator(rawSeriesId, raw),
          externalIds: _extractExternalIds(raw['ProviderIds']),
          createdAt: now,
          updatedAt: now,
        ),
      );

      final seasonNum = _nonNegativeInt(raw['ParentIndexNumber']);
      final epNum = _nonNegativeInt(raw['IndexNumber']);
      final isSpecial = seasonNum == 0;
      final episodeKey = RemoteScanBatchBuilder.buildEpisodeKey(
        seriesCanonicalId: seriesCanonicalId,
        fallbackItemId: itemId,
        seasonNumber: seasonNum,
        episodeNumber: epNum,
        isSpecial: isSpecial,
        isMovie: isMovie,
      );

      final mediaSources = _extractMediaSources(raw);
      final validation = DirectPlayValidator.evaluateItem(
        baseHttpUri: _baseHttpUri,
        itemId: itemId,
        mediaSources: mediaSources,
      );
      // A complete page can still omit playback capabilities. Never treat
      // a supplied but rejected URL or an explicit refusal as an omission.
      final missingCapabilities = raw['MediaSources'] == null ||
          raw['MediaSources'] is List && mediaSources.every((source) =>
              source is Map && !source.containsKey('SupportsDirectPlay') &&
              !source.containsKey('DirectStreamUrl') && !source.containsKey('TranscodingUrl') &&
              !source.containsKey('SupportsDirectStream'));

      final itemLocator = RemoteScanBatchBuilder.sanitizePublicLocator(
        DirectPlayValidator.resolveServerPath(_baseHttpUri, '/Items/$itemId'),
      );
      final ref = SourceItemRef(
        endpointId: endpoint.endpointId,
        providerItemId: itemId,
        kind: MediaSourceKind.privateCloud,
        locator: itemLocator,
        seriesCanonicalId: seriesCanonicalId,
        episodeKey: episodeKey,
      );
      final facts = SourceItemFacts(
        sourceKey: ref.key,
        availability: SourceItemAvailability.available,
        container: validation.container,
        videoWidth: validation.videoWidth,
        videoHeight: validation.videoHeight,
        bitrateBps: validation.bitrateBps,
        resolutionHint: validation.resolutionHint,
        fileSizeBytes: validation.fileSizeBytes,
        etag: validation.isValid ? validation.revision : null,
        directPlay: missingCapabilities ? null : validation.isValid,
        seasonNumber: seasonNum,
        episodeNumber: epNum,
        subtitles: validation.subtitles,
      );
      // A partial listing must not replace the duration of a trusted bookmark.
      final durationMs = scan.complete && root.isEmpty ? _ticksToMs(raw['RunTimeTicks']) : null;
      final metadata = EpisodeMetadataPatch(
        seriesCanonicalId: seriesCanonicalId,
        episodeKey: episodeKey,
        title: RemoteScanBatchBuilder.isSafeMetadataText(name) ? name : null,
        seasonNumber: seasonNum,
        episodeNumber: epNum,
        durationMs: durationMs,
      );
      scanItems.add((item: ref, facts: facts, metadata: metadata));
    }

    return scan.build(
      endpointId: endpoint.endpointId,
      scanSessionId: scanSessionId,
      series: seriesById.values,
      items: scanItems,
      chunkSize: chunkSize,
      wholeEndpoint: root.isEmpty,
    );
  }

  @override
  Future<List<RemoteSubtitleTrack>> listExternalSubtitles(
    SourceItemKey source,
  ) async {
    if (source.endpointId != endpoint.endpointId) {
      throw ArgumentError('Source belongs to another endpoint');
    }
    final outcome = await _fetchSingleItem(source.providerItemId);
    if (!outcome.report.ok) {
      throw PlaybackConnectionFailure(outcome.report);
    }
    final item = outcome.value;
    if (item == null) {
      throw PlaybackConnectionFailure(
        ConnectionReport(
          status: ConnectionStatus.notFound,
          serverName: _serverName,
        ),
      );
    }
    final tracks = <RemoteSubtitleTrack>[];
    final seenIds = <String>{};
    for (final rawSource in _extractMediaSources(item)) {
      if (rawSource is! Map<Object?, Object?>) continue;
      final sourceId = (rawSource['Id'] as String?) ?? source.providerItemId;
      for (final track in DirectPlayValidator.extractExternalSubtitles(
        mediaSourceId: sourceId,
        mediaStreams: rawSource['MediaStreams'],
      )) {
        if (seenIds.add(track.trackId)) tracks.add(track);
      }
    }
    return List<RemoteSubtitleTrack>.unmodifiable(tracks);
  }

  @override
  Future<SubtitleFetchDescriptor> describeSubtitle(
    SourceItemKey source,
    RemoteSubtitleTrack track,
  ) async {
    if (source.endpointId != endpoint.endpointId) {
      throw ArgumentError('Source belongs to another endpoint');
    }
    return SubtitleFetchDescriptor(
      sourceKey: source,
      track: track,
      requiresAuthentication: true,
    );
  }

  /// Resolves a transient authenticated request `(uri, headers)` for W2B
  /// `SecureExternalSubtitleLoader` inside the credential lifecycle.
  Future<T> withSubtitleRequest<T>(
    SourceItemKey source,
    RemoteSubtitleTrack track,
    FutureOr<T> Function(Uri uri, Map<String, String> headers) action,
  ) async {
    if (source.endpointId != endpoint.endpointId) {
      throw ArgumentError('Source belongs to another endpoint');
    }
    final outcome = await runSafeCredentialOperation<({T value})>(
      store: _credentialStore,
      endpoint: endpoint,
      serverName: _serverName,
      action: (cred) async {
        final session = await _ensureSession(cred);
        if (!session.report.ok || session.active == null) {
          return (report: session.report, value: null);
        }
        final itemRes = await _fetchItemWithSession(
          itemId: source.providerItemId,
          credential: session.active!,
        );
        if (!itemRes.report.ok) {
          return (report: itemRes.report, value: null);
        }
        final item = itemRes.item;
        if (item == null) {
          return (
            report: ConnectionReport(
              status: ConnectionStatus.notFound,
              serverName: _serverName,
            ),
            value: null,
          );
        }
        final subUri = _resolveSubtitleUri(
          itemId: source.providerItemId,
          item: item,
          track: track,
        );
        if (subUri == null) {
          return (
            report: ConnectionReport(
              status: ConnectionStatus.notFound,
              serverName: _serverName,
            ),
            value: null,
          );
        }
        final headers =
            itemRes.activeCred.mediaServerHeaders(deviceId: _deviceId);
        final result = await action(subUri, headers);
        return (
          report: ConnectionReport(
            status: ConnectionStatus.ok,
            serverName: _serverName,
          ),
          value: (value: result),
        );
      },
    );
    if (!outcome.report.ok || outcome.value == null) {
      throw PlaybackConnectionFailure(outcome.report);
    }
    return outcome.value!.value;
  }

  /// Fetches primary poster image bytes via authenticated header request.
  /// Returns `null` if the server responds 404, or throws
  /// [PlaybackConnectionFailure] on auth/network errors.
  Future<Uint8List?> fetchPrimaryImageBytes(
    String itemId, {
    int? maxWidth,
  }) async {
    final trimmedId = itemId.trim();
    if (trimmedId.isEmpty) return null;
    final baseUri = DirectPlayValidator.resolveServerPath(
      _baseHttpUri,
      '/Items/$trimmedId/Images/Primary',
    );
    if (baseUri == null) return null;
    final uri = maxWidth == null
        ? baseUri
        : baseUri.replace(queryParameters: {'maxWidth': '$maxWidth'});

    final outcome = await runSafeCredentialOperation<Uint8List?>(
      store: _credentialStore,
      endpoint: endpoint,
      serverName: _serverName,
      action: (cred) async {
        final session = await _ensureSession(cred);
        if (!session.report.ok || session.active == null) {
          return (report: session.report, value: null);
        }
        final (res, _) = await _getWithSession(
          session.active!,
          (active) => _transport.send(
            method: 'GET',
            uri: uri,
            serverName: _serverName,
            headers: active.mediaServerHeaders(deviceId: _deviceId),
          ),
        );
        if (res.report.status == ConnectionStatus.notFound) {
          return (
            report: ConnectionReport(
              status: ConnectionStatus.ok,
              serverName: _serverName,
            ),
            value: null,
          );
        }
        return (report: res.report, value: res.response?.bodyBytes);
      },
    );
    if (!outcome.report.ok) {
      throw PlaybackConnectionFailure(outcome.report);
    }
    return outcome.value;
  }

  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) async {
    if (item.providerId != endpoint.endpointId) {
      throw ArgumentError('Item belongs to another endpoint');
    }
    return _resolveDirectPlay(item.id);
  }

  @override
  Future<MediaOpenRequest> resolveSource(
    SourceItemRef item, {
    SourceItemFacts? expectedFacts,
    bool resuming = false,
  }) async {
    if (item.endpointId != endpoint.endpointId) {
      throw ArgumentError('Source belongs to another endpoint');
    }
    if (expectedFacts != null &&
        (expectedFacts.sourceKey != item.key || expectedFacts.directPlay == false)) {
      throw PlaybackConnectionFailure(ConnectionReport(status: ConnectionStatus.unsupported));
    }
    return _resolveDirectPlay(item.providerItemId, expectedFacts, resuming);
  }

  Future<MediaOpenRequest> _resolveDirectPlay(String itemId, [
    SourceItemFacts? expectedFacts,
    bool resuming = false,
  ]) async {
    final outcome = await runSafeCredentialOperation<MediaOpenRequest>(
      store: _credentialStore,
      endpoint: endpoint,
      serverName: _serverName,
      action: (cred) async {
        final session = await _ensureSession(cred);
        if (!session.report.ok || session.active == null) {
          return (report: session.report, value: null);
        }
        final itemRes = await _fetchItemWithSession(
          itemId: itemId,
          credential: session.active!,
        );
        if (!itemRes.report.ok) {
          return (report: itemRes.report, value: null);
        }
        final item = itemRes.item;
        if (item == null) {
          return (
            report: ConnectionReport(
              status: ConnectionStatus.notFound,
              serverName: _serverName,
            ),
            value: null,
          );
        }

        final sources = _extractMediaSources(item);
        final validation = DirectPlayValidator.evaluateItem(
          baseHttpUri: _baseHttpUri,
          itemId: itemId,
          mediaSources: sources,
          expectedRevision: expectedFacts?.etag,
          resuming: resuming,
        );
        final multiple = sources.length > 1 && (resuming || expectedFacts?.etag != null);
        final size = expectedFacts?.fileSizeBytes;
        final unsupported = ConnectionReport(status: ConnectionStatus.unsupported, serverName: _serverName);
        if (!validation.isValid || validation.streamUri == null ||
            size != null && size != validation.fileSizeBytes ||
            !validation.matchesTarget(validation.streamUri!, multiple: multiple)) {
          return (report: unsupported, value: null);
        }

        final headers =
            itemRes.activeCred.mediaServerHeaders(deviceId: _deviceId);
        final client = _createClient();
        try {
          final decision = await SafeRedirectGuard(
            client,
            timeout: _timeout,
          ).preflight(validation.streamUri!, headers: headers,
              matchesVersion: (uri) => validation.matchesTarget(uri, multiple: multiple));
          if (!decision.report.ok || decision.target == null) {
            return (report: decision.report, value: null);
          }
          if (!validation.matchesTarget(decision.target!, multiple: multiple)) {
            return (report: unsupported, value: null);
          }
          return (
            report: decision.report,
            value: MediaOpenRequest(
              uri: decision.target!.toString(),
              headers: decision.anonymous
                  ? const <String, String>{}
                  : Map<String, String>.unmodifiable(headers),
            ),
          );
        } finally {
          client.close();
        }
      },
    );
    if (!outcome.report.ok || outcome.value == null) {
      throw PlaybackConnectionFailure(outcome.report);
    }
    return outcome.value!;
  }

  Future<MediaCatalogPage> _queryItemsPage({
    required Map<String, String> queryParams,
    required String? cursor,
    required int limit,
  }) async {
    final token = RegExp(r'^(\d+):([a-f0-9]{16}):([a-f0-9]{16}):(\d+)$').firstMatch(cursor ?? '');
    final offset = int.tryParse(token?[1] ?? cursor ?? '') ?? 0;
    if (offset < 0) throw PlaybackConnectionFailure(_protocolError);
    final body = await _requestItems(queryParams, offset, limit);
    final rawItems = _extractItemsList(body);
    final total = _nonNegativeInt(body['TotalRecordCount']);

    // Only slice locally when the server supplied the whole table.
    final whole = rawItems.length > limit || (offset > 0 && rawItems.length == total);
    final page = whole ? rawItems.skip(offset).take(limit) : rawItems;
    final end = offset + page.length;
    String? nextCursor;
    if (whole || total != null) {
      final count = whole ? rawItems.length : total!;
      if (page.isNotEmpty && end < count) nextCursor = '$end';
    } else {
      final start = body['StartIndex'];
      if (start != null && start != offset) throw PlaybackConnectionFailure(_protocolError);
      if (page.length == limit) {
        final ids = page.map((row) => row['Id'] as String? ?? '').toList()..sort();
        final digest = RemoteScanBatchBuilder.safeHashId(jsonEncode(ids));
        if (digest == token?[2] || digest == token?[3]) {
          throw PlaybackConnectionFailure(_protocolError);
        }
        // Remember the previous page and a checkpoint at pages 1, 3, 7, ...
        // to stop repeating cycles without growing a list of IDs in the cursor.
        final number = (int.tryParse(token?[4] ?? '') ?? 0) + 1;
        final anchor = (number & (number + 1)) == 0 ? digest : token![3];
        nextCursor = '$end:$digest:$anchor:$number';
      }
    }

    return MediaCatalogPage(
      items: List<MediaItem>.unmodifiable(page.map(_mapServerItemToMediaItem)),
      nextCursor: nextCursor,
      hasMore: nextCursor != null,
    );
  }

  Future<Map<String, Object?>> _requestItems(
    Map<String, String> queryParams,
    int offset,
    int limit, {
    bool Function(RemoteCredentialPayload)? allowSession,
  }) async {
    final outcome = await _runAuthenticatedJson(
      buildPath: (userId) => '/Users/$userId/Items',
      allowSession: allowSession,
      queryParams: {
        ...queryParams,
        'StartIndex': '$offset',
        'Limit': '$limit',
      },
    );
    if (!outcome.report.ok || outcome.value == null) {
      throw PlaybackConnectionFailure(outcome.report);
    }
    return outcome.value!;
  }

  ConnectionReport get _protocolError => ConnectionReport(
    status: ConnectionStatus.protocolError,
    serverName: _serverName,
  );

  Future<CredentialOperationOutcome<Map<String, Object?>>>
      _runAuthenticatedJson({
    required String Function(String userId) buildPath,
    Map<String, String> queryParams = const {},
    bool Function(RemoteCredentialPayload)? allowSession,
  }) =>
          runSafeCredentialOperation<Map<String, Object?>>(
            store: _credentialStore,
            endpoint: endpoint,
            serverName: _serverName,
            action: (cred) async {
              final session = await _ensureSession(cred);
              if (!session.report.ok || session.active == null) {
                return (report: session.report, value: null);
              }
              final (result, _) = await _getWithSession(
                session.active!,
                (active) async {
                  if (allowSession != null && !allowSession(active)) {
                    return RemoteHttpResult(report: ConnectionReport(
                      status: ConnectionStatus.forbidden, serverName: _serverName,
                    ));
                  }
                  return _sendJsonGet(
                    buildPath(active.userId!),
                    queryParams: queryParams,
                    credential: active,
                  );
                },
              );
              if (!result.report.ok || result.response == null) {
                return (report: result.report, value: null);
              }
              final json =
                  MediaServerAuth.decodeJsonObject(result.response!.bodyBytes);
              if (json == null) {
                return (report: _protocolError, value: null);
              }
              return (report: result.report, value: json);
            },
          );

  /// Retry an authenticated GET at most once, rebuilding headers and any
  /// user-specific path with the renewed session inside the credential scope.
  Future<(RemoteHttpResult, RemoteCredentialPayload)> _getWithSession(
    RemoteCredentialPayload active,
    Future<RemoteHttpResult> Function(RemoteCredentialPayload) fetch,
  ) async {
    final result = await fetch(active);
    if (result.report.status != ConnectionStatus.authFailed ||
        !active.hasBasicCredentials) {
      return (result, active);
    }
    final refreshed = await MediaServerAuth.authenticateByName(
      transport: _transport,
      baseHttpUri: _baseHttpUri,
      serverName: _serverName,
      credential: active,
      deviceId: _deviceId,
      store: _credentialStore,
      credentialRef: endpoint.credentialRef,
    );
    final renewed = refreshed.updated;
    if (!refreshed.report.ok || renewed == null) return (result, active);
    return (await fetch(renewed), renewed);
  }

  Future<RemoteHttpResult> _sendJsonGet(
    String subPath, {
    required Map<String, String> queryParams,
    required RemoteCredentialPayload credential,
  }) async {
    final baseUri = DirectPlayValidator.resolveServerPath(_baseHttpUri, subPath);
    if (baseUri == null) {
      return RemoteHttpResult(report: _protocolError);
    }
    final uri = queryParams.isEmpty
        ? baseUri
        : baseUri.replace(queryParameters: queryParams);
    return _transport.send(
      method: 'GET',
      uri: uri,
      serverName: _serverName,
      headers: credential.mediaServerHeaders(deviceId: _deviceId),
    );
  }

  Future<({ConnectionReport report, RemoteCredentialPayload? active})>
      _ensureSession(RemoteCredentialPayload? cred) =>
          MediaServerAuth.ensureSession(
            transport: _transport,
            baseHttpUri: _baseHttpUri,
            serverName: _serverName,
            credential: cred,
            deviceId: _deviceId,
            store: _credentialStore,
            credentialRef: endpoint.credentialRef,
          );

  Future<CredentialOperationOutcome<Map<String, Object?>?>> _fetchSingleItem(
    String itemId,
  ) =>
      runSafeCredentialOperation<Map<String, Object?>?>(
        store: _credentialStore,
        endpoint: endpoint,
        serverName: _serverName,
        action: (cred) async {
          final session = await _ensureSession(cred);
          if (!session.report.ok || session.active == null) {
            return (report: session.report, value: null);
          }
          final res = await _fetchItemWithSession(
            itemId: itemId,
            credential: session.active!,
          );
          return (report: res.report, value: res.item);
        },
      );

  Future<
      ({
        ConnectionReport report,
        Map<String, Object?>? item,
        RemoteCredentialPayload activeCred,
      })> _fetchItemWithSession({
    required String itemId,
    required RemoteCredentialPayload credential,
  }) async {
    Future<RemoteHttpResult> fetch(RemoteCredentialPayload cred) =>
        _sendJsonGet(
          '/Users/${cred.userId!}/Items',
          queryParams: {
            'Ids': itemId,
            'Recursive': 'true',
            'Fields': 'ProviderIds,MediaSources,OriginalTitle',
          },
          credential: cred,
        );

    final (result, active) = await _getWithSession(credential, fetch);
    if (!result.report.ok || result.response == null) {
      return (report: result.report, item: null, activeCred: active);
    }
    final json = MediaServerAuth.decodeJsonObject(result.response!.bodyBytes);
    if (json == null) {
      return (report: _protocolError, item: null, activeCred: active);
    }
    final items = _extractItemsList(json);
    final match = items.cast<Map<String, Object?>?>().firstWhere(
          (it) => it?['Id'] == itemId,
          orElse: () => null,
        );
    return (report: result.report, item: match, activeCred: active);
  }

  Uri? _resolveSubtitleUri({
    required String itemId,
    required Map<String, Object?> item,
    required RemoteSubtitleTrack track,
  }) {
    final sep = track.trackId.lastIndexOf(':');
    if (sep <= 0) return null;
    final targetSourcePrefix = track.trackId.substring(0, sep);
    final targetIndex = int.tryParse(track.trackId.substring(sep + 1));
    if (targetIndex == null || targetIndex < 0) return null;

    for (final rawSource in _extractMediaSources(item)) {
      if (rawSource is! Map<Object?, Object?>) continue;
      final sourceId = (rawSource['Id'] as String?) ?? itemId;
      final sanitizedSource = sourceId.replaceAll(RegExp(r'[^a-zA-Z0-9_.-]'), '_');
      if (sanitizedSource != targetSourcePrefix) continue;

      final streams = rawSource['MediaStreams'];
      if (streams is! List<Object?>) continue;
      for (final rawStream in streams) {
        if (rawStream is! Map<Object?, Object?>) continue;
        if (rawStream['Index'] != targetIndex) continue;
        final deliveryUrl = rawStream['DeliveryUrl'] as String?;
        final Uri? resolved;
        if (deliveryUrl != null && deliveryUrl.trim().isNotEmpty) {
          resolved = DirectPlayValidator.resolveServerPath(
            _baseHttpUri,
            deliveryUrl,
          );
        } else {
          resolved = DirectPlayValidator.resolveServerPath(
            _baseHttpUri,
            '/Videos/$itemId/$sourceId/Subtitles/$targetIndex/Stream.${track.format}',
          );
        }
        if (resolved == null || resolved.origin != _baseHttpUri.origin) {
          return null;
        }
        // Strip any server-supplied api_key / token query param (M2-R05).
        if (!resolved.hasQuery) return resolved;
        final safeParams = Map<String, String>.from(resolved.queryParameters)
          ..removeWhere((k, _) {
            final lower = k.toLowerCase();
            return lower == 'api_key' ||
                lower == 'token' ||
                lower == 'x-emby-token';
          });
        return resolved.replace(
          queryParameters: safeParams.isEmpty ? null : safeParams,
        );
      }
    }
    return null;
  }

  MediaItem _mapServerItemToMediaItem(Map<String, Object?> raw) {
    final id = (raw['Id'] as String?) ?? '';
    final name = (raw['Name'] as String?) ?? id;
    final type = (raw['Type'] as String?) ?? '';
    final lowerType = type.toLowerCase();
    final isDir = lowerType == 'collectionfolder' ||
        lowerType == 'folder' ||
        lowerType == 'series' ||
        lowerType == 'season';

    final externalIds = _extractExternalIds(raw['ProviderIds']);
    final bangumiId = int.tryParse(externalIds['bangumi'] ?? '');
    final tmdbId = int.tryParse(externalIds['tmdb'] ?? '');
    final durationMs = _ticksToMs(raw['RunTimeTicks']);
    final seasonNum = _nonNegativeInt(raw['ParentIndexNumber']);
    final epNum = _nonNegativeInt(raw['IndexNumber']);

    final seriesId = lowerType == 'episode'
        ? ((raw['SeriesId'] as String?) ?? id)
        : id;
    final seriesCanonicalId = RemoteScanBatchBuilder.buildSeriesId(
      protocol: protocol,
      endpointId: endpoint.endpointId,
      stableSeriesKey: seriesId,
    );
    final mediaSources = _extractMediaSources(raw);
    final validation = (!isDir && mediaSources.isNotEmpty)
        ? DirectPlayValidator.evaluateItem(
            baseHttpUri: _baseHttpUri,
            itemId: id,
            mediaSources: mediaSources,
          )
        : null;

    final imageTags = raw['ImageTags'];
    final primaryTag = imageTags is Map<Object?, Object?>
        ? imageTags['Primary'] as String?
        : null;

    MediaEpisodeIdentity? episodeIdentity;
    if (lowerType == 'episode' || lowerType == 'movie') {
      final isMovie = lowerType == 'movie';
      final seriesTitle =
          isMovie ? name : ((raw['SeriesName'] as String?) ?? name);
      final epKey = RemoteScanBatchBuilder.buildEpisodeKey(
        seriesCanonicalId: seriesCanonicalId,
        fallbackItemId: id,
        seasonNumber: seasonNum,
        episodeNumber: epNum,
        isSpecial: seasonNum == 0,
        isMovie: isMovie,
      );
      episodeIdentity = MediaEpisodeIdentity(
        episodeKey: epKey,
        series: MediaIdentity(
          canonicalId: seriesCanonicalId,
          title: seriesTitle,
          bangumiId: bangumiId,
          tmdbId: tmdbId,
          coverUri: _buildPrimaryImageLocator(seriesId, raw),
          externalIds: externalIds,
          librarySeriesId: seriesCanonicalId,
        ),
        episodeIndex: epNum ?? 1,
        episodeNumber: epNum,
        episodeTitle: name,
      );
    }

    final locator = RemoteScanBatchBuilder.sanitizePublicLocator(
          DirectPlayValidator.resolveServerPath(_baseHttpUri, '/Items/$id'),
        ) ??
        '';

    return MediaItem(
      id: id,
      providerId: endpoint.endpointId,
      kind: MediaSourceKind.privateCloud,
      displayTitle: name,
      locator: locator,
      duration: durationMs == null ? null : Duration(milliseconds: durationMs),
      episodeIdentity: episodeIdentity,
      metadata: <String, String>{
        'type': type,
        'isDirectory': isDir ? 'true' : 'false',
        if (raw['CollectionType'] is String)
          'collectionType': raw['CollectionType'] as String,
        if (raw['SeriesId'] is String) 'seriesId': raw['SeriesId'] as String,
        if (raw['SeriesName'] is String)
          'seriesName': raw['SeriesName'] as String,
        if (seasonNum != null) 'seasonNumber': '$seasonNum',
        if (epNum != null) 'episodeNumber': '$epNum',
        if (primaryTag != null && primaryTag.isNotEmpty)
          'primaryImageTag': primaryTag,
        if (validation != null) 'directPlay': '${validation.isValid}',
        if (externalIds['bangumi'] != null)
          'bangumiId': externalIds['bangumi']!,
        if (externalIds['tmdb'] != null) 'tmdbId': externalIds['tmdb']!,
      },
    );
  }

  String? _buildPrimaryImageLocator(
    String itemId,
    Map<String, Object?> raw,
  ) {
    final imageTags = raw['ImageTags'];
    final hasPrimary = imageTags is Map<Object?, Object?> &&
        imageTags['Primary'] is String &&
        (imageTags['Primary'] as String).isNotEmpty;
    if (!hasPrimary) return null;
    return RemoteScanBatchBuilder.sanitizePublicLocator(
      DirectPlayValidator.resolveServerPath(
        _baseHttpUri,
        '/Items/$itemId/Images/Primary',
      ),
    );
  }

  static List<Map<String, Object?>> _extractItemsList(
    Map<String, Object?> payload,
  ) {
    final raw = payload['Items'];
    if (raw is! List<Object?>) return const [];
    return [
      for (final entry in raw)
        if (entry is Map<Object?, Object?>) entry.cast<String, Object?>(),
    ];
  }

  static List<Object?> _extractMediaSources(Map<String, Object?> item) {
    final raw = item['MediaSources'];
    return raw is List<Object?> ? raw : const [];
  }

  static Map<String, String> _extractExternalIds(Object? raw) {
    if (raw is! Map<Object?, Object?>) return const {};
    final ids = <String, String>{};
    raw.forEach((key, value) {
      if (key is! String || value == null) return;
      final k = key.trim().toLowerCase();
      final v = value.toString().trim();
      if (k.isEmpty || v.isEmpty) return;
      if (RemoteScanBatchBuilder.isSafeMetadataText(k) &&
          RemoteScanBatchBuilder.isSafeMetadataText(v)) {
        ids[k] = v;
      }
    });
    return Map<String, String>.unmodifiable(ids);
  }

  static int? _ticksToMs(Object? raw) {
    if (raw is int && raw >= 0) return raw ~/ 10000;
    if (raw is num && raw.isFinite && raw >= 0) return raw.toInt() ~/ 10000;
    return null;
  }

  static int? _nonNegativeInt(Object? raw) {
    if (raw is int && raw >= 0) return raw;
    if (raw is num && raw.isFinite && raw >= 0) return raw.toInt();
    return null;
  }

  static MediaCatalogPage _slicePage(
    List<MediaItem> items, {
    required int offset,
    required int limit,
  }) {
    if (offset < 0 || offset >= items.length) {
      return const MediaCatalogPage(items: []);
    }
    final end = (offset + limit).clamp(0, items.length);
    return MediaCatalogPage(
      items: List<MediaItem>.unmodifiable(items.sublist(offset, end)),
      nextCursor: end < items.length ? '$end' : null,
      hasMore: end < items.length,
    );
  }
}
