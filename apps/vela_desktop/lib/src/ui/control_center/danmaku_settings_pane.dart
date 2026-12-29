import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../app/playback_orchestrator/index.dart';
import '../../app/danmaku_session/search_index.dart' show DanmakuStrokeStyle, DanmakuSourceControls, prepareDanmakuSourceToggle, supplementalDanmakuSourceId, danmakuDiagnostics;
import '../appearance_tokens_ext.dart';
import '../danmaku_source_status_widgets.dart';
import 'control_center_widgets.dart';
import 'danmaku_external_service_card.dart';

/// Shell-less danmaku settings pane.
///
/// Reuses the same controller getters/setters as the playback OSD; no danmaku
/// pipeline, painter or persistence is re-implemented here. Body rebuilds via
/// [ListenableBuilder] on the controller's danmaku settings signal.
class DanmakuSettingsPane extends StatefulWidget {
  const DanmakuSettingsPane({
    super.key,
    required this.controller,
    this.inlineInteractionEnabled,
    this.onInlineInteractionChanged,
    this.hdrAdaptiveEnabled,
    this.onHdrAdaptiveChanged,
    this.hdrAdaptiveStrength,
    this.onHdrAdaptiveStrengthChanged,
    this.offlineArchiveStats,
    this.offlineArchiveMaxBytes,
    this.onOfflineArchiveMaxBytesChanged,
    this.onClearOfflineArchive,
    this.onRefreshOfflineArchiveStats,
    this.sourceStatusSnapshots,
    this.onSourceEnabledChanged,
    this.onResetDanmakuBreakers,
    this.onRefreshSourceStatuses,
    this.externalDanmakuService,
    this.danmakuProxyConfig,
    this.onApplyDanmakuProxy,
  });

  final VelaPlayerController controller;
  final bool? inlineInteractionEnabled;
  final Future<void> Function(bool enabled)? onInlineInteractionChanged;
  final bool? hdrAdaptiveEnabled;
  final Future<void> Function(bool enabled)? onHdrAdaptiveChanged;
  final double? hdrAdaptiveStrength;
  final Future<void> Function(double strength)? onHdrAdaptiveStrengthChanged;
  final OfflineDanmakuArchiveStats? offlineArchiveStats;
  final int? offlineArchiveMaxBytes;
  final Future<void> Function(int maxBytes)? onOfflineArchiveMaxBytesChanged;
  final Future<void> Function()? onClearOfflineArchive;
  final Future<OfflineDanmakuArchiveStats> Function()?
  onRefreshOfflineArchiveStats;
  final List<DanmakuSourceStatusSnapshot>? sourceStatusSnapshots;
  final Future<void> Function(String sourceKey, bool enabled)?
  onSourceEnabledChanged;
  final Future<DanmakuSourceResetOutcome> Function()? onResetDanmakuBreakers;
  final Future<List<DanmakuSourceStatusSnapshot>> Function()?
  onRefreshSourceStatuses;
  final bool? externalDanmakuService;
  final DanmakuOutboundProxyConfig? danmakuProxyConfig;
  final Future<void> Function(DanmakuOutboundProxyConfig config)?
  onApplyDanmakuProxy;

  @override
  State<DanmakuSettingsPane> createState() => _DanmakuSettingsPaneState();
}

class _DanmakuSettingsPaneState extends State<DanmakuSettingsPane> {
  static const Map<String, String> _fontOptions = <String, String>{
    '黑体': 'Microsoft YaHei',
    '宋体': 'SimSun',
    '楷体': 'KaiTi',
    '仿宋': 'FangSong',
  };

  static const List<int> _archiveLimitOptionsMiB = <int>[
    32,
    64,
    128,
    256,
    512,
    1024,
    2048,
  ];

  late final TextEditingController _proxyInput;
  late DanmakuOutboundProxyMode _proxyMode;
  bool _proxyBusy = false;
  String? _proxyStatus;
  bool _proxyStatusIsError = false;

  OfflineDanmakuArchiveStats? _archiveStats;
  int? _localArchiveMaxBytes;
  bool _archiveBusy = false;
  String? _archiveNotice;

  List<DanmakuSourceStatusSnapshot>? _loadedSnapshots;
  List<DanmakuSourceStatusSnapshot>? _snapshotsOverride;
  String? _sourceFailure;

  VelaPlayerController get controller => widget.controller;

  DanmakuSourceControls? get _fallbackControls =>
      DanmakuSourceControls.from(controller.danmakuPipeline);

  @override
  void initState() {
    super.initState();
    final initialProxy =
        widget.danmakuProxyConfig ??
        _fallbackControls?.currentOutboundProxy ??
        DanmakuOutboundProxyConfig.defaults;
    final draftMode = controlCenterDrafts(context)?.readState(
      context,
      identifier: 'danmaku-proxy-mode',
    );
    _proxyMode = draftMode is DanmakuOutboundProxyMode ? draftMode : initialProxy.mode;
    _proxyInput = controlCenterDraftController(
      context,
      'danmaku-proxy-url-input',
      () => (widget.danmakuProxyConfig ?? _fallbackControls?.currentOutboundProxy)
              ?.customProxyUrl ??
          '',
    );
    unawaited(_loadArchiveStats());
    unawaited(_loadSourceSnapshots());
  }

