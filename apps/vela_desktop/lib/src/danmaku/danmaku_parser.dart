import 'dart:convert';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:vela_core/vela_core.dart';
import 'package:xml/xml.dart';

/// Pure Dart parser and heatmap analyzer for XML, JSON, and `danmu_api`
/// danmaku payloads.
abstract final class DanmakuParser {
  static const _workerThreshold = 32 * 1024;

  /// Decode large API metadata without transferring UI-owned callbacks.
  static Future<Object?> decodeJson(Uint8List bytes, {bool allowMalformed = true}) async {
    Object? decode() => jsonDecode(utf8.decode(bytes, allowMalformed: allowMalformed));
    if (bytes.length < _workerThreshold) return decode();
    return Isolate.run(decode, debugName: 'danmaku-json');
  }

  /// Keep the worker closure independent of clients, sessions and cancellation
  /// tokens. The caller owns revision checks on both sides of this await.
  static Future<List<DanmakuComment>> parseBytes(
    Uint8List bytes, {
    required String sourceId,
    bool xml = false,
    bool allowMalformed = false,
  }) async {
    List<DanmakuComment> parse() {
      final text = utf8.decode(bytes, allowMalformed: allowMalformed);
      return xml
          ? parseXml(text, sourceId: sourceId)
          : parseJson(text, sourceId: sourceId);
    }

    if (bytes.length < _workerThreshold) return parse();
    return Isolate.run(parse, debugName: 'danmaku-decode');
  }

  /// Parses Bilibili / DanDanPlay XML format (`<d p="time,mode,size,color,...">`).
  static List<DanmakuComment> parseXml(
    String xmlContent, {
    required String sourceId,
  }) {
    final comments = <DanmakuComment>[];
    if (xmlContent.trim().isEmpty) return comments;

    try {
      final document = XmlDocument.parse(xmlContent);
      var idx = 0;
      for (final node in document.findAllElements('d')) {
        final pAttr = node.getAttribute('p');
        final text = node.innerText.trim();
        if (pAttr == null || text.isEmpty) continue;
        final parts = pAttr.split(',');
        if (parts.length < 4) continue;
        final timeSec = double.tryParse(parts[0].trim());
        final modeCode = int.tryParse(parts[1].trim()) ?? 1;
        final fontSize = double.tryParse(parts[2].trim()) ?? 25.0;
        final colorDec = int.tryParse(parts[3].trim()) ?? 0xFFFFFF;
        if (timeSec == null || timeSec.isNaN || timeSec < 0) continue;

        comments.add(
          DanmakuComment(
            id: '$sourceId#$idx',
            sourceId: sourceId,
            timestamp: Duration(microseconds: (timeSec * 1000000).round()),
            text: text,
            mode: mapModeCode(modeCode),
            colorArgb: 0xFF000000 | (colorDec & 0x00FFFFFF),
            fontSize: fontSize.clamp(14.0, 48.0),
          ),
        );
        idx++;
      }
    } catch (_) {
      // Fall back to permissive regex extraction if XML contains unescaped `&`.
      final pattern = RegExp(r'<d\s+[^>]*p="([^"]+)"[^>]*>(.*?)</d>', dotAll: true);
      var idx = 0;
      for (final match in pattern.allMatches(xmlContent)) {
        final parts = match.group(1)!.split(',');
        final rawText = _unescapeXml(match.group(2) ?? '').trim();
        if (parts.length < 4 || rawText.isEmpty) continue;
        final timeSec = double.tryParse(parts[0].trim());
        final modeCode = int.tryParse(parts[1].trim()) ?? 1;
        final fontSize = double.tryParse(parts[2].trim()) ?? 25.0;
        final colorDec = int.tryParse(parts[3].trim()) ?? 0xFFFFFF;
        if (timeSec == null || timeSec.isNaN || timeSec < 0) continue;

        comments.add(
          DanmakuComment(
            id: '$sourceId#$idx',
            sourceId: sourceId,
            timestamp: Duration(microseconds: (timeSec * 1000000).round()),
            text: rawText,
            mode: mapModeCode(modeCode),
            colorArgb: 0xFF000000 | (colorDec & 0x00FFFFFF),
            fontSize: fontSize.clamp(14.0, 48.0),
          ),
        );
        idx++;
      }
    }

    comments.sort((a, b) => a.timestamp.compareTo(b.timestamp));
    return comments;
  }

