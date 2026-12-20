import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../stream_rule_adapter.dart';

import 'models.dart';
import 'safety.dart';

String _canonicalJson(Object? value) {
  Object? normalize(Object? current) {
    if (current is Map) {
      final keys = current.keys.map((key) => key.toString()).toList()..sort();
      final map = <String, Object?>{};
      for (final key in keys) {
        map[key] = normalize(current[key]);
      }
      return map;
    }
    if (current is List) {
      return current.map(normalize).toList(growable: false);
    }
    return current;
  }

  return jsonEncode(normalize(value));
}

String revisionForItemValues({
  required String name,
  required String version,
  required bool useNativePlayer,
  required bool antiCrawlerEnabled,
  required String author,
  required String lastUpdate,
  String? reference,
  String? licenseName,
  String? licenseNotice,
  Map<String, Object?>? content,
}) {
  final body = <String, Object?>{
    'name': name,
    'version': version,
    'useNativePlayer': useNativePlayer,
    'antiCrawlerEnabled': antiCrawlerEnabled,
    'author': author,
    'lastUpdate': lastUpdate,
    'reference': ?reference,
    if (content != null)
      'license': <String, Object?>{
        'name': licenseName,
        if (licenseNotice != null && licenseNotice.isNotEmpty)
          'notice': licenseNotice,
      },
    'content': ?content,
  };
  return sha256.convert(utf8.encode(_canonicalJson(body))).toString();
}

bool validateMetadataString(
  String value,
  Set<StreamSourceShareIssueCode> reasons, {
  required int maxLength,
  required bool allowEmpty,
  bool nameField = false,
}) {
  if (value.isEmpty) {
    if (!allowEmpty) reasons.add(StreamSourceShareIssueCode.invalidInput);
    return false;
  }
  if (value.length > maxLength) {
    reasons.add(StreamSourceShareIssueCode.tooLarge);
    return false;
  }
  final before = reasons.length;
  scanPlainString(value, reasons, maxLength: maxLength);
  if (nameField &&
      (value.contains('/') ||
          value.contains('\\') ||
          value.contains('..') ||
          value.trim() != value)) {
    reasons.add(StreamSourceShareIssueCode.pathField);
  }
  return reasons.length == before;
}

List<StreamSourceShareIssueCode> validateReference(
  String reference,
  String expectedName,
) {
  final reasons = <StreamSourceShareIssueCode>{};
  final trimmed = reference.trim();
  if (reference != trimmed) {
    reasons.add(StreamSourceShareIssueCode.referenceInvalid);
  }
  if (trimmed.isEmpty || trimmed.length > 2048) {
    reasons.add(StreamSourceShareIssueCode.referenceInvalid);
    return reasons.toList(growable: false);
  }
  if (RegExp(r'[\x00-\x20\x7f\\<>"]').hasMatch(trimmed)) {
    reasons.add(StreamSourceShareIssueCode.dangerousValue);
    reasons.add(StreamSourceShareIssueCode.referenceInvalid);
  }
  scanUrlValue(trimmed, reasons);
  final uri = Uri.tryParse(trimmed);
  if (uri == null) {
    reasons.add(StreamSourceShareIssueCode.referenceInvalid);
  } else {
    if (uri.query.isNotEmpty) {
      for (final pair in uri.query.split('&')) {
        final separator = pair.indexOf('=');
        final rawKey = separator < 0 ? pair : pair.substring(0, separator);
        final rawValue = separator < 0 ? '' : pair.substring(separator + 1);
        String decodedKey;
        try {
          decodedKey = Uri.decodeQueryComponent(rawKey);
        } catch (_) {
          decodedKey = rawKey;
        }
        final decodedValue = safeDecodeQueryValue(rawValue);
        if (isSensitiveQueryKey(decodedKey)) {
          reasons.add(StreamSourceShareIssueCode.signatureParameter);
        }
        reasons.addAll(classifyKey(decodedKey));
        if (StreamRuleSafety.containsSecretValue(decodedValue)) {
          reasons.add(StreamSourceShareIssueCode.credentialValue);
        }
      }
      reasons.add(StreamSourceShareIssueCode.referenceInvalid);
    }
    if (uri.fragment.isNotEmpty) {
      reasons.add(StreamSourceShareIssueCode.referenceInvalid);
    }
    final segments = uri.pathSegments;
    if (segments.isEmpty || segments.last != '$expectedName.json') {
      reasons.add(StreamSourceShareIssueCode.invalidReferenceName);
      reasons.add(StreamSourceShareIssueCode.referenceInvalid);
    }
  }
  if (reasons.isNotEmpty) {
    reasons.add(StreamSourceShareIssueCode.referenceInvalid);
  }
  return reasons.toList(growable: false);
}

final class ParsedShareItem {
  const ParsedShareItem({
    required this.name,
    required this.version,
    required this.useNativePlayer,
    required this.antiCrawlerEnabled,
    required this.author,
    required this.lastUpdate,
    required this.kind,
    required this.revision,
    required this.warnings,
    this.enabled,
    this.reference,
    this.licenseName,
    this.licenseNotice,
    this.content,
  });

  final String name;
  final String version;
  final bool useNativePlayer;
  final bool antiCrawlerEnabled;
  final String author;
  final String lastUpdate;
  final StreamSourceShareItemKind kind;
  final String revision;
  final Set<StreamSourceShareIssueCode> warnings;
  final bool? enabled;
  final String? reference;
  final String? licenseName;
  final String? licenseNotice;
  final Map<String, Object?>? content;

  StreamSourceSharePreviewItem toPreviewItem() => StreamSourceSharePreviewItem(
    name: name,
    version: version,
    useNativePlayer: useNativePlayer,
    antiCrawlerEnabled: antiCrawlerEnabled,
    author: author,
    lastUpdate: lastUpdate,
    kind: kind,
    revision: revision,
    warnings: List<StreamSourceShareIssueCode>.unmodifiable(warnings),
    enabled: enabled,
    reference: reference,
    licenseName: licenseName,
    licenseNotice: licenseNotice,
    content: content,
  );
}

final class ParsedItemResult {
  const ParsedItemResult({
    this.item,
    this.reasons = const <StreamSourceShareIssueCode>[],
  });

  final ParsedShareItem? item;
  final List<StreamSourceShareIssueCode> reasons;
}

final class ShareDocument {
  const ShareDocument(this.items);

  final List<StreamSourceShareItem> items;

  Map<String, Object?> toJson() => <String, Object?>{
    'schema': 'vela.stream_source_share.v1',
    'items': items.map((item) => item.toJson()).toList(growable: false),
  };
}

Map<String, Object?>? asStringMap(Object? value) {
  if (value is! Map) return null;
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    final key = entry.key;
    if (key is! String) return null;
    result[key] = entry.value;
  }
  return result;
}

bool jsonDepthExceeds(String text, int maxDepth) {
  var depth = 0;
  var inString = false;
  var escaped = false;
  for (final code in text.codeUnits) {
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (code == 0x5c) {
        escaped = true;
      } else if (code == 0x22) {
        inString = false;
      }
      continue;
    }
    if (code == 0x22) {
      inString = true;
    } else if (code == 0x7b || code == 0x5b) {
      depth += 1;
      if (depth > maxDepth) return true;
    } else if (code == 0x7d || code == 0x5d) {
      depth -= 1;
      if (depth < 0) return false;
    }
  }
  return false;
}
