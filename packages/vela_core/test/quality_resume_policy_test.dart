import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

QualitySlotSpec _slot(int index, {bool experimental = false}) {
  return QualitySlotSpec(
    slotIndex: index,
    name: 'slot $index',
    tier: QualityTier.upscaleOnly,
    backend: QualityBackendKind.tensorRt,
    usesUpscale: true,
    isExperimental: experimental,
  );
}

void main() {
  group('resolveResumeSlot', () {
    test('keeps normal and passthrough slots', () {
      final slots = <QualitySlotSpec>[_slot(0), _slot(1)];
      expect(resolveResumeSlot(0, slots), 0);
      expect(resolveResumeSlot(1, slots), 1);
    });

    test('drops experimental slots', () {
      final slots = <QualitySlotSpec>[_slot(2, experimental: true)];
      expect(resolveResumeSlot(2, slots), isNull);
    });

    test('keeps unknown slots so the engine falls back as before', () {
      expect(resolveResumeSlot(9, <QualitySlotSpec>[_slot(1)]), 9);
    });

    test('isExperimental defaults to false', () {
      expect(_slot(1).isExperimental, isFalse);
    });
  });
}