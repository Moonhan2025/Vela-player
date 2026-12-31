import 'package:vela_core/vela_core.dart';

import '../auth/safe_redirect_guard.dart';
import 'remote_scan_batch_builder.dart';

final class DirectPlayValidationResult {
  const DirectPlayValidationResult({
    required this.isValid,
    this.mediaSourceId,
    this.streamUri,
    this.container,
    this.videoWidth,
    this.videoHeight,
    this.bitrateBps,
    this.resolutionHint,
    this.fileSizeBytes,
    this.subtitles = const [],
    this.rejectionReason,
  });

  final bool isValid;
  final String? mediaSourceId;
  final Uri? streamUri;
  final String? container;
  final int? videoWidth;
  final int? videoHeight;
  final int? bitrateBps;
  final String? resolutionHint;
  final int? fileSizeBytes;
  final List<RemoteSubtitleTrack> subtitles;
  final String? rejectionReason;

  String? get revision {
    final id = mediaSourceId;
    return id == null || id.isEmpty
        ? null
        : 'ms1-${RemoteScanBatchBuilder.safeHashId(id, hexLength: 64)}';
  }

  bool matchesTarget(Uri target, {required bool multiple}) {
    final ids = target.queryParametersAll.entries
        .where((e) => e.key.toLowerCase() == 'mediasourceid')
        .expand((e) => e.value);
    if (ids.isEmpty) return !multiple;
    return ids.length == 1 && ids.single == mediaSourceId;
  }
}

/// M2-R06 strict Direct Play validator for Emby and Jellyfin MediaSources.
///
/// Rejects:
/// - `SupportsDirectPlay != true` (even when `static=true` or `SupportsDirectStream=true`)
/// - HLS / DASH / transcoding endpoints (`/master.m3u8`, `.m3u8`, `.mpd`, `/transcode`)
/// - Any transcoding, bitrate-capping, remux, or subtitle burn-in query parameters
/// - Cross-origin `DirectStreamUrl`, HTTPS->HTTP downgrade, or URLs carrying secrets
abstract final class DirectPlayValidator {
  static const _forbiddenQueryKeys = <String>{
    'videocodec',
    'audiocodec',
    'transcodingprotocol',
    'transcodingcontainer',
    'maxstreamingbitrate',
    'videobitrate',
    'audiobitrate',
    'maxwidth',
    'maxheight',
    'framerate',
    'maxframerate',
    'profile',
    'level',
    'subtitlemethod',
    'transcodereasons',
    'breakonnonkeyframe',
    'segmentcontainer',
    'minsegments',
    'audiochannels',
    'maxaudiochannels',
    'enablemjpeg',
    'copytimestamps',
    'h264-level',
    'h264-profile',
    'hevc-level',
    'hevc-profile',
    'deinterlace',
  };

