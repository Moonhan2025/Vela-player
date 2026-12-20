import 'transport_types.dart';

enum HlsPlaylistKind { master, media }

enum HlsRenditionType { audio, video, subtitles, closedCaptions }

enum HlsKeyMethod { none, aes128, sampleAes }

enum HlsPlaylistError {
  invalidHeader('清单格式无效'),
  invalidEncoding('清单编码无效'),
  unknownTag('清单包含未知标签'),
  wrongPlaylistKind('清单标签类型冲突'),
  invalidAttribute('清单属性格式无效'),
  invalidDuration('分片时长无效'),
  danglingTag('清单标签缺少目标'),
  unexpectedUri('清单包含意外地址'),
  missingTargetDuration('VOD 清单缺少目标时长'),
  notVod('仅支持 VOD 清单'),
  tooManyLines('清单行数超过限制'),
  lineTooLong('清单行长度超过限制'),
  tooManySegments('分片数量超过限制'),
  tooManyVariants('变体数量超过限制'),
  tooManyRenditions('轨道数量超过限制'),
  tooManyKeys('密钥数量超过限制'),
  tooManyInitSections('初始化段数量超过限制'),
  invalidUri('清单地址无效'),
  uriOutOfBounds('清单地址超出允许范围'),
  schemeDowngrade('清单地址发生协议降级'),
  forbiddenScheme('清单地址协议不受支持'),
  invalidByteRange('字节范围无效'),
  invalidKey('密钥标签无效'),
  invalidMap('初始化段标签无效'),
  duplicateVariant('清单包含重复变体'),
  playlistLoop('检测到清单循环引用'),
  depthExceeded('清单嵌套层级超过限制'),
  contentTypeNotAllowed('清单响应类型不受支持'),
  emptyPlaylist('清单为空');

  const HlsPlaylistError(this.message);
  final String message;
}

final class HlsPlaylistException extends FormatException {
  HlsPlaylistException(this.reason, {this.detail}) : super(reason.message);
  final HlsPlaylistError reason;
  final String? detail;
}

final class HlsFetchException implements Exception {
  const HlsFetchException(this.status, {this.statusCode});
  final StreamFetchStatus status;
  final int? statusCode;
  String get message => status.safeMessage;

  @override
  String toString() => 'HlsFetchException: $message';
}

final class HlsPlaylistLimits {
  const HlsPlaylistLimits({
    this.maxDepth = 2,
    this.maxSegments = 4096,
    this.maxVariants = 128,
    this.maxRenditions = 128,
    this.maxKeys = 256,
    this.maxInitSections = 64,
    this.maxLines = 20000,
    this.maxLineLength = 8192,
    this.maxUriLength = 4096,
  }) : assert(maxDepth > 0),
       assert(maxSegments > 0),
       assert(maxVariants > 0),
       assert(maxRenditions > 0),
       assert(maxKeys > 0),
       assert(maxInitSections > 0),
       assert(maxLines > 0),
       assert(maxLineLength > 0),
       assert(maxUriLength > 0);

  final int maxDepth;
  final int maxSegments;
  final int maxVariants;
  final int maxRenditions;
  final int maxKeys;
  final int maxInitSections;
  final int maxLines;
  final int maxLineLength;
  final int maxUriLength;
}

final class HlsByteRange {
  const HlsByteRange({required this.length, this.offset});
  final int length;
  final int? offset;
}

final class HlsKey {
  const HlsKey({required this.method, this.uri, this.iv});
  final HlsKeyMethod method;
  final Uri? uri;
  final String? iv;
}

final class HlsInitSection {
  const HlsInitSection({required this.uri, this.byteRange});
  final Uri uri;
  final HlsByteRange? byteRange;
}

final class HlsSegment {
  const HlsSegment({
    required this.uri,
    required this.durationSeconds,
    this.title,
    this.byteRange,
    this.discontinuity = false,
    this.key,
    this.initSection,
    this.sequence,
  });

  final Uri uri;
  final double durationSeconds;
  final String? title;
  final HlsByteRange? byteRange;
  final bool discontinuity;
  final HlsKey? key;
  final HlsInitSection? initSection;
  final int? sequence;
}

final class HlsVariant {
  const HlsVariant({
    required this.uri,
    required this.bandwidth,
    this.averageBandwidth,
    this.resolution,
    this.codecs,
    this.frameRate,
    this.audioGroup,
    this.subtitleGroup,
    this.isIFrameOnly = false,
  });

  final Uri uri;
  final int bandwidth;
  final int? averageBandwidth;
  final String? resolution;
  final String? codecs;
  final double? frameRate;
  final String? audioGroup;
  final String? subtitleGroup;
  final bool isIFrameOnly;
}

final class HlsMediaRendition {
  const HlsMediaRendition({
    required this.type,
    required this.groupId,
    required this.name,
    this.language,
    this.uri,
    this.isDefault = false,
    this.autoselect = false,
    this.forced = false,
  });

  final HlsRenditionType type;
  final String groupId;
  final String name;
  final String? language;
  final Uri? uri;
  final bool isDefault;
  final bool autoselect;
  final bool forced;
}

final class HlsPlaylist {
  const HlsPlaylist({
    required this.kind,
    required this.baseUri,
    this.version,
    this.targetDuration,
    this.mediaSequence = 0,
    this.isVod = false,
    this.variants = const <HlsVariant>[],
    this.renditions = const <HlsMediaRendition>[],
    this.segments = const <HlsSegment>[],
    this.initSections = const <HlsInitSection>[],
    this.keys = const <HlsKey>[],
    this.endList = false,
  });

  final HlsPlaylistKind kind;
  final Uri baseUri;
  final int? version;
  final int? targetDuration;
  final int mediaSequence;
  final bool isVod;
  final List<HlsVariant> variants;
  final List<HlsMediaRendition> renditions;
  final List<HlsSegment> segments;
  final List<HlsInitSection> initSections;
  final List<HlsKey> keys;
  final bool endList;

  List<HlsMediaRendition> get subtitleRenditions => renditions
      .where((rendition) => rendition.type == HlsRenditionType.subtitles)
      .toList(growable: false);
}
