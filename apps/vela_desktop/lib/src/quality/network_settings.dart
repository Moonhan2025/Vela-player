import 'dart:io';

import 'package:flutter/foundation.dart';

import '../config/vela_data_dir.dart';
import '../config/versioned_file_store.dart';
import '../media/remote/auth/stream_transport.dart';

/// Unified outbound proxy mode for all Vela desktop HTTP/streaming consumers.
enum VelaProxyMode { system, direct, custom }

enum StreamSourceNetworkRoute { followGlobal, direct, proxy }

enum StreamRuleProxyMode { followGlobal, direct }

/// Validation result for a custom Bangumi API base URL.
@immutable
final class BangumiBaseUrlValidation {
  const BangumiBaseUrlValidation._({
    required this.isValid,
    this.normalizedUrl,
    this.errorMessage,
  });

  const BangumiBaseUrlValidation.valid(String normalizedUrl)
    : this._(isValid: true, normalizedUrl: normalizedUrl);

  const BangumiBaseUrlValidation.invalid(String errorMessage)
    : this._(isValid: false, errorMessage: errorMessage);

  final bool isValid;
  final String? normalizedUrl;
  final String? errorMessage;
}

/// Immutable unified network & data-source settings persisted locally.
@immutable
final class VelaNetworkSettings {
  const VelaNetworkSettings({
    this.streamSourceRoutes = const {},
    this.proxyMode = VelaProxyMode.system,
    this.streamRuleProxyMode = StreamRuleProxyMode.followGlobal,
    this.customProxyUrl = '',
    this.bangumiBaseUrl = '',
    this.ruleRepositoryAcceleratorPrefix = '',
    this.bangumiImageFollowApi = false,
    this.bangumiImageMirrorBaseUrl = '',
    this.bangumiAutoFallback = false,
    this.bangumiFallbackBaseUrl = '',
  });

  static const String defaultBangumiBaseUrl = 'https://api.bgm.tv';
  static const VelaNetworkSettings defaults = VelaNetworkSettings();

  final Map<String, StreamSourceNetworkRoute> streamSourceRoutes;

  StreamSourceNetworkRoute routeForRule(String ruleId) =>
      streamSourceRoutes[ruleId] ?? StreamSourceNetworkRoute.followGlobal;

  VelaProxyMode effectiveRouteForRule(String ruleId) => switch (routeForRule(ruleId)) {
    StreamSourceNetworkRoute.followGlobal => streamRuleRoute,
    StreamSourceNetworkRoute.direct => VelaProxyMode.direct,
    StreamSourceNetworkRoute.proxy => proxyMode == VelaProxyMode.custom
        ? VelaProxyMode.custom : VelaProxyMode.system,
  };

  final VelaProxyMode proxyMode;
  final StreamRuleProxyMode streamRuleProxyMode;
  VelaProxyMode get streamRuleRoute =>
      streamRuleProxyMode == StreamRuleProxyMode.direct
      ? VelaProxyMode.direct
      : proxyMode;

  final String customProxyUrl;
  String get safeCustomProxyUrl =>
      validateCustomProxyUrl(customProxyUrl) == null
      ? customProxyUrl.trim()
      : '';

  /// Empty string means the official [defaultBangumiBaseUrl].
  /// Non-empty values must be validated HTTPS public URLs.
  final String bangumiBaseUrl;
  final String ruleRepositoryAcceleratorPrefix;
  final bool bangumiImageFollowApi;
  final String bangumiImageMirrorBaseUrl;
  final bool bangumiAutoFallback;
  final String bangumiFallbackBaseUrl;

  static bool _hasTraversalOrEncodedSep(String raw) =>
      RegExp(r'%(?:2f|5c|25|2e)', caseSensitive: false).hasMatch(raw) ||
      RegExp(r'(?:^|[/\\])\.\.(?:[/\\]|$)').hasMatch(raw);

