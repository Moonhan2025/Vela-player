import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

import 'fixtures/golden_cases.dart';

void main() {
  test(
    '221 unique inputs, 164 exact hits, 44 wrong season/episode refusals',
    () {
      final rows = corpus();
      expect(rows, hasLength(221));
      expect(rows.map((g) => g.input).toSet(), hasLength(221));
      final engine = OfflineIdentity(OfflineIndex(subjects));
      var hits = 0, negatives = 0;
      for (final g in rows) {
        final r = engine.resolve(g.input);
        final reason = '${g.group}: ${g.input} ${r.evidence}';
        expect(r.status, g.status, reason: reason);
        expect((r.subject?.id, r.episode), (g.id, g.episode), reason: reason);
        expect(r.evidence, isNotEmpty, reason: reason);
        if (g.status == ResolutionStatus.matched) {
          expect(r.subject, isNotNull, reason: reason);
          expect(r.confidence, inInclusiveRange(0.8, 1.0), reason: reason);
          hits++;
        } else {
          expect(r.confidence, 0, reason: reason);
          expect(
            (r.subject, r.episode, r.absoluteEpisode),
            (null, null, null),
            reason: reason,
          );
          if (g.status == ResolutionStatus.wrongEpisode ||
              g.status == ResolutionStatus.wrongSeason) {
            negatives++;
          }
        }
      }
      expect((hits, negatives), (164, 44));
    },
  );
}
