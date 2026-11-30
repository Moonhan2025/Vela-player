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

    test('converges unknown slots to passthrough S0', () {
      expect(resolveResumeSlot(9, <QualitySlotSpec>[_slot(1)]), 0);
    });

    test('converges unknown slots to 0 even with an empty profile', () {
      expect(resolveResumeSlot(3, const <QualitySlotSpec>[]), 0);
    });

    test('converges negative or stale high slot indexes to 0', () {
      final slots = <QualitySlotSpec>[_slot(0), _slot(1), _slot(2)];
      expect(resolveResumeSlot(-1, slots), 0);
      expect(resolveResumeSlot(1002, slots), 0);
    });

    test('experimental interception wins over unknown-slot convergence', () {
      // Slot 9 exists but is experimental: must stay null (keep current),
      // never be rewritten to 0 by the unknown-slot rule.
      final slots = <QualitySlotSpec>[_slot(9, experimental: true)];
      expect(resolveResumeSlot(9, slots), isNull);
    });

    test('known non-experimental slot 0 resumes as 0', () {
      expect(resolveResumeSlot(0, <QualitySlotSpec>[_slot(0)]), 0);
    });

    test('isExperimental defaults to false', () {
      expect(_slot(1).isExperimental, isFalse);
    });
  });
}