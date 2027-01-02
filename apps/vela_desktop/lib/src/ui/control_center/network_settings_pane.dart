import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart' show VelaAccentPalette;

import '../../media/bangumi/index.dart';
import '../../config/index.dart' show VelaNetworkSettings, VelaNetworkSettingsStore, VelaProxyMode, StreamRuleProxyMode, DiagnosticProxyMode, NetworkProxyStatus, NetworkProxyReader;
import '../appearance_tokens_ext.dart';
import 'control_center_widgets.dart';

typedef BangumiConnectivityTester = Future<BangumiConnectivityResult> Function(
  VelaNetworkSettings settings,
);

/// Control Center pane for unified outbound proxy mode, Bangumi API source,
/// connectivity check, and discovery cache management.
class NetworkSettingsPane extends StatefulWidget {
  const NetworkSettingsPane({
    super.key,
    this.settingsStore,
    this.proxyResolver,
    this.discoveryCache,
    this.onTestConnectivity,
    this.onToast,
  });

  final VelaNetworkSettingsStore? settingsStore;
  final Object? proxyResolver;
  final BangumiDiscoveryCache? discoveryCache;
  final BangumiConnectivityTester? onTestConnectivity;
  final ValueChanged<String>? onToast;

  @override
  State<NetworkSettingsPane> createState() => _NetworkSettingsPaneState();
}

class _NetworkSettingsPaneState extends State<NetworkSettingsPane> {
  VelaNetworkSettingsStore get _store =>
      widget.settingsStore ?? VelaNetworkSettingsStore.instance;
  BangumiDiscoveryCache get _cache =>
      widget.discoveryCache ?? BangumiDiscoveryCache.instance;

  final _customProxyController = TextEditingController();
  final _bangumiUrlController = TextEditingController();
  VelaNetworkSettings? _previous;
  int _generation = 0;
  final _backup = TextEditingController();
  final _image = TextEditingController();
  final _prefix = TextEditingController();
  bool _auto = false;
  bool _follow = false;
  String? _error;
  String? _diagnostics;
  bool _customBangumiSelected = false;
  String? _proxyError;
  String? _bangumiError;
  NetworkProxyStatus? _resolvedProxy;
  bool _resolvingProxy = false;

  bool _testingConnectivity = false;
  BangumiConnectivityResult? _connectivityResult;

  BangumiDiscoveryCacheStats _cacheStats = BangumiDiscoveryCacheStats.empty;
  bool _clearingCache = false;

  @override
  void initState() {
    super.initState();
    _store.revisionChanges.addListener(_onStoreChanged);
    _onStoreChanged();
    unawaited(_refreshCacheStats());
  }

  @override
  void didUpdateWidget(NetworkSettingsPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget.settingsStore ?? VelaNetworkSettingsStore.instance;
    if (old == _store) return;
    old.revisionChanges.removeListener(_onStoreChanged);
    _store.revisionChanges.addListener(_onStoreChanged);
    _previous = null;
    _onStoreChanged();
  }

  @override
  void dispose() {
    _store.revisionChanges.removeListener(_onStoreChanged);
    _customProxyController.dispose();
    _backup.dispose();
    _image.dispose();
    _prefix.dispose();
    _bangumiUrlController.dispose();
    super.dispose();
  }

  void _onStoreChanged() {
    if (!mounted) return;
    final old = _previous;
    final next = _store.value;
    _previous = next;
    // Keep unsaved edits when another entry updates unrelated settings.
    if (old?.safeCustomProxyUrl != next.safeCustomProxyUrl) {
      _customProxyController.text = next.safeCustomProxyUrl;
      _proxyError = null;
    }
    if (old?.bangumiBaseUrl != next.bangumiBaseUrl) {
      _customBangumiSelected = next.usesCustomBangumiBaseUrl;
      _bangumiUrlController.text = next.bangumiBaseUrl;
      _bangumiError = null;
    }
    if (old?.bangumiFallbackBaseUrl != next.bangumiFallbackBaseUrl) _backup.text = next.bangumiFallbackBaseUrl;
    if (old?.bangumiImageMirrorBaseUrl != next.bangumiImageMirrorBaseUrl) _image.text = next.bangumiImageMirrorBaseUrl;
    if (old?.ruleRepositoryAcceleratorPrefix != next.ruleRepositoryAcceleratorPrefix) _prefix.text = next.ruleRepositoryAcceleratorPrefix;
    if (old?.bangumiAutoFallback != next.bangumiAutoFallback) _auto = next.bangumiAutoFallback;
    if (old?.bangumiImageFollowApi != next.bangumiImageFollowApi) _follow = next.bangumiImageFollowApi;
    setState(() {
      _testingConnectivity = false;
      _connectivityResult = null;
      _diagnostics = null;
      _resolvedProxy = null;
      _resolvingProxy = true;
    });
    unawaited(_refreshResolvedProxy(++_generation));
  }

