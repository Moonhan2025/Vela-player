import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

const endpoint = {
  'endpointId': 'nas',
  'displayName': 'Media',
  'kind': 'privateCloud',
  'baseUri': 'https://example.org/dav',
};

void main() {
  test('endpoint rejects Basic headers even in nested encoded paths', () {
    for (final path in ['Basic%20dTpw', 'Basic%2520dTpw', 'Bearer%20marker']) {
      expect(() => MediaSourceEndpoint.fromJson({
        ...endpoint, 'baseUri': 'https://example.org/root/$path',
      }), throwsFormatException);
    }
  });

  test('endpoint admits only typed protocol, enabled and scan time', () {
    final values = {
      'protocol': 'webdav', 'enabled': false,
      'lastScannedAt': '2026-12-14T01:02:03.000Z',
    };
    final restored = MediaSourceEndpoint.fromJson({...endpoint, ...values});
    expect(restored.toJson(), containsPair('enabled', false));
    for (final field in values.keys) {
      expect(restored.toJson()[field], values[field]);
      expect(() => MediaSourceEndpoint.fromJson({
        ...endpoint, field: 'token=marker',
      }), throwsFormatException);
    }
  });

  test('3A explicit zero and opaque slot survive sparse JSON', () {
    final prefs = SeriesPreference.fromJson({'slotRef': '003', 'danmakuOffsetMs': 0});
    expect(prefs.toJson(), {'slotRef': '003', 'danmakuOffsetMs': 0});
    expect(const SeriesPreference().toJson(), isEmpty);
  });

  test('workspace overrides survive older preference keys', () {
    final prefs = AppearancePreferences.fromJson({
      'accent': 'sky_cyan', 'homeLayoutMode': 'cinemaFocus',
      'defaultStartTab': 'sources', 'minimalHideTopBar': true,
    }).copyWith(reduceMotion: true);
    expect(prefs.toJson()['homeLayoutMode'], 'cinemaFocus');
    expect(prefs.toJson()['defaultStartTab'], 'sources');
    expect(prefs.toJson()['minimalHideTopBar'], true);
    expect(prefs.accent, VelaAccentPalette.skyCyan);
  });
}
