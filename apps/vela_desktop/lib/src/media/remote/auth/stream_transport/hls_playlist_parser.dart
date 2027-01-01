import 'dart:convert';
import 'dart:io';

import 'hls_playlist.dart';
import 'request_context.dart';
import 'transport_client.dart';
import 'transport_types.dart';

final class _PendingVariant {
  const _PendingVariant({
    required this.bandwidth,
    this.averageBandwidth,
    this.resolution,
    this.codecs,
    this.frameRate,
    this.audioGroup,
    this.subtitleGroup,
  });

  final int bandwidth;
  final int? averageBandwidth;
  final String? resolution;
  final String? codecs;
  final double? frameRate;
  final String? audioGroup;
  final String? subtitleGroup;
}

Never _hlsFail(HlsPlaylistError reason, {String? detail}) =>
    throw HlsPlaylistException(reason, detail: detail);

abstract final class HlsPlaylistParser {
  static HlsPlaylist parse(
    String text, {
    required Uri baseUri,
    Set<String>? allowedHosts,
    bool allowPublicHttps = false,
    HlsPlaylistLimits limits = const HlsPlaylistLimits(),
  }) {
    final baseScheme = baseUri.scheme.toLowerCase();
    if ((baseScheme != 'http' && baseScheme != 'https') ||
        baseUri.host.isEmpty ||
        baseUri.userInfo.isNotEmpty ||
        baseUri.hasFragment) {
      _hlsFail(HlsPlaylistError.invalidUri);
    }
    final Set<String>? allowed = allowedHosts
        ?.map((host) => host.trim().toLowerCase())
        .toSet();
    var source = text;
    if (source.startsWith('\uFEFF')) source = source.substring(1);
    if (source.isEmpty) _hlsFail(HlsPlaylistError.invalidHeader);
    final rawLines = source.split('\n');
    if (rawLines.length > limits.maxLines) {
      _hlsFail(HlsPlaylistError.tooManyLines);
    }
    final controlPattern = RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]');
    final lines = <String>[];
    for (final raw in rawLines) {
      final line = raw.endsWith('\r') ? raw.substring(0, raw.length - 1) : raw;
      if (line.length > limits.maxLineLength) {
        _hlsFail(HlsPlaylistError.lineTooLong);
      }
      if (controlPattern.hasMatch(line)) {
        _hlsFail(HlsPlaylistError.invalidEncoding);
      }
      lines.add(line);
    }
    if (lines.isEmpty || lines.first != '#EXTM3U') {
      _hlsFail(HlsPlaylistError.invalidHeader);
    }

    HlsPlaylistKind? kind;
    void mark(HlsPlaylistKind value) {
      if (kind == null) {
        kind = value;
      } else if (kind != value) {
        _hlsFail(HlsPlaylistError.wrongPlaylistKind);
      }
    }

    int? version;
    int? targetDuration;
    var mediaSequence = 0;
    var endList = false;
    final variants = <HlsVariant>[];
    final renditions = <HlsMediaRendition>[];
    final segments = <HlsSegment>[];
    final initSections = <HlsInitSection>[];
    final keys = <HlsKey>[];
    final variantKeys = <String>{};
    double? pendingDuration;
    String? pendingTitle;
    var pendingDiscontinuity = false;
    HlsByteRange? pendingByteRange;
    HlsKey? activeKey;
    HlsInitSection? activeMap;
    _PendingVariant? pendingVariant;

    void addVariant(HlsVariant variant) {
      if (variants.length >= limits.maxVariants) {
        _hlsFail(HlsPlaylistError.tooManyVariants);
      }
      final key = _hlsUriKey(variant.uri);
      if (key == _hlsUriKey(baseUri)) {
        _hlsFail(HlsPlaylistError.playlistLoop);
      }
      if (!variantKeys.add(key)) {
        _hlsFail(HlsPlaylistError.duplicateVariant);
      }
      variants.add(variant);
    }