  @override
  void didUpdateWidget(DanmakuSettingsPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.danmakuProxyConfig != oldWidget.danmakuProxyConfig) {
      final next = widget.danmakuProxyConfig;
      if (next != null) {
        _proxyMode = next.mode;
        final text = next.customProxyUrl ?? '';
        if (_proxyInput.text != text) _proxyInput.text = text;
      }
    }
    if (oldWidget.offlineArchiveMaxBytes != widget.offlineArchiveMaxBytes &&
        widget.offlineArchiveMaxBytes != null) {
      _localArchiveMaxBytes = null;
    }
    if (oldWidget.sourceStatusSnapshots != widget.sourceStatusSnapshots ||
        oldWidget.controller != controller) {
      _sourceFailure = null;
      _snapshotsOverride = null;
    }
  }

  @override
  void dispose() {
    _proxyInput.dispose();
    super.dispose();
  }

  Future<void> _loadArchiveStats() async {
    try {
      final loader = widget.onRefreshOfflineArchiveStats;
      final stats = loader != null
          ? await loader()
          : await controller.danmakuSettings.getOfflineArchiveStats();
      if (!mounted) return;
      setState(() => _archiveStats = stats);
    } catch (_) {
      // Best-effort stats refresh; the card keeps its placeholder values.
    }
  }

  Future<void> _loadSourceSnapshots() async {
    if (widget.sourceStatusSnapshots != null) return;
    final loader = widget.onRefreshSourceStatuses;
    final client = _fallbackControls;
    if (loader == null && client == null) return;
    try {
      final snapshots = loader != null
          ? await loader()
          : await client!.fetchSourceHealthSnapshots();
      if (!mounted) return;
      setState(() => _loadedSnapshots = snapshots);
    } catch (_) {
      // Snapshot loading is diagnostic only and never blocks the settings UI.
    }
  }

  bool get _inlineEnabled =>
      widget.inlineInteractionEnabled ??
      controller.danmakuSettings.inlineInteractionEnabled;

  Future<void> _setInlineEnabled(bool value) {
    final callback = widget.onInlineInteractionChanged;
    return callback != null
        ? callback(value)
        : controller.danmakuSettings.setInlineInteractionEnabled(value);
  }

  bool get _hdrEnabled =>
      widget.hdrAdaptiveEnabled ??
      controller.danmakuSettings.hdrAdaptiveEnabled;

  double get _hdrStrength =>
      widget.hdrAdaptiveStrength ??
      controller.danmakuSettings.hdrAdaptiveStrength;

  Future<void> _setHdrEnabled(bool value) {
    final callback = widget.onHdrAdaptiveChanged;
    return callback != null
        ? callback(value)
        : controller.danmakuSettings.setHdrAdaptiveEnabled(value);
  }

  Future<void> _setHdrStrength(double value) {
    final callback = widget.onHdrAdaptiveStrengthChanged;
    return callback != null
        ? callback(value)
        : controller.danmakuSettings.setHdrAdaptiveStrength(value);
  }

  int get _archiveMaxBytes =>
      _localArchiveMaxBytes ??
      widget.offlineArchiveMaxBytes ??
      controller.danmakuSettings.offlineArchiveMaxBytes;

  OfflineDanmakuArchiveStats get _archiveStatsSnapshot =>
      widget.offlineArchiveStats ??
      _archiveStats ??
      OfflineDanmakuArchiveStats(
        uniqueBodyCount: 0,
        indexEntryCount: 0,
        uniquePhysicalBytes: 0,
        totalCommentCount: 0,
        maxBytes: _archiveMaxBytes,
      );

  Future<void> _changeArchiveMaxBytes(int maxBytes) async {
    setState(() {
      _localArchiveMaxBytes = maxBytes;
      _archiveNotice = null;
    });
    try {
      final callback = widget.onOfflineArchiveMaxBytesChanged;
      if (callback != null) {
        await callback(maxBytes);
      } else {
        await controller.danmakuSettings.setOfflineArchiveMaxBytes(maxBytes);
      }
      if (mounted) await _loadArchiveStats();
    } catch (_) {
      if (mounted) {
        setState(() {
          if (_localArchiveMaxBytes == maxBytes) _localArchiveMaxBytes = null;
          _archiveNotice = '容量上限保存失败，请稍后重试';
        });
      }
    }
  }

  Future<void> _clearArchive() async {
    if (_archiveBusy) return;
    setState(() {
      _archiveBusy = true;
      _archiveNotice = null;
    });
    try {
      final callback = widget.onClearOfflineArchive;
      if (callback != null) {
        await callback();
      } else {
        await controller.danmakuSettings.clearOfflineArchive();
      }
      if (mounted) await _loadArchiveStats();
      if (mounted) setState(() => _archiveNotice = '离线弹幕缓存已清理');
    } catch (_) {
      if (mounted) {
        setState(() => _archiveNotice = '清理失败，请稍后重试');
      }
    } finally {
      if (mounted) setState(() => _archiveBusy = false);
    }
  }

  List<DanmakuSourceStatusSnapshot> get _effectiveSnapshots =>
      _snapshotsOverride ??
      widget.sourceStatusSnapshots ??
      _loadedSnapshots ??
      danmakuStatusSnapshotsFromSources(controller.danmakuSources);

  Future<void> _toggleSource(
    DanmakuSourceStatusSnapshot snapshot,
    bool enabled,
  ) async {
    final callback = widget.onSourceEnabledChanged;
    if (!prepareDanmakuSourceToggle(controller.danmakuPipeline, snapshot, hasCallback: callback != null)) return;
    final current = _effectiveSnapshots;
    final index = current.indexWhere((row) => row.sourceKey == snapshot.sourceKey);
    if (index < 0) return;
    final previous = current[index];
    final pending = previous.copyWith(
      enabled: enabled,
      state: !enabled
          ? DanmakuSourceHealthState.disabled
          : previous.state == DanmakuSourceHealthState.disabled
          ? DanmakuSourceHealthState.unqueried
          : previous.state,
    );
    setState(() {
      _sourceFailure = null;
      _snapshotsOverride = [...current]..[index] = pending;
    });
    try {
      if (callback != null) {
        await callback(snapshot.sourceKey, enabled);
      } else if (snapshot.providerManaged) {
        final client = _fallbackControls;
        if (client != null) {
          await client.setManagedSourceEnabled(snapshot.sourceKey, enabled);
        }
      } else {
        await controller.toggleSourceEnabled(snapshot.sourceKey, enabled);
      }
    } catch (_) {
      if (!mounted) return;
      final latest = _effectiveSnapshots;
      final position = latest.indexWhere((row) => identical(row, pending));
      if (position < 0) return;
      setState(() {
        _snapshotsOverride = [...latest]..[position] = previous;
        _sourceFailure = '未能更改弹幕来源「${previous.displayName}」，请重试';
      });
    }
  }

  Future<DanmakuSourceResetOutcome> _resetBreakers() async {
    try {
      final callback = widget.onResetDanmakuBreakers;
      final DanmakuSourceResetOutcome outcome;
      if (callback != null) {
        outcome = await callback();
      } else {
        final client = _fallbackControls;
        if (client == null) {
          return const DanmakuSourceResetOutcome(
            clientReset: false,
            message: '弹幕服务暂时不可用，无法重置来源状态',
          );
        }
        final report = await client.resetBreakersAndReadBack();
        outcome = DanmakuSourceResetOutcome(
          clientReset: report.clientReset,
          serverReset: report.serverReset,
          externalUntouched: report.externalUntouched,
          statuses: report.statuses,
        );
      }
      if (mounted && outcome.statuses.isNotEmpty) {
        setState(() => _snapshotsOverride = outcome.statuses);
      }
      return outcome;
    } catch (_) {
      return const DanmakuSourceResetOutcome(
        clientReset: false,
        message: '重置失败，请稍后重试',
      );
    }
  }

  DanmakuOutboundProxyConfig get _proxyConfig => DanmakuOutboundProxyConfig(
    mode: _proxyMode,
    customProxyUrl: _proxyMode == DanmakuOutboundProxyMode.custom
        ? _proxyInput.text
        : null,
  );

  static String _proxyErrorText(String? code) => switch (code) {
    'empty_proxy_url' => '请输入代理地址',
    'invalid_characters' => '代理地址不能包含空格或控制字符',
    'query_or_fragment_forbidden' => '代理地址不能包含查询参数或片段',
    'invalid_proxy_url' => '代理地址格式不正确',
    'unsupported_scheme' => '仅支持 http、https、socks5 或 socks5h',
    'path_forbidden' => '代理地址不能包含路径',
    'userinfo_forbidden' ||
    'proxy_credentials_forbidden' ||
    'embedded_credentials_forbidden' => '默认不允许在代理地址中内嵌账号或密码',
    'invalid_port' => '端口需在 1 至 65535 之间',
    'missing_port' => 'SOCKS5 代理必须填写端口',
    _ => '代理地址不符合要求，请检查后重试',
  };

  Future<void> _applyProxy() async {
    if (_proxyBusy) return;
    final config = _proxyConfig;
    final validation = config.validate();
    if (!validation.isValid) {
      setState(() {
        _proxyStatus = _proxyErrorText(validation.errorCode);
        _proxyStatusIsError = true;
      });
      return;
    }
    if (widget.onApplyDanmakuProxy == null && _fallbackControls == null) {
      setState(() {
        _proxyStatus = '弹幕服务暂时不可用，无法应用代理设置';
        _proxyStatusIsError = true;
      });
      return;
    }
    setState(() {
      _proxyBusy = true;
      _proxyStatus = null;
      _proxyStatusIsError = false;
    });
    try {
      final callback = widget.onApplyDanmakuProxy;
      if (callback != null) {
        await callback(config);
        if (mounted) {
          setState(() {
            _proxyStatus = '代理设置已应用';
            _proxyStatusIsError = false;
          });
        }
      } else {
        final result = await _fallbackControls!.applyOutboundProxy(config);
        if (!mounted) return;
        setState(() {
          if (result.applied) {
            _proxyStatus = result.restarted
                ? '代理设置已应用，弹幕服务已重新连接'
                : '代理设置已应用';
            _proxyStatusIsError = false;
          } else if (result.warningCode == 'proxy_credentials_forbidden') {
            _proxyStatus = '默认不允许在代理地址中内嵌账号或密码';
            _proxyStatusIsError = true;
          } else {
            _proxyStatus = '代理设置未发生变化';
            _proxyStatusIsError = false;
          }
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _proxyStatus = '应用代理设置失败，弹幕服务暂时不可用';
          _proxyStatusIsError = true;
        });
      }
    } finally {
      if (mounted) setState(() => _proxyBusy = false);
    }
  }

  static String _speedLabel(double speed) {
    final label = speed < 0.85 ? '慢' : speed > 1.2 ? '快' : '适中';
    return '$label ${speed.toStringAsFixed(2)}×';
  }

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    return formatControlCenterBytes(bytes);
  }

  static String _formatLimitLabel(int bytes) {
    final mib = bytes ~/ (1024 * 1024);
    if (bytes % (1024 * 1024) == 0 && mib >= 1024 && mib % 1024 == 0) {
      return '${mib ~/ 1024} GiB';
    }
    return '${(bytes / (1024 * 1024)).round()} MiB';
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller.danmakuSettingsChanges,
      builder: (context, _) {
        final tokens = VelaAppearanceScope.of(context);
        final badge = tokens.statusColors(tokens.accentColor);
        final filter = controller.danmakuFilterConfig;
        final fontValue =
            _fontOptions.containsValue(controller.danmakuFontFamily)
            ? controller.danmakuFontFamily
            : _fontOptions.values.first;
        const rowPadding = EdgeInsets.symmetric(horizontal: 16, vertical: 10);
        const switchPadding = EdgeInsets.symmetric(horizontal: 16, vertical: 2);

        final hdrEnabled = _hdrEnabled;
        final hdrStrength = _hdrStrength;
        final inlineEnabled = _inlineEnabled;

        final archiveStats = _archiveStatsSnapshot;
        final archiveMaxBytes = _archiveMaxBytes;
        final limitOptions = <int>{
          for (final mib in _archiveLimitOptionsMiB) mib * 1024 * 1024,
          archiveMaxBytes,
        }.toList()..sort();

        final snapshots = _effectiveSnapshots;
        const supplement = supplementalDanmakuSourceId;
        final alignment = controller.danmakuAlignmentResults[supplement];
        final pending = controller.danmakuSources.any(
          (source) => source.sourceId == supplement && !source.enabled,
        ) && (alignment == null ||
            alignment.reason != null ||
            (!filter.autoAlignEnabled && alignment.suggestedOffsetMs != 0));
        final externalServiceInUse =
            widget.externalDanmakuService ??
            (danmakuDiagnostics(controller.sidecarLifecycle).state ==
                SidecarLifecycleState.external);

        final proxyValidation = _proxyConfig.validate();
        final customProxyText = _proxyInput.text;
        String? customProxyError;
        if (_proxyMode == DanmakuOutboundProxyMode.custom &&
            customProxyText.trim().isNotEmpty &&
            !proxyValidation.isValid) {
          customProxyError = _proxyErrorText(proxyValidation.errorCode);
        }
        final canApplyProxy =
            !_proxyBusy &&
            proxyValidation.isValid &&
            (widget.onApplyDanmakuProxy != null || _fallbackControls != null);

        return ControlCenterPanelBody(
          key: const ValueKey<String>('control-center-danmaku-pane'),
          children: <Widget>[
            const ControlCenterSectionTitle(title: '弹幕显示'),
            ControlCenterGroupedCard(
              children: <Widget>[
                ControlCenterSwitchRow(
                  label: '显示弹幕',
                  description: '隐藏弹幕并保留已载入的弹幕源',
                  value: controller.danmakuVisible,
                  switchKey: const ValueKey<String>('danmaku-visible-switch'),
                  card: false,
                  contentPadding: switchPadding,
                  onChanged: (_) => controller.toggleDanmakuVisible(),
                ),
                Padding(
                  padding: rowPadding,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      const Text(
                        '繁简转换',
                        style: controlCenterSettingLabel,
                      ),
                      const SizedBox(height: 8),
                      LayoutBuilder(
                        builder: (context, constraints) =>
                            SegmentedButton<DanmakuScriptMode>(
                              direction: constraints.maxWidth < 330
                                  ? Axis.vertical
                                  : Axis.horizontal,
                              showSelectedIcon: false,
                              style: ButtonStyle(
                                foregroundColor: WidgetStateProperty.resolveWith(
                                  (states) => states.contains(WidgetState.selected)
                                      ? badge.fg
                                      : tokens.textPrimaryColor,
                                ),
                                backgroundColor: WidgetStateProperty.resolveWith(
                                  (states) => states.contains(WidgetState.selected)
                                      ? badge.bg
                                      : tokens.controlFillColor,
                                ),
                                side: tokens.isLight
                                    ? const WidgetStatePropertyAll(BorderSide.none)
                                    : null,
                                textStyle: WidgetStateProperty.resolveWith(
                                  (states) => controlCenterTextTheme(context).labelLarge!.copyWith(
                                    fontWeight: states.contains(
                                      WidgetState.selected,
                                    )
                                        ? FontWeight.w600
                                        : FontWeight.w400,
                                  ),
                                ),
                              ),
                              segments: const [
                                ButtonSegment(
                                  value: DanmakuScriptMode.toSimplified,
                                  label: Text('转为简体（默认）'),
                                ),
                                ButtonSegment(
                                  value: DanmakuScriptMode.original,
                                  label: Text('保持原文'),
                                ),
                                ButtonSegment(
                                  value: DanmakuScriptMode.toTraditional,
                                  label: Text('转为繁体'),
                                ),
                              ],
                              selected: {filter.scriptMode},
                              onSelectionChanged: (selection) => _toggleFilter(
                                (config) => config.copyWith(
                                  scriptMode: selection.single,
                                ),
                              ),
                            ),
                      ),
                    ],
                  ),
                ),
                ControlCenterSwitchRow(
                  label: '自动时间轴对齐',
                  switchKey: const ValueKey<String>('danmaku-auto-align-switch'),
                  value: filter.autoAlignEnabled,
                  card: false,
                  contentPadding: switchPadding,
                  onChanged: (value) => _toggleFilter(
                    (config) => config.copyWith(autoAlignEnabled: value),
                  ),
                ),
                if (pending || controller.danmakuAlignmentResults.length > 1)
                  Padding(
                    padding: rowPadding,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final source in controller.danmakuSources)
                          if (source.sourceId == supplement && pending)
                            Text(
                              '${source.label} · 待确认',
                              style: TextStyle(
                                color: VelaAppearanceScope.of(context).textSecondaryColor,
                                fontSize: VelaTypographyTokens.label,
                              ),
                            )
                          else if (controller.danmakuAlignmentResults[source.sourceId]
                              case final result?)
                            Text(
                              '${source.label} · ${result.appliedOffsetMs} ms'
                              '${result.manualOverride ? '（手动）' : result.autoApplied ? '（自动，置信度 ${(result.confidence * 100).round()}%）' : ''}',
                              style: TextStyle(
                                color: VelaAppearanceScope.of(context).textSecondaryColor,
                                fontSize: VelaTypographyTokens.label,
                              ),
                            ),
                      ],
                    ),
                  ),
                ControlCenterSwitchRow(
                  label: '复读爆发合并',
                  switchKey: const ValueKey<String>('danmaku-burst-switch'),
                  value: filter.burstClusterEnabled,
                  card: false,
                  contentPadding: switchPadding,
                  onChanged: (value) => _toggleFilter(
                    (config) => config.copyWith(burstClusterEnabled: value),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 28),
            const ControlCenterSectionTitle(title: '屏内互动与显示'),
            ControlCenterGroupedCard(
              children: <Widget>[
                ControlCenterSwitchRow(
                  label: '屏内直点弹幕',
                  description: '暂停时直接点击弹幕，播放时按住 Alt 悬停后点击',
                  switchKey: const ValueKey<String>(
                    'danmaku-inline-interaction-switch',
                  ),
                  value: inlineEnabled,
                  card: false,
                  contentPadding: switchPadding,
                  onChanged: (value) => unawaited(_setInlineEnabled(value)),
                ),
                ControlCenterSwitchRow(
                  label: 'HDR 弹幕亮度自适应',
                  description: '在 HDR 屏幕上自动收敛弹幕亮度，SDR 环境不生效',
                  switchKey: const ValueKey<String>(
                    'danmaku-hdr-adaptive-switch',
                  ),
                  value: hdrEnabled,
                  card: false,
                  contentPadding: switchPadding,
                  onChanged: (value) => unawaited(_setHdrEnabled(value)),
                ),
                Padding(
                  padding: rowPadding.copyWith(left: rowPadding.left + 20),
                  child: ControlCenterSliderRow(
                    label: '自适应强度',
                    value: hdrStrength,
                    min: 0,
                    max: 1,
                    displayValue: '${(hdrStrength * 100).round()}%',
                    sliderKey: const ValueKey<String>(
                      'danmaku-hdr-adaptive-strength-slider',
                    ),
                    onChanged: (value) =>
                        unawaited(_setHdrStrength(value)),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 28),
            const ControlCenterSectionTitle(title: '显示与排版'),
            ControlCenterGroupedCard(
              children: <Widget>[
                Padding(
                  padding: rowPadding,
                  child: ControlCenterSliderRow(
                    label: '显示区域',
                    value: controller.danmakuDisplayArea,
                    min: 0.15,
                    max: 1.0,
                    displayValue:
                        '${(controller.danmakuDisplayArea * 100).round()}%',
                    sliderKey: const ValueKey<String>(
                      'danmaku-display-area-slider',
                    ),
                    onChanged: controller.setDanmakuDisplayArea,
                  ),
                ),
                Padding(
                  padding: rowPadding,
                  child: ControlCenterSliderRow(
                    label: '不透明度',
                    value: controller.danmakuOpacity,
                    min: 0.1,
                    max: 1.0,
                    displayValue: '${(controller.danmakuOpacity * 100).round()}%',
                    sliderKey: const ValueKey<String>('danmaku-opacity-slider'),
                    onChanged: controller.setDanmakuOpacity,
                  ),
                ),
                Padding(
                  padding: rowPadding,
                  child: ControlCenterSliderRow(
                    label: '持续时间',
                    value: filter.durationSeconds.clamp(3.0, 20.0),
                    min: 3,
                    max: 20,
                    displayValue: '${filter.durationSeconds.toStringAsFixed(1)} 秒',
                    sliderKey: const ValueKey<String>('danmaku-duration-slider'),
                    onChanged: (value) => _toggleFilter(
                      (config) => config.copyWith(durationSeconds: value),
                    ),
                  ),
                ),
                Padding(
                  padding: rowPadding,
                  child: ControlCenterSliderRow(
                    label: '行高',
                    value: filter.lineHeightScale,
                    min: 1,
                    max: 2,
                    displayValue: '${filter.lineHeightScale.toStringAsFixed(2)}×',
                    sliderKey: const ValueKey<String>(
                      'danmaku-line-height-slider',
                    ),
                    onChanged: (value) => _toggleFilter(
                      (config) => config.copyWith(lineHeightScale: value),
                    ),
                  ),
                ),
                Padding(
                  padding: rowPadding,
                  child: ControlCenterSliderRow(
                    label: '底部避让边距',
                    description: '防止底部固定弹幕遮挡字幕',
                    value: filter.bottomSafeMarginPx,
                    min: 0,
                    max: 240,
                    displayValue: '${filter.bottomSafeMarginPx.round()} px',
                    sliderKey: const ValueKey<String>(
                      'danmaku-bottom-safe-margin-slider',
                    ),
                    onChanged: (value) => _toggleFilter(
                      (config) => config.copyWith(bottomSafeMarginPx: value),
                    ),
                  ),
                ),
                ControlCenterSwitchRow(
                  label: '跟随视频倍速',
                  switchKey: const ValueKey<String>('danmaku-follow-speed-switch'),
                  value: filter.followPlaybackSpeed,
                  card: false,
                  contentPadding: switchPadding,
                  onChanged: (value) => _toggleFilter(
                    (config) => config.copyWith(followPlaybackSpeed: value),
                  ),
                ),
                Padding(
                  padding: rowPadding,
                  child: ControlCenterSliderRow(
                    label: '弹幕字号',
                    value: controller.danmakuFontScale,
                    min: 0.3,
                    max: 2.0,
                    displayValue:
                        '${(controller.danmakuFontScale * 100).round()}%',
                    sliderKey: const ValueKey<String>(
                      'danmaku-font-scale-slider',
                    ),
                    onChanged: controller.setDanmakuFontScale,
                  ),
                ),
                Padding(
                  padding: rowPadding,
                  child: ControlCenterSliderRow(
                    label: '弹幕速度',
                    value: controller.danmakuScrollSpeed,
                    min: 0.5,
                    max: 2.0,
                    displayValue: _speedLabel(controller.danmakuScrollSpeed),
                    sliderKey: const ValueKey<String>(
                      'danmaku-scroll-speed-slider',
                    ),
                    onChanged: controller.setDanmakuScrollSpeed,
                  ),
                ),
                ControlCenterSwitchRow(
                  label: '弹幕随屏幕缩放',
                  value: controller.danmakuScaleWithScreen,
                  switchKey: const ValueKey<String>('danmaku-scale-screen-switch'),
                  card: false,
                  contentPadding: switchPadding,
                  onChanged: controller.setDanmakuScaleWithScreen,
                ),
                ControlCenterSwitchRow(
                  label: '防挡字幕',
                  value: controller.danmakuAvoidSubtitles,
                  switchKey: const ValueKey<String>('danmaku-avoid-subs-switch'),
                  card: false,
                  contentPadding: switchPadding,
                  onChanged: controller.setDanmakuAvoidSubtitles,
                ),
              ],
            ),
            const SizedBox(height: 28),
            const ControlCenterSectionTitle(title: '离线弹幕缓存'),
            ControlCenterGroupedCard(
              children: <Widget>[
                Padding(
                  padding: rowPadding,
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            const Text('当前占用 / 上限', style: controlCenterSettingLabel),
                            const SizedBox(height: 2),
                            Text('共 ${archiveStats.indexEntryCount} 个缓存条目 · ${archiveStats.totalCommentCount} 条弹幕', style: controlCenterTextTheme(context).bodySmall),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '${_formatBytes(archiveStats.uniquePhysicalBytes)} / ${_formatBytes(archiveMaxBytes)}',
                        key: const ValueKey<String>('danmaku-offline-archive-usage'),
                        style: TextStyle(
                          color: VelaAppearanceScope.of(context).textSecondaryColor,
                          fontSize: VelaTypographyTokens.label,
                          fontWeight: FontWeight.w600,
                          fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: rowPadding,
                  child: VelaSettingRow(
                    label: '容量上限',
                    control: ControlCenterDropdown<int>(
                      key: const ValueKey<String>('danmaku-offline-archive-max-dropdown'),
                      label: '容量上限',
                      value: archiveMaxBytes,
                      items: [for (final bytes in limitOptions) ControlCenterOption<int>(bytes, _formatLimitLabel(bytes))],
                      onChanged: (bytes) => unawaited(_changeArchiveMaxBytes(bytes)),
                    ),
                  ),
                ),
                Padding(
                  padding: rowPadding,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      ControlCenterActionButton(
                        buttonKey: const ValueKey<String>('danmaku-offline-archive-clear'),
                        variant: ControlCenterActionVariant.secondary,
                        icon: Icons.delete_sweep_outlined,
                        label: _archiveBusy ? '正在清理…' : '一键清理',
                        minimumSize: const Size.fromHeight(36),
                        onPressed: _archiveBusy ? null : () => unawaited(_clearArchive()),
                      ),
                      if (_archiveNotice != null) ...<Widget>[
                        const SizedBox(height: 6),
                        Text(_archiveNotice!, key: const ValueKey<String>('danmaku-offline-archive-notice'), style: controlCenterTextTheme(context).bodySmall),
                      ],
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 28),
            const ControlCenterSectionTitle(title: '弹幕服务与来源'),
            DanmakuExternalServiceCard(controls: _fallbackControls),
            const SizedBox(height: 12),
            if (_sourceFailure != null) Text(_sourceFailure!),
            DanmakuSourceStatusPanel(
              key: const ValueKey<String>('danmaku-source-status-panel'),
              snapshots: snapshots,
              externalServiceInUse: externalServiceInUse,
              onResetBreakers: _resetBreakers,
              onSourceEnabledChanged: (sourceKey, enabled) {
                final snapshot = snapshots
                    .where((item) => item.sourceKey == sourceKey)
                    .firstOrNull;
                if (snapshot == null) return Future<void>.value();
                return _toggleSource(snapshot, enabled);
              },
            ),
            const SizedBox(height: 28),
            const ControlCenterSectionTitle(title: '弹幕网络代理'),
            ControlCenterGroupedCard(
              children: <Widget>[
                Padding(
                  padding: rowPadding,
                  child: VelaSettingRow(
                    label: '代理模式',
                    control: Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: <Widget>[
                        _FilterChip(
                          key: const ValueKey<String>(
                            'danmaku-proxy-mode-off',
                          ),
                          label: '关闭',
                          active: _proxyMode == DanmakuOutboundProxyMode.off,
                          onTap: () => _selectProxyMode(
                            DanmakuOutboundProxyMode.off,
                          ),
                        ),
                        _FilterChip(
                          key: const ValueKey<String>(
                            'danmaku-proxy-mode-system',
                          ),
                          label: '跟随系统',
                          active: _proxyMode == DanmakuOutboundProxyMode.system,
                          onTap: () => _selectProxyMode(
                            DanmakuOutboundProxyMode.system,
                          ),
                        ),
                        _FilterChip(
                          key: const ValueKey<String>(
                            'danmaku-proxy-mode-custom',
                          ),
                          label: '自定义',
                          active: _proxyMode == DanmakuOutboundProxyMode.custom,
                          onTap: () => _selectProxyMode(
                            DanmakuOutboundProxyMode.custom,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (_proxyMode == DanmakuOutboundProxyMode.custom)
                  Padding(
                    padding: rowPadding,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        ControlCenterTextField(
                          fieldKey: const ValueKey<String>(
                            'danmaku-proxy-url-input',
                          ),
                          controller: _proxyInput,
                          enabled: !_proxyBusy,
                          autocorrect: false,
                          maxLines: 1,
                          outline: true,
                          labelText: '代理地址',
                          hintText: 'http://127.0.0.1:7890',
                          errorText: customProxyError,
                          errorMaxLines: 2,
                          helperText: customProxyError == null
                              ? '支持 http / https / socks5 / socks5h，默认不接受内嵌账号或密码'
                              : null,
                          onChanged: (_) => setState(() {
                            _proxyStatus = null;
                            _proxyStatusIsError = false;
                          }),
                        ),
                      ],
                    ),
                  ),
                Padding(
                  padding: rowPadding,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          ControlCenterActionButton(
                            buttonKey: const ValueKey<String>(
                              'danmaku-proxy-apply',
                            ),
                            variant: ControlCenterActionVariant.primary,
                            label: _proxyBusy ? '正在应用…' : '应用',
                            onPressed: canApplyProxy
                                ? () => unawaited(_applyProxy())
                                : null,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '更改仅在点击「应用」后生效，不会打断当前播放。',
                              style: controlCenterTextTheme(context).bodySmall,
                            ),
                          ),
                        ],
                      ),
                      if (_proxyStatus != null) ...<Widget>[
                        const SizedBox(height: 6),
                        Text(
                          _proxyStatus!,
                          key: const ValueKey<String>('danmaku-proxy-status'),
                          style: controlCenterTextTheme(context).bodySmall!.copyWith(
                            color: _proxyStatusIsError
                                ? VelaAppearanceScope.of(context).statusFg(kControlCenterDanger)
                                : badge.fg,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 28),
            const ControlCenterSectionTitle(title: '过滤与去重'),
            ControlCenterGroupedCard(
              children: <Widget>[
                Padding(
                  padding: rowPadding,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: <Widget>[
                          _FilterChip(
                            key: const ValueKey<String>('danmaku-filter-scroll'),
                            label: '滚动',
                            active: filter.showScroll,
                            onTap: () => _toggleFilter(
                              (config) =>
                                  config.copyWith(showScroll: !config.showScroll),
                            ),
                          ),
                          _FilterChip(
                            key: const ValueKey<String>('danmaku-filter-top'),
                            label: '顶部',
                            active: filter.showTop,
                            onTap: () => _toggleFilter(
                              (config) =>
                                  config.copyWith(showTop: !config.showTop),
                            ),
                          ),
                          _FilterChip(
                            key: const ValueKey<String>('danmaku-filter-bottom'),
                            label: '底部',
                            active: filter.showBottom,
                            onTap: () => _toggleFilter(
                              (config) => config.copyWith(
                                showBottom: !config.showBottom,
                              ),
                            ),
                          ),
                          _FilterChip(
                            key: const ValueKey<String>('danmaku-filter-colored'),
                            label: '彩色',
                            active: filter.showColored,
                            onTap: () => _toggleFilter(
                              (config) => config.copyWith(
                                showColored: !config.showColored,
                              ),
                            ),
                          ),
                          _FilterChip(
                            key: const ValueKey<String>(
                              'danmaku-filter-advanced',
                            ),
                            label: '高级',
                            active: filter.showAdvanced,
                            onTap: () => _toggleFilter(
                              (config) => config.copyWith(
                                showAdvanced: !config.showAdvanced,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Text(
                        '去重强度',
                        style: TextStyle(
                          color: VelaAppearanceScope.of(context).textSecondaryColor,
                          fontSize: VelaTypographyTokens.label,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: <Widget>[
                          for (final strength in DanmakuDedupStrength.values)
                            _FilterChip(
                              key: ValueKey<String>(
                                'danmaku-dedup-${strength.name}',
                              ),
                              label: switch (strength) {
                                DanmakuDedupStrength.off => '关闭',
                                DanmakuDedupStrength.standard => '标准',
                                DanmakuDedupStrength.aggressive => '积极',
                              },
                              active:
                                  controller.danmakuDedupStrength == strength,
                              onTap: () => unawaited(
                                controller.setDanmakuDedupStrength(strength),
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 28),
            const ControlCenterSectionTitle(title: '字体与描边'),
            ControlCenterGroupedCard(
              children: <Widget>[
                ControlCenterSwitchRow(
                  label: '纯白护眼',
                  switchKey: const ValueKey<String>('danmaku-monochrome-switch'),
                  value: filter.monochromeWhite,
                  card: false,
                  contentPadding: switchPadding,
                  onChanged: (value) => _toggleFilter(
                    (config) => config.copyWith(monochromeWhite: value),
                  ),
                ),
                ControlCenterSwitchRow(
                  label: '描边',
                  switchKey: const ValueKey<String>(
                    'danmaku-stroke-enabled-switch',
                  ),
                  value: filter.strokeEnabled,
                  card: false,
                  contentPadding: switchPadding,
                  onChanged: (value) => _toggleFilter(
                    (config) => config.copyWith(strokeEnabled: value),
                  ),
                ),
                if (filter.strokeEnabled)
                  Padding(
                    padding: rowPadding,
                    child: ControlCenterSliderRow(
                      label: '描边粗细',
                      value: filter.strokeWidth,
                      min: 0.5,
                      max: 4,
                      displayValue: '${filter.strokeWidth.toStringAsFixed(1)} px',
                      sliderKey: const ValueKey<String>(
                        'danmaku-stroke-width-slider',
                      ),
                      onChanged: (value) => _toggleFilter(
                        (config) => config.copyWith(strokeWidth: value),
                      ),
                    ),
                  ),
                Padding(
                  padding: rowPadding,
                  child: VelaSettingRow(
                    label: '弹幕字体',
                    control: ControlCenterDropdown<String>(
                      key: const ValueKey<String>('danmaku-font-dropdown'),
                      label: '弹幕字体',
                      value: fontValue,
                      items: [
                        for (final entry in _fontOptions.entries)
                          ControlCenterOption(entry.value, entry.key),
                      ],
                      onChanged: controller.setDanmakuFontFamily,
                    ),
                  ),
                ),
                Padding(
                  padding: rowPadding,
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final (index, label) in ['常规', '中等', '粗体'].indexed)
                        _FilterChip(
                          key: ValueKey<String>('danmaku-font-weight-$index'),
                          label: label,
                          active: filter.fontWeightIndex == index,
                          onTap: () => _toggleFilter(
                            (config) => config.copyWith(fontWeightIndex: index),
                          ),
                        ),
                    ],
                  ),
                ),
                Padding(
                  padding: rowPadding,
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: <Widget>[
                      for (final entry in <(String, DanmakuStrokeStyle)>[
                        ('重墨', DanmakuStrokeStyle.heavy),
                        ('描边', DanmakuStrokeStyle.outline),
                        ('45°投影', DanmakuStrokeStyle.shadow45),
                        ('无', DanmakuStrokeStyle.none),
                      ])
                        _FilterChip(
                          key: ValueKey<String>(
                            'danmaku-stroke-${entry.$2.name}',
                          ),
                          label: entry.$1,
                          active: controller.danmakuStrokeStyle == entry.$2,
                          onTap: () =>
                              controller.setDanmakuStrokeStyle(entry.$2),
                        ),
                    ],
                  ),
                ),
                Padding(
                  padding: rowPadding,
                  child: ControlCenterActionButton(
                    buttonKey: const ValueKey<String>('danmaku-reset-defaults'),
                    variant: ControlCenterActionVariant.secondary,
                    icon: Icons.restart_alt_rounded,
                    label: '一键恢复默认',
                    minimumSize: const Size.fromHeight(36),
                    onPressed: controller.resetDanmakuStyleDefaults,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 28),
            _BlockRuleEditor(controller: controller),
            const SizedBox(height: 14),
            ControlCenterCard(
              child: Text(
                '在播放控制栏的弹幕高级设置中搜索或导入弹幕',
                style: TextStyle(
                  color: VelaAppearanceScope.of(context).textMutedColor,
                  fontSize: VelaTypographyTokens.label,
                  height: 1.5,
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  void _selectProxyMode(DanmakuOutboundProxyMode mode) {
    if (_proxyMode == mode) return;
    controlCenterDrafts(context)?.writeState(
      context,
      mode,
      identifier: 'danmaku-proxy-mode',
    );
    setState(() {
      _proxyMode = mode;
      _proxyStatus = null;
      _proxyStatusIsError = false;
    });
  }

  Future<void> _toggleFilter(
    DanmakuFilterConfig Function(DanmakuFilterConfig current) mutate,
  ) {
    return controller.updateDanmakuFilter(mutate);
  }
}

class _FilterChip extends StatelessWidget {
  const _FilterChip({
    super.key,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final badge = tokens.statusColors(tokens.accentColor);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: active
                ? (tokens.isLight ? tokens.accentSelectedBgColor : badge.bg)
                : (tokens.isLight ? tokens.insetSurfaceColor : tokens.surfaceColor),
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
            border: tokens.isLight
                ? null
                : Border.all(
                    color: active ? badge.border : tokens.hairlineBorderColor,
                  ),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: active
                  ? (tokens.isLight ? tokens.accentTextColor : badge.fg)
                  : tokens.textSecondaryColor,
              fontSize: VelaTypographyTokens.body,
              fontWeight: active ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ),
      ),
    );
  }
}

class _BlockRuleEditor extends StatefulWidget {
  const _BlockRuleEditor({required this.controller});

  final VelaPlayerController controller;

  @override
  State<_BlockRuleEditor> createState() => _BlockRuleEditorState();
}

class _BlockRuleEditorState extends State<_BlockRuleEditor> {
  late final _input = controlCenterDraftController(
    context,
    'danmaku-block-pattern',
    () => '',
  );
  late bool _isRegex = controlCenterDrafts(context)?.readState(
    context,
    identifier: 'danmaku-block-regex',
  ) == true;
  bool _saving = false;
  String? _saveError;

  static const _rowPadding = EdgeInsets.symmetric(
    horizontal: 16,
    vertical: 10,
  );
  static const _switchPadding = EdgeInsets.symmetric(
    horizontal: 16,
    vertical: 2,
  );

  String? get _regexError => _isRegex && _input.text.isNotEmpty
      ? validateDanmakuRegex(_input.text).errorMessage
      : null;

  bool get _canAdd =>
      !_saving && _input.text.trim().isNotEmpty && _regexError == null;

  Future<void> _addRule() async {
    if (!_canAdd) return;
    setState(() {
      _saving = true;
      _saveError = null;
    });
    try {
      final result = await widget.controller.danmakuSettings.addRule(
        pattern: _input.text,
        isRegex: _isRegex,
      );
      if (!mounted) return;
      setState(() {
        if (result.isValid) {
          _input.clear();
        } else {
          _saveError = result.errorMessage;
        }
      });
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final badge = tokens.statusColors(tokens.accentColor);
    final accent = badge.fg;
    final store = widget.controller.danmakuSettings;
    return ValueListenableBuilder(
      valueListenable: store.configListenable,
      builder: (context, config, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const ControlCenterSectionTitle(title: '屏蔽规则中心'),
          ControlCenterGroupedCard(
            children: <Widget>[
              ControlCenterSwitchRow(
                label: '剧透防火墙',
                value: config.spoilerFirewallEnabled,
                switchKey: const ValueKey('danmaku-spoiler-firewall'),
                card: false,
                contentPadding: _switchPadding,
                onChanged: (enabled) =>
                    unawaited(store.setSpoilerFirewallEnabled(enabled)),
              ),
              Padding(
                padding: _rowPadding,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    TextField(
                      key: const ValueKey('danmaku-block-pattern'),
                      controller: _input,
                      style: controlCenterTextTheme(context).bodyMedium,
                      readOnly: _saving,
                      cursorColor: accent,
                      textInputAction: TextInputAction.done,
                      decoration: InputDecoration(
                        labelText: _isRegex ? '屏蔽正则' : '屏蔽关键词',
                        errorText: _regexError ?? _saveError,
                        errorMaxLines: 3,
                        focusedBorder: UnderlineInputBorder(
                          borderSide: BorderSide(color: accent),
                        ),
                      ),
                      onChanged: (_) => setState(() => _saveError = null),
                      onSubmitted: (_) => unawaited(_addRule()),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        FilterChip(
                          label: const Text('正则'),
                          selected: _isRegex,
                          showCheckmark: !tokens.isLight,
                          side: tokens.isLight ? BorderSide.none : null,
                          backgroundColor: tokens.isLight ? tokens.insetSurfaceColor : null,
                          labelStyle: _isRegex
                              ? TextStyle(
                                  color: tokens.isLight ? tokens.accentTextColor : accent,
                                  fontWeight: FontWeight.w600,
                                )
                              : (tokens.isLight
                                    ? TextStyle(color: tokens.textSecondaryColor)
                                    : null),
                          selectedColor: tokens.isLight
                              ? tokens.accentSelectedBgColor
                              : badge.bg,
                          checkmarkColor: accent,
                          onSelected: _saving
                              ? null
                              : (enabled) => setState(() {
                                  _isRegex = enabled;
                                  controlCenterDrafts(context)?.writeState(
                                    context,
                                    enabled,
                                    identifier: 'danmaku-block-regex',
                                  );
                                  _saveError = null;
                                }),
                        ),
                        TextButton(
                          key: const ValueKey('danmaku-block-add'),
                          style: TextButton.styleFrom(foregroundColor: accent),
                          onPressed: _canAdd ? () => unawaited(_addRule()) : null,
                          child: const Text('添加规则'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              for (final rule in config.rules)
                Row(
                  children: [
                    Expanded(
                      child: ControlCenterSwitchRow(
                        key: ValueKey(rule.id),
                        label: rule.pattern,
                        description: rule.isRegex ? '正则' : '关键词',
                        value: rule.enabled,
                        card: false,
                        contentPadding: _switchPadding,
                        onChanged: (enabled) =>
                            unawaited(store.toggleRule(rule.id, enabled)),
                      ),
                    ),
                    IconButton(
                      tooltip: '删除屏蔽规则',
                      color: accent,
                      icon: const Icon(Icons.delete_outline_rounded),
                      onPressed: () => unawaited(store.removeRule(rule.id)),
                    ),
                  ],
                ),
            ],
          ),
        ],
      ),
    );
  }
}
