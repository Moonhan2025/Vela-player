import 'package:vela_core/vela_core.dart';

import 'network_settings.dart';

final class NetworkAccelerationPolicy {
  const NetworkAccelerationPolicy(this.settings);
  final VelaNetworkSettings settings;

  /// Derive the configured prefixes from the same public release asset
  /// router. Never forward arbitrary API paths, credentials or signed queries.
  static List<Uri> releaseCandidates(Uri api, DownloadSourcePreferences prefs) {
    if (api.originOrEmpty != 'https://api.github.com' ||
        !const {
          '/repos/Moonhan2025/Vela-player/releases',
          '/repos/Moonhan2025/Vela-player/releases/latest',
        }.contains(api.path) ||
        api.hasFragment ||
        api.queryParameters.entries.any(
          (e) =>
              !const {'page', 'per_page'}.contains(e.key) ||
              int.tryParse(e.value) == null,
        )) {
      return [api];
    }
    final manifest = Uri.https(
      'github.com',
      '/Moonhan2025/Vela-player/releases/latest/download/SHA256SUMS.txt',
    );
    return [
      for (final candidate in DownloadMirrorRouter.buildCandidateUris(
        manifest,
        prefs,
      ))
        if (candidate == manifest)
          api
        else
          Uri.parse(
            candidate.toString().replaceFirst(
              manifest.toString(),
              api.toString(),
            ),
          ),
    ];
  }

  static String _root(String raw) =>
      VelaNetworkSettings.validateBangumiBaseUrl(raw).normalizedUrl ?? '';

  String? get backup {
    final root = _root(settings.bangumiFallbackBaseUrl);
    return settings.bangumiAutoFallback &&
            !settings.usesCustomBangumiBaseUrl &&
            root.isNotEmpty &&
            root != VelaNetworkSettings.defaultBangumiBaseUrl
        ? root
        : null;
  }

  /// Retry only a transport failure or a temporary server outage.
  /// Never replay a cancellation, a rate limit or an empty search.
  Future<T> recover<T>({
    required String primaryUrl,
    required T primary,
    required bool unavailable,
    required Future<T> Function(String root) retry,
    required bool Function(T value) failed,
  }) async {
    final root = backup;
    if (!unavailable ||
        root == null ||
        primaryUrl != VelaNetworkSettings.defaultBangumiBaseUrl) {
      return primary;
    }
    final alternative = await retry(root);
    return failed(alternative) ? primary : alternative;
  }

  String? cover(String? url) {
    if (settings.usesCustomBangumiBaseUrl) {
      final target = Uri.tryParse(url ?? '');
      return target != null && settings.allowsBangumiUri(target) ? url : null;
    }
    if (url == null) return null;
    final uri = Uri.tryParse(url);
    if (uri == null || uri.originOrEmpty != 'https://lain.bgm.tv') return url;
    var base = _root(settings.bangumiImageMirrorBaseUrl);
    if (settings.bangumiImageFollowApi) {
      final api = Uri.tryParse(
        _root(
          settings.usesCustomBangumiBaseUrl
              ? settings.bangumiBaseUrl
              : settings.bangumiFallbackBaseUrl,
        ),
      );
      if (api == null || api.host.isEmpty || api.host.contains(':')) return url;
      base = _root(
        Uri(
          scheme: 'https',
          host: 'lain.${api.host}',
          port: api.port,
        ).toString(),
      );
    }
    return base.isEmpty
        ? url
        : '$base${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}${uri.hasFragment ? '#${uri.fragment}' : ''}';
  }

  Uri repository(Uri uri) {
    final prefix = _root(settings.ruleRepositoryAcceleratorPrefix);
    if (prefix.isEmpty ||
        !const {
          'https://github.com',
          'https://raw.githubusercontent.com',
        }.contains(uri.originOrEmpty)) {
      return uri;
    }
    return Uri.parse('$prefix/$uri');
  }
}

extension on Uri {
  String get originOrEmpty =>
      scheme == 'https' && host.isNotEmpty && userInfo.isEmpty ? origin : '';
}