  Future<void> _refreshResolvedProxy(int generation) async {
    NetworkProxyStatus? resolved;
    try {
      resolved = await NetworkProxyReader(resolver: widget.proxyResolver).read(_store.value);
    } catch (_) {
      resolved = null; // Failed lookup cannot establish a direct connection.
    }
    if (!mounted || generation != _generation) return;
    setState(() {
      _resolvedProxy = resolved;
      _resolvingProxy = false;
    });
  }

  Future<void> _refreshCacheStats() async {
    final stats = await _cache.stats();
    if (!mounted) return;
    setState(() => _cacheStats = stats);
  }

  Future<void> _save(Future<void> write, [String? message]) async {
    final store = _store;
    try {
      await write;
    } catch (_) {
      message = '网络设置保存失败，请检查地址和目录写入权限';
    }
    if (mounted && store == _store && message != null) widget.onToast?.call(message);
  }

  Future<void> _selectProxyMode(VelaProxyMode mode) async {
    setState(() => _proxyError = null);
    if (mode == VelaProxyMode.custom) {
      final raw = _customProxyController.text.trim();
      final err = VelaNetworkSettings.validateCustomProxyUrl(raw);
      _proxyError = raw.isEmpty ? null : err;
      await _save(_store.mutate(
        (current) => current.copyWith(proxyMode: mode, customProxyUrl: err == null ? raw : ''),
      ));
      return;
    }
    await _save(_store.setProxyMode(mode));
  }

  Future<void> _saveCustomProxy() async {
    final raw = _customProxyController.text.trim();
    final err = VelaNetworkSettings.validateCustomProxyUrl(raw);
    if (err != null) {
      setState(() => _proxyError = err);
      return;
    }
    setState(() => _proxyError = null);
    await _save(_store.mutate((s) => s.copyWith(
      proxyMode: VelaProxyMode.custom, customProxyUrl: raw,
    )), '自定义代理已生效');
  }

  Future<void> _selectBangumiSource({required bool custom}) async {
    setState(() {
      _customBangumiSelected = custom;
      _bangumiError = null;
    });
    if (!custom) {
      _bangumiUrlController.clear();
      await _save(_store.resetBangumiBaseUrl(), '已恢复 Bangumi 官方源');
    }
  }

  Future<void> _saveCustomBangumiUrl() async {
    final raw = _bangumiUrlController.text.trim();
    if (raw.isEmpty) {
      setState(() => _bangumiError = '请输入合法的 HTTPS 镜像地址');
      return;
    }
    final validation = VelaNetworkSettings.validateBangumiBaseUrl(raw);
    if (!validation.isValid) {
      setState(() => _bangumiError = validation.errorMessage);
      return;
    }
    setState(() => _bangumiError = null);
    final normalized = validation.normalizedUrl ?? '';
    _bangumiUrlController.text = normalized;
    await _save(_store.setBangumiBaseUrl(normalized), 'Bangumi 数据源已更新');
  }

  Future<void> _saveAcceleration() async {
    for (final c in [_backup, _image, _prefix]) {
      final check = VelaNetworkSettings.validateBangumiBaseUrl(c.text);
      if (!check.isValid) {
        setState(() => _error = check.errorMessage);
        return;
      }
    }
    if (_auto && _backup.text.trim().isEmpty) {
      setState(() => _error = '请填写备用镜像地址');
      return;
    }
    setState(() => _error = null);
    final backup = _backup.text, image = _image.text, prefix = _prefix.text;
    final auto = _auto, follow = _follow;
    await _save(_store.mutate(
      (current) => current.copyWith(
        bangumiFallbackBaseUrl: backup,
        bangumiAutoFallback: auto,
        bangumiImageMirrorBaseUrl: image,
        bangumiImageFollowApi: follow,
        ruleRepositoryAcceleratorPrefix: prefix,
      ),
    ), '访问加速设置已保存');
  }

