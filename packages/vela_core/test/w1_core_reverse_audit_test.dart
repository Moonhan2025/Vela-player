import 'dart:convert';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  group('W1 reverse audit', () {
    for (final (label, value) in [
      ('Unicode line separator', 'value\u2028extra=value'),
      ('NUL', 'value\u0000suffix'),
      ('Unicode paragraph separator', 'value\u2029extra=value'),
      ('bidi control', 'value\u202esuffix'),
      ('inline comment', 'value ; ignored'),
    ]) {
      test('rejects Raw INI $label', () {
        expect(validateCustomSlotRawIni({'option': value}).isValid, isFalse);
      });
    }

    test('rejects a bare CR hiding a section inside an apparent comment', () {
      expect(
        parseAndValidateCustomSlotRawIni('; harmless\r[global]\rbackend=x').isValid,
        isFalse,
      );
    });

    test('Raw INI cannot enable a structured chain behind its risk flags', () {
      const slot = CustomEnhancementSlot(
        id: 'pure',
        name: 'Pure',
        extraRawKeys: {'chain_3_rife': 'yes'},
      );
      expect(slot.isPurePostProcess, isTrue);
      expect(slot.toSlotIniLines(), isNot(contains('chain_3_rife=yes')));
      expect(validateCustomSlotRawIni(slot.extraRawKeys).isValid, isFalse);
    });

    test('structured slot text cannot create a new INI key or section', () {
      const slot = CustomEnhancementSlot(
        id: 'id\n[global]',
        name: 'Name\r\nbackend=other',
        chains: [
          CustomEnhancementChain(
            upscale: true,
            modelNames: ['model\n[slot_99]'],
            rife: true,
            rifeModel: '426\rbackend=other',
          ),
        ],
      );
      for (final line in slot.toSlotIniLines()) {
        expect(line, isNot(contains(RegExp(r'[\r\n]'))), reason: line);
      }
      expect(slot.toSlotIniLines().join('\n'), isNot(contains('backend=other')));
      expect(CustomEnhancementSlot.fromJson(slot.toJson()), isNull);
    });

    for (final (label, path) in [
      ('drive', '${String.fromCharCode(88)}:/Users/private_user/filter.glsl'),
      ('UNC', r'\\server\private_user\filter.glsl'),
      ('POSIX', '/home/private_user/filter.glsl'),
    ]) {
      test('portable slot export strips $label paths outside the shader list', () {
        final slot = CustomEnhancementSlot(
          id: 'slot-a',
          name: 'Local setup',
          note: 'Shader stored at $path',
          chains: [
            CustomEnhancementChain(
              upscale: true,
              modelNames: ['portable-model', path],
              rifeModel: path,
            ),
          ],
          postProcess: MpvPostProcessConfig(glslShaderPaths: [path]),
          extraRawKeys: {'hint': path, 'buffer_limit': '3'},
        );
        final exported = slot.toSanitizedExportJson();
        expect(jsonEncode(exported), isNot(contains('private_user')));

        final imported = CustomEnhancementSlot.fromImportJson(slot.toJson())!;
        expect(jsonEncode(imported.toJson()), isNot(contains('private_user')));
        expect(imported.chains.single.modelNames, ['portable-model']);
        expect(imported.postProcess.glslShaderPaths, isEmpty);
      });
    }

    test('portable export removes a path in the slot ID and name', () {
      const slot = CustomEnhancementSlot(
        id: r'\\server\private_user\id',
        name: '/home/private_user/profile',
      );
      final exported = slot.toSanitizedExportJson();
      expect(jsonEncode(exported), isNot(contains('private_user')));
      expect(CustomEnhancementSlot.fromImportJson(exported, overrideId: 'new')?.id,
          'new');
    });

    test('portable export also strips paths used as Raw INI keys', () {
      const slot = CustomEnhancementSlot(
        id: 'safe',
        name: 'Safe',
        extraRawKeys: {
          r'\\server\private_user\shader': 'on',
          'buffer_limit': '3',
        },
      );
      final exported = slot.toSanitizedExportJson();
      expect(jsonEncode(exported), isNot(contains('private_user')));
      expect(exported['extraRawKeys'], {'buffer_limit': '3'});
    });

    test('NaN never escapes a const subtitle presentation into JSON', () {
      const presentation = SubtitlePresentationConfig(scale: double.nan);
      expect(presentation.scale, SubtitlePresentationConfig.defaults.scale);
      expect(jsonEncode(presentation.toJson()), contains('"scale":1.0'));
      expect(MpvPostProcessConfig.fromJson({
        'sharpen': double.infinity,
        'debandThreshold': double.nan,
      }).isIdentity, isTrue);
    });

    test('zero or negative RIFE denominators stay safe in math and INI', () {
      for (final invalidDenominator in [0, -2]) {
        final chain = CustomEnhancementChain.fromJson({
          'rife': true,
          'minFps': double.nan,
          'maxFps': double.infinity,
          'rifeFactorDenominator': invalidDenominator,
        });
        expect(chain.effectiveRifeFactor, 2.0);
        expect(chain.toIniEntries(1)['chain_1_rife_factor_denominator'], '1');
        expect(chain.toIniEntries(1)['chain_1_max_fps'], '31.0');
        expect(chain.toIniEntries(1)['chain_1_min_fps'], '0.0');
      }
    });

    test('constructor canonicalizes duplicate and whitespace-only IDs before quota', () {
      const prefs = EnhancementPreferences(
        enabled: true,
        preset: EnhancementPreset.s2AjiBalanced,
        byorRoot: '',
        activeCustomSlotId: ' a ',
        customSlots: [
          CustomEnhancementSlot(id: '', name: 'Bad'),
          CustomEnhancementSlot(id: '  ', name: 'Also bad'),
          CustomEnhancementSlot(id: ' a ', name: 'First'),
          CustomEnhancementSlot(id: 'a', name: 'Duplicate'),
          CustomEnhancementSlot(id: 'b', name: 'B'),
          CustomEnhancementSlot(id: 'c', name: 'C'),
          CustomEnhancementSlot(id: 'd', name: 'D'),
          CustomEnhancementSlot(id: 'e', name: 'E'),
          CustomEnhancementSlot(id: 'f', name: 'Overflow'),
        ],
      );
      expect(prefs.customSlots.map((slot) => slot.id), ['a', 'b', 'c', 'd', 'e']);
      expect(prefs.activeCustomSlot?.name, 'First');
      expect(prefs.copyWith(activeCustomSlotId: 'f').activeCustomSlotId, isNull);
      expect(prefs.withoutCustomSlot(' a ').preset, EnhancementPreset.s0Passthrough);
      expect(prefs.withoutCustomSlot('a').activeCustomSlotId, isNull);
    });

    test('a corrupt slot leaves siblings intact and clears its saved selection', () {
      final prefs = EnhancementPreferences.fromJson({
        'schemaVersion': 3,
        'activeCustomSlotId': 'bad\nid',
        'customSlots': [
          {'id': 'a', 'name': 'Retained'},
          {'id': 'bad\nid', 'name': 'Broken'},
          {'id': 'a', 'name': 'Duplicate'},
          123,
          {'id': 'b', 'name': 'Also retained'},
        ],
      })!;
      expect(prefs.customSlots.map((slot) => slot.id), ['a', 'b']);
      expect(prefs.activeCustomSlotId, isNull);
    });

    test('slot limits never cut a Unicode supplementary character in half', () {
      final value = '${'x' * (CustomEnhancementSlot.maxNameLength - 1)}🙂suffix';
      final slot = CustomEnhancementSlot.fromJson({'id': 'safe', 'name': value})!;
      expect(slot.name, '${'x' * (CustomEnhancementSlot.maxNameLength - 1)}🙂');
      expect(jsonDecode(jsonEncode(slot.toJson()))['name'], slot.name);
    });
  });
}
