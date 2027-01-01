import 'dart:convert';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  test('sleep timer actions expose the frozen storage keys and labels', () {
    expect(
      SleepTimerAction.values.map((action) => (action.storageKey, action.displayLabel)),
      [('off', '关闭'), ('quit_app', '播完本集退出应用'), ('system_sleep', '播完本集系统休眠')],
    );
  });

  group('Plan B hardware decoding', () {
    test('exposes only the six safe storage values', () {
      expect(PlanBHwdecMode.values.map((mode) => mode.mpvValue), <String>[
        'auto',
        'nvdec',
        'nvdec-copy',
        'd3d11va',
        'd3d11va-copy',
        'vulkan',
      ]);
      expect(PlanBHwdecMode.auto.displayLabel, '自动推荐');
      for (final mode in PlanBHwdecMode.values) {
        expect(PlanBHwdecMode.fromStorage(mode.mpvValue), mode);
      }
      for (final invalid in <Object?>['auto-safe', 'dxva2', 'no', 1, null]) {
        expect(PlanBHwdecMode.fromStorage(invalid), PlanBHwdecMode.auto);
      }
    });

    for (final mode in PlanBHwdecMode.values) {
      test('${mode.mpvValue}: forces nvdec only during enhancement', () {
        for (final enabled in <bool>[false, true]) {
          final enhanced = resolvePlanBHwdecPolicy(
            hwdecEnabled: enabled,
            preferredMode: mode,
            enhancementActive: true,
          );
          expect(enhanced.effectiveMpvHwdec, 'nvdec');
          expect(enhanced.forcedByEnhancement, isTrue);

          final bypassed = resolvePlanBHwdecPolicy(
            hwdecEnabled: enabled,
            preferredMode: mode,
            enhancementActive: false,
          );
          final preferred = mode == PlanBHwdecMode.auto
              ? 'auto-safe'
              : mode.mpvValue;
          expect(bypassed.effectiveMpvHwdec, enabled ? preferred : 'no');
          expect(bypassed.forcedByEnhancement, isFalse);
        }
      });
    }

    test('auto uses nvdec only when hardware decoding is enabled and preferred', () {
      for (final (enabled, preferNvdec, expected) in [
        (true, true, 'nvdec'),
        (true, false, 'auto-safe'),
        (false, true, 'no'),
      ]) {
        final policy = resolvePlanBHwdecPolicy(
          hwdecEnabled: enabled,
          preferredMode: PlanBHwdecMode.auto,
          enhancementActive: false,
          preferNvdecForAuto: preferNvdec,
        );
        expect(policy.effectiveMpvHwdec, expected);
        expect(policy.forcedByEnhancement, isFalse);
      }
    });
  });

  test('aspect presets set and reset the complete mpv property tuple', () {
    const cases = <VideoAspectPreset, (String, String, String, double, bool)>{
      VideoAspectPreset.original: ('original', '原始比例', 'no', 0.0, true),
      VideoAspectPreset.ratio16x9: ('16:9', '16:9', '16:9', 0.0, true),
      VideoAspectPreset.ratio4x3: ('4:3', '4:3', '4:3', 0.0, true),
      VideoAspectPreset.ratio21x9: ('21:9', '21:9', '21:9', 0.0, true),
      VideoAspectPreset.fillCrop: ('fill_crop', '铺满裁剪', 'no', 1.0, true),
      VideoAspectPreset.stretchFill: (
        'stretch_fill',
        '拉伸铺满',
        'no',
        0.0,
        false,
      ),
    };
    for (final preset in VideoAspectPreset.values) {
      expect(
        (
          preset.storageKey,
          preset.displayLabel,
          preset.mpvAspectOverride,
          preset.mpvPanscan,
          preset.mpvKeepAspect,
        ),
        cases[preset],
      );
      expect(VideoAspectPreset.fromStorage(preset.storageKey), preset);
    }
    expect(VideoAspectPreset.fromStorage(16 / 9), VideoAspectPreset.original);
  });

  group('AppFontConfig', () {
    const safeFallbacks = <String>[
      'Microsoft YaHei UI',
      'Microsoft YaHei',
      'Noto Sans CJK SC',
      'PingFang SC',
      'sans-serif',
    ];

    test('font presets round-trip by storage key', () {
      for (final preset in AppFontPreset.values) {
        final config = AppFontConfig(preset: preset, customFamilyName: 'Inter');
        final roundTrip = AppFontConfig.fromJson(config.toJson());
        expect(roundTrip.preset, preset);
        expect(roundTrip.customFamilyName, 'Inter');
        expect(
          roundTrip.effectivePrimaryFamily,
          preset == AppFontPreset.custom ? 'Inter' : preset.primaryFamily,
        );
      }
    });

    test('uses the chosen family with the fixed fallback suffix', () {
      const config = AppFontConfig(
        preset: AppFontPreset.custom,
        customFamilyName: '  Inter  ',
      );
      expect(config.effectivePrimaryFamily, 'Inter');
      expect(config.fallbackChain, <String>['Inter', ...safeFallbacks]);
      expect(AppFontConfig.defaults.fallbackChain, safeFallbacks);

      const duplicate = AppFontConfig(
        preset: AppFontPreset.custom,
        customFamilyName: 'microsoft yahei',
      );
      expect(duplicate.fallbackChain, safeFallbacks);
    });

    test('falls back to YaHei UI for blank or malformed values', () {
      const blank = AppFontConfig(
        preset: AppFontPreset.custom,
        customFamilyName: '  ',
      );
      expect(blank.effectivePrimaryFamily, 'Microsoft YaHei UI');
      expect(blank.fallbackChain, safeFallbacks);
      expect(AppFontConfig.fromJson(42), same(AppFontConfig.defaults));
      expect(
        AppFontConfig.fromJson(<String, Object?>{
          'preset': 'unknown',
          'customFamilyName': false,
        }).toJson(),
        AppFontConfig.defaults.toJson(),
      );
    });
  });

  group('SeriesTrackMemoryEntry', () {
    test('round-trips and copies manual choices independently', () {
      const entry = SeriesTrackMemoryEntry(
        seriesKey: 'bgm:42',
        audioTrackHint: 'jpn|Japanese|aac',
        subtitleTrackHint: 'zh-Hans|Simplified Chinese|ass',
        updatedAtEpochMs: 1234,
      );
      final restored = SeriesTrackMemoryEntry.fromJson(
        jsonDecode(jsonEncode(entry.toJson())),
      );
      expect(restored.toJson(), entry.toJson());
      expect(
        restored.copyWith(audioTrackHint: '', updatedAtEpochMs: 5678).toJson(),
        <String, Object?>{
          'seriesKey': 'bgm:42',
          'audioTrackHint': null,
          'subtitleTrackHint': 'zh-Hans|Simplified Chinese|ass',
          'updatedAtEpochMs': 5678,
        },
      );
    });

    test('reads malformed entries without throwing', () {
      for (final raw in <Object?>[
        null,
        <String, Object?>{
          'seriesKey': 42,
          'audioTrackHint': false,
          'subtitleTrackHint': ' ',
          'updatedAtEpochMs': -1,
        },
      ]) {
        final entry = SeriesTrackMemoryEntry.fromJson(raw);
        expect(entry.seriesKey, isEmpty);
        expect(entry.audioTrackHint, isNull);
        expect(entry.subtitleTrackHint, isNull);
        expect(entry.updatedAtEpochMs, 0);
      }
    });
  });

  group('PlaybackPreferences', () {
    const defaults = PlaybackPreferences.defaults;

    test('defaults include enabled thumbnail preview and language priority', () {
      expect(defaults.toJson(), <String, Object?>{
        'hwdecEnabled': true,
        'hwdecMode': 'auto',
        'defaultAspectPreset': 'original',
        'fontConfig': <String, Object?>{
          'preset': 'ms_yahei_ui',
          'customFamilyName': '',
        },
        'seekThumbnailPreviewEnabled': true,
        'preferredAudioLanguages': <String>['jpn', 'ja', 'zho', 'zh'],
        'preferredSubtitleLanguages': <String>['chs', 'zh-Hans', 'sc', 'zho', 'zh'],
        'autoResumeLastPosition': true,
        'resumeRewindSeconds': 5,
        'preferQualitySource': false,
        'autoPlayNextEpisode': true,
        'pauseOnMinimize': false,
        'holdBoostRate': 2.0,
        'autoSkipOpEd': false,
        'screenshotIncludeSubtitles': true,
        'subtitlePresentation': <String, Object?>{
          'scale': 1.0,
          'verticalPos': 100,
          'autoLoadSiblingFonts': true,
        },
        'skipNonMainFeatureOnAutoNext': true,
        'pauseOnAudioDeviceDisconnect': true,
        'pauseOnSystemLock': true,
        'screenshotCopyToClipboard': false,
      });
      expect(PlaybackPreferences.fromJson(null), same(defaults));
      expect(
        PlaybackPreferences.fromJson(<String, Object?>{}).toJson(),
        defaults.toJson(),
      );
    });

    test('round-trips every override including empty language lists', () {
      final audioLanguages = <String>['en', 'jpn'];
      final preferences = defaults.copyWith(
        hwdecEnabled: false,
        hwdecMode: PlanBHwdecMode.d3d11vaCopy,
        defaultAspectPreset: VideoAspectPreset.fillCrop,
        fontConfig: const AppFontConfig(preset: AppFontPreset.harmonyOsSans),
        seekThumbnailPreviewEnabled: false,
        preferredAudioLanguages: audioLanguages,
        preferredSubtitleLanguages: const <String>[],
        autoResumeLastPosition: false,
        autoPlayNextEpisode: false,
        pauseOnMinimize: true,
      );
      audioLanguages.clear();
      final restored = PlaybackPreferences.fromJson(
        jsonDecode(jsonEncode(preferences.toJson())),
      );
      expect(restored.toJson(), preferences.toJson());
      expect(restored.preferredAudioLanguages, <String>['en', 'jpn']);
      expect(restored.preferredSubtitleLanguages, isEmpty);
      expect(restored.copyWith().toJson(), preferences.toJson());
    });

    test('defaults invalid fields independently and reads legacy auto-next', () {
      final restored = PlaybackPreferences.fromJson(<Object?, Object?>{
        'hwdecEnabled': 'yes',
        'hwdecMode': 'dxva2',
        'defaultAspectPreset': 'unknown',
        'fontConfig': true,
        'seekThumbnailPreviewEnabled': 0,
        'preferredAudioLanguages': <Object?>[42, ' ja ', '', 'zh'],
        'preferredSubtitleLanguages': <Object?>[null, false, ' '],
        'autoResumeLastPosition': 'no',
        'autoNextEpisode': false,
        'pauseOnMinimize': true,
      });
      expect(
        restored.toJson(),
        defaults.copyWith(
          preferredAudioLanguages: const <String>['ja', 'zh'],
          autoPlayNextEpisode: false,
          pauseOnMinimize: true,
        ).toJson(),
      );
      expect(
        PlaybackPreferences.fromJson(<String, Object?>{
          'autoPlayNextEpisode': true,
          'autoNextEpisode': false,
        }).autoPlayNextEpisode,
        isTrue,
      );
    });
  });

  group('resolveActiveAudioTrackId', () {
    const tracks = <TrackInfo>[
      TrackInfo(id: '3', type: TrackType.subtitle, isSelected: true),
      TrackInfo(id: 'auto', type: TrackType.audio, isSelected: true),
      TrackInfo(
        id: '1',
        type: TrackType.audio,
        isDefault: true,
        isSelected: true,
      ),
      TrackInfo(id: '2', type: TrackType.audio),
    ];

    test('matches actual numeric aid before any selected flag', () {
      expect(resolveActiveAudioTrackId(aid: 2, tracks: tracks), '2');
      expect(resolveActiveAudioTrackId(aid: ' 2 ', tracks: tracks), '2');
      expect(resolveActiveAudioTrackId(aid: 'auto', tracks: tracks), '1');
      expect(resolveActiveAudioTrackId(aid: null, tracks: tracks), '1');
    });

    test('clears selection for disabled or unmatched IDs', () {
      for (final aid in <Object>['no', -2, '3', 4]) {
        expect(resolveActiveAudioTrackId(aid: aid, tracks: tracks), isNull);
      }
    });

    test('does not guess a default track while aid is unresolved', () {
      expect(
        resolveActiveAudioTrackId(
          aid: 'auto',
          tracks: const <TrackInfo>[
            TrackInfo(id: '1', type: TrackType.audio, isDefault: true),
          ],
        ),
        isNull,
      );
    });
  });
}
