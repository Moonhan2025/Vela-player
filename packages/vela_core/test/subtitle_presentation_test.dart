import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  test('subtitle preferences clamp and participate in value semantics', () {
    const extremes = SubtitlePresentationConfig(scale: 9, verticalPos: -1);
    expect(extremes.scale, 2.0);
    expect(extremes.verticalPos, 0);
    final changed = extremes.copyWith(
      scale: 0.1,
      verticalPos: 151,
      autoLoadSiblingFonts: false,
    );
    expect(changed.scale, 0.5);
    expect(changed.verticalPos, 150);
    expect(changed.autoLoadSiblingFonts, isFalse);

    final defaults = PlaybackPreferences.fromJson({'autoSkipOpEd': true});
    expect(defaults.subtitlePresentation, SubtitlePresentationConfig.defaults);
    final prefs = defaults.copyWith(subtitlePresentation: changed);
    final restored = PlaybackPreferences.fromJson(prefs.toJson());
    expect(restored, prefs);
    expect(restored.hashCode, prefs.hashCode);
    expect(restored, isNot(defaults));
    expect(restored.subtitlePresentation.hashCode, changed.hashCode);
  });

  test('only explicit positive subtitle track IDs match secondary-sid', () {
    const tracks = [
      TrackInfo(id: '42', type: TrackType.audio),
      TrackInfo(id: '4', type: TrackType.subtitle, isSelected: true),
      TrackInfo(id: '17', type: TrackType.subtitle),
    ];
    String? resolve(Object? id) =>
        resolveActiveSecondarySubtitleTrackId(secondarySid: id, tracks: tracks);

    expect(resolve(' 17 '), '17');
    expect(resolve(4), '4');
    for (final invalid in [null, 'auto', 'no', '0', 0, -1, 42, 99, 17.25]) {
      expect(resolve(invalid), isNull, reason: '$invalid');
    }
  });

  test('visual tokens expose the five sizes and three radii', () {
    expect([
      VelaVisualTokens.fontSizeDisplay,
      VelaVisualTokens.fontSizeTitle,
      VelaVisualTokens.fontSizeBody,
      VelaVisualTokens.fontSizeLabel,
      VelaVisualTokens.fontSizeCaption,
    ], [
      VelaTypographyTokens.display,
      VelaTypographyTokens.title,
      VelaTypographyTokens.body,
      VelaTypographyTokens.label,
      VelaTypographyTokens.caption,
    ]);
    expect([
      VelaTypographyTokens.display,
      VelaTypographyTokens.title,
      VelaTypographyTokens.body,
      VelaTypographyTokens.label,
      VelaTypographyTokens.caption,
    ], [18.0, 14.0, 13.0, 12.0, 11.0]);
    expect([
      VelaVisualTokens.radiusCard,
      VelaVisualTokens.radiusControl,
      VelaVisualTokens.radiusDialog,
    ], [14.0, 10.0, 18.0]);
  });
}