  static String _validatedImageRoot(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || _hasTraversalOrEncodedSep(trimmed)) return '';
    final normalized = validateBangumiBaseUrl(trimmed).normalizedUrl ?? '';
    if (normalized.isEmpty || _hasTraversalOrEncodedSep(normalized)) return '';
    return normalized;
  }

  /// Validated image mirror base URL derived from [bangumiImageFollowApi] or
  /// [bangumiImageMirrorBaseUrl]; empty string when none is configured/valid.
  String get effectiveBangumiImageBaseUrl {
    if (bangumiImageFollowApi) {
      final apiRoot = usesCustomBangumiBaseUrl
          ? effectiveBangumiBaseUrl
          : bangumiFallbackBaseUrl;
      final api = Uri.tryParse(
        validateBangumiBaseUrl(apiRoot).normalizedUrl ?? '',
      );
      if (api == null ||
          api.host.isEmpty ||
          api.host.contains(':') ||
          InternetAddress.tryParse(api.host) != null) {
        return '';
      }
      final derived = Uri(
        scheme: 'https',
        host: 'lain.${api.host}',
        port: api.port,
      ).toString();
      return _validatedImageRoot(derived);
    }
    return _validatedImageRoot(bangumiImageMirrorBaseUrl);
  }

  /// Rewrites official `lain.bgm.tv` cover URLs through
  /// [effectiveBangumiImageBaseUrl] while keeping custom API isolation strict.
  String? rewriteBangumiCoverUrl(String? raw) {
    if (raw == null) return null;
    final trimmed = raw.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasAuthority || uri.userInfo.isNotEmpty) {
      return usesCustomBangumiBaseUrl ? null : raw;
    }
    final isLain = (uri.scheme == 'https' || uri.scheme == 'http') &&
        uri.host.toLowerCase() == 'lain.bgm.tv' &&
        (!uri.hasPort || uri.port == (uri.scheme == 'https' ? 443 : 80));
    if (isLain) {
      if (_hasTraversalOrEncodedSep(trimmed) ||
          _hasTraversalOrEncodedSep(uri.path)) {
        return usesCustomBangumiBaseUrl ? null : raw;
      }
      final base = effectiveBangumiImageBaseUrl;
      if (base.isEmpty) {
        return usesCustomBangumiBaseUrl ? null : raw;
      }
      final rewritten =
          '$base${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}${uri.hasFragment ? '#${uri.fragment}' : ''}';
      final target = Uri.tryParse(rewritten);
      if (target == null ||
          (usesCustomBangumiBaseUrl && !allowsBangumiUri(target))) {
        return null;
      }
      return rewritten;
    }
    if (usesCustomBangumiBaseUrl) {
      return allowsBangumiUri(uri) ? raw : null;
    }
    return raw;
  }

  /// Invalid custom settings stay isolated until explicitly repaired.
  bool allowsBangumiUri(Uri uri) {
    if (!usesCustomBangumiBaseUrl) return true;
    final apiRoot = Uri.tryParse(effectiveBangumiBaseUrl);
    if (apiRoot != null && withinBangumiRoot(apiRoot, uri)) return true;
    final imageRoot = effectiveBangumiImageBaseUrl;
    return imageRoot.isNotEmpty && withinBangumiRoot(Uri.parse(imageRoot), uri);
  }

  static bool withinBangumiRoot(Uri root, Uri uri) {
    return root.hasAuthority &&
        (root.scheme == 'https' || root.scheme == 'http') && uri.scheme == root.scheme &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty &&
        uri.origin == root.origin &&
        !RegExp(r'%(?:2f|5c|25|2e)', caseSensitive: false).hasMatch(uri.path) &&
        (root.path.isEmpty || uri.path == root.path || uri.path.startsWith('${root.path}/'));
  }

  String get effectiveBangumiBaseUrl {
    final trimmed = bangumiBaseUrl.trim();
    if (trimmed.isEmpty) {
      return defaultBangumiBaseUrl;
    }
    final validation = validateBangumiBaseUrl(trimmed);
    if (!validation.isValid ||
        validation.normalizedUrl == null ||
        validation.normalizedUrl!.isEmpty) {
      return 'about:invalid';
    }
    return validation.normalizedUrl!;
  }

  bool get usesCustomBangumiBaseUrl => bangumiBaseUrl.trim().isNotEmpty;

  VelaNetworkSettings copyWith({
    Map<String, StreamSourceNetworkRoute>? streamSourceRoutes,
    VelaProxyMode? proxyMode,
    StreamRuleProxyMode? streamRuleProxyMode,
    String? customProxyUrl,
    String? bangumiBaseUrl,
    String? ruleRepositoryAcceleratorPrefix,
    bool? bangumiImageFollowApi,
    String? bangumiImageMirrorBaseUrl,
    bool? bangumiAutoFallback,
    String? bangumiFallbackBaseUrl,
  }) {
    return VelaNetworkSettings(
      streamSourceRoutes: Map.unmodifiable(streamSourceRoutes ?? this.streamSourceRoutes),
      proxyMode: proxyMode ?? this.proxyMode,
      streamRuleProxyMode: streamRuleProxyMode ?? this.streamRuleProxyMode,
      customProxyUrl: customProxyUrl ?? this.customProxyUrl,
      bangumiBaseUrl: bangumiBaseUrl ?? this.bangumiBaseUrl,
      ruleRepositoryAcceleratorPrefix:
          ruleRepositoryAcceleratorPrefix ??
          this.ruleRepositoryAcceleratorPrefix,
      bangumiImageFollowApi:
          bangumiImageFollowApi ?? this.bangumiImageFollowApi,
      bangumiImageMirrorBaseUrl:
          bangumiImageMirrorBaseUrl ?? this.bangumiImageMirrorBaseUrl,
      bangumiAutoFallback: bangumiAutoFallback ?? this.bangumiAutoFallback,
      bangumiFallbackBaseUrl:
          bangumiFallbackBaseUrl ?? this.bangumiFallbackBaseUrl,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'streamSourceRoutes': streamSourceRoutes.map((id, route) => MapEntry(id, route.name)),
    'streamRuleProxyMode': streamRuleProxyMode.name,
    'proxyMode': proxyMode.name,
    'customProxyUrl': safeCustomProxyUrl,
    'bangumiBaseUrl': bangumiBaseUrl,
    'ruleRepositoryAcceleratorPrefix': ruleRepositoryAcceleratorPrefix,
    'bangumiImageFollowApi': bangumiImageFollowApi,
    'bangumiImageMirrorBaseUrl': bangumiImageMirrorBaseUrl,
    'bangumiAutoFallback': bangumiAutoFallback,
    'bangumiFallbackBaseUrl': bangumiFallbackBaseUrl,
  };

  factory VelaNetworkSettings.fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) {
      return defaults;
    }
    String readUrl(String key) {
      final value = raw[key];
      return value is String
          ? validateBangumiBaseUrl(value).normalizedUrl ?? ''
          : '';
    }

    final routes = <String, StreamSourceNetworkRoute>{};
    final overrides = raw['streamSourceRoutes'];
    if (overrides is Map) {
      for (final entry in overrides.entries) {
        final id = entry.key;
        if (id is! String || id.trim().isEmpty || id.length > 256 ||
            RegExp(r'[\x00-\x1f\x7f]').hasMatch(id)) {
          continue;
        }
        final route = StreamSourceNetworkRoute.values.where((v) => v.name == entry.value).firstOrNull;
        if (route != null) routes[id] = route;
      }
    }
    final rawMode = raw['proxyMode'];
    final mode = VelaProxyMode.values
        .where((item) => item.name == rawMode)
        .firstOrNull;
    final rawCustomProxy = raw['customProxyUrl'];
    final customProxy =
        rawCustomProxy is String &&
            validateCustomProxyUrl(rawCustomProxy) == null
        ? rawCustomProxy.trim()
        : '';
    final rawBangumi = raw['bangumiBaseUrl'];
    final fields = defaults.toJson();
    final invalidSourceFields = raw.entries.any((entry) {
      final key = entry.key;
      if (key is! String || !key.startsWith('bangumi')) return false;
      final expected = fields[key];
      if (expected == null || expected is bool && entry.value is! bool ||
          expected is String && entry.value is! String) {
        return true;
      }
      return !raw.containsKey('bangumiBaseUrl') && entry.value != expected;
    });
    var bangumi = rawBangumi is String
        ? rawBangumi.trim()
        : !raw.containsKey('bangumiBaseUrl')
        ? ''
        : 'about:invalid';
    if (rawBangumi is String && rawBangumi.trim().isNotEmpty) {
      final validation = validateBangumiBaseUrl(rawBangumi);
      if (validation.isValid && validation.normalizedUrl != null) {
        bangumi = validation.normalizedUrl!;
      }
    }
    return VelaNetworkSettings(
      streamSourceRoutes: Map.unmodifiable(routes),
      streamRuleProxyMode:
          raw['streamRuleProxyMode'] == StreamRuleProxyMode.direct.name
          ? StreamRuleProxyMode.direct
          : StreamRuleProxyMode.followGlobal,
      proxyMode: mode ?? VelaProxyMode.system,
      customProxyUrl: customProxy,
      bangumiBaseUrl: invalidSourceFields ? 'about:invalid' : bangumi,
      ruleRepositoryAcceleratorPrefix: readUrl(
        'ruleRepositoryAcceleratorPrefix',
      ),
      bangumiImageFollowApi: raw['bangumiImageFollowApi'] == true,
      bangumiImageMirrorBaseUrl: readUrl('bangumiImageMirrorBaseUrl'),
      bangumiAutoFallback: raw['bangumiAutoFallback'] == true,
      bangumiFallbackBaseUrl: readUrl('bangumiFallbackBaseUrl'),
    );
  }

  /// Validates a custom proxy URL (`http://host:port` or `https://host:port`).
  /// Returns an error message when invalid, or `null` when valid.
  static String? validateCustomProxyUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      return '请输入代理地址，例如 http://example.invalid:8080';
    }
    if (trimmed.contains(RegExp(r'\s'))) {
      return '代理地址不能包含空格';
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null) {
      return '代理地址格式无效，仅支持 http://host:port 或 https://host:port';
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      return '代理地址格式无效，仅支持 http:// 或 https:// 协议';
    }
    if (!uri.hasAuthority || uri.host.trim().isEmpty) {
      return '代理地址缺少主机名';
    }
    if (uri.userInfo.isNotEmpty ||
        trimmed.contains('@') ||
        uri.host.contains('%')) {
      return '自定义代理不支持账号密码，请使用无认证的代理地址';
    }
    if (uri.hasQuery ||
        uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/') ||
        trimmed.contains(String.fromCharCode(92)) ||
        !RegExp(
          r'^https?://[^/?#]+/?$',
          caseSensitive: false,
        ).hasMatch(trimmed)) {
      return '代理地址只能包含协议、主机和端口';
    }
    if (uri.hasPort && (uri.port <= 0 || uri.port > 65535)) {
      return '代理端口必须在 1 到 65535 之间';
    }
    return null;
  }

  /// Validates a custom Bangumi API base URL with strict HTTPS and
  /// SSRF / private-network host checks.
  static BangumiBaseUrlValidation validateBangumiBaseUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      return const BangumiBaseUrlValidation.valid('');
    }
    if (trimmed.contains(RegExp(r'\s'))) {
      return const BangumiBaseUrlValidation.invalid('镜像地址不能包含空格');
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null) {
      return const BangumiBaseUrlValidation.invalid('请输入合法的 HTTPS 地址');
    }
    if (uri.scheme.toLowerCase() != 'https') {
      return const BangumiBaseUrlValidation.invalid(
        '自定义 Bangumi 地址必须使用 https:// 协议',
      );
    }
    if (!uri.hasAuthority || uri.host.trim().isEmpty) {
      return const BangumiBaseUrlValidation.invalid('地址缺少有效域名');
    }
    if (uri.userInfo.isNotEmpty) {
      return const BangumiBaseUrlValidation.invalid('地址不允许包含用户名或密码');
    }
    if (uri.hasQuery || uri.hasFragment) {
      return const BangumiBaseUrlValidation.invalid('地址不能包含查询参数或锚点');
    }
    if (uri.hasPort && (uri.port <= 0 || uri.port > 65535)) {
      return const BangumiBaseUrlValidation.invalid('端口必须在 1 到 65535 之间');
    }
    final host = uri.host.trim().toLowerCase();
    if (_isPrivateOrLocalHost(host)) {
      return const BangumiBaseUrlValidation.invalid('出于安全限制，不允许使用本机或内网私有地址');
    }
    var normalizedPath = uri.path;
    while (normalizedPath.endsWith('/')) {
      normalizedPath = normalizedPath.substring(0, normalizedPath.length - 1);
    }
    final normalized = uri
        .replace(scheme: 'https', host: host, path: normalizedPath)
        .toString();
    return BangumiBaseUrlValidation.valid(normalized);
  }

  static bool _isPrivateOrLocalHost(String host) {
    if (host.isEmpty || host.endsWith('.')) {
      return true;
    }
    if (host == 'localhost' ||
        host.endsWith('.localhost') ||
        host.endsWith('.local') ||
        host.endsWith('.internal') ||
        host.endsWith('.lan') ||
        host.endsWith('.home.arpa')) {
      return true;
    }
    final unbracketed = host.startsWith('[') && host.endsWith(']')
        ? host.substring(1, host.length - 1)
        : host;
    final parsedIp = InternetAddress.tryParse(unbracketed);
    if (parsedIp != null) {
      return !StreamAddressPolicy.isPublicAddress(parsedIp);
    }
    if (!host.contains('.') ||
        !RegExp(r'^[a-z0-9.-]+$').hasMatch(host) ||
        host.contains('..') ||
        RegExp(r'^(?:0x[0-9a-f]+|[0-9]+)(?:\.(?:0x[0-9a-f]+|[0-9]+))*$')
            .hasMatch(host)) {
      return true;
    }
    return false;
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is VelaNetworkSettings &&
        other.ruleRepositoryAcceleratorPrefix ==
            ruleRepositoryAcceleratorPrefix &&
        other.bangumiImageFollowApi == bangumiImageFollowApi &&
        other.bangumiImageMirrorBaseUrl == bangumiImageMirrorBaseUrl &&
        other.bangumiAutoFallback == bangumiAutoFallback &&
        other.bangumiFallbackBaseUrl == bangumiFallbackBaseUrl &&
        mapEquals(other.streamSourceRoutes, streamSourceRoutes) &&
        other.streamRuleProxyMode == streamRuleProxyMode &&
        other.proxyMode == proxyMode &&
        other.customProxyUrl == customProxyUrl &&
        other.bangumiBaseUrl == bangumiBaseUrl;
  }

  @override
  int get hashCode => Object.hash(
    proxyMode,
    Object.hashAllUnordered(streamSourceRoutes.entries.map((e) => Object.hash(e.key, e.value))),
    streamRuleProxyMode,
    ruleRepositoryAcceleratorPrefix,
    bangumiImageFollowApi,
    bangumiImageMirrorBaseUrl,
    bangumiAutoFallback,
    bangumiFallbackBaseUrl,
    customProxyUrl,
    bangumiBaseUrl,
  );
}

