import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../../media/bangumi/index.dart';
import '../../config/index.dart' show VelaNetworkSettings, VelaNetworkSettingsStore, VelaProxyMode, StreamRuleProxyMode, DiagnosticProxyMode;
import '../../quality/windows_proxy_resolver.dart' show WindowsProxyResolver, ResolvedProxy;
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
  final WindowsProxyResolver? proxyResolver;
  final BangumiDiscoveryCache? discoveryCache;
  final BangumiConnectivityTester? onTestConnectivity;
  final ValueChanged<String>? onToast;

  @override
  State<NetworkSettingsPane> createState() => _NetworkSettingsPaneState();
}

class _NetworkSettingsPaneState extends State<NetworkSettingsPane> {
  VelaNetworkSettingsStore get _store =>
      widget.settingsStore ?? VelaNetworkSettingsStore.instance;
  WindowsProxyResolver get _resolver =>
      widget.proxyResolver ?? WindowsProxyResolver();
  BangumiDiscoveryCache get _cache =>
      widget.discoveryCache ?? BangumiDiscoveryCache.instance;

  late final TextEditingController _customProxyController;
  late final TextEditingController _bangumiUrlController;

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
  ResolvedProxy? _resolvedProxy;
  bool _resolvingProxy = false;

  bool _testingConnectivity = false;
  BangumiConnectivityResult? _connectivityResult;

  BangumiDiscoveryCacheStats _cacheStats = BangumiDiscoveryCacheStats.empty;
  bool _clearingCache = false;

  @override
  void initState() {
    super.initState();
    final current = _store.value;
    _customProxyController = TextEditingController(
      text: current.safeCustomProxyUrl,
    );
    _backup.text = current.bangumiFallbackBaseUrl;
    _image.text = current.bangumiImageMirrorBaseUrl;
    _prefix.text = current.ruleRepositoryAcceleratorPrefix;
    _auto = current.bangumiAutoFallback;
    _follow = current.bangumiImageFollowApi;
    _bangumiUrlController = TextEditingController(text: current.bangumiBaseUrl);
    _customBangumiSelected = current.usesCustomBangumiBaseUrl;
    _store.listenable.addListener(_onStoreChanged);
    unawaited(_refreshResolvedProxy());
    unawaited(_refreshCacheStats());
  }

  @override
  void dispose() {
    _store.listenable.removeListener(_onStoreChanged);
    _customProxyController.dispose();
    _backup.dispose();
    _image.dispose();
    _prefix.dispose();
    _bangumiUrlController.dispose();
    super.dispose();
  }

  void _onStoreChanged() {
    if (!mounted) return;
    final current = _store.value;
    if (_customProxyController.text.trim() != current.safeCustomProxyUrl &&
        current.proxyMode != VelaProxyMode.custom) {
      _customProxyController.text = current.safeCustomProxyUrl;
    }
    if (current.usesCustomBangumiBaseUrl && !_customBangumiSelected) {
      _customBangumiSelected = true;
    }
    setState(() {
      _connectivityResult = null;
      _diagnostics = null;
    });
    unawaited(_refreshResolvedProxy());
  }