  /// Parses JSON danmaku arrays or DanDanPlay / `danmu_api` `{comments: [...]}` maps.
  static List<DanmakuComment> parseJson(
    String rawJson, {
    required String sourceId,
    bool isSelfDefault = false,
  }) {
    var content = rawJson;
    if (content.startsWith('\uFEFF')) {
      content = content.substring(1);
    }
    if (content.trim().isEmpty) return <DanmakuComment>[];

    final decoded = jsonDecode(content);
    if (decoded is List<Object?>) {
      return _parseJsonList(
        decoded,
        sourceId: sourceId,
        isSelfDefault: isSelfDefault,
      );
    }
    if (decoded is Map<String, Object?>) {
      final commentsField = decoded['comments'];
      if (commentsField is List<Object?>) {
        final parsed = _parseApiComments(commentsField, sourceId: sourceId);
        if (commentsField.isNotEmpty && parsed.isEmpty) {
          throw const FormatException('Invalid danmaku comments');
        }
        return parsed;
      }
      final danmukuField = decoded['danmuku'];
      if (danmukuField is List<Object?>) {
        return _parseDanmukuArray(danmukuField, sourceId: sourceId);
      }
    }
    return <DanmakuComment>[];
  }

  static List<DanmakuComment> _parseJsonList(
    List<Object?> list, {
    required String sourceId,
    required bool isSelfDefault,
  }) {
    final result = <DanmakuComment>[];
    var idx = 0;
    for (final item in list) {
      if (item is! Map<Object?, Object?>) continue;
      final message = item['m'] ?? item['text'];
      if (message is! String) continue;
      final text = message.trim();
      if (text.isEmpty) continue;

      if (item['c'] is String) {
        final parts = (item['c']! as String).split(',');
        if (parts.length < 4) continue;
        final timeSec = double.tryParse(parts[0].trim());
        final colorDec = int.tryParse(parts[1].trim()) ?? 0xFFFFFF;
        final modeCode = int.tryParse(parts[2].trim()) ?? 1;
        final fontSize = double.tryParse(parts[3].trim()) ?? 25.0;
        if (timeSec == null || !timeSec.isFinite || timeSec < 0) continue;
        result.add(
          DanmakuComment(
            id: '$sourceId#$idx',
            sourceId: sourceId,
            timestamp: Duration(microseconds: (timeSec * 1000000).round()),
            text: text,
            mode: mapModeCode(modeCode),
            colorArgb: 0xFF000000 | (colorDec & 0x00FFFFFF),
            fontSize: fontSize.clamp(14.0, 48.0),
            isSelf: isSelfDefault || item['isSelf'] == true,
          ),
        );
      } else if (item['timestampMs'] is num) {
        final tsMs = (item['timestampMs']! as num).toInt();
        final modeName = item['mode']?.toString() ?? 'scrollRtl';
        final colorArgb = int.tryParse('${item['colorArgb']}') ?? 0xFFFFFFFF;
        result.add(
          DanmakuComment(
            id: item['id']?.toString() ?? '$sourceId#$idx',
            sourceId: sourceId,
            timestamp: Duration(milliseconds: math.max(0, tsMs)),
            text: text,
            mode: DanmakuMode.values.firstWhere(
              (m) => m.name == modeName,
              orElse: () => DanmakuMode.scrollRtl,
            ),
            colorArgb: colorArgb,
            fontSize: double.tryParse('${item['fontSize']}') ?? 25.0,
            isSelf: isSelfDefault || item['isSelf'] == true,
          ),
        );
      }
      idx++;
    }
    result.sort((a, b) => a.timestamp.compareTo(b.timestamp));
    return result;
  }

  static List<DanmakuComment> _parseApiComments(
    List<Object?> list, {
    required String sourceId,
  }) {
    final result = <DanmakuComment>[];
    var idx = 0;
    for (final item in list) {
      if (item is! Map<Object?, Object?>) continue;
      final pStr = item['p'];
      final message = item['m'];
      if (pStr is! String || message is! String) continue;
      final text = message.trim();
      if (text.isEmpty) continue;
      final parts = pStr.split(',');
      if (parts.length < 3) continue;
      final shift = double.tryParse('${item['shift']}') ?? 0.0;
      final baseTime = double.tryParse(parts[0].trim());
      if (baseTime == null || !(baseTime + shift).isFinite) continue;
      final timeSec = math.max(0.0, baseTime + shift);
      final modeCode = int.tryParse(parts[1].trim()) ?? 1;
      final colorDec = int.tryParse(parts[2].trim()) ?? 0xFFFFFF;

      result.add(
        DanmakuComment(
          id: '$sourceId#${item['cid'] ?? idx}',
          sourceId: sourceId,
          timestamp: Duration(microseconds: (timeSec * 1000000).round()),
          text: text,
          mode: mapModeCode(modeCode),
          colorArgb: 0xFF000000 | (colorDec & 0x00FFFFFF),
        ),
      );
      idx++;
    }
    result.sort((a, b) => a.timestamp.compareTo(b.timestamp));
    return result;
  }

