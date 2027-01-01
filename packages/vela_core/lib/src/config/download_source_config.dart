import 'package:meta/meta.dart';

/// Only categories cross the UI boundary, never a resolved URL.
enum DownloadHitSource { mirror, officialDirect, cache }

enum DownloadSourceMode { autoMirror, officialDirect }

@immutable
final class DownloadSourcePreferences {
  const DownloadSourcePreferences._(this.mode, this.customMirrorPrefix);
  static const defaults = DownloadSourcePreferences._(
    DownloadSourceMode.autoMirror,
    null,
  );

  factory DownloadSourcePreferences({
    DownloadSourceMode mode = DownloadSourceMode.autoMirror,
    String? customMirrorPrefix,
  }) => DownloadSourcePreferences._(mode, _normalize(customMirrorPrefix));

  final DownloadSourceMode mode;
  final String? customMirrorPrefix;

  static String? _normalize(String? input) {
    if (input == null || input.trim().isEmpty) return null;
    final value = input.trim();
    final uri = Uri.tryParse(value);
    final label = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');
    if (uri == null ||
        uri.scheme != 'https' ||
        !uri.hasAuthority ||
        uri.host.length > 253 ||
        !uri.host.contains('.') ||
        !uri.host.split('.').every(label.hasMatch) ||
        !RegExp(r'^[a-z]{2,63}$').hasMatch(uri.host.split('.').last) ||
        const [
          '.localhost',
          '.local',
          '.internal',
          '.lan',
          '.home.arpa',
        ].any(uri.host.endsWith) ||
        uri.port < 1 ||
        uri.port > 65535 ||
        !RegExp(
          r'^https://[a-zA-Z0-9.-]+(?::[0-9]+)?(?:/[-a-zA-Z0-9._~/]*)?$',
          caseSensitive: false,
        ).hasMatch(value) ||
        value.split('/').any((s) => s == '.' || s == '..')) {
      throw const FormatException('Invalid HTTPS mirror prefix');
    }
    return uri.toString().replaceFirst(RegExp(r'/*$'), '/');
  }

  factory DownloadSourcePreferences.fromJson(Object? raw) {
    if (raw is! Map) return defaults;
    final mode = raw['mode'] == DownloadSourceMode.officialDirect.name
        ? DownloadSourceMode.officialDirect
        : DownloadSourceMode.autoMirror;
    final prefix = raw['customMirrorPrefix'];
    try {
      return DownloadSourcePreferences(
        mode: mode,
        customMirrorPrefix: prefix is String? ? prefix : null,
      );
    } on FormatException {
      return DownloadSourcePreferences(mode: mode);
    }
  }

  Map<String, Object?> toJson() => {
    'mode': mode.name,
    'customMirrorPrefix': ?customMirrorPrefix,
  };
  Map<String, Object> toDiagnostics() => {
    'mode': mode.name,
    'hasCustomMirror': customMirrorPrefix != null,
  };

  @override
  bool operator ==(Object other) =>
      other is DownloadSourcePreferences &&
      other.mode == mode &&
      other.customMirrorPrefix == customMirrorPrefix;
  @override
  int get hashCode => Object.hash(mode, customMirrorPrefix);
}

abstract final class DownloadMirrorRouter {
  static const _prefixes = ['https://gh-proxy.com/', 'https://ghfast.top/'];

  static bool isReleaseAsset(Uri uri) {
    if (uri.scheme != 'https' ||
        uri.hasPort ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        uri.path.length <= 1) {
      return false;
    }
    return switch (uri.host) {
      'github.com' => RegExp(
        r'^/[^/]+/[^/]+/releases/(?:download/[^/]+|latest/download)/[^/]+$',
      ).hasMatch(uri.path),
      'release-assets.githubusercontent.com' ||
      'objects.githubusercontent.com' ||
      'github-releases.githubusercontent.com' => true,
      _ => false,
    };
  }

  static List<Uri> buildCandidateUris(
    Uri officialUri,
    DownloadSourcePreferences prefs,
  ) {
    // Never disclose signed query strings to a public proxy.
    if (prefs.mode == DownloadSourceMode.officialDirect ||
        !isReleaseAsset(officialUri) ||
        officialUri.hasQuery) {
      return [officialUri];
    }
    return [
      for (final prefix in <String>{?prefs.customMirrorPrefix, ..._prefixes})
        Uri.parse('$prefix$officialUri'),
      officialUri,
    ];
  }
}

/// Ephemeral task progress. Only the active writer accepts a route choice.
/// The last index is official. Other indices follow the user's mirror order.
enum DownloadRouteReason {
  connecting,
  sampling,
  initial,
  slow,
  manual,
  fallback,
  restart,
  resume,
}

@immutable
final class DownloadRouteNotice {
  const DownloadRouteNotice({
    required this.index,
    required this.count,
    required this.offset,
    required this.reason,
    this.select,
  });

  /// -1 during initial sampling, before opening any payload connection.
  final int index;
  final int count;
  final int offset;
  final DownloadRouteReason reason;
  final bool Function(int index)? select;
}