  Widget _address(TextEditingController controller, String label, String key,
      {String helperText = '仅支持公网 HTTPS 地址，留空则直连'}) =>
      TextField(
        key: ValueKey(key),
        controller: controller,
        decoration: InputDecoration(
          labelText: label,
          hintText: 'https://example.invalid',
          helperText: helperText,
        ),
      );

  Future<BangumiConnectivityResult> _probe(VelaNetworkSettings settings) async {
    final client = HttpBangumiSearchClient(
      baseUrl: settings.usesCustomBangumiBaseUrl ? settings.effectiveBangumiBaseUrl : null,
    );
    try {
      final tester = widget.onTestConnectivity;
      return await (tester == null ? client.testConnectivity() : tester(settings));
    } catch (_) {
      return const BangumiConnectivityResult(
        ok: false,
        elapsedMs: 0,
        errorMessage: '连接超时',
      );
    } finally {
      client.close();
    }
  }

  Future<void> _runConnectivityTest() async {
    if (_testingConnectivity || !_store.canRequestBangumi) return;
    setState(() {
      _testingConnectivity = true;
      _connectivityResult = null;
      _diagnostics = null;
    });
    final settings = _store.value;
    final generation = _generation;
    final custom = settings.usesCustomBangumiBaseUrl;
    final targets = {
      if (custom) '自定义镜像': settings.bangumiBaseUrl else '官方源': '',
      if (!custom && settings.bangumiFallbackBaseUrl.isNotEmpty)
        '备用镜像': settings.bangumiFallbackBaseUrl,
    };
    final results = await Future.wait(targets.entries.map((entry) async {
      final result = await _probe(settings.copyWith(bangumiBaseUrl: entry.value));
      return (label: entry.key, result: result);
    }));
    if (!mounted || generation != _generation) return;
    setState(() {
      _testingConnectivity = false;
      _connectivityResult = results.first.result;
      _diagnostics = [
        for (final row in results) ...[
          '${row.label} ${row.result.ok ? '可连接' : '连接失败'} · ${row.result.elapsedMs} ms',
          ...row.result.details,
        ],
        if (!settings.bangumiAutoFallback ||
            settings.bangumiFallbackBaseUrl.isEmpty)
          '备用镜像未启用',
        if (results.any((row) => !row.result.ok))
          '没有代理时，可选择直连并设置可信的备用镜像，或在发现页直接搜索播放来源。',
      ].join('\n');
    });
  }

  Future<void> _clearDiscoveryCache() async {
    if (_clearingCache) return;
    setState(() => _clearingCache = true);
    final ok = await _cache.clear();
    if (!mounted) return;
    await _refreshCacheStats();
    if (!mounted) return;
    setState(() => _clearingCache = false);
    widget.onToast?.call(ok ? '已清除发现页本地缓存' : '发现页本地缓存未完全清除，请重试');
  }

