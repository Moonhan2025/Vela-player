import 'dart:convert';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

const _timestamp = '2026-01-01T00:00:00.000Z';
const _drivePath = r'Z:\Fixture\asset.mkv';
const _identityHash = 'aabbccddeeff00112233445566778899';
const _publicEndpoint = 'https://danmaku.example.org/api/v2';

Map<String, Object?> _envelope([Map<String, Object?> fields = const {}]) => {
  'format': VelaProfileBackup.formatMagic,
  'schemaVersion': 1,
  'exportedAtUtcIso': _timestamp,
  'appVersion': '0.10.2',
  ...fields,
};

VelaProfileValidationResult _decode(Map<String, Object?> fields) =>
    VelaProfileBackup.decodeAndValidate(jsonEncode(_envelope(fields)));

void main() {
  for (final version in [1, 2]) {
    test('v$version validates scoped binding clocks and preserves legacy rows', () {
      final legacy = DanmakuSeriesBinding(
        seriesKey: 'Orbit', bangumiId: 42, bangumiTitle: 'Orbit',
        serverUrl: _publicEndpoint, serverLabel: 'Public',
        updatedAt: DateTime.parse(_timestamp),
      ).toJson();
      final scoped = {
        ...legacy, 'seasonNumber': 2, 'partNumber': 1, 'startEpisode': 13,
        'numberingMode': 'absolute', 'episodeOffset': -12, 'labelOffset': 12,
        'mappingEvidence': 'manual', 'isManual': true,
        'storageKey': 'orbit::season=2::part=1',
      };
      VelaProfileValidationResult decode(Map<String, Object?> row) => _decode({
        'schemaVersion': version, 'danmakuSeriesBindings': [legacy, row],
      });
      final decoded = decode(scoped);
      expect(decoded.isValid, isTrue, reason: decoded.errorMessage);
      expect(decoded.profile!.danmakuSeriesBindings, [legacy, scoped]);
      expect(decode({...legacy, 'seriesKey': scoped['storageKey']}).isValid, isFalse);
      for (final invalid in [
        {'seasonNumber': -1}, {'seasonNumber': '2'}, {'partNumber': 0},
        {'startEpisode': 0}, {'episodeOffset': 1.5}, {'labelOffset': '12'},
        {'episodeOffset': 0x80000000}, {'labelOffset': -0x80000001},
        {'numberingMode': 'other'}, {'mappingEvidence': 'unknown'},
        {'storageKey': 'orbit'}, {'unrecognized': 1},
      ]) {
        expect(decode({...scoped, ...invalid}).isValid, isFalse, reason: '$invalid');
      }
    });
  }

  test('portable profile round-trips all configured sections', () {
    final profile = VelaProfileBackup.sanitized(
      exportedAtUtcIso: _timestamp,
      appVersion: '0.10.2',
      shortcuts: ShortcutConfig.defaults,
      appearance: const AppearancePreferences(homeAmbientTintEnabled: false),
      playback: const PlaybackPreferences(
        autoPlayNextEpisode: false,
        screenshotCopyToClipboard: true,
      ),
      runtime: const AppRuntimePreferences(lowMemoryMode: true),
      allowSpeedWithEnhancement: false,
      customEnhancementSlots: [
        CustomEnhancementSlot(
          id: 'demo',
          name: 'Demo',
          chains: [
            CustomEnhancementChain.purePostProcess.copyWith(
              modelNames: ['DemoModel'],
              preUpscaleResizeHeight: 540,
            ),
          ],
        ),
      ],
      enhancementEnabled: true,
      enhancementPreset: 'balanced',
      audio: const AudioPreferences(deviceDelaysSeconds: {'auto': 0.2}),
      danmakuPreferences: {
        ...DanmakuFilterConfig.defaults.toJson(),
        'fontFamily': 'Test Sans',
        'blockedKeywords': ['test'],
      },
      danmakuBlockRules: const DanmakuBlockListConfig(
        rules: [DanmakuBlockRule(id: 'rule', pattern: r'\btest\b', isRegex: true)],
      ),
      danmakuBindings: [
        DanmakuEpisodeBinding(
          mediaCanonicalId: 'bgm:42',
          episodeKey: 'md5:$_identityHash',
          episodeId: 103,
          label: 'Episode 3',
          serverUrl: _publicEndpoint,
          serverLabel: 'Public',
          updatedAt: DateTime.parse(_timestamp),
        ).toJson(),
      ],
      danmakuSeriesBindings: [
        DanmakuSeriesBinding(
          seriesKey: 'bgm:42',
          bangumiId: 42,
          bangumiTitle: 'Show',
          serverUrl: _publicEndpoint,
          serverLabel: 'Public',
          updatedAt: DateTime.parse(_timestamp),
        ).toJson(),
      ],
      recentWatch: const [{
        'partialHash16Mb': _identityHash,
        'seriesKey': 'bgm:42',
        'episodeNumber': 3,
        'lastPositionMs': 2000,
        'durationMs': 3000,
      }],
    );
    final encoded = profile.encodePrettyJson();
    expect(encoded, contains('\n  "format"'));
    expect(VelaProfileBackup.scanForbiddenSecretsOrPaths(encoded), isEmpty);
    final result = VelaProfileBackup.decodeAndValidate(encoded);
    expect(result.isValid, isTrue, reason: result.errorMessage);
    expect(result.profile!.toJson(), profile.toJson());
  });

  test('both export entry points remove local configuration and identities', () {
    const audio = AudioPreferences(
      deviceName: 'wasapi/{00000000-0000-4000-8000-000000000001}',
      deviceDelaysSeconds: {'auto': 0.2, 'wasapi/fixture': 0.1, 'other': 0.3},
      spdifEnabled: true,
    );
    const slots = [
      CustomEnhancementSlot(
        id: 'slot',
        name: 'Portable',
        note: _drivePath,
        chains: [CustomEnhancementChain(modelNames: ['Model', _drivePath])],
        postProcess: MpvPostProcessConfig(glslShaderPaths: ['relative.glsl']),
        extraRawKeys: {'one': _drivePath, 'two': 'yes'},
      ),
    ];
    const episodeBindings = [
      {'episodeKey': r'shows\one.mkv', 'episodeId': 1},
      {'episodeKey': 'md5:$_identityHash', 'episodeId': 2,
        'serverUrl': 'http://127.0.0.1:8000', 'serverLabel': 'Local server'},
      {'episodeKey': 'bgm:43:3', 'episodeId': 3, 'serverUrl': _publicEndpoint},
    ];
    const seriesBindings = [
      {'seriesKey': '/media/local', 'bangumiId': 1},
      {'seriesKey': 'bgm:42', 'bangumiId': 42,
        'serverUrl': 'https://danmaku.example.org/api?token=fixture'},
    ];
    const recentWatch = [{
      'locator': _drivePath,
      'episodeKey': _drivePath,
      'md5': _identityHash,
      'seriesKey': _drivePath,
      'thumbnailKey': '/home/fixture/thumb.jpg',
      'displayTitle': 'Portable title',
      'lastPositionMs': 42,
      'lastOpenedAt': _timestamp,
    }];
    const preferences = {
      'opacity': 0.6,
      'fontFamily': _drivePath,
      'byorRoot': 'relative',
      'proxyOverride': 'direct',
      'windowBounds': {'x': 1},
      'runtimeSource': 'custom',
    };

    final profile = VelaProfileBackup.sanitized(
      exportedAtUtcIso: _timestamp,
      appVersion: '0.10.2',
      audio: audio,
      customEnhancementSlots: slots,
      danmakuBindings: episodeBindings,
      danmakuSeriesBindings: seriesBindings,
      recentWatch: recentWatch,
      danmakuPreferences: preferences,
    );
    expect(profile.audio!.deviceName, 'auto');
    expect(profile.audio!.deviceDelaysSeconds, {'auto': 0.2});
    expect(profile.audio!.spdifEnabled, isTrue);
    expect(profile.customEnhancementSlots.single.note, isEmpty);
    expect(profile.customEnhancementSlots.single.chains.single.modelNames, ['Model']);
    expect(profile.customEnhancementSlots.single.postProcess.glslShaderPaths, isEmpty);
    expect(profile.customEnhancementSlots.single.extraRawKeys, {'two': 'yes'});
    expect(profile.danmakuBindings, [
      {'episodeKey': 'md5:$_identityHash', 'episodeId': 2},
      {'episodeKey': 'bgm:43:3', 'episodeId': 3, 'serverUrl': _publicEndpoint},
    ]);
    expect(profile.danmakuSeriesBindings, [{'seriesKey': 'bgm:42', 'bangumiId': 42}]);
    expect(profile.danmakuPreferences, {'opacity': 0.6});
    expect(profile.recentWatch.single, {
      'md5': _identityHash,
      'displayTitle': 'Portable title',
      'lastPositionMs': 42,
      'lastOpenedAt': _timestamp,
    });

    const direct = VelaProfileBackup(
      exportedAtUtcIso: _timestamp,
      appVersion: '0.10.2',
      audio: audio,
      customEnhancementSlots: slots,
      danmakuBindings: episodeBindings,
      danmakuSeriesBindings: seriesBindings,
      recentWatch: recentWatch,
      danmakuPreferences: preferences,
    );
    expect(direct.toJson(), profile.toJson());
    expect(VelaProfileBackup.scanForbiddenSecretsOrPaths(direct.encodePrettyJson()),
        isEmpty);
  });

  test('frozen JSON containers keep validated profiles independent of sources', () {
    final supplied = <String, Object?>{
      'blockedKeywords': ['example'],
      'fontFamily': 'Safe Sans',
    };
    final profile = VelaProfileBackup.sanitized(
      exportedAtUtcIso: _timestamp,
      appVersion: '0.10.2',
      danmakuPreferences: supplied,
    );
    (supplied['blockedKeywords']! as List<String>).add(_drivePath);
    supplied['opacity'] = 0.1;
    expect(profile.danmakuPreferences, {
      'blockedKeywords': ['example'],
      'fontFamily': 'Safe Sans',
    });
    final keywords =
        profile.danmakuPreferences!['blockedKeywords']! as List<Object?>;
    expect(() => keywords.add(_drivePath), throwsUnsupportedError);
    expect(
      () => profile.danmakuPreferences!['unsafe'] = _drivePath,
      throwsUnsupportedError,
    );
  });

  test('rejects bad JSON, format, and missing or non-integer versions', () {
    for (final invalid in ['{', 'null', '[]', '32', '{}']) {
      expect(VelaProfileBackup.decodeAndValidate(invalid).isValid, isFalse);
    }
    for (final version in [null, 1.0, '1', 0, -1, 3, true]) {
      expect(_decode({'schemaVersion': version}).isValid, isFalse, reason: '$version');
    }
    final missing = _envelope()..remove('schemaVersion');
    expect(VelaProfileBackup.decodeAndValidate(jsonEncode(missing)).isValid, isFalse);
    expect(_decode({'format': 'VELA-profile'}).isValid, isFalse);
    expect(_decode({'appVersion': 1}).isValid, isFalse);
    expect(_decode({'exportedAtUtcIso': 'unknown'}).isValid, isFalse);
    expect(_decode(<String, Object?>{}).isValid, isTrue);
    expect(_decode({'schemaVersion': 2}).isValid, isTrue);
  });

  test('rejects structurally invalid sections before tolerant model decoders', () {
    const invalid = <Map<String, Object?>>[
      {'shortcuts': {'bindings': {'open_command_palette': {'primary': false}}}},
      {'shortcuts': {'bindings': {
        'open_command_palette': {'primary': <String, Object?>{}},
      }}},
      {'appearance': {'homeAmbientTintEnabled': 'true'}},
      {'playback': {'preferredAudioLanguages': ['jpn', 7]}},
      {'runtime': {'lowMemoryMode': 1}},
      {'allowSpeedWithEnhancement': 'false'},
      {'enhancementEnabled': 1},
      {'enhancementPreset': []},
      {'customEnhancementSlots': [false]},
      {'customEnhancementSlots': [{'id': 'foo', 'name': 'Foo', 'chains': [1]}]},
      {'customEnhancementSlots': [{'id': 'foo', 'name': 'Foo',
        'postProcess': {'glslShaderPaths': ['relative.glsl']}}]},
      {'audio': {'deviceName': 'non-portable'}},
      {'audio': {'deviceDelaysSeconds': {'speaker': 0.4}}},
      {'audio': {'eq': {'bandGainsDb': [false]}}},
      {'danmakuPreferences': []},
      {'danmakuPreferences': {'blockedKeywords': [true]}},
      {'danmakuBlockRules': {'rules': [{'id': 'rule'}]}},
      {'danmakuBindings': [42]},
      {'danmakuSeriesBindings': [{'bangumiId': '42'}]},
      {'recentWatch': [{'lastPositionMs': 'bad'}]},
      {'recentWatch': [{'thumbnailKey': 'thumbnail'}]},
    ];
    for (final sample in invalid) {
      final decoded = _decode(sample);
      expect(decoded.isValid, isFalse, reason: '$sample');
      expect(decoded.profile, isNull);
      expect(decoded.errorCode, 'invalid_structure', reason: '$sample');
    }
  });

  test('rejects local paths and secrets in nested keys, values and endpoints', () {
    const samples = [
      _drivePath,
      'Q:/Fixture/frame.png',
      r'\\fictional\share\movie',
      '//fictional/share/movie',
      '/Users/fixture/clip',
      '/home/fixture/clip',
      'http://fixture:demo@example.org/api',
      'socks5://proxy.example.org:1080',
      'https://example.org/api?access_token=demo',
      'http://localhost:9000',
      'http://10.5.1.2:9000',
      'https://172.19.1.2',
      'https://192.168.7.8',
      'http://[::1]:9000',
      'http://[fd00::1]:9000',
      'http://[::ffff:127.0.0.1]',
      '{00000000-0000-4000-8000-000000000001}',
    ];
    for (final value in samples) {
      final profile = _envelope({
        'danmakuPreferences': {
          'nested': [
            {'more': {value: true}},
          ],
        },
      });
      final encoded = jsonEncode(profile);
      final decoded = VelaProfileBackup.decodeAndValidate(encoded);
      expect(decoded.isValid, isFalse, reason: value);
      expect(decoded.errorCode, 'forbidden_content', reason: value);
      expect(VelaProfileBackup.scanForbiddenSecretsOrPaths(encoded), isNotEmpty);
      expect(VelaProfileBackup.scanForbiddenSecretsOrPaths({'value': value}),
          isNotEmpty);
    }
  });

  test('scans JSON carried as a nested string before import or export', () {
    const nested = r'{"value":"\u005a\u003a\u005cFixture\u005casset.mkv"}';
    final fields = {'danmakuPreferences': {'blockedKeywords': [nested]}};
    expect(_decode(fields).errorCode, 'forbidden_content');
    final profile = VelaProfileBackup.sanitized(
      exportedAtUtcIso: _timestamp,
      appVersion: '0.10.2',
      danmakuPreferences: {'blockedKeywords': [nested, 'safe']},
    );
    expect(profile.danmakuPreferences, {'blockedKeywords': ['safe']});
  });

  test('blocks percent-encoded paths and query token names', () {
    for (final value in [
      'Z%3A%2FFixture%2Fasset.mkv',
      'https://danmaku.example.org/?%74oken=fixture',
    ]) {
      expect(_decode({'danmakuPreferences': {'fontFamily': value}}).errorCode,
          'forbidden_content', reason: value);
    }
  });

  test('blocks abbreviated and non-decimal loopback URL hosts', () {
    for (final host in ['127.1', '0x7f.0x0.0x0.0x1', '0177.0.0.1']) {
      expect(
        _decode({'danmakuBindings': [{'serverUrl': 'http://$host/api'}]}).errorCode,
        'forbidden_content',
        reason: host,
      );
    }
  });

  test('rejects sensitive values overwritten by duplicate JSON keys', () {
    final raw = jsonEncode(_envelope()).replaceFirst(
      '"appVersion":"0.10.2"',
      '"appVersion":"Z:/Fixture/secret","appVersion":"0.10.2"',
    );
    expect(VelaProfileBackup.decodeAndValidate(raw).errorCode, 'forbidden_content');
    expect(VelaProfileBackup.scanForbiddenSecretsOrPaths(raw), isNotEmpty);
  });

  test('removes an encoded relative binding key and compound credential fields', () {
    const bindings = [{'episodeKey': 'shows%2Ffixture.mkv', 'episodeId': 1}];
    const preferences = {'opacity': 0.5, 'server_api_token': 'fixture'};
    expect(_decode({'danmakuBindings': bindings}).errorCode, 'forbidden_content');
    expect(_decode({'danmakuPreferences': preferences}).errorCode,
        'forbidden_content');
    expect(
      VelaProfileBackup.scanForbiddenSecretsOrPaths({
        'nested': {'server_api_token': 'fixture'},
      }),
      isNotEmpty,
    );

    final profile = VelaProfileBackup.sanitized(
      exportedAtUtcIso: _timestamp,
      appVersion: '0.10.2',
      danmakuBindings: bindings,
      danmakuPreferences: preferences,
    );
    expect(profile.danmakuBindings, isEmpty);
    expect(profile.danmakuPreferences, {'opacity': 0.5});
  });

  test('preserves a public server route named like a local directory', () {
    const url = 'https://danmaku.example.org/media/api';
    final result = _decode({'danmakuBindings': [{'serverUrl': url}]});
    expect(result.isValid, isTrue, reason: result.errorMessage);
    expect(result.profile!.toJson()['danmakuBindings'], [{'serverUrl': url}]);
    expect(
      _decode({'danmakuBindings': [{'serverUrl': '$url?source=/home/fixture'}]})
          .errorCode,
      'forbidden_content',
    );
  });

  test('alternatePosters false round-trips in v1/v2 while bad types and unknown keys stay rejected', () {
    for (final version in [1, 2]) {
      final profile = VelaProfileBackup.sanitized(
        schemaVersion: version,
        exportedAtUtcIso: _timestamp,
        appVersion: '1.2.1',
        runtime: const AppRuntimePreferences(alternatePosters: false),
      );
      final encoded = profile.encodePrettyJson();
      expect(VelaProfileBackup.scanForbiddenSecretsOrPaths(encoded), isEmpty);
      final decoded = VelaProfileBackup.decodeAndValidate(encoded);
      expect(decoded.isValid, isTrue, reason: decoded.errorMessage);
      expect(decoded.profile!.runtime!.alternatePosters, isFalse);

      final missing = _decode({'schemaVersion': version, 'runtime': {'lowMemoryMode': false}});
      expect(missing.isValid, isTrue, reason: missing.errorMessage);
      expect(missing.profile!.runtime!.alternatePosters, isTrue);

      for (final bad in [
        {'alternatePosters': 'false'},
        {'alternatePosters': 0},
        {'alternatePosters': 1},
        {'unknownRuntimeKey': false},
      ]) {
        final rejected = _decode({'schemaVersion': version, 'runtime': bad});
        expect(rejected.isValid, isFalse, reason: 'v$version $bad');
        expect(rejected.errorCode, 'invalid_structure', reason: 'v$version $bad');
      }
    }
  });
}
