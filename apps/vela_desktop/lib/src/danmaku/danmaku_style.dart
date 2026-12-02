/// Outline treatment for Flutter-rendered danmaku, mirroring Bilibili's
/// 「重墨 / 描边 / 45°投影」 presets plus an explicit no-outline option.
enum DanmakuStrokeStyle { heavy, outline, shadow45, none }

/// Desktop-only choices shared by the legacy OSD and Flutter painter.
typedef DanmakuPresentationStyle = ({
  double scrollSpeed,
  bool scaleWithScreen,
  bool avoidSubtitles,
  String fontFamily,
  DanmakuStrokeStyle strokeStyle,
});

const defaultDanmakuPresentationStyle = (
  scrollSpeed: 1.0,
  scaleWithScreen: true,
  avoidSubtitles: false,
  fontFamily: 'Microsoft YaHei',
  strokeStyle: DanmakuStrokeStyle.outline,
);