    for (var index = 1; index < lines.length; index++) {
      final line = lines[index];
      if (line.isEmpty) continue;
      if (line.startsWith('#EXT')) {
        final colon = line.indexOf(':');
        final name = colon == -1 ? line : line.substring(0, colon);
        final value = colon == -1 ? '' : line.substring(colon + 1);
        switch (name) {
          case '#EXTINF':
            mark(HlsPlaylistKind.media);
            if (pendingDuration != null) {
              _hlsFail(HlsPlaylistError.danglingTag);
            }
            final comma = value.indexOf(',');
            if (comma < 0) _hlsFail(HlsPlaylistError.invalidDuration);
            final durationText = value.substring(0, comma).trim();
            if (!RegExp(r'^[0-9]+(?:\.[0-9]+)?$').hasMatch(durationText)) {
              _hlsFail(HlsPlaylistError.invalidDuration);
            }
            final duration = double.tryParse(durationText);
            if (duration == null || !duration.isFinite || duration <= 0) {
              _hlsFail(HlsPlaylistError.invalidDuration);
            }
            pendingDuration = duration;
            final title = value.substring(comma + 1);
            pendingTitle = title.isEmpty ? null : title;
            break;
          case '#EXT-X-VERSION':
            version = _parseHlsInt(value.trim(), allowZero: false);
            break;
          case '#EXT-X-TARGETDURATION':
            mark(HlsPlaylistKind.media);
            targetDuration = _parseHlsInt(value.trim(), allowZero: false);
            break;
          case '#EXT-X-MEDIA-SEQUENCE':
            mark(HlsPlaylistKind.media);
            mediaSequence = _parseHlsInt(value.trim(), allowZero: true);
            break;
          case '#EXT-X-PLAYLIST-TYPE':
            mark(HlsPlaylistKind.media);
            if (value.trim().toUpperCase() != 'VOD') {
              _hlsFail(HlsPlaylistError.notVod);
            }
            break;
          case '#EXT-X-ALLOW-CACHE':
            mark(HlsPlaylistKind.media);
            final allowCache = value.trim().toUpperCase();
            if (allowCache != 'YES' && allowCache != 'NO') {
              _hlsFail(HlsPlaylistError.invalidAttribute);
            }
            break;
          case '#EXT-X-ENDLIST':
            mark(HlsPlaylistKind.media);
            if (value.trim().isNotEmpty) {
              _hlsFail(HlsPlaylistError.invalidAttribute);
            }
            endList = true;
            break;
          case '#EXT-X-INDEPENDENT-SEGMENTS':
            if (value.trim().isNotEmpty) {
              _hlsFail(HlsPlaylistError.invalidAttribute);
            }
            break;
          case '#EXT-X-DISCONTINUITY':
            mark(HlsPlaylistKind.media);
            if (value.trim().isNotEmpty) {
              _hlsFail(HlsPlaylistError.invalidAttribute);
            }
            pendingDiscontinuity = true;
            break;
          case '#EXT-X-DISCONTINUITY-SEQUENCE':
            mark(HlsPlaylistKind.media);
            _parseHlsInt(value.trim(), allowZero: true);
            break;
          case '#EXT-X-BYTERANGE':
            mark(HlsPlaylistKind.media);
            pendingByteRange = _parseHlsByteRange(value.trim());
            break;
          case '#EXT-X-KEY':
            mark(HlsPlaylistKind.media);
            final key = _parseHlsKey(
              value,
              baseUri,
              allowed,
              limits,
              allowPublicHttps: allowPublicHttps,
            );
            if (keys.length >= limits.maxKeys) {
              _hlsFail(HlsPlaylistError.tooManyKeys);
            }
            keys.add(key);
            activeKey = key.method == HlsKeyMethod.none ? null : key;
            break;
          case '#EXT-X-MAP':
            mark(HlsPlaylistKind.media);
            final map = _parseHlsMap(
              value,
              baseUri,
              allowed,
              limits,
              allowPublicHttps: allowPublicHttps,
            );
            if (initSections.length >= limits.maxInitSections) {
              _hlsFail(HlsPlaylistError.tooManyInitSections);
            }
            initSections.add(map);
            activeMap = map;
            break;
          case '#EXT-X-PROGRAM-DATE-TIME':
            mark(HlsPlaylistKind.media);
            if (value.trim().isEmpty) {
              _hlsFail(HlsPlaylistError.invalidAttribute);
            }
            break;
          case '#EXT-X-STREAM-INF':
            mark(HlsPlaylistKind.master);
            if (pendingVariant != null) {
              _hlsFail(HlsPlaylistError.danglingTag);
            }
            pendingVariant = _parseHlsVariantAttrs(_parseHlsAttributes(value));
            break;
          case '#EXT-X-I-FRAME-STREAM-INF':
            mark(HlsPlaylistKind.master);
            final frameAttrs = _parseHlsAttributes(value);
            final framePending = _parseHlsVariantAttrs(frameAttrs);
            final frameRawUri = frameAttrs['URI'];
            if (frameRawUri == null || frameRawUri.isEmpty) {
              _hlsFail(HlsPlaylistError.invalidAttribute);
            }
            final frameUri = _resolveHlsUri(
              frameRawUri,
              baseUri,
              allowed,
              limits,
              allowPublicHttps: allowPublicHttps,
            );
            addVariant(
              HlsVariant(
                uri: frameUri,
                bandwidth: framePending.bandwidth,
                averageBandwidth: framePending.averageBandwidth,
                resolution: framePending.resolution,
                codecs: framePending.codecs,
                frameRate: framePending.frameRate,
                audioGroup: framePending.audioGroup,
                subtitleGroup: framePending.subtitleGroup,
                isIFrameOnly: true,
              ),
            );
            break;
          case '#EXT-X-MEDIA':
            mark(HlsPlaylistKind.master);
            final mediaAttrs = _parseHlsAttributes(value);
            final mediaTypeRaw = mediaAttrs['TYPE'];
            if (mediaTypeRaw == null) {
              _hlsFail(HlsPlaylistError.invalidAttribute);
            }
            final mediaType = switch (mediaTypeRaw) {
              'AUDIO' => HlsRenditionType.audio,
              'VIDEO' => HlsRenditionType.video,
              'SUBTITLES' => HlsRenditionType.subtitles,
              'CLOSED-CAPTIONS' => HlsRenditionType.closedCaptions,
              _ => _hlsFail(HlsPlaylistError.invalidAttribute),
            };
            final mediaGroupId = mediaAttrs['GROUP-ID'];
            final mediaName = mediaAttrs['NAME'];
            if (mediaGroupId == null ||
                mediaGroupId.isEmpty ||
                mediaName == null ||
                mediaName.isEmpty) {
              _hlsFail(HlsPlaylistError.invalidAttribute);
            }
            final mediaRawUri = mediaAttrs['URI'];
            if (mediaType == HlsRenditionType.closedCaptions &&
                mediaRawUri != null) {
              _hlsFail(HlsPlaylistError.invalidAttribute);
            }
            final mediaUri = mediaRawUri == null
                ? null
                : _resolveHlsUri(
                    mediaRawUri,
                    baseUri,
                    allowed,
                    limits,
                    allowPublicHttps: allowPublicHttps,
                  );
            bool mediaFlag(String key) {
              final raw = mediaAttrs[key];
              if (raw == null) return false;
              if (raw == 'YES') return true;
              if (raw == 'NO') return false;
              _hlsFail(HlsPlaylistError.invalidAttribute);
            }
            final rendition = HlsMediaRendition(
              type: mediaType,
              groupId: mediaGroupId,
              name: mediaName,
              language: mediaAttrs['LANGUAGE'],
              uri: mediaUri,
              isDefault: mediaFlag('DEFAULT'),
              autoselect: mediaFlag('AUTOSELECT'),
              forced: mediaFlag('FORCED'),
            );
            if (renditions.length >= limits.maxRenditions) {
              _hlsFail(HlsPlaylistError.tooManyRenditions);
            }
            renditions.add(rendition);
            break;
          default:
            // RFC 8216 requires clients to ignore unrecognized #EXT tags.
            break;
        }
        continue;
      }
      if (line.startsWith('#')) continue;
      if (pendingVariant != null) {
        mark(HlsPlaylistKind.master);
        final pending = pendingVariant;
        pendingVariant = null;
        final uri = _resolveHlsUri(
          line,
          baseUri,
          allowed,
          limits,
          allowPublicHttps: allowPublicHttps,
        );
        addVariant(
          HlsVariant(
            uri: uri,
            bandwidth: pending.bandwidth,
            averageBandwidth: pending.averageBandwidth,
            resolution: pending.resolution,
            codecs: pending.codecs,
            frameRate: pending.frameRate,
            audioGroup: pending.audioGroup,
            subtitleGroup: pending.subtitleGroup,
          ),
        );
        continue;
      }
      if (pendingDuration != null) {
        mark(HlsPlaylistKind.media);
        final duration = pendingDuration;
        final title = pendingTitle;
        var byteRange = pendingByteRange;
        final discontinuity = pendingDiscontinuity;
        pendingDuration = null;
        pendingTitle = null;
        pendingByteRange = null;
        pendingDiscontinuity = false;
        final uri = _resolveHlsUri(
          line,
          baseUri,
          allowed,
          limits,
          allowPublicHttps: allowPublicHttps,
        );
        if (byteRange != null && byteRange.offset == null) {
          final previous = segments.lastOrNull;
          final prior = previous?.byteRange;
          if (previous?.uri != uri || prior == null || prior.offset == null) {
            _hlsFail(HlsPlaylistError.invalidByteRange);
          }
          byteRange = HlsByteRange(
            length: byteRange.length,
            offset: prior.offset! + prior.length,
          );
        }
        if (segments.length >= limits.maxSegments) {
          _hlsFail(HlsPlaylistError.tooManySegments);
        }
        segments.add(
          HlsSegment(
            uri: uri,
            durationSeconds: duration,
            title: title,
            byteRange: byteRange,
            discontinuity: discontinuity,
            key: activeKey,
            initSection: activeMap,
            sequence: mediaSequence + segments.length,
          ),
        );
        continue;
      }
      _hlsFail(HlsPlaylistError.unexpectedUri);
    }

