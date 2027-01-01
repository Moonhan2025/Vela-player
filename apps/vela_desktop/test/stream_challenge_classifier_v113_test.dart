import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'stream_k1_v112_test.dart' show rule, imported;

import 'package:vela_desktop/src/media/stream_rules/resolution/error_mapper.dart';

void main() {
  const jsd = '<script src="/cdn-cgi/challenge-platform/scripts/jsd/main.js"></script>';
  test('passive script and inert templates vs visible challenge', () {
    for (final extra in ['', '<script>var captcha = 1</script>',
      '<!-- captcha -->', '<template>请完成验证</template>', '<video src="/ok.mp4">']) {
      expect(streamRuleLooksLikeChallenge({}, '$jsd$extra'), isFalse);
    }
    for (final extra in ['Checking your browser', '请完成验证', '<form id="challenge-form">']) {
      expect(streamRuleLooksLikeChallenge({}, '$jsd$extra'), isTrue);
    }
    expect(streamRuleLooksLikeChallenge({'CF-Mitigated': 'Challenge'}, jsd), isTrue);
  });
  test('adapter honors status and hard block priority', () {
    final compiled = imported(rule()).compiled!;
    for (final code in [200, 403, 503]) {
      parse(String body) => const StreamRuleAdapter().parseSearchResponse(compiled,
        StreamRuleTransportResponse(statusCode: code, bodyText: '$jsd$body'));
      if (code == 200) {
        expect(parse('<article><a href="/a">name</a></article>'), hasLength(1));
        expect(() => parse('error 1020 请完成验证'), throwsA(
          isA<StreamRuleFormatException>().having((e) => e.code, 'code', 'site_blocked')));
      } else {
        expect(() => parse(''), throwsFormatException);
      }
    }
  });

  test('status and trusted header evidence without accepting passive noise', () {
    for (final status in [403, 503]) {
      expect(streamRuleLooksLikeChallenge({}, jsd, statusCode: status), isTrue);
    }
    for (final text in ['error 1020', 'Sorry, you have been blocked', 'You are unable to access']) {
      expect(streamRuleLooksLikeChallenge({'cf-mitigated': 'challenge'}, '$jsd$text'), isFalse);
    }
    expect(streamRuleLooksLikeChallenge({'X-Challenge': 'true'}, jsd, statusCode: 200), isTrue);
    expect(streamRuleLooksLikeChallenge({}, '<div hidden>captcha</div>$jsd', statusCode: 200), isFalse);
  });
}