enum NetworkLoadState { missingFirstRun, loading, valid, corruptReadError }

/// Global listenable store for [VelaNetworkSettings], backed by
/// [VersionedFileStore] in the machine-local Vela data directory.
final class VelaNetworkSettingsStore {
  VelaNetworkSettingsStore({
    String? filePath,
    this.persistToDisk = true,
    VelaNetworkSettings initial = VelaNetworkSettings.defaults,
  }) : _fileStore = persistToDisk
           ? VersionedFileStore(
               file: File(filePath ?? defaultFilePath()),
               fileName: 'vela_network_settings.json',
               schemaVersion: 1,
             )
           : null,
       _notifier = ValueNotifier<VelaNetworkSettings>(initial),
       _state = persistToDisk ? NetworkLoadState.loading : NetworkLoadState.valid;

  NetworkLoadState _state;
  NetworkLoadState get loadState => _state;
  bool get loading => _state == NetworkLoadState.loading;
  bool get corrupt => _state == NetworkLoadState.corruptReadError;

  bool get canRequestBangumi => !loading && !corrupt &&
      value.effectiveBangumiBaseUrl != 'about:invalid';

  String? allowedCover(String? raw) {
    if (!canRequestBangumi) return null;
    final rewritten = value.rewriteBangumiCoverUrl(raw);
    final uri = Uri.tryParse(rewritten?.trim() ?? '');
    if (uri == null || !uri.hasAuthority || !value.allowsBangumiUri(uri)) return null;
    return uri.toString();
  }

