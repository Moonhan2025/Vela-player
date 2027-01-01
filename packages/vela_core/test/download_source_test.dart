import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  final official = Uri.parse(
    'https://github.com/vela/demo/releases/download/v1/asset.7z',
  );
  final prefs = DownloadSourcePreferences(
    customMirrorPrefix: 'https://cdn.example.org/base///',
  );
  test('validated prefix, stable fallback and official only', () {
    expect(prefs.customMirrorPrefix, 'https://cdn.example.org/base/');
    final chain = DownloadMirrorRouter.buildCandidateUris(official, prefs);
    expect(chain.first.toString(), 'https://cdn.example.org/base/$official');
    expect(chain.map((uri) => uri.host), [
      'cdn.example.org', 'gh-proxy.com', 'ghfast.top', 'github.com',
    ]);
    expect(chain.toSet(), hasLength(chain.length));
    expect(chain.last, official);
    expect(
      DownloadMirrorRouter.buildCandidateUris(
        official,
        DownloadSourcePreferences(mode: DownloadSourceMode.officialDirect),
      ),
      [official],
    );
    for (final host in [
      'objects.githubusercontent.com',
      'release-assets.githubusercontent.com',
    ]) {
      expect(
        DownloadMirrorRouter.buildCandidateUris(
          Uri.https(host, '/asset'),
          prefs,
        ).length,
        greaterThan(1),
      );
    }
  });
  test('no mirror for spoofed or unrelated destinations', () {
    for (final value in [
      'http://github.com/x/y/releases/download/a/b',
      'https://github.com.example.org/x',
      'https://github.com/login',
      'https://user@github.com/x/y/releases/download/a/b',
      'https://github.com:8443/x/y/releases/download/a/b',
      'https://localhost/asset',
    ]) {
      final uri = Uri.parse(value);
      expect(DownloadMirrorRouter.buildCandidateUris(uri, prefs), [uri]);
    }
  });
  test('rejects unsafe mirror settings and restores safe defaults', () {
    for (final prefix in [
      'http://example.org',
      'https://',
      'https://bad host',
      'https://user@example.org',
      'https://example.org?q=x',
      'https://example.org/#x',
      'https://127.0.0.1',
      'https://localhost',
      'https://example.org/../foo',
      'https://example.org:0',
      'https://example.org/%2e%2e/',
    ]) {
      expect(
        () => DownloadSourcePreferences(customMirrorPrefix: prefix),
        throwsFormatException,
        reason: prefix,
      );
      expect(
        DownloadSourcePreferences.fromJson({'customMirrorPrefix': prefix})
            .customMirrorPrefix,
        isNull,
      );
    }
  });
  test('legacy settings, portable profile and runtime copy', () {
    expect(
      AppRuntimePreferences.fromJson({}).downloadSource.mode,
      DownloadSourceMode.autoMirror,
    );
    final runtime = AppRuntimePreferences.defaults
        .copyWith(downloadSource: prefs)
        .withLowMemoryMode(true);
    expect(AppRuntimePreferences.fromJson(runtime.toJson()), runtime);
    final profile = VelaProfileBackup.sanitized(
      exportedAtUtcIso: '2026-01-01T00:00:00.000Z',
      appVersion: '0.10.7',
      runtime: runtime,
    );
    expect(
      VelaProfileBackup.decodeAndValidate(profile.encodePrettyJson())
          .profile!
          .runtime!
          .downloadSource,
      prefs,
    );
  });
  test('peak boundaries, unknown output and bad overrides', () {
    for (final value in [100, 250, 1000]) {
      expect(
        PlayerBackendConfig.windowsPlanB(mpvTargetPeak: value)
            .resolveTargetPeak(null),
        '$value',
      );
    }
    for (final value in [null, -1, 0, 99, 1001]) {
      final config = PlayerBackendConfig.windowsPlanB(mpvTargetPeak: value);
      expect(config.resolveTargetPeak(false), 'auto');
      expect(config.resolveTargetPeak(true), 'auto');
      expect(config.resolveTargetPeak(null), 'auto');
    }
  });
}