    if (pendingDuration != null || pendingVariant != null) {
      _hlsFail(HlsPlaylistError.danglingTag);
    }
    if (kind == null) _hlsFail(HlsPlaylistError.emptyPlaylist);
    if (kind == HlsPlaylistKind.master) {
      if (variants.isEmpty) _hlsFail(HlsPlaylistError.emptyPlaylist);
      return HlsPlaylist(
        kind: HlsPlaylistKind.master,
        baseUri: baseUri,
        version: version,
        variants: List<HlsVariant>.unmodifiable(variants),
        renditions: List<HlsMediaRendition>.unmodifiable(renditions),
      );
    }
    if (targetDuration == null) {
      _hlsFail(HlsPlaylistError.missingTargetDuration);
    }
    if (!endList) _hlsFail(HlsPlaylistError.notVod);
    if (segments.isEmpty) _hlsFail(HlsPlaylistError.emptyPlaylist);
    return HlsPlaylist(
      kind: HlsPlaylistKind.media,
      baseUri: baseUri,
      version: version,
      targetDuration: targetDuration,
      mediaSequence: mediaSequence,
      isVod: true,
      segments: List<HlsSegment>.unmodifiable(segments),
      initSections: List<HlsInitSection>.unmodifiable(initSections),
      keys: List<HlsKey>.unmodifiable(keys),
      endList: true,
    );
  }
}

