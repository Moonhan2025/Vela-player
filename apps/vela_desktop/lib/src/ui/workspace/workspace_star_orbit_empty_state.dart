import 'dart:math' as math;
import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';
import '../search_shortcut_binding.dart';
import '../vela_brand_mark.dart';

class WorkspaceStarOrbitEmptyState extends StatefulWidget {
  const WorkspaceStarOrbitEmptyState({
    super.key,
    this.brandMarkKey,
    this.hideBrandMark = false,
    this.onOpenLocalVideo,
    this.onAddLocalDirectory,
    this.onConnectMediaLibrary,
    this.onOpenCommandPalette,
    this.onImportTap,
    this.onOpenSourcesTap,
  });

  final GlobalKey? brandMarkKey;
  final bool hideBrandMark;
  final VoidCallback? onOpenLocalVideo;
  final VoidCallback? onAddLocalDirectory;
  final VoidCallback? onConnectMediaLibrary;
  final VoidCallback? onOpenCommandPalette;
  final VoidCallback? onImportTap;
  final VoidCallback? onOpenSourcesTap;

  @override
  State<WorkspaceStarOrbitEmptyState> createState() => _OrbitState();
}

class _OrbitState extends State<WorkspaceStarOrbitEmptyState> {
  (Size, VelaVisualTokens)? _signature;
  ui.Picture? _picture;

  @override
  void dispose() {
    _picture?.dispose();
    super.dispose();
  }

