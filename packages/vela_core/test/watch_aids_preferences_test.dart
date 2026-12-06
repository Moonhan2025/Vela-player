import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  test('old playback JSON applies defaults while keeping the auto-next alias', () {
    final legacy = PlaybackPreferences.fromJson({'autoNextEpisode': false});
    expect(legacy.skipNonMainFeatureOnAutoNext, isTrue);
    expect(legacy.pauseOnAudioDeviceDisconnect, isTrue);
    expect(legacy.pauseOnSystemLock, isTrue);
    expect(legacy.screenshotCopyToClipboard, isFalse);
    expect(legacy.autoPlayNextEpisode, isFalse);
    expect(PlaybackPreferences.fromJson({
      'skipNonMainFeatureOnAutoNext': 'false',
      'pauseOnAudioDeviceDisconnect': 0,
      'pauseOnSystemLock': null,
      'screenshotCopyToClipboard': 1,
    }), PlaybackPreferences.defaults);
  });

  test('each playback option participates in copy, JSON and equality', () {
    const base = PlaybackPreferences.defaults;
    final changes = [
      (base.copyWith(skipNonMainFeatureOnAutoNext: false),
        'skipNonMainFeatureOnAutoNext', false),
      (base.copyWith(pauseOnAudioDeviceDisconnect: false),
        'pauseOnAudioDeviceDisconnect', false),
      (base.copyWith(pauseOnSystemLock: false), 'pauseOnSystemLock', false),
      (base.copyWith(screenshotCopyToClipboard: true),
        'screenshotCopyToClipboard', true),
    ];
    for (final (changed, key, value) in changes) {
      expect(changed, isNot(base));
      final json = changed.toJson();
      expect(json[key], value);
      final decoded = PlaybackPreferences.fromJson(json);
      expect(decoded, changed);
      expect(decoded.hashCode, changed.hashCode);
      expect(decoded.copyWith(), changed);
    }
  });

  test('OLED disables tint while preserving the stored user setting', () {
    final legacy = AppearancePreferences.fromJson({'oledPureBlack': true});
    expect(legacy.homeAmbientTintEnabled, isTrue);
    expect(legacy.effectiveHomeAmbientTint, isFalse);
    expect(legacy.copyWith(oledPureBlack: false).effectiveHomeAmbientTint, isTrue);

    final disabled = legacy.copyWith(homeAmbientTintEnabled: false);
    expect(disabled, isNot(legacy));
    expect(disabled.copyWith(oledPureBlack: false).effectiveHomeAmbientTint, isFalse);
    final restored = AppearancePreferences.fromJson(disabled.toJson());
    expect(restored, disabled);
    expect(restored.hashCode, disabled.hashCode);
  });
}