String _hlsUriKey(Uri uri) {
  final query = uri.hasQuery ? '?${uri.query}' : '';
  return '${uri.origin}${uri.path}$query';
}

int _parseHlsInt(String raw, {required bool allowZero}) {
  if (!RegExp(r'^[0-9]+$').hasMatch(raw)) {
    _hlsFail(HlsPlaylistError.invalidAttribute);
  }
  final value = int.tryParse(raw);
  if (value == null || (!allowZero && value <= 0)) {
    _hlsFail(HlsPlaylistError.invalidAttribute);
  }
  return value;
}

Map<String, String> _parseHlsAttributes(String input) {
  final attrs = <String, String>{};
  var index = 0;
  final length = input.length;
  while (index < length) {
    while (index < length &&
        (input.codeUnitAt(index) == 0x20 || input.codeUnitAt(index) == 0x09)) {
      index++;
    }
    if (index >= length) break;
    final keyStart = index;
    while (index < length) {
      final code = input.codeUnitAt(index);
      if ((code >= 0x41 && code <= 0x5a) ||
          (code >= 0x30 && code <= 0x39) ||
          code == 0x2d) {
        index++;
      } else {
        break;
      }
    }
    if (index == keyStart) {
      _hlsFail(HlsPlaylistError.invalidAttribute);
    }
    final key = input.substring(keyStart, index);
    if (attrs.containsKey(key)) {
      _hlsFail(HlsPlaylistError.invalidAttribute);
    }
    while (index < length && input.codeUnitAt(index) == 0x20) {
      index++;
    }
    if (index >= length || input.codeUnitAt(index) != 0x3d) {
      _hlsFail(HlsPlaylistError.invalidAttribute);
    }
    index++;
    while (index < length && input.codeUnitAt(index) == 0x20) {
      index++;
    }
    if (index >= length) {
      _hlsFail(HlsPlaylistError.invalidAttribute);
    }
    String value;
    if (input.codeUnitAt(index) == 0x22) {
      index++;
      final start = index;
      while (index < length && input.codeUnitAt(index) != 0x22) {
        final code = input.codeUnitAt(index);
        if (code < 0x20 || code == 0x7f) {
          _hlsFail(HlsPlaylistError.invalidAttribute);
        }
        index++;
      }
      if (index >= length) {
        _hlsFail(HlsPlaylistError.invalidAttribute);
      }
      value = input.substring(start, index);
      index++;
      while (index < length && input.codeUnitAt(index) == 0x20) {
        index++;
      }
      if (index < length && input.codeUnitAt(index) != 0x2c) {
        _hlsFail(HlsPlaylistError.invalidAttribute);
      }
    } else {
      final start = index;
      while (index < length && input.codeUnitAt(index) != 0x2c) {
        final code = input.codeUnitAt(index);
        if (code < 0x20 || code == 0x7f) {
          _hlsFail(HlsPlaylistError.invalidAttribute);
        }
        index++;
      }
      value = input.substring(start, index).trim();
      if (value.isEmpty) {
        _hlsFail(HlsPlaylistError.invalidAttribute);
      }
    }
    attrs[key] = value;
    if (index < length) {
      if (input.codeUnitAt(index) != 0x2c) {
        _hlsFail(HlsPlaylistError.invalidAttribute);
      }
      index++;
      if (index >= length) {
        _hlsFail(HlsPlaylistError.invalidAttribute);
      }
    }
  }
  return attrs;
}