  // main binds the disk-backed store before creating any network clients.
  static VelaNetworkSettingsStore instance = VelaNetworkSettingsStore(
    persistToDisk: false,
  );

  static String defaultFilePath() {
    return VelaDataDir.current().child('vela_network_settings.json');
  }

  final VersionedFileStore? _fileStore;
  final bool persistToDisk;
  final ValueNotifier<VelaNetworkSettings> _notifier;
  Future<void>? _loadFuture;
  int _revision = 0;
  int _ruleNetworkRevision = 0;
  int get ruleNetworkRevision => _ruleNetworkRevision;
  final _bangumiChanges = ValueNotifier<int>(0);
  int _bangumiScopeRevision = 0;
  int get bangumiScopeRevision => _bangumiScopeRevision;
  Listenable get bangumiChanges => _bangumiChanges;
  final _revisions = ValueNotifier<int>(0);
  Listenable get revisionChanges => _revisions;

  void _publish(VelaNetworkSettings next) {
    final old = value;
    final proxyChanged = old.proxyMode != next.proxyMode || old.customProxyUrl != next.customProxyUrl;
    if (proxyChanged || old.streamRuleProxyMode != next.streamRuleProxyMode ||
        !mapEquals(old.streamSourceRoutes, next.streamSourceRoutes)) {
      _ruleNetworkRevision++;
    }
    if (proxyChanged || old.bangumiBaseUrl != next.bangumiBaseUrl ||
        old.bangumiAutoFallback != next.bangumiAutoFallback ||
        old.bangumiFallbackBaseUrl != next.bangumiFallbackBaseUrl ||
        old.bangumiImageFollowApi != next.bangumiImageFollowApi ||
        old.bangumiImageMirrorBaseUrl != next.bangumiImageMirrorBaseUrl) {
      _bangumiScopeRevision++;
    }
    _revision++;
    _notifier.value = next;
    _bangumiChanges.value = _bangumiScopeRevision;
    // Reapplying identical settings also invalidates network operations.
    _revisions.value = _revision;
  }

