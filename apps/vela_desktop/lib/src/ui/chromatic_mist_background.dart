import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:flutter/widgets.dart';
import 'package:vela_core/vela_core.dart';

import 'appearance_tokens_ext.dart';
import 'motion/vela_spring_motion.dart';

List<int> projectCinemaMistColors({
  required int seedArgb,
  required bool isLight,
  required int accentArgb,
  int tabIndex = 0,
  bool detail = false,
}) {
  final seed = OklchColor.fromArgb(seedArgb);
  final accent = OklchColor.fromArgb(accentArgb).h;
  final hue = seed.c < .01 ? accent : seed.h;
  final drift = const [0.0, 9.0, -8.0, 15.0][tabIndex % 4];
  final h = detail ? hue : hue + drift;
  if (isLight) {
    // Vivid airy white-RGB pastel stops: clearly visible on #F7F8FA while keeping dark ink readable.
    return [
      OklchColor(.908, .062, h).toArgb(),
      OklchColor(.898, .058, detail ? h + 15 : accent - 55 + drift).toArgb(),
      OklchColor(.904, .052, h - (detail ? 18 : 115)).toArgb(),
    ];
  }
  if (detail) {
    // Keep the lower pool close to the cover, with less chroma than the hero.
    return [
      OklchColor(.29, .046, h).toArgb(),
      OklchColor(.24, .038, h + 15).toArgb(),
      OklchColor(.27, .030, h - 18).toArgb(),
    ];
  }
  final shift = 18 * math.sin(h * math.pi / 180);
  return [
    OklchColor(.29, .058, 335 + shift).toArgb(),
    OklchColor(.24, .052, 256 + drift).toArgb(),
    OklchColor(.27, .048, 294 - shift).toArgb(),
  ];
}

/// Quantize to 4 bits/channel, then average the most populated opaque cluster.
int? _dominant(Uint8List pixels) {
  final bins = <int, List<int>>{};
  List<int>? winner;
  final stride = 4 * math.max<int>(1, pixels.length ~/ (4 * 1600));
  for (var i = 0; i < pixels.length; i += stride) {
    if (pixels[i + 3] < 180) continue;
    final r = pixels[i], g = pixels[i + 1], b = pixels[i + 2];
    final key = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4);
    final bin = bins.putIfAbsent(key, () => [0, 0, 0, 0]);
    bin[0]++;
    bin[1] += r;
    bin[2] += g;
    bin[3] += b;
    if (winner == null || bin[0] > winner[0]) winner = bin;
  }
  if (winner == null) return null;
  final n = winner[0];
  return 0xff000000 |
      ((winner[1] ~/ n) << 16) |
      ((winner[2] ~/ n) << 8) |
      (winner[3] ~/ n);
}

Future<int?> _cluster(Uint8List rgba) => Isolate.run(() => _dominant(rgba));

/// The workspace owns one controller. A cover ID identifies a particular
/// artwork revision, so reusing the ID reuses the sampled color.
class ChromaticAmbientController extends ChangeNotifier {
  // Dart map literals preserve insertion order. Promote each hit to the tail.
  final _cache = <String, int>{};
  int _tab = 0;
  int? _legacy, _fallback, _dominantArgb;
  String? _source;
  ImageProvider? _provider;
  ImageStream? _stream;
  ImageStreamListener? _listener;
  Timer? _deadline;
  Timer? _sampleDelay;
  int _generation = 0;
  int _mounts = 0;
  ({int? left, int? right})? _heroEdgeTints;
  int _homeSurfaceMounts = 0;
  bool _disposed = false, _notifyQueued = false;

  int get activeTabIndex => _tab;
  int? get seedArgb => _dominantArgb ?? _fallback ?? _legacy;
  String? get coverSourceId => _source;
  bool get _isDetail => _source?.startsWith('detail:') ?? false;
  int get cacheSize => _cache.length;
  ({int? left, int? right})? get heroEdgeTints => _heroEdgeTints;
  bool get homeSurfaceAttached => _homeSurfaceMounts > 0;

  void _scheduleNotify() {
    if (_disposed) return;
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.idle || phase == SchedulerPhase.postFrameCallbacks) {
      notifyListeners();
      return;
    }
    if (_notifyQueued) return;
    _notifyQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _notifyQueued = false;
      if (!_disposed) notifyListeners();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// Stores the last non-null Hero left/right edge colors across pages.
  void setHeroEdgeTints(int? left, int? right) {
    if (_disposed || (left == null && right == null)) return;
    final next = (left: left, right: right);
    if (_heroEdgeTints == next) return;
    _heroEdgeTints = next;
    notifyListeners();
  }

