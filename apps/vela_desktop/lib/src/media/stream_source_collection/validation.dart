import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../stream_rule_adapter.dart';
import '../stream_rule_import.dart';

const String streamSourceCollectionSchema = 'vela.stream_source_collection.v1';

final RegExp _localIdPattern = RegExp(r'^[A-Za-z0-9._-]{1,80}$');
final RegExp controlPattern = RegExp(r'[\x00-\x1f\x7f]');

final class StreamSourceCollectionException implements FormatException {
  const StreamSourceCollectionException(this.code, this.message);

  final String code;

  @override
  final String message;

  @override
  dynamic get source => null;

  @override
  int? get offset => null;

  @override
  String toString() => 'StreamSourceCollectionException($code)';
}

enum StreamSourceRepositoryKind { k1Index, local }

enum StreamSourceItemSafety { active, revoked, dangerous }

enum StreamSourceRemovalChoice { keep, disable, removeInstalled }

enum StreamSourcePermission { nativePlayer, antiCrawler, webview }

enum StreamSourceUpdateKind {
  added,
  versionChanged,
  contentChanged,
  metadataChanged,
  permissionExpanded,
  delisted,
  lost,
  invalid,
  dangerous,
  blocked,
}

String sha256Hex(String text) => sha256.convert(utf8.encode(text)).toString();

String canonicalJson(Object? value) {
  final buffer = StringBuffer();
  void write(Object? current) {
    if (current == null ||
        current is bool ||
        current is num ||
        current is String) {
      buffer.write(jsonEncode(current));
      return;
    }
    if (current is List) {
      buffer.write('[');
      for (var i = 0; i < current.length; i++) {
        if (i > 0) buffer.write(',');
        write(current[i]);
      }
      buffer.write(']');
      return;
    }
    if (current is Map) {
      final entries = current.entries.toList()
        ..sort((a, b) => a.key.toString().compareTo(b.key.toString()));
      buffer.write('{');
      for (var i = 0; i < entries.length; i++) {
        if (i > 0) buffer.write(',');
        buffer.write(jsonEncode(entries[i].key.toString()));
        buffer.write(':');
        write(entries[i].value);
      }
      buffer.write('}');
      return;
    }
    buffer.write(jsonEncode(current.toString()));
  }

  write(value);
  return buffer.toString();
}

String sourceIdentityKey(
  String? repositoryId,
  String? upstreamId,
  String? itemId,
) {
  if (upstreamId != null && upstreamId.isNotEmpty) {
    return '${repositoryId ?? ''}|upstream|$upstreamId';
  }
  return '${repositoryId ?? ''}|local|${itemId ?? ''}';
}

bool validLocalId(String value) => _localIdPattern.hasMatch(value);

String allocateLocalId(Iterable<String> existing, String prefix) {
  var max = 0;
  final pattern = RegExp('^${RegExp.escape(prefix)}-([0-9]+)\$');
  for (final id in existing) {
    final match = pattern.firstMatch(id);
    if (match == null) continue;
    final value = int.tryParse(match.group(1)!);
    if (value != null && value > max) max = value;
  }
  return '$prefix-${max + 1}';
}

String requireText(
  Object? value, {
  required String code,
  required String message,
  int maxLength = 128,
  bool allowEmpty = false,
}) {
  if (value is! String || controlPattern.hasMatch(value)) {
    throw StreamSourceCollectionException(code, message);
  }
  final text = value.trim();
  if ((!allowEmpty && text.isEmpty) || text.length > maxLength) {
    throw StreamSourceCollectionException(code, message);
  }
  return text;
}

String? optionalText(Object? value, {int maxLength = 128}) {
  if (value == null) return null;
  if (value is! String || controlPattern.hasMatch(value)) return null;
  final text = value.trim();
  if (text.isEmpty || text.length > maxLength) return null;
  return text;
}

final class ParsedRuleDocument {
  const ParsedRuleDocument({
    required this.document,
    required this.ruleJson,
    required this.digest,
  });

  final StreamRuleDocument document;
  final String ruleJson;
  final String digest;
}

final class RuleBodyResult {
  const RuleBodyResult.ok(this.rule)
    : failedKind = null,
      failedCode = null,
      failedMessage = null;

  const RuleBodyResult.failed(
    StreamSourceUpdateKind kind,
    String code,
    String message,
  ) : rule = null,
      failedKind = kind,
      failedCode = code,
      failedMessage = message;

  final ParsedRuleDocument? rule;
  final StreamSourceUpdateKind? failedKind;
  final String? failedCode;
  final String? failedMessage;
}