  VelaNetworkSettings get value => _notifier.value;
  ValueListenable<VelaNetworkSettings> get listenable => _notifier;

  /// Monotonically increasing counter bumped on every applied change so
  /// long-lived HTTP clients hot-reload immediately without waiting for TTL.
  int get revision => _revision;

  Future<void> load() => ensureLoaded();

  Future<void> ensureLoaded() => _loadFuture ??= _load();

  Future<void> _load() async {
    if (_fileStore == null) return;
    try {
      if (_fileStore.missingOnFirstRead) {
        _state = NetworkLoadState.missingFirstRun;
        return;
      }
      final result = await _fileStore.readChecked();
      if (result.missing) {
        _state = NetworkLoadState.missingFirstRun;
        return;
      }
      final doc = result.payload;
      if (doc == null) throw const FormatException();
      if (doc.isNotEmpty && !doc.keys.any(VelaNetworkSettings.defaults.toJson().containsKey)) {
        throw const FormatException();
      }
      // Validate before the legacy decoder can discard misspelled settings.
      final fields = VelaNetworkSettings.defaults.toJson();
      String canonical(String key) =>
          key.toLowerCase().replaceAll(RegExp('[^a-z0-9]'), '');
      final names = fields.keys.map(canonical).toSet();
      for (final entry in doc.entries) {
        final key = entry.key;
        final raw = entry.value;
        final expected = fields[key];
        if (expected == null) {
          final name = canonical(key);
          if (names.contains(name) || name.startsWith('bangumi')) {
            throw const FormatException();
          }
          continue;
        }
        if (expected is bool && raw is! bool ||
            expected is String && raw is! String ||
            key == 'proxyMode' && !VelaProxyMode.values.any((m) => m.name == raw) ||
            key == 'streamRuleProxyMode' && !StreamRuleProxyMode.values.any((m) => m.name == raw)) {
          throw const FormatException();
        }
        if (key == 'streamSourceRoutes' && (raw is! Map ||
            raw.entries.any((e) => e.key is! String ||
                (e.key as String).trim().isEmpty ||
                !StreamSourceNetworkRoute.values.any((m) => m.name == e.value)))) {
          throw const FormatException();
        }
      }
      final loaded = VelaNetworkSettings.fromJson(doc);
      _state = loaded.effectiveBangumiBaseUrl == 'about:invalid'
          ? NetworkLoadState.corruptReadError : NetworkLoadState.valid;
      if (loaded != value) {
        _publish(loaded);
      }
      if (doc.containsKey('customProxyUrl') && doc['customProxyUrl'] != loaded.customProxyUrl) {
        await _fileStore.write({...doc, 'customProxyUrl': loaded.customProxyUrl});
      }
    } catch (_) {
      _state = NetworkLoadState.corruptReadError;
      _publish(value.copyWith(bangumiBaseUrl: 'about:invalid'));
    }
  }