  /// Resolves a server-returned relative or root-relative path against [baseUri]
  /// while preserving any base path prefix (such as `/emby` or `/jellyfin`).
  static Uri? resolveServerPath(Uri baseUri, String rawPath) {
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.contains('://')) {
      return Uri.tryParse(trimmed);
    }
    if (trimmed.startsWith('/')) {
      final basePath = baseUri.path.endsWith('/') && baseUri.path.length > 1
          ? baseUri.path.substring(0, baseUri.path.length - 1)
          : (baseUri.path == '/' ? '' : baseUri.path);
      final rawUri = Uri.tryParse(trimmed);
      if (rawUri == null) return null;
      final path = rawUri.path;
      final normalizedPath = (basePath.isNotEmpty &&
              path != basePath &&
              !path.startsWith('$basePath/'))
          ? '$basePath$path'
          : path;
      final querySuffix = rawUri.hasQuery ? '?${rawUri.query}' : '';
      final fragmentSuffix = rawUri.hasFragment ? '#${rawUri.fragment}' : '';
      return Uri.tryParse('${baseUri.origin}$normalizedPath$querySuffix$fragmentSuffix');
    }
    final baseWithSlash = baseUri.path.endsWith('/')
        ? baseUri
        : baseUri.replace(path: '${baseUri.path}/');
    return baseWithSlash.resolve(trimmed);
  }

  /// Preserve the first valid source for fresh discovery. A pinned version
  /// must match uniquely. A legacy resume cannot choose between valid cuts.
  static DirectPlayValidationResult evaluateItem({
    required Uri baseHttpUri,
    required String itemId,
    required List<Object?> mediaSources,
    String? expectedRevision,
    bool resuming = false,
  }) {
    if (mediaSources.isEmpty) {
      return const DirectPlayValidationResult(
        isValid: false,
        rejectionReason: 'no_media_sources',
      );
    }

    DirectPlayValidationResult? firstFailure;
    DirectPlayValidationResult? selected;
    for (final raw in mediaSources) {
      if (raw is! Map<Object?, Object?>) continue;
      final result = evaluateMediaSource(
        baseHttpUri: baseHttpUri,
        itemId: itemId,
        mediaSource: raw,
      );
      if (expectedRevision != null && result.revision != expectedRevision) continue;
      if (!result.isValid) {
        if (expectedRevision != null) return result;
        firstFailure ??= result;
      } else if (expectedRevision == null && !resuming) {
        return result;
      } else if (selected != null) {
        return const DirectPlayValidationResult(isValid: false, rejectionReason: 'ambiguous_source');
      } else {
        selected = result;
      }
    }

    return selected ?? firstFailure ??
        const DirectPlayValidationResult(
          isValid: false,
          rejectionReason: 'no_media_sources',
        );
  }

  static DirectPlayValidationResult evaluateMediaSource({
    required Uri baseHttpUri,
    required String itemId,
    required Map<Object?, Object?> mediaSource,
  }) {
    final sourceId = mediaSource['Id'] is String
        ? (mediaSource['Id'] as String).trim()
        : null;
    final container = _safeMetaString(mediaSource['Container'] as String?);
    final fileSize = _nonNegativeInt(mediaSource['Size']);
    final streams = mediaSource['MediaStreams'];
    final videoInfo = _extractVideoStreamInfo(streams);
    final subtitles = extractExternalSubtitles(
      mediaSourceId: sourceId ?? itemId,
      mediaStreams: streams,
    );

    DirectPlayValidationResult fail(String reason) => DirectPlayValidationResult(
      isValid: false,
      mediaSourceId: sourceId,
      container: container,
      videoWidth: videoInfo.width,
      videoHeight: videoInfo.height,
      bitrateBps: videoInfo.bitrate ?? _nonNegativeInt(mediaSource['Bitrate']),
      resolutionHint:
          RemoteScanBatchBuilder.resolutionHintFromHeight(videoInfo.height),
      fileSizeBytes: fileSize,
      subtitles: subtitles,
      rejectionReason: reason,
    );

    // M2-R06: SupportsDirectPlay must be explicitly true. Static=true alone
    // must never authorize playback.
    if (mediaSource['SupportsDirectPlay'] != true) {
      return fail('supports_direct_play_false');
    }

    final rawDirectUrl = mediaSource['DirectStreamUrl'];
    final Uri? candidateUri;
    if (rawDirectUrl is String && rawDirectUrl.trim().isNotEmpty) {
      candidateUri = resolveServerPath(baseHttpUri, rawDirectUrl);
    } else {
      final path = resolveServerPath(baseHttpUri, '/Videos/$itemId/stream');
      candidateUri = path?.replace(
        queryParameters: <String, String>{
          'static': 'true',
          if (sourceId != null && sourceId.isNotEmpty) 'mediaSourceId': sourceId,
        },
      );
    }

    if (candidateUri == null || !SafeRedirectGuard.accepts(candidateUri, const {})) {
      return fail('unsafe_stream_url');
    }
    if (baseHttpUri.scheme == 'https' && candidateUri.scheme != 'https') {
      return fail('tls_downgrade');
    }
    if (candidateUri.origin != baseHttpUri.origin) {
      return fail('cross_origin_stream_url');
    }

    final lowerPath = candidateUri.path.toLowerCase();
    if (lowerPath.endsWith('.m3u8') ||
        lowerPath.endsWith('.mpd') ||
        lowerPath.contains('/master.m3u8') ||
        lowerPath.contains('/main.m3u8') ||
        lowerPath.contains('/transcode') ||
        lowerPath.contains('/hls/')) {
      return fail('transcode_path');
    }

    for (final entry in candidateUri.queryParametersAll.entries) {
      final key = entry.key.toLowerCase();
      if (key == 'static') {
        if (entry.value.any((v) => v.toLowerCase() == 'false')) {
          return fail('static_false');
        }
        continue;
      }
      if (key == 'subtitlemethod') {
        return fail('subtitle_burn_in');
      }
      if (_forbiddenQueryKeys.contains(key)) {
        return fail('transcode_query_param');
      }
    }

    return DirectPlayValidationResult(
      isValid: true,
      mediaSourceId: sourceId,
      streamUri: candidateUri,
      container: container,
      videoWidth: videoInfo.width,
      videoHeight: videoInfo.height,
      bitrateBps: videoInfo.bitrate ?? _nonNegativeInt(mediaSource['Bitrate']),
      resolutionHint:
          RemoteScanBatchBuilder.resolutionHintFromHeight(videoInfo.height),
      fileSizeBytes: fileSize,
      subtitles: subtitles,
    );
  }

  static List<RemoteSubtitleTrack> extractExternalSubtitles({
    required String mediaSourceId,
    required Object? mediaStreams,
  }) {
    if (mediaStreams is! List<Object?>) return const [];
    final tracks = <RemoteSubtitleTrack>[];
    for (final raw in mediaStreams) {
      if (raw is! Map<Object?, Object?>) continue;
      if ((raw['Type'] as String?)?.toLowerCase() != 'subtitle') continue;
      final isExternal = raw['IsExternal'] == true ||
          (raw['DeliveryMethod'] as String?)?.toLowerCase() == 'external';
      if (!isExternal) continue;

      final index = raw['Index'];
      if (index is! int || index < 0) continue;
      final format = _normalizeSubtitleFormat(
        codec: raw['Codec'] as String?,
        deliveryUrl: raw['DeliveryUrl'] as String?,
      );
      if (format == null) continue;

      final trackId = _safeTrackId(mediaSourceId, index);
      final language = _safeMetaString(raw['Language'] as String?);
      final label = _safeMetaString(
        (raw['DisplayTitle'] as String?) ?? (raw['Title'] as String?),
      );
      final isForced = raw['IsForced'] == true;

      try {
        tracks.add(
          RemoteSubtitleTrack(
            trackId: trackId,
            format: format,
            language: language,
            label: label,
            isForced: isForced,
          ),
        );
      } on FormatException {
        // Skip malformed/unsafe subtitle metadata without breaking discovery.
      }
    }
    return List.unmodifiable(tracks);
  }

  static String _safeTrackId(String mediaSourceId, int index) {
    final cleaned = mediaSourceId.replaceAll(RegExp(r'[^a-zA-Z0-9_.-]'), '_');
    return '$cleaned:$index';
  }

  static String? _normalizeSubtitleFormat({
    String? codec,
    String? deliveryUrl,
  }) {
    final lowerCodec = codec?.trim().toLowerCase();
    if (lowerCodec == 'subrip' || lowerCodec == 'srt') return 'srt';
    if (lowerCodec == 'ass') return 'ass';
    if (lowerCodec == 'ssa') return 'ssa';
    if (lowerCodec == 'webvtt' || lowerCodec == 'vtt') return 'vtt';
    if (deliveryUrl != null) {
      final path = deliveryUrl.split('?').first.toLowerCase();
      for (final ext in const ['ass', 'ssa', 'srt', 'vtt']) {
        if (path.endsWith('.$ext')) return ext;
      }
    }
    return null;
  }

  static ({int? width, int? height, int? bitrate}) _extractVideoStreamInfo(
    Object? mediaStreams,
  ) {
    if (mediaStreams is! List<Object?>) {
      return (width: null, height: null, bitrate: null);
    }
    for (final raw in mediaStreams) {
      if (raw is! Map<Object?, Object?>) continue;
      if ((raw['Type'] as String?)?.toLowerCase() != 'video') continue;
      return (
        width: _nonNegativeInt(raw['Width']),
        height: _nonNegativeInt(raw['Height']),
        bitrate: _nonNegativeInt(raw['BitRate']),
      );
    }
    return (width: null, height: null, bitrate: null);
  }

  static int? _nonNegativeInt(Object? raw) {
    if (raw is int && raw >= 0) return raw;
    if (raw is num && raw.isFinite && raw >= 0) return raw.toInt();
    return null;
  }

  static String? _safeMetaString(String? raw) {
    if (raw == null) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    return RemoteScanBatchBuilder.isSafeMetadataText(trimmed) ? trimmed : null;
  }
}