RuleBodyResult parseRuleBody(
  String body, {
  required bool? entryUseNativePlayer,
  required bool? entryAntiCrawlerEnabled,
}) {
  final trimmed = body.trim();
  if (trimmed.isEmpty) {
    return const RuleBodyResult.failed(
      StreamSourceUpdateKind.lost,
      'empty_rule_body',
      '规则正文为空，视为失联',
    );
  }
  if (utf8.encode(trimmed).length > 256 * 1024) {
    return const RuleBodyResult.failed(
      StreamSourceUpdateKind.invalid,
      'rule_too_large',
      '规则正文超过大小限制',
    );
  }
  StreamRuleImportBatch batch;
  try {
    batch = const StreamRuleImporter().importJson(trimmed);
  } catch (_) {
    return const RuleBodyResult.failed(
      StreamSourceUpdateKind.invalid,
      'invalid_rule',
      '规则正文无效',
    );
  }
  if (batch.entries.length != 1) {
    return const RuleBodyResult.failed(
      StreamSourceUpdateKind.invalid,
      'invalid_rule',
      '规则文件必须且只能包含一条规则',
    );
  }
  final entry = batch.entries.single;
  if (entry.disposition == StreamRuleImportDisposition.added &&
      entry.rule != null) {
    final document = entry.rule!;
    final canonical = canonicalJson(document.toJson());
    return RuleBodyResult.ok(
      ParsedRuleDocument(
        document: document,
        ruleJson: canonical,
        digest: sha256Hex(canonical),
      ),
    );
  }
  final codes = <String>{
    for (final diagnostic in entry.diagnostics) diagnostic.code,
  };
  if (codes.any(
    (code) =>
        code == 'secret_field' ||
        code == 'dangerous_field' ||
        code == 'dangerous_value' ||
        code == 'forbidden_header',
  )) {
    return const RuleBodyResult.failed(
      StreamSourceUpdateKind.dangerous,
      'dangerous_rule',
      '规则包含危险或敏感内容',
    );
  }
  return RuleBodyResult.failed(
    StreamSourceUpdateKind.invalid,
    codes.isEmpty ? 'invalid_rule' : codes.first,
    codes.contains('auth_required') ? '需规则登录（暂不支持）' : '规则正文无效',
  );
}

Set<String> extractRuleDomains(StreamRuleDocument document) {
  final domains = <String>{};
  final urlPattern = RegExp("https?://[^\\s\"'<>]+", caseSensitive: false);
  void walk(Object? value) {
    if (value is String) {
      for (final match in urlPattern.allMatches(value)) {
        final raw = match.group(0)!;
        final cleaned = raw.replaceFirst(RegExp(r'[),.;\]]+$'), '');
        final uri = Uri.tryParse(cleaned);
        if (uri != null && uri.host.isNotEmpty) {
          domains.add(uri.host.toLowerCase());
        }
      }
      return;
    }
    if (value is List) {
      for (final item in value) {
        walk(item);
      }
      return;
    }
    if (value is Map) {
      for (final entry in value.entries) {
        walk(entry.value);
      }
    }
  }

  walk(document.payload);
  return domains;
}

/// Only compare declared hosts. A shared domain is a hint, never a merge key.
Map<String, List<String>> duplicateStreamSourceHosts(Map<String, Uri> baseUrls) {
  final groups = <String, List<String>>{};
  for (final entry in baseUrls.entries) {
    final host = entry.value.host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
    if (host.isNotEmpty) (groups[host] ??= []).add(entry.key);
  }
  groups.removeWhere((_, ids) => ids.length < 2);
  return groups;
}

bool isStreamSourceDeprecated(Map<String, Object?> upstream) =>
    const ['deprecated', 'delisted', 'disabled', 'revoked', 'removed'].any(
        (key) => StreamRuleSafety.parseSwitch(upstream[key]) == true) ||
    upstream.containsKey('enabled') && StreamRuleSafety.parseSwitch(upstream['enabled']) == false ||
    const {'deprecated', 'delisted', 'disabled', 'revoked', 'removed'}
        .contains(upstream['status']?.toString().trim().toLowerCase());

enum StreamSourceAvailability {
  available, manualVerificationRequired, siteBlocked, unreachable, playbackError, deprecated;

  bool get skipAutomaticRace => this != available && this != playbackError;

  static StreamSourceAvailability classify({
    bool upstreamDeprecated = false,
    String? diagnosticCode,
    int? httpStatusCode,
  }) {
    if (upstreamDeprecated) return deprecated;
    return switch (diagnosticCode) {
      'deprecated' || 'revoked' || 'delisted' => deprecated,
      'site_blocked' => siteBlocked,
      'challenge_detected' || 'manual_verification_required' => manualVerificationRequired,
      'timeout' || 'unreachable' || 'tlsError' || 'navigation_failed' => unreachable,
      _ when httpStatusCode == 403 => siteBlocked,
      _ when httpStatusCode != null && httpStatusCode >= 400 => unreachable,
      null || '' => available,
      _ => playbackError,
    };
  }
}
