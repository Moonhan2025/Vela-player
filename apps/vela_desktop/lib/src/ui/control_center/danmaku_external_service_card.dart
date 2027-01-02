import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../app/danmaku_session/search_index.dart' show DanmakuSourceControls;
import '../../config/index.dart' show VelaRuntimeConfig;
import '../appearance_tokens_ext.dart';
import 'control_center_widgets.dart';

/// Manages built-in and user-configured external danmaku service endpoints.
///
/// Strictly ships zero preset third-party domains and talks to config/danmaku
/// exclusively through allowed barrel exports.
class DanmakuExternalServiceCard extends StatefulWidget {
  const DanmakuExternalServiceCard({
    super.key,
    this.controls,
    this.initialConfig,
    this.configFilePath,
    this.onTestEndpoint,
    this.onActiveChanged,
    this.onServicesChanged,
  });

  final DanmakuSourceControls? controls;
  final VelaRuntimeConfig? initialConfig;
  final String? configFilePath;
  final Future<({bool ok, int latencyMs, String? message})> Function(
    String endpointUrl,
  )?
  onTestEndpoint;
  final Future<void> Function(
    String activeEndpoint,
    List<DanmakuSourcePreset> servers,
  )?
  onActiveChanged;
  final ValueChanged<List<DanmakuSourcePreset>>? onServicesChanged;

  @override
  State<DanmakuExternalServiceCard> createState() =>
      _DanmakuExternalServiceCardState();
}

