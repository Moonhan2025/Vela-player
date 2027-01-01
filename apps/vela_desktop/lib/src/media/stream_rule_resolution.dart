import 'webview_media_sniffer.dart';

export 'stream_rule_adapter.dart' show StreamMediaKind;
export 'stream_rules/resolution/error_mapper.dart'
    show streamRuleLooksLikeChallenge, streamRuleBlockCode;
export 'stream_rules/resolution/models.dart'
    show
        StreamRuleResolutionStatus,
        StreamResolutionMode,
        StreamResolutionPhase,
        StreamResolutionTrace,
        StreamMediaLeaseConsumeStatus,
        StreamRuleChapterSelection,
        StreamRuleWorkMatchIndex,
        StreamRuleWorkSelector,
        StreamRuleCallbackWorkMatchIndex,
        StreamRuleHttpResult,
        StreamRuleHttpClient,
        StreamTransportRuleHttpClient,
        StreamMediaLeaseGrant,
        StreamMediaLeaseConsumption,
        StreamRuleMediaLease,
        StreamRuleResolutionResult;
export 'stream_rules/resolution/stage_runner.dart' show StreamRuleResolver;
export 'stream_rules/resolution/webview_bridge.dart'
    show
        StreamRulePageCaptureResult,
        nextPageCaptureSessionId,
        captureStreamRulePage;

// Separate drain ownership, shared native host. Routing is applied at dispatch
// so wrappers and direct capture callers cannot accidentally skip it.
MethodChannelWebViewSniffer routedStreamBrowser(MethodChannelWebViewSniffer host) =>
    host.newOwner();
