import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import '../../../quality/vela_http_client_factory.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../../../storage/index.dart';
import '../auth/playback_auth_session.dart';
import '../auth/safe_redirect_guard.dart';
import '../common/remote_credentials.dart';
import '../common/remote_http_transport.dart';
import '../common/remote_scan_batch_builder.dart';
import 'webdav_path.dart';
import 'webdav_propfind_parser.dart';

typedef WebdavScanResult = ({
  List<LibrarySeriesRecord> series,
  List<LibraryScanBatch> batches,
  LibraryScanCompletion completion,
  int videoCount,
});

typedef _WebdavVideo = ({
  WebdavEntry entry,
  MediaItem item,
  List<RemoteSubtitleTrack> subtitles,
});

/// WebDAV protocol adapter implementing [RemoteMediaSourceAdapter],
/// [RemoteCatalogCapabilities], and [ExternalSubtitleProvider].
final class WebdavMediaSourceAdapter
    implements
        RemoteMediaSourceAdapter,
        RemoteCatalogCapabilities,
        ExternalSubtitleProvider {
  WebdavMediaSourceAdapter({
    required this.endpoint,
    this._credentialStore,
    http.Client Function()? createClient,
    this._timeout = const Duration(seconds: 8),
  }) : _createClient = createClient ?? VelaHttpClientFactory.privateMedia,
       _httpBaseUri = WebdavPath.toHttpBaseUri(endpoint.baseUri) {
    if (endpoint.kind != MediaSourceKind.privateCloud ||
        (endpoint.protocol != null &&
            endpoint.protocol != MediaSourceProtocol.webdav)) {
      throw const FormatException('Invalid WebDAV endpoint protocol');
    }
    _transport = RemoteHttpTransport(
      createClient: _createClient,
      timeout: _timeout,
    );
  }

  static const _propfindBody =
      '<?xml version="1.0" encoding="utf-8"?>'
      '<d:propfind xmlns:d="DAV:"><d:allprop/></d:propfind>';

  static const _videoExtensions = <String>{
    '.mkv',
    '.mp4',
    '.mov',
    '.avi',
    '.webm',
    '.m2ts',
    '.ts',
    '.flv',
    '.m4v',
  };

  static const _subtitleExtensions = <String>{
    '.ass',
    '.ssa',
    '.srt',
    '.vtt',
  };

  @override
  final MediaSourceEndpoint endpoint;

  final CredentialStore? _credentialStore;
  final http.Client Function() _createClient;
  final Duration _timeout;
  final Uri _httpBaseUri;
  late final RemoteHttpTransport _transport;

  @override
  String get providerId => endpoint.endpointId;

  @override
  String get displayName => endpoint.displayName;

  @override
  MediaSourceKind get kind => endpoint.kind;

  @override
  bool get supportsSearch => endpoint.supportsSearch;

  @override
  bool get supportsIncrementalListing => true;

  @override
  Future<T> withEndpointCredential<T>(
    FutureOr<T> Function(Uint8List? bytes) action,
  ) =>
      withEndpointCredentialBytes(_credentialStore, endpoint, action);

  @override
  Future<bool> testConnection() async => (await testConnectionReport()).ok;

  @override
  Future<ConnectionReport> testConnectionReport() async {
    final stopwatch = Stopwatch()..start();
    final outcome = await runSafeCredentialOperation<void>(
      store: _credentialStore,
      endpoint: endpoint,
      serverName: 'WebDAV',
      action: (cred) async {
        final result = await _propfind(const [], depth: '0', credential: cred);
        return (report: result.report, value: null);
      },
    );
    stopwatch.stop();
    return ConnectionReport(
      status: outcome.report.status,
      serverName: 'WebDAV',
      latencyMs: stopwatch.elapsedMilliseconds,
    );
  }

  Future<ConnectionReport> probeOptions() async {
    final outcome = await runSafeCredentialOperation<void>(
      store: _credentialStore,
      endpoint: endpoint,
      serverName: 'WebDAV',
      action: (cred) async {
        final result = await _transport.send(
          method: 'OPTIONS',
          uri: _httpBaseUri,
          serverName: 'WebDAV',
          headers: _authHeaders(cred),
          expectedStatuses: const {200, 204},
        );
        return (report: result.report, value: null);
      },
    );
    return outcome.report;
  }

  @override
  Future<MediaCatalogPage> discoverViews({
    String? cursor,
    int limit = 50,
  }) =>
      browse(folderId: '/', cursor: cursor, limit: limit);

  @override
  Future<MediaCatalogPage> browse({
    String? folderId,
    String? cursor,
    int limit = 50,
  }) async {
    if (limit <= 0) throw ArgumentError('limit must be positive');
    final segments = _resolveFolderSegments(folderId);
    final entries = await _listDirectory(segments);
    final items = _buildMediaItemsForDirectory(entries);
    return _paginateItems(items, cursor: cursor, limit: limit);
  }

  @override
  Future<MediaCatalogPage> search(
    String query, {
    String? cursor,
    int limit = 50,
  }) async {
    if (limit <= 0) throw ArgumentError('limit must be positive');
    final needle = query.trim().toLowerCase();
    if (!supportsSearch || needle.isEmpty) {
      return const MediaCatalogPage(items: []);
    }
    final all = await _walkVideos(const [], maxDepth: 8);
    final matched = [
      for (final found in all)
        if (found.item.displayTitle.toLowerCase().contains(needle)) found.item,
    ];
    return _paginateItems(matched, cursor: cursor, limit: limit);
  }

  @override
  Future<MediaCatalogPage> listChanges({
    required DateTime since,
    String? folderId,
    String? cursor,
    int limit = 50,
  }) async {
    if (limit <= 0) throw ArgumentError('limit must be positive');
    final segments = _resolveFolderSegments(folderId);
    final all = await _walkVideos(segments, maxDepth: 16);
    final utcSince = since.toUtc();
    final changed = [
      for (final found in all)
        if (found.entry.modifiedAt == null ||
            !found.entry.modifiedAt!.isBefore(utcSince))
          found.item,
    ];
    return _paginateItems(changed, cursor: cursor, limit: limit);
  }

  /// Recursively scans directories via `PROPFIND Depth: 1` (zero 16MiB hashes)
  /// and produces allowlisted [LibraryScanBatch]es + [LibraryScanCompletion].
  Future<WebdavScanResult> scanToBatches({
    required String scanSessionId,
    String? rootFolderId,
    int maxDepth = 16,
    int chunkSize = 100,
  }) async {
    final segments = _resolveFolderSegments(rootFolderId);
    final discovered =
        await _walkVideos(segments, maxDepth: maxDepth, fullScan: true);
    final now = DateTime.now().toUtc();
    final seriesById = <String, LibrarySeriesRecord>{};
    final scanItems = <LibraryScanItem>[];

    for (final found in discovered) {
      final entry = found.entry;
      final claims = MediaTitleSanitizer.parseFilename(entry.name);
      final parentSegs = entry.segments.length > 1
          ? entry.segments.sublist(0, entry.segments.length - 1)
          : const <String>[];
      final parentPath = WebdavPath.joinSegments(parentSegs);
      final seriesId = RemoteScanBatchBuilder.buildSeriesId(
        protocol: MediaSourceProtocol.webdav,
        endpointId: endpoint.endpointId,
        stableSeriesKey: parentPath,
      );
      final seriesTitle = _deriveSeriesTitle(
        parentSegs: parentSegs,
        claims: claims,
      );
      seriesById.putIfAbsent(
        seriesId,
        () => LibrarySeriesRecord(
          canonicalId: seriesId,
          displayTitle: seriesTitle,
          createdAt: now,
          updatedAt: now,
        ),
      );

      final providerItemId =
          WebdavPath.encodeProviderItemId(entry.relativePath);
      final epNum =
          claims.episodeNumber != null && claims.episodeNumber! > 0 && !claims.isSpecialOrExtra
              ? claims.episodeNumber
              : null;
      final seasonNum = claims.seasonNumber;
      final episodeKey = RemoteScanBatchBuilder.buildEpisodeKey(
        seriesCanonicalId: seriesId,
        fallbackItemId: providerItemId,
        seasonNumber: seasonNum,
        episodeNumber: epNum,
        isSpecial: claims.isSpecialOrExtra,
      );

      final requestUri = WebdavPath.buildRequestUri(
        _httpBaseUri,
        entry.segments,
      );
      final publicLocator =
          RemoteScanBatchBuilder.sanitizePublicLocator(requestUri);
      final ref = SourceItemRef(
        endpointId: endpoint.endpointId,
        providerItemId: providerItemId,
        kind: MediaSourceKind.privateCloud,
        locator: publicLocator,
        seriesCanonicalId: seriesId,
        episodeKey: episodeKey,
      );
      final container = _extensionWithoutDot(entry.name);
      final facts = SourceItemFacts(
        sourceKey: ref.key,
        availability: SourceItemAvailability.available,
        container: container,
        resolutionHint: claims.claimedResolution,
        fileSizeBytes: entry.sizeBytes,
        modifiedAt: entry.modifiedAt,
        etag: _safeEtag(entry.etag),
        directPlay: true,
        seasonNumber: seasonNum,
        episodeNumber: epNum,
        subtitles: found.subtitles,
      );
      final metadata = EpisodeMetadataPatch(
        seriesCanonicalId: seriesId,
        episodeKey: episodeKey,
        title: _safeTitle(entry.name),
        seasonNumber: seasonNum,
        episodeNumber: epNum,
      );
      scanItems.add((item: ref, facts: facts, metadata: metadata));
    }

    return (
      series: List<LibrarySeriesRecord>.unmodifiable(seriesById.values),
      batches: RemoteScanBatchBuilder.buildBatches(
        endpointId: endpoint.endpointId,
        scanSessionId: scanSessionId,
        items: scanItems,
        chunkSize: chunkSize,
      ),
      completion: RemoteScanBatchBuilder.buildCompletion(
        endpointId: endpoint.endpointId,
        scanSessionId: scanSessionId,
      ),
      videoCount: scanItems.length,
    );
  }

  @override
  Future<List<RemoteSubtitleTrack>> listExternalSubtitles(
    SourceItemKey source,
  ) async {
    if (source.endpointId != endpoint.endpointId) {
      throw ArgumentError('Source belongs to another endpoint');
    }
    final videoSegments =
        WebdavPath.decodeIdentifierToSegments(source.providerItemId);
    if (videoSegments.isEmpty) return const [];
    final parentSegments = videoSegments.sublist(0, videoSegments.length - 1);
    final entries = await _listDirectory(parentSegments);
    final videoEntry = entries.cast<WebdavEntry?>().firstWhere(
          (e) =>
              e != null &&
              !e.isDirectory &&
              e.relativePath == WebdavPath.joinSegments(videoSegments),
          orElse: () => null,
        );
    final videoName = videoEntry?.name ?? videoSegments.last;
    return _matchSiblingSubtitles(videoName, entries);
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
      requiresAuthentication: endpoint.credentialRef != null,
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
    final subSegments = WebdavPath.decodeIdentifierToSegments(track.trackId);
    final subUri = WebdavPath.buildRequestUri(_httpBaseUri, subSegments);
    return withEndpointCredential((bytes) async {
      final cred = bytes == null || bytes.isEmpty
          ? null
          : RemoteCredentialPayload.fromBytes(bytes);
      return action(subUri, _authHeaders(cred));
    });
  }

  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) async {
    if (item.providerId != endpoint.endpointId) {
      throw ArgumentError('Item belongs to another endpoint');
    }
    final segments = _resolveItemSegments(
      providerItemId: item.id,
      locator: item.locator,
    );
    return _resolveSegmentsToOpenRequest(segments);
  }

  @override
  Future<MediaOpenRequest> resolveSource(SourceItemRef item) async {
    if (item.endpointId != endpoint.endpointId) {
      throw ArgumentError('Source belongs to another endpoint');
    }
    final segments = _resolveItemSegments(
      providerItemId: item.providerItemId,
      locator: item.locator,
    );
    return _resolveSegmentsToOpenRequest(segments);
  }

  /// Probes HTTP byte-range support (`GET` with `Range: bytes=start-end`).
  Future<RemoteHttpResponse> probeRange(
    SourceItemRef item, {
    int start = 0,
    int? end,
  }) async {
    if (item.endpointId != endpoint.endpointId) {
      throw ArgumentError('Source belongs to another endpoint');
    }
    if (start < 0 || (end != null && end < start)) {
      throw ArgumentError('Invalid byte range');
    }
    final segments = _resolveItemSegments(
      providerItemId: item.providerItemId,
      locator: item.locator,
    );
    final uri = WebdavPath.buildRequestUri(_httpBaseUri, segments);
    final rangeHeader = 'bytes=$start-${end ?? ''}';

    final outcome = await runSafeCredentialOperation<RemoteHttpResponse>(
      store: _credentialStore,
      endpoint: endpoint,
      serverName: 'WebDAV',
      action: (cred) async {
        final result = await _transport.send(
          method: 'GET',
          uri: uri,
          serverName: 'WebDAV',
          headers: _authHeaders(cred),
          rangeHeader: rangeHeader,
          expectedStatuses: const {200, 206},
        );
        return (report: result.report, value: result.response);
      },
    );
    if (!outcome.report.ok || outcome.value == null) {
      throw PlaybackConnectionFailure(outcome.report);
    }
    return outcome.value!;
  }

  /// Performs an authenticated `HEAD` probe on a WebDAV resource.
  Future<RemoteHttpResponse> headItem(SourceItemRef item) async {
    if (item.endpointId != endpoint.endpointId) {
      throw ArgumentError('Source belongs to another endpoint');
    }
    final segments = _resolveItemSegments(
      providerItemId: item.providerItemId,
      locator: item.locator,
    );
    final uri = WebdavPath.buildRequestUri(_httpBaseUri, segments);
    final outcome = await runSafeCredentialOperation<RemoteHttpResponse>(
      store: _credentialStore,
      endpoint: endpoint,
      serverName: 'WebDAV',
      action: (cred) async {
        final result = await _transport.send(
          method: 'HEAD',
          uri: uri,
          serverName: 'WebDAV',
          headers: _authHeaders(cred),
          expectedStatuses: const {200},
        );
        return (report: result.report, value: result.response);
      },
    );
    if (!outcome.report.ok || outcome.value == null) {
      throw PlaybackConnectionFailure(outcome.report);
    }
    return outcome.value!;
  }

  /// Performs a full `GET` read of a WebDAV resource (useful for small files/verification).
  Future<RemoteHttpResponse> getItem(SourceItemRef item) async {
    if (item.endpointId != endpoint.endpointId) {
      throw ArgumentError('Source belongs to another endpoint');
    }
    final segments = _resolveItemSegments(
      providerItemId: item.providerItemId,
      locator: item.locator,
    );
    final uri = WebdavPath.buildRequestUri(_httpBaseUri, segments);
    final outcome = await runSafeCredentialOperation<RemoteHttpResponse>(
      store: _credentialStore,
      endpoint: endpoint,
      serverName: 'WebDAV',
      action: (cred) async {
        final result = await _transport.send(
          method: 'GET',
          uri: uri,
          serverName: 'WebDAV',
          headers: _authHeaders(cred),
          expectedStatuses: const {200},
        );
        return (report: result.report, value: result.response);
      },
    );
    if (!outcome.report.ok || outcome.value == null) {
      throw PlaybackConnectionFailure(outcome.report);
    }
    return outcome.value!;
  }

  Future<MediaOpenRequest> _resolveSegmentsToOpenRequest(
    List<String> segments,
  ) async {
    final targetUri = WebdavPath.buildRequestUri(_httpBaseUri, segments);
    final outcome = await runSafeCredentialOperation<MediaOpenRequest>(
      store: _credentialStore,
      endpoint: endpoint,
      serverName: 'WebDAV',
      action: (cred) async {
        final headers = _authHeaders(cred);
        final client = _createClient();
        try {
          final decision = await SafeRedirectGuard(
            client,
            timeout: _timeout,
          ).preflight(targetUri, headers: headers);
          if (!decision.report.ok || decision.target == null) {
            return (report: decision.report, value: null);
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

  Future<List<WebdavEntry>> _listDirectory(
    List<String> segments, {
    bool fullScan = false,
  }) async {
    final outcome = await runSafeCredentialOperation<List<WebdavEntry>>(
      store: _credentialStore,
      endpoint: endpoint,
      serverName: 'WebDAV',
      action: (cred) => _propfind(segments, depth: '1', credential: cred),
    );
    if (!outcome.report.ok || outcome.value == null) {
      throw PlaybackConnectionFailure(outcome.report);
    }
    final entries = outcome.value!;
    if (fullScan && entries.any((entry) => !entry.resourceTypeKnown)) {
      throw PlaybackConnectionFailure(ConnectionReport(
        status: ConnectionStatus.protocolError, serverName: 'WebDAV',
      ));
    }
    final selfPath = WebdavPath.joinSegments(segments);
    return entries.where((entry) => entry.relativePath != selfPath).toList();
  }

  Future<CredentialOperationOutcome<List<WebdavEntry>>> _propfind(
    List<String> segments, {
    required String depth,
    required RemoteCredentialPayload? credential,
  }) async {
    final uri =
        WebdavPath.buildRequestUri(_httpBaseUri, segments, isDirectory: true);
    final result = await _transport.send(
      method: 'PROPFIND',
      uri: uri,
      serverName: 'WebDAV',
      headers: {
        ..._authHeaders(credential),
        'Depth': depth,
        'Content-Type': 'application/xml; charset=utf-8',
      },
      bodyText: _propfindBody,
      expectedStatuses: const {207, 200},
    );
    if (!result.report.ok || result.response == null) {
      return (report: result.report, value: null);
    }
    final parsed = WebdavPropfindParser.parseMultistatus(
      result.response!.bodyText,
      baseHttpUri: _httpBaseUri,
    );
    return (report: result.report, value: parsed);
  }

  Future<List<_WebdavVideo>> _walkVideos(
    List<String> rootSegments, {
    required int maxDepth,
    bool fullScan = false,
  }) async {
    final results = <_WebdavVideo>[];
    final visitedDirs = <String>{};
    final queue = Queue<({List<String> segments, int depth})>()
      ..add((segments: rootSegments, depth: 0));

    while (queue.isNotEmpty) {
      final current = queue.removeFirst();
      final relPath = WebdavPath.joinSegments(current.segments);
      if (!visitedDirs.add(relPath)) continue;

      final entries = await _listDirectory(current.segments, fullScan: fullScan);
      entries.sort(
        (a, b) => RemoteScanBatchBuilder.naturalCompare(a.name, b.name),
      );
      for (final entry in entries) {
        if (entry.isDirectory) {
          if (current.depth < maxDepth) {
            queue.add((segments: entry.segments, depth: current.depth + 1));
          }
        } else if (_isVideoFile(entry.name)) {
          final subs = _matchSiblingSubtitles(entry.name, entries);
          final item = _toMediaItem(entry, subtitles: subs);
          results.add((entry: entry, item: item, subtitles: subs));
        }
      }
    }
    return results;
  }

  List<MediaItem> _buildMediaItemsForDirectory(List<WebdavEntry> entries) {
    final dirs = entries.where((e) => e.isDirectory).toList()
      ..sort((a, b) => RemoteScanBatchBuilder.naturalCompare(a.name, b.name));
    final videos = entries.where((e) => !e.isDirectory && _isVideoFile(e.name)).toList()
      ..sort((a, b) => RemoteScanBatchBuilder.naturalCompare(a.name, b.name));

    return [
      for (final dir in dirs) _toMediaItem(dir),
      for (final video in videos)
        _toMediaItem(
          video,
          subtitles: _matchSiblingSubtitles(video.name, entries),
        ),
    ];
  }

  MediaItem _toMediaItem(
    WebdavEntry entry, {
    List<RemoteSubtitleTrack> subtitles = const [],
  }) {
    final uri = WebdavPath.buildRequestUri(
      _httpBaseUri,
      entry.segments,
      isDirectory: entry.isDirectory,
    );
    final locator = RemoteScanBatchBuilder.sanitizePublicLocator(uri) ?? '';
    return MediaItem(
      id: WebdavPath.encodeProviderItemId(entry.relativePath),
      providerId: endpoint.endpointId,
      kind: MediaSourceKind.privateCloud,
      displayTitle: entry.name,
      locator: locator,
      metadata: <String, String>{
        'isDirectory': entry.isDirectory ? 'true' : 'false',
        'relativePath': entry.relativePath,
        if (entry.sizeBytes != null) 'sizeBytes': '${entry.sizeBytes}',
        if (entry.etag != null) 'etag': entry.etag!,
        if (subtitles.isNotEmpty) 'subtitleCount': '${subtitles.length}',
      },
    );
  }

  List<RemoteSubtitleTrack> _matchSiblingSubtitles(
    String videoFileName,
    List<WebdavEntry> directoryEntries,
  ) {
    final videoStem = p.basenameWithoutExtension(videoFileName);
    final lowerStem = videoStem.toLowerCase();
    final tracks = <RemoteSubtitleTrack>[];
    for (final entry in directoryEntries) {
      if (entry.isDirectory) continue;
      final ext = p.extension(entry.name).toLowerCase();
      if (!_subtitleExtensions.contains(ext)) continue;
      final subStem = p.basenameWithoutExtension(entry.name);
      final lowerSubStem = subStem.toLowerCase();
      if (lowerSubStem != lowerStem && !lowerSubStem.startsWith('$lowerStem.')) {
        continue;
      }
      final trackId = WebdavPath.encodeSubtitleTrackId(entry.relativePath);
      final format = ext.substring(1);
      final language = WebdavPath.inferSubtitleLanguage(videoStem, subStem);
      tracks.add(
        RemoteSubtitleTrack(
          trackId: trackId,
          format: format,
          language: language,
          label: _safeTitle(entry.name),
        ),
      );
    }
    return List.unmodifiable(tracks);
  }

  MediaCatalogPage _paginateItems(
    List<MediaItem> items, {
    required String? cursor,
    required int limit,
  }) {
    final offset = cursor == null ? 0 : (int.tryParse(cursor) ?? 0);
    if (offset < 0 || offset >= items.length) {
      return const MediaCatalogPage(items: []);
    }
    final end = (offset + limit).clamp(0, items.length);
    final hasMore = end < items.length;
    return MediaCatalogPage(
      items: List<MediaItem>.unmodifiable(items.sublist(offset, end)),
      nextCursor: hasMore ? '$end' : null,
      hasMore: hasMore,
    );
  }

  List<String> _resolveFolderSegments(String? folderId) {
    if (folderId == null || folderId.trim().isEmpty || folderId.trim() == '/') {
      return const [];
    }
    final trimmed = folderId.trim();
    if (trimmed.startsWith('dav:') || trimmed.startsWith('davsub:')) {
      return WebdavPath.decodeIdentifierToSegments(trimmed);
    }
    return WebdavPath.normalizeSegments(trimmed);
  }

  List<String> _resolveItemSegments({
    required String providerItemId,
    String? locator,
  }) {
    if (providerItemId.startsWith('dav:') ||
        providerItemId.startsWith('davsub:') ||
        providerItemId.startsWith('/')) {
      return WebdavPath.decodeIdentifierToSegments(providerItemId);
    }
    if (locator != null && locator.trim().isNotEmpty) {
      return WebdavPath.decodeHrefToRelativeSegments(_httpBaseUri, locator);
    }
    throw const FormatException('Unresolvable WebDAV item identifier');
  }

  Map<String, String> _authHeaders(RemoteCredentialPayload? credential) {
    final basic = credential?.basicAuthHeader();
    if (basic == null) return const {};
    return <String, String>{'Authorization': basic};
  }

  static bool _isVideoFile(String fileName) =>
      _videoExtensions.contains(p.extension(fileName).toLowerCase());

  static String? _extensionWithoutDot(String fileName) {
    final ext = p.extension(fileName).toLowerCase();
    if (ext.length <= 1) return null;
    final clean = ext.substring(1);
    return RemoteScanBatchBuilder.isSafeMetadataText(clean) ? clean : null;
  }

  static final RegExp _nonTitleEpisodeMarker = RegExp(
    r'^(?:\d{1,4}(?:v\d+)?|'
    r'(?:ep?|episode|ova|oad|sp|ncop|nced|pv|cm|s\d{1,2}e\d{1,4})[\s._-]?\d*(?:v\d+)?|'
    r'第\s*[\d零〇一二三四五六七八九十百兩两]+\s*[话話集回])$',
    caseSensitive: false,
  );

  static final RegExp _seasonDirectorySegment = RegExp(
    r'^(?:season[\s._-]*\d{1,2}|s\d{1,2}|'
    r'\d{1,2}(?:st|nd|rd|th)\s+season|'
    r'第\s*[\d零〇一二三四五六七八九十百兩两]+\s*[季期部]|'
    r'cour[\s._-]*\d{1,2})$',
    caseSensitive: false,
  );

  static final RegExp _specialDirectorySegment = RegExp(
    r'^(?:sp|sps|special|specials|ova|oad|extra|extras|bonus|'
    r'ncop|nced|pv|cm|menu|特典|映像特典|番外|特别篇|特別篇)$',
    caseSensitive: false,
  );

  static String _deriveSeriesTitle({
    required List<String> parentSegs,
    required FilenameMediaClaims claims,
  }) {
    final cleaned = claims.cleanSeriesTitle.trim();
    final needsParentFallback =
        cleaned.isEmpty || _nonTitleEpisodeMarker.hasMatch(cleaned);
    if (needsParentFallback && parentSegs.isNotEmpty) {
      String? fallbackDir;
      for (var i = parentSegs.length - 1; i >= 0; i--) {
        final seg = parentSegs[i].trim();
        if (seg.isEmpty) continue;
        fallbackDir ??= seg;
        if (_seasonDirectorySegment.hasMatch(seg) ||
            _specialDirectorySegment.hasMatch(seg)) {
          continue;
        }
        final dirTitle = MediaTitleSanitizer.parseFilename(seg)
            .cleanSeriesTitle
            .trim();
        if (dirTitle.isNotEmpty && !_nonTitleEpisodeMarker.hasMatch(dirTitle)) {
          return dirTitle;
        }
        return seg;
      }
      if (fallbackDir != null) {
        final dirTitle = MediaTitleSanitizer.parseFilename(fallbackDir)
            .cleanSeriesTitle
            .trim();
        return dirTitle.isNotEmpty ? dirTitle : fallbackDir;
      }
    }
    if (cleaned.isNotEmpty) return cleaned;
    return claims.rawFileName;
  }

  static String? _safeEtag(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final trimmed = raw.trim();
    return RemoteScanBatchBuilder.isSafeMetadataText(trimmed) ? trimmed : null;
  }

  static String? _safeTitle(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    return RemoteScanBatchBuilder.isSafeMetadataText(trimmed) ? trimmed : null;
  }
}