_PendingVariant _parseHlsVariantAttrs(Map<String, String> attrs) {
  final bandwidthRaw = attrs['BANDWIDTH'];
  if (bandwidthRaw == null) {
    _hlsFail(HlsPlaylistError.invalidAttribute);
  }
  final bandwidth = _parseHlsInt(bandwidthRaw, allowZero: false);
  int? averageBandwidth;
  final averageRaw = attrs['AVERAGE-BANDWIDTH'];
  if (averageRaw != null) {
    averageBandwidth = _parseHlsInt(averageRaw, allowZero: false);
  }
  final resolution = attrs['RESOLUTION'];
  if (resolution != null &&
      !RegExp(r'^[0-9]{1,5}x[0-9]{1,5}$').hasMatch(resolution)) {
    _hlsFail(HlsPlaylistError.invalidAttribute);
  }
  double? frameRate;
  final frameRateRaw = attrs['FRAME-RATE'];
  if (frameRateRaw != null) {
    frameRate = double.tryParse(frameRateRaw);
    if (frameRate == null || !frameRate.isFinite || frameRate <= 0) {
      _hlsFail(HlsPlaylistError.invalidAttribute);
    }
  }
  final codecs = attrs['CODECS'];
  if (codecs != null && codecs.isEmpty) {
    _hlsFail(HlsPlaylistError.invalidAttribute);
  }
  final audio = attrs['AUDIO'];
  if (audio != null && audio.isEmpty) {
    _hlsFail(HlsPlaylistError.invalidAttribute);
  }
  final subtitles = attrs['SUBTITLES'];
  if (subtitles != null && subtitles.isEmpty) {
    _hlsFail(HlsPlaylistError.invalidAttribute);
  }
  return _PendingVariant(
    bandwidth: bandwidth,
    averageBandwidth: averageBandwidth,
    resolution: resolution,
    codecs: codecs,
    frameRate: frameRate,
    audioGroup: audio,
    subtitleGroup: subtitles,
  );
}