  static List<DanmakuComment> _parseDanmukuArray(
    List<Object?> list, {
    required String sourceId,
  }) {
    final result = <DanmakuComment>[];
    var idx = 0;
    for (final item in list) {
      if (item is! List<Object?> || item.length < 5) continue;
      final timeSec = double.tryParse('${item[0]}');
      if (timeSec == null || !timeSec.isFinite) continue;
      final pos = '${item[1] ?? 'right'}'.toLowerCase();
      final colorRaw = item[2];
      final text = '${item[4] ?? item[3] ?? ''}'.trim();
      if (text.isEmpty) continue;

      final mode = switch (pos) {
        'top' => DanmakuMode.topFixed,
        'bottom' => DanmakuMode.bottomFixed,
        'left' => DanmakuMode.reverseScrollLtr,
        _ => DanmakuMode.scrollRtl,
      };
      final colorRgb = switch (colorRaw) {
        final num n => n.toInt() & 0x00FFFFFF,
        final String s => _parseHexColor(s),
        _ => 0xFFFFFF,
      };

      result.add(
        DanmakuComment(
          id: '$sourceId#$idx',
          sourceId: sourceId,
          timestamp: Duration(microseconds: (math.max(0.0, timeSec) * 1000000).round()),
          text: text,
          mode: mode,
          colorArgb: 0xFF000000 | colorRgb,
        ),
      );
      idx++;
    }
    result.sort((a, b) => a.timestamp.compareTo(b.timestamp));
    return result;
  }

  /// Computes a 120-segment high-energy heatmap matching Vela Stage 0's `p10`/`p98`
  /// dynamic-range curve (`ratio ^ 1.65`) so climax scenes stand out sharply.
  static List<DanmakuDensityBucket> computeHeatmapBuckets(
    List<DanmakuComment> comments, {
    required Duration duration,
    int segments = 120,
    Map<String, int> burstCounts = const {},
  }) {
    if (segments <= 0 || comments.isEmpty) {
      return const <DanmakuDensityBucket>[];
    }

    final effectiveDuration = duration > Duration.zero
        ? duration
        : comments.last.timestamp + const Duration(seconds: 10);
    final totalUs = math.max(1, effectiveDuration.inMicroseconds);
    final counts = List<double>.filled(segments, 0);

    for (final c in comments) {
      if (c.timestamp.isNegative || c.timestamp >= effectiveDuration) continue;
      final rawIdx = (c.timestamp.inMicroseconds * segments) ~/ totalUs;
      final idx = rawIdx.clamp(0, segments - 1);
      final count = burstCounts[c.id] ?? 1;
      counts[idx] += count <= 1
          ? 1
          : 1 + math.min(4, math.log(count) / math.ln2);
    }

    // Stage 0 light 3-tap smoothing so waves stay organic while keeping climax spikes sharp.
    final smoothed = List<double>.filled(segments, 0.0);
    for (var i = 0; i < segments; i++) {
      final prev = counts[math.max(0, i - 1)];
      final next = counts[math.min(segments - 1, i + 1)];
      smoothed[i] = prev * 0.15 + counts[i] * 0.70 + next * 0.15;
    }

    final sorted = List<double>.from(smoothed)..sort();
    final p10Idx = math.max(0, (segments * 0.10).floor() - 1);
    final p98Idx = math.min(segments - 1, (segments * 0.98).ceil() - 1);
    final floorVal = sorted[p10Idx] * 0.90;
    final peakVal = math.max(floorVal + 1e-6, sorted[p98Idx]);
    final span = peakVal - floorVal;

    final buckets = <DanmakuDensityBucket>[];
    for (var i = 0; i < segments; i++) {
      final startUs = (totalUs * i) ~/ segments;
      final endUs = (totalUs * (i + 1)) ~/ segments;
      final ratio = ((smoothed[i] - floorVal) / span).clamp(0.0, 1.0);
      final intensity = math.pow(ratio, 1.65).toDouble();
      buckets.add(
        DanmakuDensityBucket(
          bucketIndex: i,
          start: Duration(microseconds: startUs),
          end: Duration(microseconds: endUs),
          count: counts[i].round(),
          normalizedIntensity: intensity,
        ),
      );
    }
    return buckets;
  }

  static DanmakuMode mapModeCode(int code) {
    return switch (code) {
      4 => DanmakuMode.bottomFixed,
      5 => DanmakuMode.topFixed,
      6 => DanmakuMode.reverseScrollLtr,
      7 || 8 || 9 => DanmakuMode.advanced,
      _ => DanmakuMode.scrollRtl,
    };
  }

  static int toModeCode(DanmakuMode mode) {
    return switch (mode) {
      DanmakuMode.scrollRtl => 1,
      DanmakuMode.bottomFixed => 4,
      DanmakuMode.topFixed => 5,
      DanmakuMode.reverseScrollLtr => 6,
      DanmakuMode.advanced => 7,
    };
  }

  static int _parseHexColor(String raw) {
    final cleaned = raw.trim().replaceFirst('#', '').replaceFirst('0x', '');
    return int.tryParse(cleaned, radix: 16) ?? 0xFFFFFF;
  }

  static String _unescapeXml(String input) {
    return input
        .replaceAll('&quot;', '"')
        .replaceAll('&apos;', "'")
        .replaceAll('&gt;', '>')
        .replaceAll('&lt;', '<')
        .replaceAll('&amp;', '&');
  }
}