  Future<void> _refreshResolvedProxy() async {
    setState(() => _resolvingProxy = true);
    final resolved = await _resolver.resolveFromSettings(_store.value);
    if (!mounted) return;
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

  Future<void> _selectProxyMode(VelaProxyMode mode) async {
    setState(() => _proxyError = null);
    if (mode == VelaProxyMode.custom) {
      final raw = _customProxyController.text.trim();
      final err = VelaNetworkSettings.validateCustomProxyUrl(raw);
      await _store.mutate(
        (current) => current.copyWith(proxyMode: mode, customProxyUrl: err == null ? raw : ''),
      );
      if (mounted) {
        setState(() => _proxyError = raw.isEmpty ? null : err);
      }
      return;
    }
    await _store.setProxyMode(mode);
  }

  Future<void> _saveCustomProxy() async {
    final raw = _customProxyController.text.trim();
    final err = VelaNetworkSettings.validateCustomProxyUrl(raw);
    if (err != null) {
      setState(() => _proxyError = err);
      return;
    }
    setState(() => _proxyError = null);
    await _store.mutate(
      (current) => current.copyWith(
        proxyMode: VelaProxyMode.custom,
        customProxyUrl: raw,
      ),
    );
    widget.onToast?.call('自定义代理已生效');
  }

  Future<void> _selectBangumiSource({required bool custom}) async {
    setState(() {
      _customBangumiSelected = custom;
      _bangumiError = null;
    });
    if (!custom) {
      _bangumiUrlController.clear();
      await _store.resetBangumiBaseUrl();
      widget.onToast?.call('已恢复 Bangumi 官方源');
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
    await _store.setBangumiBaseUrl(normalized);
    widget.onToast?.call('Bangumi 数据源已更新');
  }

  Future<void> _resetBangumiUrl() async {
    setState(() {
      _customBangumiSelected = false;
      _bangumiError = null;
    });
    _bangumiUrlController.clear();
    await _store.resetBangumiBaseUrl();
    widget.onToast?.call('已恢复 Bangumi 官方源');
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
    await _store.mutate(
      (current) => current.copyWith(
        bangumiFallbackBaseUrl: _backup.text,
        bangumiAutoFallback: _auto,
        bangumiImageMirrorBaseUrl: _image.text,
        bangumiImageFollowApi: _follow,
        ruleRepositoryAcceleratorPrefix: _prefix.text,
      ),
    );
    widget.onToast?.call('访问加速设置已保存');
  }

  Widget _address(TextEditingController controller, String label, String key) =>
      TextField(
        key: ValueKey(key),
        controller: controller,
        decoration: InputDecoration(
          labelText: label,
          hintText: 'https://example.invalid',
          helperText: '仅支持公网 HTTPS 地址，留空则直连',
        ),
      );

  Future<BangumiConnectivityResult> _probe(VelaNetworkSettings settings) async {
    final client = HttpBangumiSearchClient(
      baseUrl: settings.usesCustomBangumiBaseUrl ? settings.effectiveBangumiBaseUrl : null,
    );
    try {
      final tester = widget.onTestConnectivity;
      return await (tester == null
          ? client.testConnectivity()
          : tester(settings));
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
    if (_testingConnectivity) return;
    setState(() {
      _testingConnectivity = true;
      _connectivityResult = null;
      _diagnostics = null;
    });
    final settings = _store.value;
    final revision = _store.revision;
    final targets = {
      if (settings.usesCustomBangumiBaseUrl) '自定义镜像': settings.bangumiBaseUrl,
      if (!settings.usesCustomBangumiBaseUrl) '官方源': '',
      if (!settings.usesCustomBangumiBaseUrl && settings.bangumiFallbackBaseUrl.isNotEmpty)
        '备用镜像': settings.bangumiFallbackBaseUrl,
    };
    final results = await Future.wait(
      targets.entries.map((entry) async {
        final result = await _probe(
          settings.copyWith(bangumiBaseUrl: entry.value),
        );
        return (label: entry.key, result: result);
      }),
    );
    if (!mounted) return;
    setState(() {
      _testingConnectivity = false;
      if (revision != _store.revision) return;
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
    await _refreshCacheStats();
    if (!mounted) return;
    setState(() => _clearingCache = false);
    widget.onToast?.call(ok ? '已清除发现页本地缓存' : '发现页本地缓存未完全清除，请重试');
  }

  String _formatProxyStatusBadge(VelaNetworkSettings settings) {
    if (_resolvingProxy && _resolvedProxy == null) {
      return '检测中…';
    }
    final resolved = _resolvedProxy;
    if (settings.proxyMode == VelaProxyMode.direct) {
      return '当前：直连';
    }
    if (resolved == null) {
      return '当前：直连';
    }
    if (resolved.hasError) {
      if (resolved.pacUrl != null) {
        return '检测到自动代理脚本，请指定代理或选择直连';
      }
      return '当前：代理配置无效';
    }
    if (resolved.isDirect || resolved.proxyUri == null) {
      return '当前：直连';
    }
    final uri = resolved.proxyUri!;
    final endpoint = uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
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
                color: statusIsError
                    ? kControlCenterDanger.withValues(alpha: 0.16)
                    : accent.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(
                  color: statusIsError
                      ? kControlCenterDanger.withValues(alpha: 0.5)
                      : accent.withValues(alpha: 0.35),
                ),
              ),
              child: Text(
                statusBadgeText,
                style: TextStyle(
                  color: statusIsError ? kControlCenterDanger : Colors.white,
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
                subtitle: '自动读取 Windows 系统代理设置；关闭系统代理时回退直连，不受残留环境变量干扰。',
                selected: settings.proxyMode == VelaProxyMode.system,
                accent: accent,
                onTap: () => unawaited(_selectProxyMode(VelaProxyMode.system)),
              ),
              const SizedBox(height: 8),
              _ModeOptionTile(
                tileKey: const ValueKey<String>('proxy-mode-direct'),
                title: '全部直连',
                subtitle: '彻底忽略系统代理与环境变量，所有番剧检索、封面与流媒体请求直接连接。',
                selected: settings.proxyMode == VelaProxyMode.direct,
                accent: accent,
                onTap: () => unawaited(_selectProxyMode(VelaProxyMode.direct)),
              ),
              const SizedBox(height: 8),
              _ModeOptionTile(
                tileKey: const ValueKey<String>('proxy-mode-custom'),
                title: '自定义代理',
                subtitle: '手动指定 HTTP/HTTPS 代理服务器，修改后立即热生效。',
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
                        style: const TextStyle(
                          color: Colors.white,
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
                      ? '番剧检索（Bangumi）、封面、更新与规则仓库仍按上方全局代理连接；流媒体规则抓取、嗅探与视频播放强制直连，避免代理节点导致国内片源无法播放。'
                      : '规则源检索和视频播放使用上方的连接方式。',
                  selected: settings.streamRuleProxyMode == mode,
                  accent: accent,
                  onTap: () => unawaited(
                    _store.mutate(
                      (current) => current.copyWith(streamRuleProxyMode: mode),
                    ),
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
        const Text('数据源、封面和离线放送表均遵循全局网络代理。', style: controlCenterSecondaryText),
        const SizedBox(height: 8),
        ControlCenterCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _ModeOptionTile(
                tileKey: const ValueKey<String>('bangumi-source-official'),
                title: '官方源 (api.bgm.tv)',
                subtitle: '使用官方源获取当季、日历、热门及剧集目录。',
                selected: !_customBangumiSelected,
                accent: accent,
                onTap: () => unawaited(_selectBangumiSource(custom: false)),
              ),
              const SizedBox(height: 8),
              _ModeOptionTile(
                tileKey: const ValueKey<String>('bangumi-source-custom'),
                title: '自定义 HTTPS 地址',
                subtitle: '始终使用你信任的镜像地址。',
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
                        style: const TextStyle(
                          color: Colors.white,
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
                      onPressed: () => unawaited(_resetBangumiUrl()),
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
                SwitchListTile(
                  title: const Text('官方优先 · 超时自动切换备用镜像'),
                  subtitle: Text(
                    _customBangumiSelected ? '选择官方源后生效' : '没有代理时，可填写可信的备用地址。',
                  ),
                  value: _auto,
                  onChanged: (v) => setState(() => _auto = v),
                ),
                _address(_backup, '备用镜像', 'network-backup'),
                const SizedBox(height: 16),
                const ControlCenterSectionTitle(title: '封面图加速'),
                SwitchListTile(
                  title: const Text('跟随自定义或备用镜像'),
                  subtitle: const Text('在镜像域名前加上 lain.'),
                  value: _follow,
                  onChanged: (v) => setState(() => _follow = v),
                ),
                if (!_follow) _address(_image, '独立封面图镜像', 'network-image'),
                const SizedBox(height: 16),
                const ControlCenterSectionTitle(title: '规则仓库加速'),
                _address(_prefix, 'GitHub 加速前缀', 'network-prefix'),
                const Text('仅用于 GitHub 仓库，连接失败时会自动直连。'),
                if (_error != null)
                  Text(
                    _error!,
                    style: const TextStyle(color: kControlCenterDanger),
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
                          style: controlCenterSecondaryText,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  ControlCenterActionButton(
                    key: const ValueKey<String>('network-test-connectivity'),
                    label: _testingConnectivity ? '检测中…' : '测试 Bangumi 连通性',
                    icon: Icons.network_check_rounded,
                    onPressed: _testingConnectivity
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
                        ? const Color(0xFF81C784)
                        : kControlCenterDanger,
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
                          '已缓存 ${_cacheStats.entryCount} 条 · '
                          '${_formatBytes(_cacheStats.totalBytes)}（有效期 6 小时，离线自动降级展示）',
                          style: controlCenterSecondaryText,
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
    required this.subtitle,
    required this.selected,
    required this.accent,
    required this.onTap,
  });

  final Key tileKey;
  final String title;
  final String subtitle;
  final bool selected;
  final Color accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return Material(
      color: selected
          ? accent.withValues(alpha: 0.14)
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
                  ? accent.withValues(alpha: 0.65)
                  : tokens.hairlineBorderColor,
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Icon(
                  selected
                      ? Icons.radio_button_checked_rounded
                      : Icons.radio_button_unchecked_rounded,
                  size: 18,
                  color: selected ? accent : Colors.white54,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(title, style: controlCenterSettingLabel),
                    const SizedBox(height: 2),
                    Text(subtitle, style: controlCenterSecondaryText),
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