Uri _resolveHlsUri(
  String rawValue,
  Uri baseUri,
  Set<String>? allowedHosts,
  HlsPlaylistLimits limits, {
  bool allowPublicHttps = false,
}) {
  final trimmedRaw = rawValue.trim();
  if (trimmedRaw.isEmpty) {
    _hlsFail(HlsPlaylistError.invalidUri, detail: 'empty');
  }
  final hashIndex = trimmedRaw.indexOf('#');
  final trimmed = hashIndex >= 0
      ? trimmedRaw.substring(0, hashIndex).trim()
      : trimmedRaw;
  if (trimmed.isEmpty) {
    _hlsFail(HlsPlaylistError.invalidUri, detail: 'empty');
  }
  final raw = trimmed.replaceAll(' ', '%20');
  if (raw.length > limits.maxUriLength) {
    _hlsFail(HlsPlaylistError.invalidUri, detail: 'too_long');
  }
  if (RegExp(r'[\x00-\x1f\x7f\\"]').hasMatch(raw)) {
    _hlsFail(HlsPlaylistError.invalidUri, detail: 'ctrl_char');
  }
  final pathPart = raw.split('?').first;
  if (RegExp(r'%(?:2e|2f|5c)', caseSensitive: false).hasMatch(pathPart)) {
    _hlsFail(HlsPlaylistError.invalidUri, detail: 'traversal');
  }
  final parsed = Uri.tryParse(raw);
  if (parsed == null) {
    _hlsFail(HlsPlaylistError.invalidUri, detail: 'parse_fail');
  }
  final baseScheme = baseUri.scheme.toLowerCase();
  if (parsed.hasScheme) {
    final rawScheme = parsed.scheme.toLowerCase();
    if (rawScheme != 'http' && rawScheme != 'https') {
      _hlsFail(HlsPlaylistError.forbiddenScheme);
    }
    if (baseScheme == 'https' && rawScheme != 'https') {
      _hlsFail(HlsPlaylistError.schemeDowngrade);
    }
  }
  final resolved = baseUri.resolveUri(parsed);
  final scheme = resolved.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') {
    _hlsFail(HlsPlaylistError.forbiddenScheme);
  }
  if (baseScheme == 'https' && scheme != 'https') {
    _hlsFail(HlsPlaylistError.schemeDowngrade);
  }
  if (resolved.host.isEmpty || resolved.userInfo.isNotEmpty) {
    _hlsFail(HlsPlaylistError.invalidUri, detail: 'bad_host');
  }
  if (resolved.hasFragment) {
    _hlsFail(HlsPlaylistError.invalidUri, detail: 'hash');
  }
  if (RegExp(r'[\x00-\x1f\x7f\\]').hasMatch(resolved.toString())) {
    _hlsFail(HlsPlaylistError.invalidUri, detail: 'ctrl_char');
  }
  final host = resolved.host.toLowerCase();
  if (resolved.hasPort && (resolved.port <= 0 || resolved.port > 65535)) {
    _hlsFail(HlsPlaylistError.invalidUri, detail: 'bad_port');
  }
  if (allowPublicHttps) {
    if (host == 'localhost' || host.endsWith('.localhost')) {
      _hlsFail(HlsPlaylistError.invalidUri, detail: 'bad_host');
    }
    final literal = InternetAddress.tryParse(host);
    if (literal != null && !StreamAddressPolicy.isPublicAddress(literal)) {
      _hlsFail(HlsPlaylistError.uriOutOfBounds);
    }
  } else if (allowedHosts != null) {
    if (!allowedHosts.contains(host)) {
      _hlsFail(HlsPlaylistError.uriOutOfBounds);
    }
  } else if (resolved.origin != baseUri.origin) {
    _hlsFail(HlsPlaylistError.uriOutOfBounds);
  }
  return resolved;
}

HlsByteRange _parseHlsByteRange(String raw) {
  final match = RegExp(r'^([0-9]+)(?:@([0-9]+))?$').firstMatch(raw.trim());
  if (match == null) _hlsFail(HlsPlaylistError.invalidByteRange);
  final length = int.tryParse(match.group(1)!);
  final offsetRaw = match.group(2);
  final offset = offsetRaw == null ? null : int.tryParse(offsetRaw);
  if (length == null ||
      length <= 0 ||
      (offsetRaw != null && (offset == null || offset < 0))) {
    _hlsFail(HlsPlaylistError.invalidByteRange);
  }
  return HlsByteRange(length: length, offset: offset);
}