  void attachHomeSurface() { if (++_homeSurfaceMounts == 1) _scheduleNotify(); }
  void detachHomeSurface() {
    if (_homeSurfaceMounts > 0 && --_homeSurfaceMounts == 0) _scheduleNotify();
  }

  void setActiveTab(int index) {
    if (_tab == index % 4) return;
    _tab = index % 4;
    notifyListeners();
  }

  void setLegacyAmbientTint(int? argb) {
    if (_legacy == argb) return;
    _legacy = argb;
    notifyListeners();
  }

  void setCoverSource({
    required String sourceId,
    ImageProvider? imageProvider,
    Color? fallbackColor,
  }) {
    final fallback = fallbackColor?.toARGB32();
    if (_source == sourceId &&
        _provider == imageProvider &&
        _fallback == fallback) {
      return;
    }
    _source = sourceId;
    _provider = imageProvider;
    _fallback = fallback;
    _refresh();
    notifyListeners();
  }

  void clearCoverSource(String sourceId) {
    if (_source != sourceId) return;
    _source = null;
    _provider = null;
    _fallback = null;
    _refresh();
    notifyListeners();
  }

  void _setSampling(bool enabled) {
    _mounts += enabled ? 1 : -1;
    if (_mounts == (enabled ? 1 : 0)) _refresh();
  }

  void _detach() {
    if (_listener != null) _stream?.removeListener(_listener!);
    _listener = null;
    _stream = null;
  }

  void _cancel() {
    ++_generation;
    _sampleDelay?.cancel();
    _sampleDelay = null;
    _deadline?.cancel();
    _deadline = null;
    _detach();
  }

  void _refresh() {
    _cancel();
    _dominantArgb = null;
    final id = _source, provider = _provider;
    if (_mounts == 0 || id == null) return;
    final hit = _cache.remove(id);
    if (hit != null) {
      _dominantArgb = _cache[id] = hit;
      return;
    }
    if (provider == null) return;
    final epoch = _generation;
    _deadline = Timer(const Duration(seconds: 6), _cancel);
    // Delay resolution too, so a cancelled request never owns an ImageInfo.
    _sampleDelay = Timer(const Duration(milliseconds: 240), () {
      _sampleDelay = null;
      if (epoch == _generation) _resolveCover(provider, id, epoch);
    });
  }

  void _resolveCover(ImageProvider provider, String id, int epoch) {
    final stream = _stream = ResizeImage(
      provider,
      width: 48,
      height: 48,
      policy: ResizeImagePolicy.fit,
    ).resolve(ImageConfiguration.empty);
    final listener = _listener = ImageStreamListener(
      (info, _) {
        if (epoch != _generation) {
          info.dispose();
          return;
        }
        _detach();
        unawaited(_sample(info, id, epoch));
      },
      onError: (error, trace) {
        if (epoch == _generation) _cancel();
      },
    );
    stream.addListener(listener);
  }

  Future<void> _sample(ImageInfo info, String id, int epoch) async {
    try {
      final data = await info.image.toByteData(
        format: ui.ImageByteFormat.rawStraightRgba,
      );
      if (data == null || epoch != _generation) return;
      final color = await _cluster(Uint8List.sublistView(data));
      if (color == null || epoch != _generation) return;
      _dominantArgb = _cache[id] = color;
      if (_cache.length > 64) _cache.remove(_cache.keys.first);
      notifyListeners();
    } catch (error) {
      debugPrint('Ambient thumbnail unavailable: ${error.runtimeType}');
    } finally {
      info.dispose();
      if (epoch == _generation) _deadline?.cancel();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _cancel();
    _cache.clear();
    super.dispose();
  }
}

class ChromaticAmbientScope
    extends InheritedNotifier<ChromaticAmbientController> {
  const ChromaticAmbientScope({
    super.key,
    required ChromaticAmbientController controller,
    required super.child,
  }) : super(notifier: controller);
  static ChromaticAmbientController? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<ChromaticAmbientScope>()
      ?.notifier;
  static ChromaticAmbientController of(BuildContext context) =>
      maybeOf(context)!;
}

class ChromaticMistBackground extends StatelessWidget {
  const ChromaticMistBackground({
    super.key,
    required this.tokens,
    this.mediaVisible = false,
    this.allowCoverTint = true,
    this.controller,
    this.activeTabIndex = 0,
    this.fallbackAmbientTintArgb,
  });
  final VelaVisualTokens tokens;
  final bool mediaVisible;
  final bool allowCoverTint;
  final ChromaticAmbientController? controller;
  final int activeTabIndex;
  final int? fallbackAmbientTintArgb;

