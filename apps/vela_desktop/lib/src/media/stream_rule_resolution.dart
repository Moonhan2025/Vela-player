import 'dart:async';

import 'package:flutter/services.dart';

import 'remote/auth/stream_transport.dart';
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

// Keep the same host, slot pool, cancellation protocol and validated WebView
// arguments. The original channel derives its proxy from global settings.
MethodChannelWebViewSniffer routedStreamBrowser(MethodChannelWebViewSniffer host) {
  final (messenger, name) = host.hostKey;
  return MethodChannelWebViewSniffer(channel: _RuleChannel(name, messenger));
}

final class _RuleChannel extends MethodChannel {
  _RuleChannel(String name, BinaryMessenger messenger)
      : super(name, const StandardMethodCodec(), messenger);

  @override
  Future<T?> invokeMethod<T>(String method, [dynamic arguments]) async {
    if ((method == 'sniffMediaPage' || method == 'capturePage') &&
        arguments is Map<String, Object?> && arguments['mode'] != 'manual_verify') {
      final policy = Zone.current[StreamAddressPolicy] as StreamAddressPolicy?;
      final route = policy?.ruleRoute;
      if (route != null) {
        final exit = await route.resolve();
        final target = Uri.parse(arguments['url'] as String);
        final direct = exit.findProxyString(target) == 'DIRECT';
        final proxy = exit.proxyUri;
        if (exit.pacUrl != null || direct && route.requiresProxy ||
            !direct && (proxy == null || proxy.userInfo.isNotEmpty)) {
          throw PlatformException(code: 'invalid_proxy');
        }
        arguments = Map<String, Object?>.of(arguments)..remove('proxyUrl');
        arguments['proxyMode'] = direct ? 'direct' : 'custom';
        if (!direct) arguments['proxyUrl'] = proxy!.origin;
      }
    }
    return super.invokeMethod<T>(method, arguments);
  }
}
