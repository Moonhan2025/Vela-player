import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart'
    show
        EnhancementStatus,
        MediaDisplayInfo,
        MediaTitleSanitizer,
        PlaybackState,
        PlaybackTelemetry, VelaVisualTokens;

import '../app/playback_orchestrator/index.dart';
import 'appearance_tokens_ext.dart';
import 'slot_labels.dart';
import 'vela_overlay_transition.dart';
import 'vela_toast.dart';

/// Visibility lifecycle of the `i`/`T` media stats panel.
///
/// [temporary] auto-collapses after 4 seconds (hover / page switch resets the
/// countdown); [pinned] stays until explicitly closed.
enum MediaStatsOverlayMode { hidden, temporary, pinned }

/// Three-page mpv-style media stats panel (`i` = temporary, `T` = pinned).
///
/// Anti-rebuild contract (frozen): this widget samples the controller's
/// telemetry snapshot plus lazy per-page [VelaPlayerController.readEngineProperty]
/// reads on its own 1s `Timer.periodic` and refreshes through **local setState
/// only**. It never calls `controller.notifyListeners`, never touches the
/// Plan B stage cutout, and display-metadata backfills arrive through the
/// standalone `displayInfoListenable` (also never notifying the controller).
class MediaStatsOverlay extends StatefulWidget {
  const MediaStatsOverlay({
    super.key,
    required this.controller,
    required this.mode,
    required this.uiFpsListenable,
    required this.onClose,
    this.enhancementStatus,
  });

  final VelaPlayerController controller;
  final MediaStatsOverlayMode mode;
  final ValueListenable<double> uiFpsListenable;
  final VoidCallback onClose;

  /// Optional enhancement state. Only the dedicated row below subscribes to
  /// it (a local `ValueListenableBuilder`), so i/T refreshes never rebuild the
  /// stage cutout or the danmaku painter.
  final ValueListenable<EnhancementStatus>? enhancementStatus;

  @override
  MediaStatsOverlayState createState() => MediaStatsOverlayState();
}

class MediaStatsOverlayState extends State<MediaStatsOverlay> {
  static const int _pageCount = 3;
  static const Duration _sampleInterval = Duration(seconds: 1);
  static const Duration _temporaryLifetime = Duration(seconds: 4);

  static const List<String> _page1Properties = <String>[
    'video-codec',
    'video-params/w',
    'video-params/h',
    'video-params/pixelformat',
    'video-params/hw-pixelformat',
    'video-params/primaries',
    'container-fps',
    'audio-codec',
    'audio-params/samplerate',
    'audio-params/channel-count',
    'file-format',
  ];
  static const List<String> _page2Properties = <String>['display-fps'];
  static const List<String> _page3Properties = <String>[
    'demuxer-cache-duration',
  ];

  int _page = 0;
  Timer? _sampleTimer;
  Timer? _autoHideTimer;
  bool _sampling = false;
  bool _hovered = false;
  final Map<String, String> _props = <String, String>{};

  @override
  void initState() {
    super.initState();
    if (widget.mode != MediaStatsOverlayMode.hidden) {
      _startSampling();
      _restartAutoHide();
    }
  }