  @override
  Widget build(BuildContext context) {
    if (mediaVisible || tokens.oledPureBlack) return const SizedBox.shrink();
    if (tokens.reduceMotion ||
        tokens.qualityTier == VisualQualityTier.lite ||
        MediaQuery.maybeDisableAnimationsOf(context) == true) {
      return DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              tokens.canvasColor,
              Color.lerp(tokens.canvasColor, tokens.ambientColors.first, .25)!,
            ],
          ),
        ),
      );
    }
    final source = controller ?? ChromaticAmbientScope.maybeOf(context);
    final balanced = tokens.qualityTier == VisualQualityTier.balanced;
    final mist = _CoverMist(
      // Drop the previous spring immediately when cover tint is disabled.
      key: ValueKey((allowCoverTint, balanced)),
      tokens: tokens,
      controller: allowCoverTint ? source : null,
      tab: source?.activeTabIndex ?? activeTabIndex,
      fallback: allowCoverTint ? fallbackAmbientTintArgb : null,
    );
    final base = _MistSurface(tokens.canvasColor, tokens.ambientBlobColors, 0, isLight: tokens.isLight);
    if (!allowCoverTint || source == null) return balanced ? base : mist;
    Widget layer() {
      final surface = balanced ? (source._isDetail ? mist : base) : mist;
      final tints = (!source._isDetail && !source.homeSurfaceAttached) ? source.heroEdgeTints : null;
      if (tints == null) return surface;
      return Stack(fit: StackFit.expand, children: [surface, _InheritedHeroGlow(tints, tokens.isLight)]);
    }
    return controller == null
        ? layer()
        : ListenableBuilder(listenable: source, builder: (_, _) => layer());
  }
}

class _InheritedHeroGlow extends StatelessWidget {
  const _InheritedHeroGlow(this.tints, this.isLight);
  final ({int? left, int? right}) tints;
  final bool isLight;

  @override
  Widget build(BuildContext context) {
    final alpha = isLight ? 0.16 : 0.19;
    Widget edge(String key, int? argb, double x) {
      if (argb == null) return const SizedBox.shrink();
      final color = Color(AmbientTintColor.clampAmbientTintArgb(argb)).withValues(alpha: alpha);
      return Positioned(
        left: 0, right: 0, top: 44, height: 520,
        child: Transform.scale(
          scaleX: 1.75,
          child: DecoratedBox(
            key: ValueKey(key),
            decoration: BoxDecoration(
              gradient: RadialGradient(
                center: Alignment(x, 0), radius: 0.5, stops: const [0, 0.44, 1],
                colors: [color, color.withValues(alpha: color.a * 0.48), color.withValues(alpha: 0)],
              ),
            ),
          ),
        ),
      );
    }
    return IgnorePointer(
      child: RepaintBoundary(
        child: Stack(fit: StackFit.expand, children: [
          edge('inherited-hero-left-light', tints.left, -0.39),
          edge('inherited-hero-right-light', tints.right, 0.36),
        ]),
      ),
    );
  }
}

class _CoverMist extends StatefulWidget {
  const _CoverMist({
    required super.key,
    required this.tokens,
    required this.controller,
    required this.tab,
    required this.fallback,
  });
  final VelaVisualTokens tokens;
  final ChromaticAmbientController? controller;
  final int tab;
  final int? fallback;
  @override
  State<_CoverMist> createState() => _CoverMistState();
}

