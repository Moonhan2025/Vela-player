import 'package:meta/meta.dart';

import '../json_fields.dart';

/// Outbound proxy mode isolated specifically to danmaku network requests.
enum DanmakuOutboundProxyMode { off, system, custom }

/// Result of validating a [DanmakuOutboundProxyConfig].
@immutable
final class DanmakuOutboundProxyValidationResult {
  const DanmakuOutboundProxyValidationResult({
    required this.isValid,
    this.normalizedUrl,
    this.errorCode,
    this.errorMessage,
  });

  const DanmakuOutboundProxyValidationResult.invalid({
    required String this.errorCode,
    required String this.errorMessage,
  }) : isValid = false,
       normalizedUrl = null;

  final bool isValid;
  final String? normalizedUrl;
  final String? errorCode;
  final String? errorMessage;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DanmakuOutboundProxyValidationResult &&
          isValid == other.isValid &&
          normalizedUrl == other.normalizedUrl &&
          errorCode == other.errorCode &&
          errorMessage == other.errorMessage;

  @override
  int get hashCode =>
      Object.hash(isValid, normalizedUrl, errorCode, errorMessage);
}

/// Pure-Dart configuration for the danmaku-only outbound proxy.
@immutable
final class DanmakuOutboundProxyConfig {
  const DanmakuOutboundProxyConfig({
    this.mode = DanmakuOutboundProxyMode.off,
    this.customProxyUrl,
    this.allowCredentialsInCustomUrl = false,
  });

  static const DanmakuOutboundProxyConfig defaults =
      DanmakuOutboundProxyConfig();

  static const Set<String> supportedSchemes = <String>{
    'http',
    'https',
    'socks5',
    'socks5h',
  };

  static final RegExp _controlOrSpaceRegex = RegExp(r'[\x00-\x20\x7F]');

  final DanmakuOutboundProxyMode mode;
  final String? customProxyUrl;
  final bool allowCredentialsInCustomUrl;

  DanmakuOutboundProxyValidationResult validate() {
    if (mode != DanmakuOutboundProxyMode.custom) {
      return const DanmakuOutboundProxyValidationResult(isValid: true);
    }
    final rawInput = customProxyUrl ?? '';
    if (rawInput.contains('\n') || rawInput.contains('\r')) {
      return const DanmakuOutboundProxyValidationResult.invalid(
        errorCode: 'invalid_characters',
        errorMessage: 'Proxy URL must not contain newline characters.',
      );
    }
    final raw = rawInput.trim();
    if (raw.isEmpty) {
      return const DanmakuOutboundProxyValidationResult.invalid(
        errorCode: 'empty_proxy_url',
        errorMessage: 'Custom proxy URL must not be empty.',
      );
    }
    if (_controlOrSpaceRegex.hasMatch(raw)) {
      return const DanmakuOutboundProxyValidationResult.invalid(
        errorCode: 'invalid_characters',
        errorMessage: 'Proxy URL must not contain whitespace or control chars.',
      );
    }
    if (raw.contains('?') || raw.contains('#')) {
      return const DanmakuOutboundProxyValidationResult.invalid(
        errorCode: 'query_or_fragment_forbidden',
        errorMessage: 'Proxy URL must not contain query or fragment.',
      );
    }

    final uri = Uri.tryParse(raw);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      return const DanmakuOutboundProxyValidationResult.invalid(
        errorCode: 'invalid_proxy_url',
        errorMessage: 'Proxy URL is malformed.',
      );
    }
    final scheme = uri.scheme.toLowerCase();
    if (!supportedSchemes.contains(scheme)) {
      return const DanmakuOutboundProxyValidationResult.invalid(
        errorCode: 'unsupported_scheme',
        errorMessage: 'Proxy scheme must be http, https, socks5, or socks5h.',
      );
    }
    if (uri.hasQuery || uri.hasFragment) {
      return const DanmakuOutboundProxyValidationResult.invalid(
        errorCode: 'query_or_fragment_forbidden',
        errorMessage: 'Proxy URL must not contain query or fragment.',
      );
    }
    if (uri.path.isNotEmpty && uri.path != '/') {
      return const DanmakuOutboundProxyValidationResult.invalid(
        errorCode: 'path_forbidden',
        errorMessage: 'Proxy URL must not contain a non-root path.',
      );
    }
    if (uri.userInfo.isNotEmpty && !allowCredentialsInCustomUrl) {
      return const DanmakuOutboundProxyValidationResult.invalid(
        errorCode: 'userinfo_forbidden',
        errorMessage: 'Embedded credentials in proxy URL are disabled.',
      );
    }
    if (uri.hasPort) {
      if (uri.port < 1 || uri.port > 65535) {
        return const DanmakuOutboundProxyValidationResult.invalid(
          errorCode: 'invalid_port',
          errorMessage: 'Proxy port must be between 1 and 65535.',
        );
      }
    } else if (scheme == 'socks5' || scheme == 'socks5h') {
      return const DanmakuOutboundProxyValidationResult.invalid(
        errorCode: 'missing_port',
        errorMessage: 'SOCKS5 proxy URL must specify an explicit port.',
      );
    }

    final hostPart = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
    final portPart = uri.hasPort ? ':${uri.port}' : '';
    final authPart = uri.userInfo.isNotEmpty ? '${uri.userInfo}@' : '';
    return DanmakuOutboundProxyValidationResult(
      isValid: true,
      normalizedUrl: '$scheme://$authPart${hostPart.toLowerCase()}$portPart',
    );
  }

  /// Never exposes embedded credentials or unparseable raw proxy strings.
  String redactedDisplay() {
    switch (mode) {
      case DanmakuOutboundProxyMode.off:
        return 'off';
      case DanmakuOutboundProxyMode.system:
        return 'system';
      case DanmakuOutboundProxyMode.custom:
        final validation = validate();
        if (!validation.isValid || validation.normalizedUrl == null) {
          return '<invalid-custom-proxy>';
        }
        final uri = Uri.parse(validation.normalizedUrl!);
        final hostPart = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
        final portPart = uri.hasPort ? ':${uri.port}' : '';
        final authPrefix = uri.userInfo.isNotEmpty ? '***@' : '';
        return '${uri.scheme}://$authPrefix$hostPart$portPart';
    }
  }

  /// Normalized fingerprint used to detect whether effective proxy settings
  /// actually changed before rotating the generation/session.
  String get effectiveFingerprint {
    switch (mode) {
      case DanmakuOutboundProxyMode.off:
        return 'off';
      case DanmakuOutboundProxyMode.system:
        return 'system';
      case DanmakuOutboundProxyMode.custom:
        final validation = validate();
        if (!validation.isValid || validation.normalizedUrl == null) {
          return 'custom:invalid';
        }
        return 'custom:${validation.normalizedUrl}';
    }
  }

  DanmakuOutboundProxyConfig copyWith({
    DanmakuOutboundProxyMode? mode,
    Object? customProxyUrl = keepNullable,
    bool? allowCredentialsInCustomUrl,
  }) => DanmakuOutboundProxyConfig(
    mode: mode ?? this.mode,
    customProxyUrl: copyNullable(customProxyUrl, this.customProxyUrl),
    allowCredentialsInCustomUrl:
        allowCredentialsInCustomUrl ?? this.allowCredentialsInCustomUrl,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DanmakuOutboundProxyConfig &&
          mode == other.mode &&
          customProxyUrl == other.customProxyUrl &&
          allowCredentialsInCustomUrl == other.allowCredentialsInCustomUrl;

  @override
  int get hashCode =>
      Object.hash(mode, customProxyUrl, allowCredentialsInCustomUrl);
}