  String _formatProxyStatusBadge(VelaNetworkSettings settings) {
    if (settings.proxyMode == VelaProxyMode.direct) return '当前：直连';
    final resolved = _resolvedProxy;
    if (resolved == null) return _resolvingProxy ? '检测中…' : '代理状态未知';
    if (resolved.hasError) {
      if (resolved.hasPac) return '检测到自动代理脚本，请指定代理或选择直连';
      return '当前：代理配置无效';
    }
    if (resolved.isDirect || resolved.endpoint == null) return '当前：直连';
    final endpoint = resolved.endpoint!;
    return switch (resolved.diagnosticMode) {
      DiagnosticProxyMode.custom => '当前：自定义代理 $endpoint',
      DiagnosticProxyMode.system => '当前：系统代理 $endpoint',
      DiagnosticProxyMode.direct => '当前：直连',
    };
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final accent = tokens.accentColor;
    final settings = _store.value;
    final statusBadgeText = _formatProxyStatusBadge(settings);
    final statusIsError = _resolvedProxy?.hasError ?? false;
    final badge = tokens.statusColors(statusIsError ? kControlCenterDanger : accent);

    return ControlCenterPanelBody(
      children: <Widget>[
        if (_store.corrupt)
          const Text('网络配置损坏或读取失败。已暂停 Bangumi 请求，请重新设置地址或明确恢复默认。'),
        Row(
          children: <Widget>[
            const Expanded(child: ControlCenterSectionTitle(title: '全局网络代理')),
            Container(
              key: const ValueKey<String>('network-proxy-status-badge'),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: badge.bg,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: badge.border),
              ),
              child: Text(
                statusBadgeText,
                style: TextStyle(
                  color: badge.fg,
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        ControlCenterCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _ModeOptionTile(
                tileKey: const ValueKey<String>('proxy-mode-system'),
                title: '跟随系统代理',
                subtitle: '跟随 Windows，系统代理关闭时直连，忽略环境变量。',
                selected: settings.proxyMode == VelaProxyMode.system,
                accent: accent,
                onTap: () => unawaited(_selectProxyMode(VelaProxyMode.system)),
              ),
              const SizedBox(height: 8),
              _ModeOptionTile(
                tileKey: const ValueKey<String>('proxy-mode-direct'),
                title: '全部直连',
                subtitle: '忽略系统代理和环境变量。',
                selected: settings.proxyMode == VelaProxyMode.direct,
                accent: accent,
                onTap: () => unawaited(_selectProxyMode(VelaProxyMode.direct)),
              ),
              const SizedBox(height: 8),
              _ModeOptionTile(
                tileKey: const ValueKey<String>('proxy-mode-custom'),
                title: '自定义代理',
                subtitle: '填写 HTTP/HTTPS 地址后点「应用」。',
                selected: settings.proxyMode == VelaProxyMode.custom,
                accent: accent,
                onTap: () => unawaited(_selectProxyMode(VelaProxyMode.custom)),
              ),
              if (settings.proxyMode == VelaProxyMode.custom) ...<Widget>[
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Expanded(
                      child: TextField(
                        key: const ValueKey<String>('custom-proxy-input'),
                        controller: _customProxyController,
                        obscureText: _customProxyController.text.contains('@'),
                        enableSuggestions: false,
                        autocorrect: false,
                        style: TextStyle(
                          color: VelaAppearanceScope.of(context).textPrimaryColor,
                          fontSize: 13,
                        ),
                        decoration: InputDecoration(
                          isDense: true,
                          hintText: 'http://example.invalid:8080',
                          errorText: _proxyError,
                          filled: true,
                          fillColor: tokens.surfaceColor,
                          border: OutlineInputBorder(
                            borderRadius:
                                VelaVisualTokensFlutterX.controlRadius,
                            borderSide: BorderSide(
                              color: tokens.hairlineBorderColor,
                            ),
                          ),
                        ),
                        onChanged: (value) {
                          final trimmed = value.trim();
                          setState(() {
                            _proxyError = trimmed.isEmpty
                                ? null
                                : VelaNetworkSettings.validateCustomProxyUrl(
                                    trimmed,
                                  );
                          });
                        },
                        onSubmitted: (_) => unawaited(_saveCustomProxy()),
                      ),
                    ),
                    const SizedBox(width: 8),
                    ControlCenterActionButton(
                      key: const ValueKey<String>('custom-proxy-apply'),
                      label: '应用',
                      icon: Icons.check_rounded,
                      onPressed: () => unawaited(_saveCustomProxy()),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 18),
        const ControlCenterSectionTitle(title: '流媒体规则源网络'),
        const SizedBox(height: 8),
        ControlCenterCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final mode in StreamRuleProxyMode.values) ...[
                if (mode == StreamRuleProxyMode.direct)
                  const SizedBox(height: 8),
                _ModeOptionTile(
                  tileKey: ValueKey('stream-rule-${mode.name}'),
                  title: mode == StreamRuleProxyMode.direct
                      ? '规则源始终直连'
                      : '跟随全局代理',
                  subtitle: mode == StreamRuleProxyMode.direct
                      ? '规则抓取、嗅探和播放直连。Bangumi、封面、更新和规则仓库仍跟随全局代理。'
                      : null,
                  selected: settings.streamRuleProxyMode == mode,
                  accent: accent,
                  onTap: () => unawaited(
                    _save(_store.mutate((s) => s.copyWith(streamRuleProxyMode: mode))),
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 18),
        const ControlCenterSectionTitle(title: '访问加速 · Bangumi 数据源'),
        Text(
          '当前连接方式：${switch (settings.proxyMode) {
            VelaProxyMode.direct => '全部直连',
            VelaProxyMode.system => '跟随系统代理',
            VelaProxyMode.custom => '自定义代理',
          }}',
        ),
        Text('数据源、封面和离线放送表跟随全局代理。', style: controlCenterTextTheme(context).bodySmall),
        const SizedBox(height: 8),
        ControlCenterCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _ModeOptionTile(
                tileKey: const ValueKey<String>('bangumi-source-official'),
                title: '官方源 (api.bgm.tv)',
                selected: !_customBangumiSelected,
                accent: accent,
                onTap: () => unawaited(_selectBangumiSource(custom: false)),
              ),
              const SizedBox(height: 8),
              _ModeOptionTile(
                tileKey: const ValueKey<String>('bangumi-source-custom'),
                title: '自定义 HTTPS 地址',
                subtitle: '请用可信镜像，保存后生效。',
                selected: _customBangumiSelected,
                accent: accent,
                onTap: () => unawaited(_selectBangumiSource(custom: true)),
              ),
              if (_customBangumiSelected) ...<Widget>[
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Expanded(
                      child: TextField(
                        key: const ValueKey<String>('bangumi-custom-url-input'),
                        controller: _bangumiUrlController,
                        style: TextStyle(
                          color: VelaAppearanceScope.of(context).textPrimaryColor,
                          fontSize: 13,
                        ),
                        decoration: InputDecoration(
                          isDense: true,
                          hintText: 'https://example.invalid',
                          errorText: _bangumiError,
                          filled: true,
                          fillColor: tokens.surfaceColor,
                          border: OutlineInputBorder(
                            borderRadius:
                                VelaVisualTokensFlutterX.controlRadius,
                            borderSide: BorderSide(
                              color: tokens.hairlineBorderColor,
                            ),
                          ),
                        ),
                        onChanged: (value) {
                          final trimmed = value.trim();
                          if (trimmed.isEmpty) {
                            setState(() => _bangumiError = null);
                            return;
                          }
                          final check =
                              VelaNetworkSettings.validateBangumiBaseUrl(
                                trimmed,
                              );
                          setState(
                            () => _bangumiError = check.isValid
                                ? null
                                : check.errorMessage,
                          );
                        },
                        onSubmitted: (_) => unawaited(_saveCustomBangumiUrl()),
                      ),
                    ),
                    const SizedBox(width: 8),
                    ControlCenterActionButton(
                      key: const ValueKey<String>('bangumi-custom-url-apply'),
                      label: '保存',
                      icon: Icons.check_rounded,
                      onPressed: () => unawaited(_saveCustomBangumiUrl()),
                    ),
                    const SizedBox(width: 8),
                    ControlCenterActionButton(
                      key: const ValueKey<String>('bangumi-custom-url-reset'),
                      label: '恢复默认',
                      icon: Icons.restore_rounded,
                      onPressed: () => unawaited(_selectBangumiSource(custom: false)),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 18),
        ControlCenterCard(
          child: Material(
            type: MaterialType.transparency,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ControlCenterSwitchRow(
                  card: false,
                  label: '官方优先 · 超时自动切换备用镜像',
                  description: _customBangumiSelected ? '保存后选择官方源生效' : '填写备用地址并保存后生效',
                  value: _auto,
                  onChanged: (v) => setState(() => _auto = v),
                ),
                _address(_backup, '备用镜像', 'network-backup',
                  helperText: _auto ? '请填写公网 HTTPS 备用镜像' : '仅支持公网 HTTPS 地址，留空则直连'),
                const SizedBox(height: 16),
                const ControlCenterSectionTitle(title: '封面图加速'),
                ControlCenterSwitchRow(
                  card: false,
                  label: '跟随自定义或备用镜像',
                  description: '保存后域名前加 lain.',
                  value: _follow,
                  onChanged: (v) => setState(() => _follow = v),
                ),
                if (!_follow) _address(_image, '独立封面图镜像', 'network-image'),
                const SizedBox(height: 16),
                const ControlCenterSectionTitle(title: '规则仓库加速'),
                _address(_prefix, 'GitHub 加速前缀', 'network-prefix'),
                const Text('仅限 GitHub 仓库，失败时自动直连。'),
                if (_error != null)
                  Text(
                    _error!,
                    style: TextStyle(color: VelaAppearanceScope.of(context).statusFg(kControlCenterDanger)),
                  ),
                FilledButton(
                  onPressed: _saveAcceleration,
                  child: const Text('保存访问加速设置'),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 18),
        const ControlCenterSectionTitle(title: '连通性检测与缓存'),
        const SizedBox(height: 8),
        ControlCenterCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        const Text(
                          'Bangumi API 连通性',
                          style: controlCenterSettingLabel,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '目标地址：${settings.effectiveBangumiBaseUrl}',
                          style: controlCenterTextTheme(context).bodySmall,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  ControlCenterActionButton(
                    key: const ValueKey<String>('network-test-connectivity'),
                    label: _testingConnectivity ? '检测中…' : '测试 Bangumi 连通性',
                    icon: Icons.network_check_rounded,
                    onPressed: _testingConnectivity || !_store.canRequestBangumi
                        ? null
                        : () => unawaited(_runConnectivityTest()),
                  ),
                ],
              ),
              if (_diagnostics != null) Text(_diagnostics!),
              if (_connectivityResult != null) ...<Widget>[
                const SizedBox(height: 10),
                Text(
                  key: const ValueKey<String>('network-connectivity-result'),
                  _connectivityResult!.ok
                      ? '连接成功 · 耗时 ${_connectivityResult!.elapsedMs} ms'
                      : '${_connectivityResult!.errorMessage ?? '连接失败，请检查网络或更换镜像'}'
                            '（${_connectivityResult!.elapsedMs} ms）',
                  style: TextStyle(
                    fontSize: 12,
                    color: _connectivityResult!.ok
                        ? tokens.statusFg(Color(VelaAccentPalette.emeraldMint.primaryArgb))
                        : VelaAppearanceScope.of(context).statusFg(kControlCenterDanger),
                  ),
                ),
              ],
              const SizedBox(height: 14),
              Divider(height: 1, color: tokens.hairlineBorderColor),
              const SizedBox(height: 14),
              Row(
                children: <Widget>[
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        const Text('发现页本地缓存', style: controlCenterSettingLabel),
                        const SizedBox(height: 2),
                        Text(
                          key: const ValueKey<String>('network-cache-stats'),
                          '${_cacheStats.entryCount} 条 · '
                          '${_formatBytes(_cacheStats.totalBytes)} · 有效期 6 小时，离线可用',
                          style: controlCenterTextTheme(context).bodySmall,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  ControlCenterActionButton(
                    key: const ValueKey<String>('network-clear-cache'),
                    label: _clearingCache ? '清除中…' : '清除发现缓存',
                    icon: Icons.delete_outline_rounded,
                    onPressed: _clearingCache
                        ? null
                        : () => unawaited(_clearDiscoveryCache()),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _ModeOptionTile extends StatelessWidget {
  const _ModeOptionTile({
    required this.tileKey,
    required this.title,
    this.subtitle,
    required this.selected,
    required this.accent,
    required this.onTap,
  });

  final Key tileKey;
  final String title;
  final String? subtitle;
  final bool selected;
  final Color accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final tone = tokens.statusColors(accent);
    final caption = subtitle;
    final hasCaption = caption != null && caption.isNotEmpty;
    return Material(
      color: selected
          ? tone.bg
          : tokens.surfaceColor.withValues(alpha: 0.6),
      borderRadius: VelaVisualTokensFlutterX.controlRadius,
      child: InkWell(
        key: tileKey,
        onTap: onTap,
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
            border: Border.all(
              color: selected
                  ? tone.border
                  : tokens.hairlineBorderColor,
            ),
          ),
          child: Row(
            crossAxisAlignment: hasCaption
                ? CrossAxisAlignment.start
                : CrossAxisAlignment.center,
            children: <Widget>[
              Padding(
                padding: EdgeInsets.only(top: hasCaption ? 2 : 0),
                child: Icon(
                  selected
                      ? Icons.radio_button_checked_rounded
                      : Icons.radio_button_unchecked_rounded,
                  size: 18,
                  color: selected ? tone.fg : tokens.textMutedColor,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(title, style: controlCenterSettingLabel),
                    if (hasCaption) ...<Widget>[
                      const SizedBox(height: 2),
                      Text(caption, style: controlCenterTextTheme(context).bodySmall),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
