import 'package:vela_core/vela_core.dart';

/// Keep the live choice separate from the source of the verified result.
UpdateProgressSnapshot projectUpdateRoute(
  UpdateProgressSnapshot current,
  DownloadRouteNotice notice,
) {
  final probing = notice.reason == DownloadRouteReason.sampling;
  final initialProbe = probing && notice.index < 0;
  return current.copyWith(
    phase: UpdatePhase.downloading,
    downloadStep: initialProbe
        ? UpdateDownloadStep.sampling
        : UpdateDownloadStep.transfer,
    route: notice,
    source: null,
    // The active line may still be delivering data during a new probe.
    // A new request, on the other hand, may have discarded a partial file.
    receivedBytes: probing ? current.receivedBytes : notice.offset,
    bytesPerSecond: probing && !initialProbe ? current.bytesPerSecond : null,
  );
}
