import 'dart:convert';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  group('DanmakuTextConverter', () {
    const simplify = DanmakuScriptMode.toSimplified;
    const traditionalize = DanmakuScriptMode.toTraditional;

    test('handles everyday character mappings and preserves non-Chinese text', () {
      const simple = '弹幕动画、这集画质绝了！ 𰻝👩‍🚀 123 カナ ABC';
      const traditional = '彈幕動畫、這集畫質絕了！ 𰻞👩‍🚀 123 カナ ABC';
      expect(DanmakuTextConverter.convert(traditional, simplify), simple);
      expect(DanmakuTextConverter.convert(simple, traditionalize), traditional);
      expect(DanmakuTextConverter.convert('', traditionalize), isEmpty);
      final original = String.fromCharCodes([0x7e41, 0xd800, 0x61]);
      expect(identical(DanmakuTextConverter.convert(
        original, DanmakuScriptMode.original,
      ), original), isTrue);
      expect(DanmakuTextConverter.convert(original, simplify).codeUnits,
          [0x7e41, 0xd800, 0x61]);
    });

    test('prioritizes context in both directions and is stable on repeated use', () {
      const simple = '皇后 以后 头发 发送 干杯 干燥 面条 里面 台北 台湾 '
          '复仇 回复 重复 松软 云彩 钟表 钟爱 余额 纪念 联系 覆盖 干扰 公里 乾坤';
      const traditional = '皇后 以後 頭髮 發送 乾杯 乾燥 麵條 裡面 臺北 台灣 '
          '復仇 回覆 重複 鬆軟 雲彩 鐘錶 鍾愛 餘額 紀念 聯繫 覆蓋 干擾 公里 乾坤';
      expect(DanmakuTextConverter.convert(simple, traditionalize), traditional);
      expect(DanmakuTextConverter.convert(traditional, simplify), simple);
      expect(DanmakuTextConverter.convert(traditional, traditionalize), traditional);
      expect(DanmakuTextConverter.convert(simple, simplify), simple);
      expect(DanmakuTextConverter.convert('臺灣裏面看動畫', simplify), '台湾里面看动画');
      expect(DanmakuTextConverter.convert('牛肉面条和方便面', traditionalize),
          '牛肉麵條和方便麵');
    });

    test('ships more than 2,000 effective BMP mappings in each direction', () {
      var counters = (simplified: 0, traditional: 0);
      for (var rune = 0x4e00; rune <= 0x9fff; rune++) {
        final character = String.fromCharCode(rune);
        counters = (
          simplified: counters.simplified +
              (DanmakuTextConverter.convert(character, simplify) == character ? 0 : 1),
          traditional: counters.traditional +
              (DanmakuTextConverter.convert(character, traditionalize) == character ? 0 : 1),
        );
      }
      expect(counters.simplified, greaterThan(2000));
      expect(counters.traditional, greaterThan(2000));
    });
  });

  group('DanmakuFilterConfig', () {
    test('preserves legacy defaults and restores settings with defaults', () {
      const defaults = DanmakuFilterConfig.defaults;
      expect(DanmakuFilterConfig.fromJson({}).toJson(), defaults.toJson());
      expect(defaults.displayArea, 0.55);
      expect(defaults.fontScale, 1.0);
      expect(defaults.fontWeightIndex, 2);
      expect(defaults.opacity, 0.38);
      expect(defaults.scriptMode, DanmakuScriptMode.toSimplified);
      expect(defaults.durationSeconds, 12.0);
      expect(defaults.lineHeightScale, 1.35);
      expect(defaults.followPlaybackSpeed, isTrue);
      expect(defaults.strokeEnabled, isTrue);
      expect(defaults.strokeWidth, 2.0);
      expect(defaults.monochromeWhite, isFalse);
      expect(defaults.burstClusterEnabled, isTrue);
      expect(defaults.autoAlignEnabled, isTrue);
    });

    test('migrates old scrolling, size, and bold preferences', () {
      final legacy = DanmakuFilterConfig.fromJson({
        'showScrolling': false,
        'fontScale': 1.45,
        'bold': false,
        'deduplicate': false,
        'showTop': false,
        'blockedKeywords': ['test', 3, false],
      });
      expect(legacy.showScroll, isFalse);
      expect(legacy.showTop, isFalse);
      expect(legacy.showBottom, isTrue);
      expect(legacy.fontScale, 1.45);
      expect(legacy.fontWeightIndex, 0);
      expect(legacy.blockedKeywords, ['test']);
      expect(legacy.effectiveDedupStrength, DanmakuDedupStrength.off);
      expect(legacy.durationSeconds, 12.0);
      expect(
        DanmakuFilterConfig.fromJson({'durationSeconds': 8.0}).durationSeconds,
        8.0,
      );
      expect(DanmakuFilterConfig.fromJson({'bold': true}).fontWeightIndex, 2);
      expect(DanmakuFilterConfig.fromJson({'showScroll': 'bad', 'showScrolling': false})
          .showScroll, isFalse);
    });

    test('uses modern keys first and round-trips JSON without losing styles', () {
      final settings = DanmakuFilterConfig.fromJson({
        'showScroll': true,
        'showScrolling': false,
        'fontWeightIndex': 1,
        'bold': true,
        'scriptMode': 'toTraditional',
        'dedupStrength': 'aggressive',
      }).copyWith(
        displayArea: 0.75,
        durationSeconds: 14,
        lineHeightScale: 1.75,
        followPlaybackSpeed: false,
        strokeEnabled: false,
        strokeWidth: 3,
        monochromeWhite: true,
        opacity: 0.75,
        fontScale: 0.75,
        burstClusterEnabled: false,
        autoAlignEnabled: false,
      );
      final serialized = jsonDecode(jsonEncode(settings)) as Map<String, Object?>;
      expect(DanmakuFilterConfig.fromJson(serialized).toJson(), settings.toJson());
      expect(settings.showScroll, isTrue);
      expect(settings.fontWeightIndex, 1);
      expect(settings.scriptMode, DanmakuScriptMode.toTraditional);
      expect(settings.copyWith(deduplicate: false).effectiveDedupStrength,
          DanmakuDedupStrength.off);
      expect(settings.copyWith().toJson(), settings.toJson());
    });

    test('clamps ranges and falls back safely for malformed field types', () {
      final bounded = DanmakuFilterConfig.fromJson({
        'scriptMode': [],
        'displayArea': -3,
        'durationSeconds': 100,
        'lineHeightScale': 0.5,
        'followPlaybackSpeed': 'false',
        'strokeEnabled': 1,
        'strokeWidth': double.nan,
        'monochromeWhite': {'enabled': true},
        'fontWeightIndex': 100,
        'fontScale': 3.0,
        'opacity': 0,
        'burstClusterEnabled': 'false',
        'autoAlignEnabled': null,
      });
      expect(bounded.scriptMode, DanmakuScriptMode.toSimplified);
      expect(bounded.displayArea, 0.15);
      expect(bounded.durationSeconds, 20);
      expect(bounded.lineHeightScale, 1);
      expect(bounded.followPlaybackSpeed, isTrue);
      expect(bounded.strokeEnabled, isTrue);
      expect(bounded.strokeWidth, 2);
      expect(bounded.monochromeWhite, isFalse);
      expect(bounded.fontWeightIndex, 2);
      expect(bounded.fontScale, 2);
      expect(bounded.opacity, 0.1);
      expect(bounded.burstClusterEnabled, isTrue);
      expect(bounded.autoAlignEnabled, isTrue);
    });
  });
}