HlsKey _parseHlsKey(
  String value,
  Uri baseUri,
  Set<String>? allowedHosts,
  HlsPlaylistLimits limits, {
  bool allowPublicHttps = false,
}) {
  final attrs = _parseHlsAttributes(value);
  for (final key in attrs.keys) {
    if (key != 'METHOD' &&
        key != 'URI' &&
        key != 'IV' &&
        key != 'KEYFORMAT' &&
        key != 'KEYFORMATVERSIONS') {
      _hlsFail(HlsPlaylistError.invalidKey);
    }
  }
  final methodRaw = attrs['METHOD'];
  final method = switch (methodRaw) {
    'NONE' => HlsKeyMethod.none,
    'AES-128' => HlsKeyMethod.aes128,
    'SAMPLE-AES' => HlsKeyMethod.sampleAes,
    _ => _hlsFail(HlsPlaylistError.invalidKey),
  };
  final keyFormat = attrs['KEYFORMAT'];
  if (keyFormat != null && keyFormat != 'identity') {
    _hlsFail(HlsPlaylistError.invalidKey);
  }
  final versions = attrs['KEYFORMATVERSIONS'];
  if (versions != null && versions != '1') {
    _hlsFail(HlsPlaylistError.invalidKey);
  }
  String? iv;
  final ivRaw = attrs['IV'];
  if (ivRaw != null) {
    final match = RegExp(r'^0[xX]([0-9a-fA-F]{32})$').firstMatch(ivRaw);
    if (match == null) _hlsFail(HlsPlaylistError.invalidKey);
    iv = match.group(1)!.toLowerCase();
  }
  final uriRaw = attrs['URI'];
  if (method == HlsKeyMethod.none) {
    if (uriRaw != null) _hlsFail(HlsPlaylistError.invalidKey);
    return const HlsKey(method: HlsKeyMethod.none);
  }
  if (uriRaw == null || uriRaw.isEmpty) {
    _hlsFail(HlsPlaylistError.invalidKey);
  }
  final uri = _resolveHlsUri(
    uriRaw,
    baseUri,
    allowedHosts,
    limits,
    allowPublicHttps: allowPublicHttps,
  );
  return HlsKey(method: method, uri: uri, iv: iv);
}

HlsInitSection _parseHlsMap(
  String value,
  Uri baseUri,
  Set<String>? allowedHosts,
  HlsPlaylistLimits limits, {
  bool allowPublicHttps = false,
}) {
  final attrs = _parseHlsAttributes(value);
  for (final key in attrs.keys) {
    if (key != 'URI' && key != 'BYTERANGE') {
      _hlsFail(HlsPlaylistError.invalidMap);
    }
  }
  final uriRaw = attrs['URI'];
  if (uriRaw == null || uriRaw.isEmpty) {
    _hlsFail(HlsPlaylistError.invalidMap);
  }
  final uri = _resolveHlsUri(
    uriRaw,
    baseUri,
    allowedHosts,
    limits,
    allowPublicHttps: allowPublicHttps,
  );
  final byteRangeRaw = attrs['BYTERANGE'];
  final byteRange = byteRangeRaw == null
      ? null
      : _parseHlsByteRange(byteRangeRaw);
  return HlsInitSection(uri: uri, byteRange: byteRange);
}

final class HlsVodLoadResult {
  const HlsVodLoadResult({
    required this.playlist,
    required this.playlistUri,
    this.stripped = false,
    this.masterStripped = false,
    this.master,
    this.variant,
  });

  final HlsPlaylist playlist;
  final Uri playlistUri;
  final bool stripped;
  final bool masterStripped;
  final HlsPlaylist? master;
  final HlsVariant? variant;
}

/// Only non-credential playback context may follow cross-origin HLS links.
Map<String, String> scopedHlsHeaders(
  Map<String, String> headers,
  String origin,
  Uri target, {
  bool stripped = false,
}) {
  if (!stripped && target.origin == origin) return headers;
  return Map.unmodifiable({
    for (final entry in headers.entries)
      if (const {'origin', 'user-agent'}.contains(entry.key.toLowerCase()))
        entry.key: entry.value,
  });
}

final class HlsVodLoader {
  const HlsVodLoader(this.transport, {this.limits = const HlsPlaylistLimits()});

  final StreamTransport transport;
  final HlsPlaylistLimits limits;

