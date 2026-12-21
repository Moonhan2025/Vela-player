import '../stream_rule_adapter.dart';
import '../stream_rule_import.dart';

final class StreamRepositoryCapabilities {
  const StreamRepositoryCapabilities.standard()
    : supported = const <String>{
        'nativeplayer',
        'xpath',
        'api',
        'mulisources',
        'webview',
        'anticrawler',
      },
      knownUnsupported = const <String>{};

  const StreamRepositoryCapabilities({
    required this.supported,
    required this.knownUnsupported,
  });

  final Set<String> supported;
  final Set<String> knownUnsupported;

  StreamRepositoryCapabilityVerdict evaluate(Iterable<String> required) {
    final supportedLower = supported.map(_canonical).toSet();
    final unsupportedLower = knownUnsupported.map(_canonical).toSet();
    final unknown = <String>[];
    final unsupported = <String>[];
    for (final raw in required) {
      final capability = _canonical(raw);
      if (capability.isEmpty) continue;
      if (supportedLower.contains(capability)) continue;
      if (unsupportedLower.contains(capability)) {
        unsupported.add(capability);
      } else {
        unknown.add(capability);
      }
    }
    return StreamRepositoryCapabilityVerdict(
      unknown: List.unmodifiable(unknown),
      unsupported: List.unmodifiable(unsupported),
    );
  }
}

final class StreamRepositoryCapabilityVerdict {
  const StreamRepositoryCapabilityVerdict({
    required this.unknown,
    required this.unsupported,
  });

  final List<String> unknown;
  final List<String> unsupported;

  bool get allowed => unknown.isEmpty && unsupported.isEmpty;
}

RepositoryRuleCapabilityResult readRepositoryRuleCapabilities(
  Map<String, Object?> payload,
  StreamRulePreview preview,
) {
  final capabilities = <String>[];
  var malformed = false;
  void addDeclaration(Object? raw) {
    if (raw == null) return;
    if (raw is List) {
      if (raw.length > 32) {
        malformed = true;
        return;
      }
      for (final item in raw) {
        if (item is! String) {
          malformed = true;
          continue;
        }
        final normalized = normalizeRepositoryCapability(item);
        if (normalized == null) {
          malformed = true;
        } else {
          capabilities.add(normalized);
        }
      }
      return;
    }
    if (raw is Map) {
      if (raw.length > 32) {
        malformed = true;
        return;
      }
      for (final entry in raw.entries) {
        final key = entry.key;
        if (key is! String ||
            StreamRuleSafety.parseSwitch(entry.value) == null) {
          malformed = true;
          continue;
        }
        final normalized = normalizeRepositoryCapability(key);
        if (normalized == null) {
          malformed = true;
        } else if (StreamRuleSafety.parseSwitch(entry.value)!) {
          capabilities.add(normalized);
        }
      }
      return;
    }
    malformed = true;
  }

  for (final key in const <String>[
    'requiredCapabilities',
    'requires',
    'capabilities',
  ]) {
    if (payload.containsKey(key)) addDeclaration(payload[key]);
  }
  if (StreamRuleSafety.parseSwitch(payload['useNativePlayer']) == true) {
    capabilities.add('nativeplayer');
  }
  if (StreamRuleSafety.parseSwitch(payload['antiCrawlerEnabled']) == true) {
    capabilities.add('anticrawler');
  }
  if (StreamRuleSafety.parseSwitch(payload['useWebview']) == true ||
      preview.requiresWebview) {
    capabilities.add('webview');
  }
  if (StreamRuleSafety.parseSwitch(
        payload['multiSources'] ?? payload['muliSources'],
      ) ==
      true) {
    capabilities.add('mulisources');
  }
  return RepositoryRuleCapabilityResult(capabilities, malformed);
}

final class RepositoryRuleCapabilityResult {
  const RepositoryRuleCapabilityResult(this.capabilities, this.malformed);

  final List<String> capabilities;
  final bool malformed;
}

String _canonical(String raw) {
  final value = raw.trim().toLowerCase();
  return value == 'multisources' ? 'mulisources' : value;
}

String? normalizeRepositoryCapability(String raw) {
  final normalized = _canonical(raw);
  if (!RegExp(r'^[a-z][a-z0-9_.-]{0,63}$').hasMatch(normalized)) {
    return null;
  }
  return normalized;
}