class _CoverMistState extends State<_CoverMist>
    with SingleTickerProviderStateMixin {
  late final _progress = AnimationController(vsync: this, value: 1);
  List<int> _from = [], _to = [];
  double _start = 0, _end = 0;
  double get _offset => ui.lerpDouble(_start, _end, _progress.value)!;
  List<int> get _colors => lerpAmbientBlobs(_from, _to, _progress.value);

  void _bind(ChromaticAmbientController? source) {
    source?._setSampling(true);
    source?.addListener(_changed);
  }

  void _unbind(ChromaticAmbientController? source) {
    source?.removeListener(_changed);
    source?._setSampling(false);
  }

  @override
  void initState() {
    super.initState();
    _bind(widget.controller);
    _retarget();
  }

  @override
  void didUpdateWidget(_CoverMist oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.controller != oldWidget.controller) {
      _unbind(oldWidget.controller);
      _bind(widget.controller);
    }
    // An in-flight dark palette must never contaminate the light canvas.
    if (widget.tokens.isLight != oldWidget.tokens.isLight) {
      _progress.value = 1;
      _to = [];
    }
    _retarget();
  }

  void _changed() => setState(_retarget);
  void _retarget() {
    final tokens = widget.tokens;
    final tab = widget.controller?.activeTabIndex ?? widget.tab;
    final colors = projectCinemaMistColors(
      seedArgb:
          widget.controller?.seedArgb ?? widget.fallback ?? tokens.accentArgb,
      isLight: tokens.isLight,
      accentArgb: tokens.accentArgb,
      tabIndex: tab,
      detail: widget.controller?._isDetail ?? false,
    );
    if (tokens.qualityTier == VisualQualityTier.balanced) {
      _to = colors;
      return;
    }
    if (listEquals(_to, colors)) return;
    final first = _to.isEmpty;
    _from = first ? colors : _colors;
    _start = _offset;
    _to = colors;
    _end = const [0.0, .1, -.08, .16][tab % 4];
    if (first) return;
    _progress.value = 0;
    animateWithVelaSpring(
      _progress,
      target: 1,
      spec: VelaMotionTokens.smooth,
      tolerance: const Tolerance(distance: .011, velocity: .15),
    );
  }

  @override
  void dispose() {
    _unbind(widget.controller);
    _progress.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _progress,
    builder: (_, _) => _MistSurface(
      widget.tokens.canvasColor,
      _colors,
      _offset,
      isLight: widget.tokens.isLight,
    ),
  );
}

class _MistSurface extends StatelessWidget {
  const _MistSurface(
    this.base,
    this.colors,
    this.shift, {
    required this.isLight,
  });
  final Color base;
  final List<int> colors;
  final double shift;
  final bool isLight;
  @override
  Widget build(BuildContext context) {
    final centers = isLight
        ? [
            Alignment(-.88 + shift, -.82),
            Alignment(.65, -.58 - shift * .5),
            Alignment(-.15 + shift * .5, -.18),
          ]
        : [
            Alignment(-.86 + shift, -.75),
            Alignment(.85, .1 - shift),
            Alignment(shift, .96),
          ];
    final alphas = isLight ? const [.72, .62, .54] : const [.84, .84, .84];
    final stops = isLight ? const [0.0, 0.78] : null;
    final radius = isLight ? 1.12 : 1.22;
    return RepaintBoundary(
      child: Stack(
        alignment: Alignment.center,
        fit: StackFit.expand,
        children: [
          ColoredBox(color: base),
          for (var i = 0; i < 3; i++)
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: RadialGradient(
                  center: centers[i],
                  radius: radius,
                  stops: stops,
                  colors: [
                    Color(colors[i]).withValues(alpha: alphas[i]),
                    Color(colors[i]).withValues(alpha: 0),
                  ],
                ),
              ),
            ),
          if (!isLight) const RepaintBoundary(child: _GrainTile()),
        ],
      ),
    );
  }
}

// Record one tile per surface, independent of window size. Repeating it in
// the shader avoids issuing a million draw points when resizing a 4K window.
class _GrainTile extends StatefulWidget {
  const _GrainTile();

  @override
  State<_GrainTile> createState() => _GrainTileState();
}

class _GrainTileState extends State<_GrainTile> {
  static ui.ImageShader _recordTile() {
    final rng = math.Random(492);
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    for (final color in const [Color(0x06ffffff), Color(0x05000000)]) {
      final points = Float32List.fromList(
        List.generate(2304, (_) => rng.nextDouble() * 128),
      );
      canvas.drawRawPoints(ui.PointMode.points, points, Paint()..color = color);
    }
    final picture = recorder.endRecording();
    final tile = picture.toImageSync(128, 128);
    picture.dispose();
    final shader = ui.ImageShader(
      tile,
      TileMode.repeated,
      TileMode.repeated,
      Matrix4.identity().storage,
    );
    tile.dispose();
    return shader;
  }

  late final _shader = _recordTile();

  @override
  Widget build(BuildContext context) => CustomPaint(painter: _Grain(_shader));

  @override
  void dispose() {
    _shader.dispose();
    super.dispose();
  }
}

class _Grain extends CustomPainter {
  const _Grain(this.shader);
  final ui.ImageShader shader;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..shader = shader);
  }

  @override
  bool shouldRepaint(_Grain oldDelegate) => shader != oldDelegate.shader;
}