  Future<HlsVodLoadResult> load(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    int? variantIndex,
    bool stripped = false,
    StreamRequestCancellation? cancellation,
  }) async {
    var remaining = 10;
    Future<({HlsPlaylist playlist, Uri uri, bool stripped})> fetch(
      Uri target,
      int depth,
      Set<String> visited,
      bool inherited,
    ) async {
      if (depth > limits.maxDepth || --remaining < 0) {
        _hlsFail(HlsPlaylistError.depthExceeded);
      }
      final key = _hlsUriKey(target);
      if (!visited.add(key)) _hlsFail(HlsPlaylistError.playlistLoop);
      // The media grant starts at the media URL, even on a different CDN
      // from the rule. Jar injection separately requires exact rule origin.
      final crossed = inherited || target.origin != uri.origin;
      final result = await StreamTransport.withMediaScope(
        () => transport.get(target, headers: scopedHlsHeaders(headers, uri.origin, target),
            allowSensitiveQuery: true, cancellation: cancellation),
        stripped: crossed,
      );
      if (!result.ok || result.response == null) {
        throw HlsFetchException(result.status, statusCode: result.statusCode);
      }
      final response = result.response!;
      final finalKey = _hlsUriKey(response.uri);
      if (finalKey != key && !visited.add(finalKey)) {
        _hlsFail(HlsPlaylistError.playlistLoop);
      }
      final contentType = (response.headers['content-type'] ?? '')
          .split(';')
          .first
          .trim()
          .toLowerCase();
      const allowedTypes = <String>{
        '',
        'application/vnd.apple.mpegurl',
        'application/x-mpegurl',
        'audio/mpegurl',
        'audio/x-mpegurl',
        'text/plain',
        'application/octet-stream',
      };
      if (!allowedTypes.contains(contentType)) {
        _hlsFail(HlsPlaylistError.contentTypeNotAllowed);
      }
      late final String text;
      try {
        text = utf8.decode(response.bodyBytes);
      } on FormatException {
        _hlsFail(HlsPlaylistError.invalidEncoding);
      }
      final playlist = HlsPlaylistParser.parse(
        text,
        baseUri: response.uri,
        allowedHosts: transport.allowedHosts,
        allowPublicHttps:
            transport.hostPolicy ==
            StreamTransportHostPolicy.publicHttpsMediaOnly,
        limits: limits,
      );
      return (playlist: playlist, uri: response.uri, stripped: crossed || result.crossedOrigin);
    }

    Future<HlsVodLoadResult> descend(
      Uri target,
      int depth,
      Set<String> ancestors,
      bool inherited,
    ) async {
      final branch = {...ancestors};
      final page = await fetch(target, depth, branch, inherited);
      if (page.playlist.kind == HlsPlaylistKind.media) {
        return HlsVodLoadResult(playlist: page.playlist, playlistUri: page.uri, stripped: page.stripped);
      }
      final variants = [...page.playlist.variants];
      if (depth == 1 && variantIndex != null) {
        if (variantIndex < 0 || variantIndex >= variants.length) {
          _hlsFail(HlsPlaylistError.invalidAttribute);
        }
        final chosen = variants[variantIndex];
        variants
          ..clear()
          ..add(chosen);
      } else {
        variants.sort(
          (a, b) => a.isIFrameOnly == b.isIFrameOnly
              ? b.bandwidth.compareTo(a.bandwidth)
              : a.isIFrameOnly
              ? 1
              : -1,
        );
      }
      for (final variant in variants.take(3)) {
        try {
          final child = await descend(variant.uri, depth + 1, branch, page.stripped);
          return HlsVodLoadResult(
            stripped: child.stripped,
            masterStripped: child.master == null ? page.stripped : child.masterStripped,
            playlist: child.playlist,
            playlistUri: child.playlistUri,
            master: child.master ?? page.playlist,
            variant: child.variant ?? variant,
          );
        } on HlsFetchException catch (error) {
          if (error.status == StreamFetchStatus.cancelled ||
              error.status == StreamFetchStatus.closed ||
              variant == variants.last ||
              variant == variants.elementAtOrNull(2) ||
              remaining <= 0) {
            rethrow;
          }
        } on HlsPlaylistException {
          if (variant == variants.last ||
              variant == variants.elementAtOrNull(2) ||
              remaining <= 0) {
            rethrow;
          }
        }
      }
      _hlsFail(HlsPlaylistError.emptyPlaylist);
    }

    return descend(uri, 1, {}, stripped);
  }
}
