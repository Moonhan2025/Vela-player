import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';

void main() {
  group('shouldAnnounceExperimentalResumeFallback', () {
    test('announces the skip when the active slot differs from the entry', () {
      expect(
        shouldAnnounceExperimentalResumeFallback(
          resolvedSlot: null,
          requestedSlot: 2,
          activeSlot: 0,
        ),
        isTrue,
      );
    });

    test('stays silent when the user picked that slot this session', () {
      expect(
        shouldAnnounceExperimentalResumeFallback(
          resolvedSlot: null,
          requestedSlot: 2,
          activeSlot: 2,
        ),
        isFalse,
      );
    });

    test('stays silent when the recorded slot is restorable', () {
      expect(
        shouldAnnounceExperimentalResumeFallback(
          resolvedSlot: 1,
          requestedSlot: 1,
          activeSlot: 3,
        ),
        isFalse,
      );
    });

    test('stays silent for a restorable slot even when active matches', () {
      expect(
        shouldAnnounceExperimentalResumeFallback(
          resolvedSlot: 1,
          requestedSlot: 1,
          activeSlot: 1,
        ),
        isFalse,
      );
    });
  });

  group('shouldAnnounceUnknownResumeFallback', () {
    test('announces convergence to S0 when the active slot really changes', () {
      expect(
        shouldAnnounceUnknownResumeFallback(
          resolvedSlot: 0,
          requestedSlot: 9,
          activeSlot: 1,
        ),
        isTrue,
      );
    });

    test('stays silent when already on the converged slot', () {
      expect(
        shouldAnnounceUnknownResumeFallback(
          resolvedSlot: 0,
          requestedSlot: 9,
          activeSlot: 0,
        ),
        isFalse,
      );
    });

    test('stays silent when the recorded slot is restorable', () {
      expect(
        shouldAnnounceUnknownResumeFallback(
          resolvedSlot: 2,
          requestedSlot: 2,
          activeSlot: 0,
        ),
        isFalse,
      );
    });

    test('stays silent for experimental skips (handled by the other rule)', () {
      expect(
        shouldAnnounceUnknownResumeFallback(
          resolvedSlot: null,
          requestedSlot: 2,
          activeSlot: 0,
        ),
        isFalse,
      );
    });
  });
}