  ui.Picture _orbit(Size size, VelaVisualTokens tokens) {
    final signature = (size, tokens);
    if (_signature == signature) return _picture!;
    _picture?.dispose();
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final w = size.width;
    final h = size.height;
    final pink = Color(VelaAccentPalette.sakuraPink.primaryArgb);
    final light = tokens.isLight;
    final color = Color.lerp(light ? tokens.textMutedColor : tokens.accentColor, pink, .65)!;
    final haze = light ? tokens.textMutedColor : color;
    final crest = Offset(w * 0.61, h * 0.105);
    final halo = Rect.fromCenter(center: crest, width: w * 0.7, height: h * 0.55);
    canvas.drawRect(halo, Paint()..shader = RadialGradient(
      colors: [haze.withValues(alpha: light ? .07 : .19), haze.withValues(alpha: 0)],
    ).createShader(halo));
    final arc = Path()
      ..moveTo(w * 0.08, h * 0.72)
      ..cubicTo(w * 0.32, -h * 0.02, w * 0.77, -h * 0.08, w * 0.94, h * 0.48);
    for (final blur in [16.0, 4.0, 0.0]) {
      final brush = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = blur == 0 ? (light ? 1 : 1.4) : blur
        ..shader = LinearGradient(
          colors: [
            color.withValues(alpha: 0),
            blur == 0 ? color.withValues(alpha: light ? .45 : .8) : haze.withValues(alpha: light ? .08 : .28),
            color.withValues(alpha: 0),
          ],
          stops: const [0.22, 0.69, 0.93],
        ).createShader(Offset.zero & size);
      if (blur > 0) brush.maskFilter = MaskFilter.blur(BlurStyle.normal, blur);
      canvas.drawPath(arc, brush);
    }
    final random = math.Random(31);
    for (var i = 0; i < 54; i++) {
      canvas.drawCircle(
        Offset(random.nextDouble() * w, random.nextDouble() * h),
        0.4 + random.nextDouble(),
        Paint()..color = color.withValues(alpha: random.nextDouble() * 0.34),
      );
    }
    _signature = signature;
    return _picture = recorder.endRecording();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    const searchLabel = '搜索番剧、观看记录、片源或设置';
    final accent = tokens.accentColor;
    return LayoutBuilder(builder: (context, bounds) {
      final width = math.min(940.0, math.max(0.0, bounds.maxWidth - 40));
      final height = bounds.hasBoundedHeight ? bounds.maxHeight : 640.0;
      final cardWidth = width >= 678 ? (width - 40) / 3 : math.min(width, 320.0);
      Widget card(IconData icon, String title, String caption, VoidCallback? tap,
          {bool primary = false}) {
        final tint = primary ? tokens.focusRingColor : tokens.iconPrimaryColor;
        return SizedBox(
          width: cardWidth,
          child: Material(
            color: tint.withValues(alpha: primary ? 0.14 : 0.035),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(color: tint.withValues(alpha: primary ? 0.85 : 0.12)),
            ),
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              hoverColor: accent.withValues(alpha: 0.09),
              onTap: tap,
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(icon, size: 36, color: tint),
                    const SizedBox(height: 16),
                    Text(title, style: TextStyle(
                      color: tokens.textPrimaryColor, fontSize: 18, fontWeight: FontWeight.w600,
                    )),
                    const SizedBox(height: 8),
                    Text(caption, style: TextStyle(color: tokens.textSecondaryColor)),
                  ],
                ),
              ),
            ),
          ),
        );
      }

      return Stack(children: [
        Positioned.fill(child: RepaintBoundary(
          child: CustomPaint(painter: _OrbitPainter(
            _orbit(Size(bounds.maxWidth, height), tokens),
          )),
        )),
        SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: height, minWidth: bounds.maxWidth),
            child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
              const SizedBox(height: 44),
              Row(mainAxisSize: MainAxisSize.min, children: [
                Opacity(
                  opacity: widget.hideBrandMark ? 0 : 1,
                  child: VelaBrandMark(key: widget.brandMarkKey, size: 48),
                ),
                const SizedBox(width: 14),
                Text('Vela', style: TextStyle(
                  color: tokens.textPrimaryColor, fontSize: 36, fontWeight: FontWeight.w600,
                )),
              ]),
              const SizedBox(height: 22),
              SizedBox(width: width, child: Text(
                '拖入本地视频，即刻开始播放',
                textAlign: TextAlign.center,
                style: TextStyle(color: tokens.textPrimaryColor, fontWeight: FontWeight.bold,
                    fontSize: (width / 17).clamp(20, 36).toDouble()),
              )),
              const SizedBox(height: 10),
              SizedBox(width: width, child: Text(
                '拖入视频或本地目录开始观看，播放时可拖入字幕或弹幕',
                textAlign: TextAlign.center,
                style: TextStyle(color: tokens.textSecondaryColor, fontSize: 16),
              )),
              SizedBox(height: (height * 0.09).clamp(24, 72).toDouble()),
              SizedBox(width: width, child: Wrap(
                spacing: 20, runSpacing: 14, alignment: WrapAlignment.center,
                children: [
                  card(Icons.folder_open_rounded, '打开本地视频', '拖放文件或点击选取',
                      widget.onOpenLocalVideo ?? widget.onImportTap, primary: true),
                  card(Icons.create_new_folder_outlined, '添加本地番剧目录', '自动匹配海报与剧集',
                      widget.onAddLocalDirectory ?? widget.onOpenSourcesTap),
                  card(Icons.dns_outlined, '连接 NAS / 媒体库', 'WebDAV · Emby · Jellyfin',
                      widget.onConnectMediaLibrary ?? widget.onOpenSourcesTap),
                ],
              )),
              SizedBox(height: (height * 0.11).clamp(28, 88).toDouble()),
              TextButton(
                onPressed: widget.onOpenCommandPalette,
                style: TextButton.styleFrom(foregroundColor: tokens.textSecondaryColor,
                    disabledForegroundColor: tokens.textDisabledColor),
                child: Semantics(
                  label: searchLabel,
                  child: SearchShortcutHint(
                    binding: SearchShortcutScope.of(context),
                    enabled: widget.onOpenCommandPalette != null,
                    reservedWidth: 0,
                    builder: (context, badge) => Wrap(
                      spacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      alignment: WrapAlignment.center,
                      children: [?badge, const Text(searchLabel)],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 22),
            ]),
          ),
        ),
      ]);
    });
  }
}

class _OrbitPainter extends CustomPainter {
  const _OrbitPainter(this.picture);
  final ui.Picture picture;

  @override
  void paint(Canvas canvas, Size size) => canvas.drawPicture(picture);

  @override
  bool shouldRepaint(_OrbitPainter oldDelegate) => picture != oldDelegate.picture;
}
