import '../../stream_rule_adapter.dart';
import 'models.dart';

export '../challenge_classifier.dart' show streamRuleLooksLikeChallenge, streamRuleBlockCode;

StreamRuleResolutionResult mapRuleError(StreamRuleFormatException error) {
  final code = error.code;
  final status = switch (code) {
    'unsafe_url' => StreamRuleResolutionStatus.unsafeMedia,
    'invalid_selection' => StreamRuleResolutionStatus.invalidSelection,
    'site_blocked' => StreamRuleResolutionStatus.siteBlocked,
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
