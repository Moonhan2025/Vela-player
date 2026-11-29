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
}