  @override
  void didUpdateWidget(MediaStatsOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.mode == widget.mode) return;
    if (widget.mode == MediaStatsOverlayMode.hidden) {
      _sampleTimer?.cancel();
      _sampleTimer = null;
      _autoHideTimer?.cancel();
      _autoHideTimer = null;
      return;
    }
    _startSampling();
    _restartAutoHide();
  }

  @override
  void dispose() {
    _sampleTimer?.cancel();
    _autoHideTimer?.cancel();
    super.dispose();
  }

  /// Called by the shell for PageUp/PageDown while the panel is open.
  void cyclePage(int delta) {
    _selectPage((_page + delta) % _pageCount);
  }

  void _selectPage(int index) {
    if (widget.mode == MediaStatsOverlayMode.hidden) return;
    final normalized = index < 0 ? index + _pageCount : index;
    if (normalized != _page) {
      setState(() => _page = normalized);
    }
    // Page switches reset the temporary countdown and refresh immediately.
    _restartAutoHide();
    unawaited(_sample());
  }

  void _startSampling() {
    _sampleTimer?.cancel();
    _sampleTimer = Timer.periodic(_sampleInterval, (_) => unawaited(_sample()));
    unawaited(_sample());
  }

  void _restartAutoHide() {
    _autoHideTimer?.cancel();
    _autoHideTimer = null;
    if (widget.mode != MediaStatsOverlayMode.temporary || _hovered) return;
    _autoHideTimer = Timer(_temporaryLifetime, () {
      if (mounted) widget.onClose();
    });
  }

  List<String> _propertiesForPage(int page) {
    switch (page) {
      case 0:
        return _page1Properties;
      case 1:
        return _page2Properties;
      default:
        return _page3Properties;
    }
  }

  /// Re-entrancy-guarded lazy sampling of the current page only.
  Future<void> _sample() async {
    if (_sampling || widget.mode == MediaStatsOverlayMode.hidden) return;
    _sampling = true;
    try {
      final names = _propertiesForPage(_page);
      final values = <String, String>{};
      for (final name in names) {
        values[name] = await widget.controller.readEngineProperty(name);
      }
      if (!mounted || widget.mode == MediaStatsOverlayMode.hidden) return;
      setState(() => _props.addAll(values));
    } finally {
      _sampling = false;
    }
  }

  MediaDisplayInfo? _currentDisplayInfo(Map<String, MediaDisplayInfo> infos) {
    final ctrl = widget.controller;
    final item = ctrl.currentItem;
    final key = ctrl.currentIdentity?.episodeKey ??
        (item != null ? ctrl.displayIdentityKeyFor(item.locator) : null);
    if (key == null) return null;
    return infos[key];
  }

  String _prop(String name) {
    final value = _props[name];
    return value == null || value.isEmpty ? 'n/a' : value;
  }

  /// Presentation-only main title for page 3: strips a trailing video
  /// extension (`EP01.mkv` -> `EP01`) through the shared filename sanitizer
  /// so the panel matches the title bar's stem-only wording. Never written
  /// back into [MediaDisplayInfo] / `displayOverrides`; `MediaIdentity` and
  /// the identity keys stay untouched.
  String _displayPrimaryTitle(MediaDisplayInfo? info) {
    final raw = info?.primaryTitle.trim() ?? '';
    if (raw.isEmpty) return 'n/a';
    return MediaTitleSanitizer.stripVideoExtension(raw);
  }

  String _measuredResolution() {
    final w = _props['video-params/w'] ?? '';
    final h = _props['video-params/h'] ?? '';
    if (w.isEmpty || h.isEmpty) return 'n/a';
    return '${w}x$h';
  }

  /// NVDEC decodes into a hardware surface, so `video-params/pixelformat`
  /// reports the opaque wrapper (`cuda`) while `video-params/hw-pixelformat`
  /// carries the real decoded layout (`p010`). Prefer the hardware format and
  /// fall back to the software one when the engine has not published it.
  String _measuredPixelFormat() {
    final hw = _props['video-params/hw-pixelformat'] ?? '';
    if (hw.isNotEmpty) return hw;
    return _prop('video-params/pixelformat');
  }

  int _loadedDanmakuCount() {
    final ctrl = widget.controller;
    var total = 0;
    for (final source in ctrl.danmakuSources) {
      total += source.commentCount;
    }
    return total;
  }

  Future<void> _copyReport() async {
    final text = await _buildReport();
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    widget.controller.pushToast(
      '已复制媒体信息报告',
      subtitle: '三页纯文本，可直接粘贴',
      kind: VelaToastKind.success,
    );
  }

  /// Fresh full three-page plain-text report (reads every property on demand,
  /// independent of which page was sampled last).
  Future<String> _buildReport() async {
    final ctrl = widget.controller;
    final props = <String, String>{};
    for (final name in <String>[
      ..._page1Properties,
      ..._page2Properties,
      ..._page3Properties,
    ]) {
      props[name] = await ctrl.readEngineProperty(name);
    }
    String p(String name) {
      final value = props[name];
      return value == null || value.isEmpty ? 'n/a' : value;
    }

    final info = _currentDisplayInfo(ctrl.displayInfoListenable.value);
    final claims = info?.claims;
    final identity = ctrl.currentIdentity;
    final telemetry = ctrl.telemetry;
    final w = props['video-params/w'] ?? '';
    final h = props['video-params/h'] ?? '';
    final resolution = w.isEmpty || h.isEmpty ? 'n/a' : '${w}x$h';
    final hwPixelFormat = props['video-params/hw-pixelformat'] ?? '';
    final pixelFormat = hwPixelFormat.isNotEmpty
        ? hwPixelFormat
        : p('video-params/pixelformat');
    String claim(String? value) => value == null || value.isEmpty ? '—' : value;

    final buffer = StringBuffer()
      ..writeln('=== Vela 媒体信息报告 ===')
      ..writeln()
      ..writeln('[第 1 页 · 文件声称 vs mpv 实测]')
      ..writeln('文件名: ${info?.originalFileName ?? ctrl.currentItem?.displayTitle ?? 'n/a'}')
      ..writeln('文件名声称: ${claims?.formatClaimSummary() ?? '文件名未声称规格'}')
      ..writeln('分辨率: 声称=${claim(claims?.claimedResolution)} 实测=$resolution')
      ..writeln('视频编码: 声称=${claim(claims?.claimedVideoCodec)} 实测=${p('video-codec')}')
      ..writeln('位深: 声称=${claim(claims?.claimedBitDepth)} 实测=$pixelFormat')
      ..writeln('HDR/色域: 声称=${claim(claims?.claimedHdr)} 实测=${p('video-params/primaries')}')
      ..writeln('帧率: 实测=${p('container-fps')}')
      ..writeln('音频编码: 声称=${claim(claims?.claimedAudioCodec)} 实测=${p('audio-codec')}')
      ..writeln('采样率: 实测=${p('audio-params/samplerate')}')
      ..writeln('声道数: 实测=${p('audio-params/channel-count')}')
      ..writeln('来源/容器: 声称=${claim(claims?.claimedSource)} 实测=${p('file-format')}')
      ..writeln()
      ..writeln('[第 2 页 · 渲染与性能]')
      ..writeln('current-vo = ${telemetry.currentVo.isEmpty ? 'n/a' : telemetry.currentVo}')
      ..writeln('gpu-api = ${telemetry.gpuApi.isEmpty ? 'n/a' : telemetry.gpuApi}')
      ..writeln('hwdec-current = ${telemetry.hwdecCurrent.isEmpty ? 'n/a' : telemetry.hwdecCurrent}')
      ..writeln('vf = ${telemetry.vf.isEmpty ? '(empty)' : telemetry.vf}')
      ..writeln('增强槽位 = ${qualitySlotLabelWithModel(ctrl.activeSlotSpec)}')
      ..writeln(
        '增强状态 = ${widget.enhancementStatus == null
            ? 'n/a'
            : enhancementStatusLabel(widget.enhancementStatus!.value)}',
      )
      ..writeln('倍速锁 = ${ctrl.speedLocked ? '锁定 1.0x' : '未锁定'}')
      ..writeln('estimated-vf-fps = ${telemetry.estimatedVfFps?.toStringAsFixed(3) ?? 'n/a'}')
      ..writeln('display-fps = ${p('display-fps')}')
      ..writeln('frame-drop-count = ${telemetry.frameDropCount}')
      ..writeln('decoder-frame-drop-count = ${telemetry.decoderFrameDropCount}')
      ..writeln('UI 叠加层 FPS = ${widget.uiFpsListenable.value.toStringAsFixed(1)} Hz')
      ..writeln()
      ..writeln('[第 3 页 · 标题识别 / 队列 / 弹幕]')
      ..writeln('canonicalId = ${identity?.series.canonicalId ?? '未解析'}')
      ..writeln('episodeKey = ${identity?.episodeKey ?? '未解析'}')
      ..writeln('primaryTitle = ${_displayPrimaryTitle(info)}')
      ..writeln('originalFileName = ${info?.originalFileName ?? 'n/a'}')
      ..writeln('显示名来源 = ${info?.source.name ?? 'n/a'}')
      ..writeln('置信度 = ${info?.confidence.toStringAsFixed(2) ?? 'n/a'}')
      ..writeln('bangumiSubjectId = ${info?.bangumiSubjectId ?? 'n/a'}')
      ..writeln('弹幕模式 = Flutter 叠加层')
      ..writeln('已载入弹幕 = ${_loadedDanmakuCount()} 条')
      ..writeln('demuxer-cache-duration = ${p('demuxer-cache-duration')}');
    return buffer.toString();
  }

  late VelaVisualTokens tokens;

  @override
  Widget build(BuildContext context) {
    final maxHeight = MediaQuery.sizeOf(context).height - 150;
    return VelaDarkroomOverride(active: true, child: Builder(builder: (context) {
      tokens = VelaAppearanceScope.of(context);
      return VelaOverlayTransition(
      visible: widget.mode != MediaStatsOverlayMode.hidden,
      beginOffset: const Offset(-0.015, 0),
      child: MouseRegion(
        onEnter: (_) {
          _hovered = true;
          _autoHideTimer?.cancel();
          _autoHideTimer = null;
        },
        onExit: (_) {
          _hovered = false;
          _restartAutoHide();
        },
        child: Container(
          key: const ValueKey<String>('media-stats-overlay'),
          width: 440,
          constraints: BoxConstraints(maxHeight: maxHeight.clamp(160.0, 640.0).toDouble()),
          decoration: BoxDecoration(
            color: tokens.overlaySurfaceColor,
            borderRadius: BorderRadius.circular(12),
            border: tokens.overlayBorder,
            boxShadow: tokens.elevatedDropShadows,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
                child: Row(
                  children: <Widget>[
                    _buildTab(0, '文件信息'),
                    _buildTab(1, '渲染性能'),
                    _buildTab(2, '识别·弹幕'),
                    const Spacer(),
                    if (widget.mode == MediaStatsOverlayMode.pinned)
                      Padding(
                        padding: const EdgeInsets.only(right: 2),
                        child: Icon(
                          Icons.push_pin_rounded,
                          size: 13,
                          color: tokens.focusRingColor,
                        ),
                      ),
                    IconButton(
                      key: const ValueKey<String>('media-stats-copy'),
                      tooltip: '复制三页报告',
                      padding: EdgeInsets.zero,
                      constraints:
                          const BoxConstraints(minWidth: 28, minHeight: 28),
                      onPressed: () => unawaited(_copyReport()),
                      icon: Icon(
                        Icons.content_copy_rounded,
                        size: 15,
                        color: tokens.textSecondaryColor,
                      ),
                    ),
                    IconButton(
                      key: const ValueKey<String>('media-stats-close'),
                      padding: EdgeInsets.zero,
                      constraints:
                          const BoxConstraints(minWidth: 28, minHeight: 28),
                      onPressed: widget.onClose,
                      icon: Icon(
                        Icons.close_rounded,
                        size: 16,
                        color: tokens.textSecondaryColor,
                        semanticLabel: '关闭',
                      ),
                    ),
                  ],
                ),
              ),
              Divider(height: 1, color: tokens.hairlineBorderColor),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
                  child: ValueListenableBuilder<Map<String, MediaDisplayInfo>>(
                    valueListenable: widget.controller.displayInfoListenable,
                    builder: (context, infos, _) {
                      final info = _currentDisplayInfo(infos);
                      switch (_page) {
                        case 0:
                          return _buildClaimsPage(info);
                        case 1:
                          return _buildRenderPage();
                        default:
                          return _buildIdentityPage(info);
                      }
                    },
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    }));
  }

  Widget _buildTab(int index, String label) {
    final active = _page == index;
    return GestureDetector(
      key: ValueKey<String>('media-stats-tab-$index'),
      behavior: HitTestBehavior.opaque,
      onTap: () => _selectPage(index),
      child: Container(
        margin: const EdgeInsets.only(right: 4),
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        decoration: BoxDecoration(
          color: active ? tokens.statusBg(tokens.accentColor) : Colors.transparent,
          borderRadius: BorderRadius.circular(7),
          border: Border.all(
            color: active ? tokens.statusBorder(tokens.accentColor) : Colors.transparent,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: active ? tokens.focusRingColor : tokens.textSecondaryColor,
            fontSize: 11.5,
            fontWeight: active ? FontWeight.w700 : FontWeight.w500,
          ),
        ),
      ),
    );
  }

  Widget _buildClaimsPage(MediaDisplayInfo? info) {
    final claims = info?.claims;
    String claim(String? value) => value == null || value.isEmpty ? '—' : value;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        _kv(
          '文件名',
          info?.originalFileName ??
              widget.controller.currentItem?.displayTitle ??
              'n/a',
          maxLines: 2,
        ),
        _kv('文件名声称', claims?.formatClaimSummary() ?? '文件名未声称规格', maxLines: 2),
        Divider(color: tokens.hairlineBorderColor, height: 14),
        Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Row(
            children: <Widget>[
              SizedBox(
                width: 76,
                child: Text(
                  '项目',
                  style: TextStyle(color: tokens.textMutedColor, fontSize: 10.5),
                ),
              ),
              Expanded(
                child: Text(
                  '文件名声称',
                  style: TextStyle(color: tokens.textMutedColor, fontSize: 10.5),
                ),
              ),
              Expanded(
                child: Text(
                  'mpv 实测',
                  style: TextStyle(color: tokens.focusRingColor, fontSize: 10.5),
                ),
              ),
            ],
          ),
        ),
        _contrastRow('分辨率', claim(claims?.claimedResolution), _measuredResolution()),
        _contrastRow('视频编码', claim(claims?.claimedVideoCodec), _prop('video-codec')),
        _contrastRow('位深', claim(claims?.claimedBitDepth), _measuredPixelFormat()),
        _contrastRow('HDR/色域', claim(claims?.claimedHdr), _prop('video-params/primaries')),
        _contrastRow('帧率', '—', _prop('container-fps')),
        _contrastRow('音频编码', claim(claims?.claimedAudioCodec), _prop('audio-codec')),
        _contrastRow('采样率', '—', _prop('audio-params/samplerate')),
        _contrastRow('声道数', '—', _prop('audio-params/channel-count')),
        _contrastRow('来源/容器', claim(claims?.claimedSource), _prop('file-format')),
      ],
    );
  }

  Widget _buildRenderPage() {
    final ctrl = widget.controller;
    return ValueListenableBuilder<PlaybackTelemetry>(
      valueListenable: ctrl.telemetryListenable,
      builder: (context, telemetry, _) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            _kv('current-vo', telemetry.currentVo),
            _kv('gpu-api', telemetry.gpuApi),
            _kv('hwdec / current', '${telemetry.hwdec} / ${telemetry.hwdecCurrent}'),
            _kv('vf', telemetry.vf.isEmpty ? '(empty)' : telemetry.vf, maxLines: 3),
            _kv('增强槽位', qualitySlotLabelWithModel(ctrl.activeSlotSpec)),
            if (widget.enhancementStatus != null)
              ValueListenableBuilder<EnhancementStatus>(
                valueListenable: widget.enhancementStatus!,
                builder: (context, status, _) {
                  final bypassed = status.isBypassed;
                  return _kv(
                    '增强状态',
                    enhancementStatusLabel(status),
                    highlight: bypassed,
                  );
                },
              ),
            _kv(
              '倍速锁',
              ctrl.speedLocked ? '锁定 1.0x' : '未锁定',
              highlight: ctrl.speedLocked,
            ),
            ValueListenableBuilder<PlaybackState>(
              valueListenable: ctrl.playbackPositionListenable,
              builder: (context, posState, _) {
                return _kv(
                  '播放进度',
                  '${_formatDuration(posState.position)} / ${_formatDuration(posState.duration)}',
                );
              },
            ),
            Divider(color: tokens.hairlineBorderColor, height: 14),
            _kv(
              'estimated-vf-fps',
              telemetry.estimatedVfFps?.toStringAsFixed(3) ?? 'n/a',
            ),
            _kv('display-fps', _prop('display-fps')),
            _kv(
              'frame-drop-count',
              '${telemetry.frameDropCount}',
              highlight: telemetry.frameDropCount > 5,
            ),
            _kv('decoder-frame-drop-count', '${telemetry.decoderFrameDropCount}'),
            ValueListenableBuilder<double>(
              valueListenable: widget.uiFpsListenable,
              builder: (context, fps, _) {
                return _kv('UI 叠加层 FPS', '${fps.toStringAsFixed(1)} Hz');
              },
            ),
          ],
        );
      },
    );
  }

  static String _formatDuration(Duration d) {
    if (d <= Duration.zero) return '00:00';
    final s = d.inSeconds;
    final h = s ~/ 3600;
    final m = (s % 3600) ~/ 60;
    final sec = s % 60;
    if (h > 0) {
      return '$h:${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
    }
    return '${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
  }

  Widget _buildIdentityPage(MediaDisplayInfo? info) {
    final ctrl = widget.controller;
    final identity = ctrl.currentIdentity;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          'MediaIdentity（播放身份 · 只读）',
          style: TextStyle(color: tokens.textMutedColor, fontSize: 10.5),
        ),
        const SizedBox(height: 4),
        _kv('canonicalId', identity?.series.canonicalId ?? '未解析', maxLines: 2),
        _kv('episodeKey', identity?.episodeKey ?? '未解析', maxLines: 2),
        Divider(color: tokens.hairlineBorderColor, height: 14),
        Text(
          'MediaDisplayInfo（仅显示 · 与身份隔离）',
          style: TextStyle(color: tokens.textMutedColor, fontSize: 10.5),
        ),
        const SizedBox(height: 4),
        _kv('主标题', _displayPrimaryTitle(info), maxLines: 2),
        _kv('原始文件名', info?.originalFileName ?? 'n/a', maxLines: 2),
        _kv('显示名来源', info?.source.name ?? 'n/a'),
        _kv('置信度', info?.confidence.toStringAsFixed(2) ?? 'n/a'),
        _kv('bangumiSubjectId', '${info?.bangumiSubjectId ?? 'n/a'}'),
        Divider(color: tokens.hairlineBorderColor, height: 14),
        _kv(
          '弹幕模式',
          'Flutter 叠加层',
        ),
        _kv('已载入弹幕', '${_loadedDanmakuCount()} 条'),
        _kv('demuxer-cache-duration', _prop('demuxer-cache-duration')),
      ],
    );
  }

  Widget _contrastRow(String label, String claimed, String measured) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 76,
            child: Text(
              label,
              style: TextStyle(color: tokens.textMutedColor, fontSize: 11),
            ),
          ),
          Expanded(
            child: Text(
              claimed,
              style: TextStyle(color: tokens.textSecondaryColor, fontSize: 11),
            ),
          ),
          Expanded(
            child: Text(
              measured,
              style: TextStyle(
                color: tokens.textPrimaryColor,
                fontSize: 11,
                fontFamily: 'Consolas',
                fontFamilyFallback: const <String>['Microsoft YaHei UI', 'sans-serif'],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _kv(
    String label,
    String value, {
    bool highlight = false,
    int? maxLines,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 128,
            child: Text(
              label,
              style: TextStyle(color: tokens.textMutedColor, fontSize: 11),
            ),
          ),
          Expanded(
            child: Text(
              value.isEmpty ? 'n/a' : value,
              maxLines: maxLines,
              overflow: maxLines == null ? null : TextOverflow.ellipsis,
              style: TextStyle(
                color: highlight ? tokens.focusRingColor : tokens.textPrimaryColor,
                fontSize: 11,
                fontFamily: 'Consolas',
                fontFamilyFallback: const <String>[
                  'Microsoft YaHei UI',
                  'sans-serif',
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