class _DanmakuExternalServiceCardState
    extends State<DanmakuExternalServiceCard> {
  static const DanmakuSourcePreset _local = DanmakuSourcePreset.localSidecar();

  late final TextEditingController _nameInput;
  late final TextEditingController _urlInput;
  late String _activeEndpoint;
  late List<DanmakuSourcePreset> _servers;
  String? _configPath;
  String? _userServicesPath;

  String? _formError;
  String? _statusMessage;
  bool _statusIsError = false;
  bool _saving = false;
  bool _confirmingDelete = false;
  int _binding = 0;
  final _probes = <String, Object>{};
  final Map<String, ({bool ok, String text})> _probeResults =
      <String, ({bool ok, String text})>{};

  @override
  void initState() {
    super.initState();
    _nameInput = TextEditingController();
    _urlInput = TextEditingController();
    _loadBinding();
  }

  void _loadBinding() {
    final cfg = widget.initialConfig ?? VelaRuntimeConfig.load();
    final explicit = widget.configFilePath?.trim() ?? '';
    final userPath = cfg.userServicesPath?.trim() ?? '';
    final source = cfg.sourcePath?.trim() ?? '';
    if (explicit.isNotEmpty) {
      _configPath = explicit;
      _userServicesPath = null;
    } else if (userPath.isNotEmpty) {
      _configPath = null;
      _userServicesPath = userPath;
    } else if (widget.initialConfig != null && source.isNotEmpty) {
      _configPath = source;
      _userServicesPath = null;
    } else {
      _configPath = null;
      _userServicesPath = VelaRuntimeConfig.resolveUserDanmakuServicesPath();
    }
    _servers = List<DanmakuSourcePreset>.from(cfg.danmakuSourcePresets);
    _activeEndpoint = _normalizeEndpoint(cfg.danmuApiEndpoint);
    if (_activeEndpoint.isEmpty) _activeEndpoint = _normalizeEndpoint(_local.endpointUrl);
  }

  @override
  void didUpdateWidget(DanmakuExternalServiceCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.configFilePath == oldWidget.configFilePath &&
        widget.initialConfig == oldWidget.initialConfig) {
      return;
    }
    _binding++;
    _probes.clear();
    _probeResults.clear();
    _statusMessage = _formError = null;
    _saving = false;
    _nameInput.clear();
    _urlInput.clear();
    _loadBinding();
  }

  @override
  void dispose() {
    _nameInput.dispose();
    _urlInput.dispose();
    super.dispose();
  }

  static String _normalizeEndpoint(String raw) =>
      VelaRuntimeConfig.normalizePath(raw).replaceFirst(RegExp(r'/+$'), '');

  bool _isActive(DanmakuSourcePreset preset) {
    final target = VelaRuntimeConfig.canonicalDanmakuEndpointKey(preset.endpointUrl);
    final active = VelaRuntimeConfig.canonicalDanmakuEndpointKey(_activeEndpoint);
    if (preset.isDefault) {
      return active == target ||
          !_servers.any(
            (item) =>
                !item.isDefault &&
                VelaRuntimeConfig.canonicalDanmakuEndpointKey(item.endpointUrl) ==
                    active,
          );
    }
    return active == target;
  }

  String _nextRemoteId() {
    var index = 1;
    final used = _servers.map((item) => item.id).toSet();
    while (used.contains('external-$index')) {
      index++;
    }
    return 'external-$index';
  }

  Future<void> _persistAndNotify(
    String nextActive,
    List<DanmakuSourcePreset> nextServers, {
    required bool switchClient,
    required String successMessage,
  }) async {
    setState(() {
      _saving = true;
      _statusMessage = null;
      _statusIsError = false;
    });
    final binding = _binding;
    final path = _configPath;
    final userPath = _userServicesPath;
    Future<void> persist(String active, List<DanmakuSourcePreset> list) =>
        userPath != null
            ? VelaRuntimeConfig.persistUserDanmakuServices(
                filePath: userPath, activeEndpoint: active, servers: list,
              )
            : VelaRuntimeConfig.persistDanmakuServices(
                filePath: path!, activeEndpoint: active, servers: list,
              );
    final previous = _activeEndpoint;
    final servers = _servers;
    final controls = widget.controls;
    final change = widget.onActiveChanged;
    var persisted = false;
    try {
      await persist(nextActive, nextServers);
      persisted = true;
      if (binding != _binding) return;
      if (switchClient) {
        if (change != null) {
          await change(nextActive, nextServers);
        } else {
          await controls?.switchActiveEndpoint(nextActive, nextServers);
        }
      }
    } catch (_) {
      if (binding != _binding) return;
      var message = '保存服务配置失败，请检查目录写入权限';
      if (persisted) {
        // The sidecar can change its server list before reconfiguration fails.
        message = '切换失败，已恢复原服务配置';
        try {
          await persist(previous, servers);
        } catch (_) {
          message = '切换失败，无法恢复原服务配置，请检查写入权限';
        }
        if (change == null && controls != null && binding == _binding) {
          try {
            await controls.switchActiveEndpoint(previous, servers);
          } catch (_) {
            message = '切换失败，无法确认当前服务，请检查配置后重试';
          }
        }
      }
      if (mounted && binding == _binding) {
        setState(() {
          _statusMessage = message;
          _statusIsError = true;
        });
      }
      return;
    } finally {
      if (mounted && binding == _binding) setState(() => _saving = false);
    }
    if (!mounted || binding != _binding) return;
    setState(() {
      _activeEndpoint = nextActive;
      _servers = nextServers;
      _statusMessage = successMessage;
      _statusIsError = false;
    });
    widget.onServicesChanged?.call(List.unmodifiable(nextServers));
  }

  Future<void> _addService() async {
    if (_saving) return;
    final validation = VelaRuntimeConfig.validateExternalDanmakuServiceUrl(
      _urlInput.text,
    );
    if (!validation.isValid || validation.normalizedUrl == null) {
      setState(() => _formError = validation.errorMessage ?? '服务地址无效');
      return;
    }
    final normalized = validation.normalizedUrl!;
    final normalizedKey = VelaRuntimeConfig.canonicalDanmakuEndpointKey(normalized);
    final duplicate = _servers.any(
      (item) =>
          VelaRuntimeConfig.canonicalDanmakuEndpointKey(item.endpointUrl) ==
          normalizedKey,
    );
    if (duplicate) {
      setState(() => _formError = '该服务地址已存在于列表中');
      return;
    }
    final rawName = _nameInput.text.trim();
    final fallbackHost = Uri.tryParse(normalized)?.host ?? '外置服务';
    final displayName = rawName.isEmpty ? fallbackHost : rawName;
    final nextRows = <Object?>[
      for (final item in _servers)
        if (!item.isDefault) item.toJson(),
      <String, Object?>{
        'id': _nextRemoteId(),
        'name': displayName,
        'endpointUrl': normalized,
        'enabled': true,
        'type': 'remote',
      },
    ];
    final nextServers = DanmakuSourcePreset.parse(nextRows);
    setState(() => _formError = null);
    final binding = _binding;
    await _persistAndNotify(
      _activeEndpoint,
      nextServers,
      switchClient: false,
      successMessage: '已添加外置弹幕服务：$displayName',
    );
    if (mounted && binding == _binding && !_statusIsError) {
      _nameInput.clear();
      _urlInput.clear();
    }
  }

  Future<void> _switchTo(DanmakuSourcePreset preset) async {
    if (_saving || _isActive(preset)) return;
    final nextEndpoint = _normalizeEndpoint(preset.endpointUrl);
    final label = preset.isDefault ? '内置弹幕服务' : preset.name;
    await _persistAndNotify(
      nextEndpoint,
      _servers,
      switchClient: true,
      successMessage: '已切换至：$label',
    );
  }

  Future<void> _deleteService(DanmakuSourcePreset preset) async {
    if (_saving || _confirmingDelete || preset.isDefault) return;
    final binding = _binding;
    final wasActive = _isActive(preset);
    final host = Uri.parse(preset.endpointUrl).host;
    final number = _servers.where((item) => !item.isDefault).toList().indexOf(preset) + 1;
    final consequence = wasActive ? '删除后将切回内置弹幕服务。' : '当前使用的服务不变。';
    _confirmingDelete = true;
    try {
      final confirmed = await showControlCenterDialog<bool>(
        context: context,
        builder: (dialog) {
          void close(bool accepted) {
            if (ModalRoute.of(dialog)?.isCurrent == true) {
              Navigator.pop(dialog, accepted);
            }
          }

          return AlertDialog(
            scrollable: true,
            title: const Text('删除外置弹幕服务？'),
            content: Text(
              '第 $number 个外置服务“${preset.name}”（$host）将从列表中删除。\n$consequence',
            ),
            actions: [
              TextButton(
                autofocus: true,
                onPressed: () => close(false),
                child: const Text('取消'),
              ),
              ControlCenterActionButton(
                variant: ControlCenterActionVariant.danger,
                label: '确认删除',
                onPressed: () => close(true),
              ),
            ],
          );
        },
      );
      if (confirmed != true ||
          !mounted ||
          binding != _binding ||
          _saving ||
          !_servers.contains(preset) ||
          wasActive != _isActive(preset)) {
        return;
      }
    } finally {
      _confirmingDelete = false;
    }
    final nextServers = _servers
        .where((item) => item.id != preset.id)
        .toList(growable: false);
    final nextActive = wasActive
        ? _normalizeEndpoint(_local.endpointUrl)
        : _activeEndpoint;
    _probeResults.remove(preset.id);
    _probes.remove(preset.id);
    await _persistAndNotify(
      nextActive,
      nextServers,
      switchClient: true,
      successMessage: wasActive ? '已删除外置服务并切回内置弹幕服务' : '已删除外置服务',
    );
  }

  Future<void> _testService(DanmakuSourcePreset preset) async {
    if (_saving || _probes.containsKey(preset.id)) return;
    final request = Object();
    final failure = preset.isDefault
        ? '内置弹幕服务未响应，请重新搜索弹幕后再测试'
        : '外置弹幕服务连接失败，请检查地址和网络后重试';
    bool current() => mounted && identical(_probes[preset.id], request);
    setState(() {
      _probes[preset.id] = request;
      _probeResults.remove(preset.id);
    });
    try {
      final test = widget.onTestEndpoint ?? widget.controls?.testExternalEndpoint;
      final result = await test?.call(preset.endpointUrl);
      if (!current()) return;
      setState(() {
        // Endpoint messages can contain private URLs or local launcher errors.
        _probeResults[preset.id] = result == null
            ? (ok: false, text: '暂时无法测试弹幕服务，请稍后重试')
            : (
                ok: result.ok,
                text: result.ok ? '连通成功（${result.latencyMs} ms）' : failure,
              );
      });
    } catch (_) {
      if (!current()) return;
      setState(() {
        _probeResults[preset.id] = (ok: false, text: failure);
      });
    } finally {
      if (current()) setState(() => _probes.remove(preset.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final accent = VelaAppearanceScope.of(context).focusRingColor;
    const rowPadding = EdgeInsets.symmetric(horizontal: 14, vertical: 10);

    return ControlCenterGroupedCard(
      key: const ValueKey<String>('danmaku-external-service-card'),
      children: <Widget>[
        for (final preset in _servers)
          _buildServiceRow(preset, accent: accent, padding: rowPadding),
        Padding(
          padding: rowPadding,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              const Text('添加外置弹幕服务', style: controlCenterSettingLabel),
              const SizedBox(height: 8),
              ControlCenterTextField(
                fieldKey: const ValueKey<String>('danmaku-external-name-input'),
                controller: _nameInput,
                enabled: !_saving,
                maxLines: 1,
                outline: true,
                labelText: '备注名称（可选）',
                hintText: '例如：自建弹幕服务',
              ),
              const SizedBox(height: 8),
              ControlCenterTextField(
                fieldKey: const ValueKey<String>('danmaku-external-url-input'),
                controller: _urlInput,
                enabled: !_saving,
                autocorrect: false,
                maxLines: 1,
                outline: true,
                labelText: '外置服务地址',
                hintText: 'https://danmu.example.com',
                errorText: _formError,
                errorMaxLines: 2,
                helperText: _formError == null
                    ? '支持公开 https:// 地址或本机回环 http://127.0.0.1:端口'
                    : null,
                onChanged: (_) {
                  if (_formError != null) setState(() => _formError = null);
                },
              ),
              const SizedBox(height: 10),
              Row(
                children: <Widget>[
                  ControlCenterActionButton(
                    buttonKey: const ValueKey<String>(
                      'danmaku-external-add-button',
                    ),
                    variant: ControlCenterActionVariant.primary,
                    icon: Icons.add_rounded,
                    label: _saving ? '正在保存…' : '添加外置服务',
                    onPressed: _saving ? null : () => unawaited(_addService()),
                  ),
                ],
              ),
              if (_statusMessage != null) ...<Widget>[
                const SizedBox(height: 6),
                Text(
                  _statusMessage!,
                  key: const ValueKey<String>('danmaku-external-status'),
                  style: controlCenterTextTheme(context).bodySmall!.copyWith(
                    color: _statusIsError ? VelaAppearanceScope.of(context).statusFg(kControlCenterDanger) : accent,
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildServiceRow(
    DanmakuSourcePreset preset, {
    required Color accent,
    required EdgeInsets padding,
  }) {
    final active = _isActive(preset);
    final badge = VelaAppearanceScope.of(context).statusColors(accent);
    final testing = _probes.containsKey(preset.id);
    final probe = _probeResults[preset.id];
    final title = preset.isDefault ? '内置弹幕服务' : preset.name;
    final subtitle = preset.isDefault ? '随应用自动管理' : preset.endpointUrl;

    return Padding(
      key: ValueKey<String>('danmaku-service-row-${preset.id}'),
      padding: padding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Flexible(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: controlCenterSettingLabel,
                          ),
                        ),
                        if (active) ...<Widget>[
                          const SizedBox(width: 8),
                          Container(
                            key: ValueKey<String>(
                              'danmaku-service-active-${preset.id}',
                            ),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: badge.bg,
                              borderRadius:
                                  VelaVisualTokensFlutterX.badgeRadius,
                              border: Border.all(
                                color: badge.border,
                              ),
                            ),
                            child: Text(
                              '正在使用',
                              style: TextStyle(
                                color: badge.fg,
                                fontSize: VelaTypographyTokens.caption,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: controlCenterTextTheme(context).bodySmall,
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: <Widget>[
              if (!active)
                ControlCenterActionButton(
                  buttonKey: ValueKey<String>(
                    'danmaku-service-switch-${preset.id}',
                  ),
                  variant: ControlCenterActionVariant.secondary,
                  label: '切换为当前',
                  onPressed: _saving ? null : () => unawaited(_switchTo(preset)),
                ),
              ControlCenterActionButton(
                buttonKey: ValueKey<String>(
                  'danmaku-service-test-${preset.id}',
                ),
                variant: ControlCenterActionVariant.secondary,
                label: testing ? '测试中…' : '测试连通性',
                onPressed: _saving || testing ? null : () => unawaited(_testService(preset)),
              ),
              if (!preset.isDefault)
                ControlCenterActionButton(
                  buttonKey: ValueKey<String>(
                    'danmaku-service-delete-${preset.id}',
                  ),
                  variant: ControlCenterActionVariant.danger,
                  label: '删除',
                  onPressed:
                      _saving ? null : () => unawaited(_deleteService(preset)),
                ),
            ],
          ),
          if (probe != null) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              probe.text,
              key: ValueKey<String>('danmaku-service-probe-${preset.id}'),
              style: controlCenterTextTheme(context).bodySmall!.copyWith(
                color: probe.ok ? accent : VelaAppearanceScope.of(context).statusFg(kControlCenterWarning),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
