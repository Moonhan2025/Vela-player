import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/startup/session_events.dart';

void main() {
  setUp(SessionEvents.clear);
  tearDown(SessionEvents.clear);

  test(
    'session events reject free text and collapse repeated download progress',
    () {
      const sensitive = 'private-title secret-token user-path';
      for (var i = 0; i < 100; i++) {
        SessionEvents.download(
          EnhancementDownloadTaskState(
            phase: EnhancementDownloadPhase.failed,
            receivedBytes: i,
            errorCode: EnhancementDownloadErrorCode.digestMismatch,
            errorMessage: sensitive,
            proxyDisplay: sensitive,
            activeComponentId: sensitive,
          ),
        );
      }
      SessionEvents.network(NetworkStage.search, 0);
      SessionEvents.network(NetworkStage.alternate, 200);
      SessionEvents.request(1);
      SessionEvents.filter(true);
      SessionEvents.switched(1, ok: true, rebuilt: true, elapsedMs: 100);
      SessionEvents.active(
        1,
        const QualitySlotSpec(
          slotIndex: 1,
          name: 'Performance $sensitive',
          tier: QualityTier.flagship,
          backend: QualityBackendKind.tensorRt,
          usesRife: true,
          usesUpscale: true,
        ),
      );
      SessionEvents.sample(
        const PlaybackTelemetry(vf: sensitive, frameDropCount: 13),
      );
      final text = SessionEvents.summary;
      expect(text.split('\n'), hasLength(8));
      expect(text, isNot(contains('private-title')));
      expect(
        text,
        stringContainsInOrder([
          'digestMismatch',
          'unavailable',
          'http-200',
          'request S1',
          'filter failed',
          'rebuilt=true',
          'profileLabel=P configuredRife=true',
          'drops=13/0',
        ]),
      );
    },
  );

  test('oldest events are evicted and memory can be cleared', () {
    for (var i = 0; i < 100; i++) {
      SessionEvents.request(i);
    }
    expect(
      SessionEvents.summary.split('\n'),
      hasLength(SessionEvents.capacity),
    );
    expect(SessionEvents.summary, isNot(contains(' S0')));
    expect(SessionEvents.summary, endsWith(' S99'));
    SessionEvents.clear();
    expect(SessionEvents.summary, isEmpty);
  });
}