  Future<void> update(VelaNetworkSettings next) async {
    // Reject credential-bearing snapshots before touching the disk store.
    if (next.customProxyUrl.trim().isNotEmpty) {
      final error = VelaNetworkSettings.validateCustomProxyUrl(next.customProxyUrl);
      if (error != null) throw ArgumentError(error);
    }
    final preserveSource = loading && next.bangumiBaseUrl == value.bangumiBaseUrl;
    return mutate((current) => preserveSource
        ? next.copyWith(bangumiBaseUrl: current.bangumiBaseUrl)
        : next);
  }

  Future<void> mutate(
    VelaNetworkSettings Function(VelaNetworkSettings current) transform, {
    bool clearsBangumiCorruption = false,
  }) async {
    if (loading) await ensureLoaded();
    // Publish synchronously after sampling. VersionedFileStore orders writes.
    final protected = corrupt && !clearsBangumiCorruption;
    var next = transform(value);
    if (protected) next = next.copyWith(bangumiBaseUrl: 'about:invalid');
    String checked(String value) {
      final result = VelaNetworkSettings.validateBangumiBaseUrl(value);
      if (!result.isValid) throw ArgumentError(result.errorMessage);
      return result.normalizedUrl!;
    }

    next = next.copyWith(
      bangumiFallbackBaseUrl: checked(next.bangumiFallbackBaseUrl),
      bangumiImageMirrorBaseUrl: checked(next.bangumiImageMirrorBaseUrl),
      ruleRepositoryAcceleratorPrefix: checked(
        next.ruleRepositoryAcceleratorPrefix,
      ),
    );
    final normalizedBangumi = next.bangumiBaseUrl.trim();
    if (!protected && normalizedBangumi.isNotEmpty) {
      final validation = VelaNetworkSettings.validateBangumiBaseUrl(
        normalizedBangumi,
      );
      if (!validation.isValid) {
        throw ArgumentError.value(
          next.bangumiBaseUrl,
          'bangumiBaseUrl',
          validation.errorMessage ?? '无效的 Bangumi 镜像地址',
        );
      }
      next = next.copyWith(bangumiBaseUrl: validation.normalizedUrl ?? '');
    } else if (!protected && next.bangumiBaseUrl.isNotEmpty) {
      next = next.copyWith(bangumiBaseUrl: '');
    }
    final normalizedProxy = next.customProxyUrl.trim();
    if (normalizedProxy.isNotEmpty) {
      final error = VelaNetworkSettings.validateCustomProxyUrl(normalizedProxy);
      if (error != null) throw ArgumentError(error);
    }
    if (normalizedProxy != next.customProxyUrl) {
      next = next.copyWith(customProxyUrl: normalizedProxy);
    }
    if (!protected) _state = NetworkLoadState.valid;
    _publish(next);
    await _fileStore?.write(next.toJson());
  }

  Future<void> setProxyMode(VelaProxyMode mode) =>
      mutate((current) => current.copyWith(proxyMode: mode));

  Future<void> setCustomProxyUrl(String url) =>
      mutate((current) => current.copyWith(customProxyUrl: url.trim()));

  Future<void> setBangumiBaseUrl(String url) => mutate(
    (current) => current.copyWith(bangumiBaseUrl: url.trim()),
    clearsBangumiCorruption: true,
  );

  Future<void> resetBangumiBaseUrl() => setBangumiBaseUrl('');

  void dispose() {
    _bangumiChanges.dispose();
    _revisions.dispose();
    _notifier.dispose();
  }
}
