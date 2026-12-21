import '../../stream_rule_adapter.dart';
import 'models.dart';

StreamRuleResolutionResult mapRuleError(StreamRuleFormatException error) {
  final code = error.code;
  final status = switch (code) {
    'unsafe_url' => StreamRuleResolutionStatus.unsafeMedia,
    'challenge_detected' => StreamRuleResolutionStatus.challengeDetected,
    'http_status' => StreamRuleResolutionStatus.httpError,
    'stage_not_compiled' => StreamRuleResolutionStatus.invalidRule,
    _ => StreamRuleResolutionStatus.parseFailed,
  };
  return resolutionFailure(status, diagnosticCode: code);
}

StreamRuleResolutionResult? checkHttpStatus(int statusCode) {
  if (statusCode >= 200 && statusCode < 300) return null;
  return resolutionFailure(
    StreamRuleResolutionStatus.httpError,
    httpStatusCode: statusCode,
  );
}

const List<String> _challengeMarkers = <String>[
  'just a moment',
  'checking your browser',
  'cf-chl',
  'challenge-platform',
  'captcha',
  'g-recaptcha',
  'h-captcha',
  'verify you are human',
  '人机验证',
  '安全验证',
  '访问验证',
  '请完成验证',
];

bool streamRuleLooksLikeChallenge(Map<String, String> headers, String body) =>
    _looksLikeChallenge(headers, body);

bool _looksLikeChallenge(Map<String, String> headers, String body) {
  for (final entry in headers.entries) {
    final name = entry.key.toLowerCase();
    final value = entry.value.toLowerCase();
    if ((name == 'cf-mitigated' || name == 'x-challenge') &&
        value.contains('challenge')) {
      return true;
    }
  }
  final lower = body.toLowerCase();
  return _challengeMarkers.any((marker) => lower.contains(marker));
}
