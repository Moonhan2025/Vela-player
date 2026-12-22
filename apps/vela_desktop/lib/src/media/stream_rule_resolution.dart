import 'dart:async';
import 'dart:convert';
import 'package:crypto/crypto.dart';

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
  return MethodChannelWebViewSniffer(channel: _RuleChannel(host));
}

final class _RuleChannel extends MethodChannel {
  _RuleChannel(this.host) : super(host.channelName);

  final MethodChannelWebViewSniffer host;

  // Pure HTTP sessions never touch the Flutter platform binding.
  @override
  BinaryMessenger get binaryMessenger => host.hostKey.$1;

  @override
  Future<T?> invokeMethod<T>(String method, [dynamic arguments]) async {
    if ((method == 'sniffMediaPage' || method == 'capturePage') &&
        arguments is Map<String, Object?> && arguments['mode'] != 'manual_verify') {
      final policy = Zone.current[StreamAddressPolicy] as StreamAddressPolicy?;
      final route = policy?.ruleRoute;
      if (route != null) {
        final cancellation = Zone.current[StreamRequestCancellation] as StreamRequestCancellation?;
        final elapsed = Stopwatch()..start();
        final exit = await Future.any([
          route.resolve(),
          if (cancellation != null) cancellation.whenCancelled.then((_) => null),
        ]);
        if (exit == null || cancellation?.isCancelled == true) {
          throw PlatformException(code: 'cancelled');
        }
        final target = Uri.parse(arguments['url'] as String);
        final direct = exit.findProxyString(target) == 'DIRECT';
        final proxy = exit.proxyUri;
        if (exit.pacUrl != null || direct && route.requiresProxy ||
            !direct && (proxy == null || proxy.userInfo.isNotEmpty)) {
          throw PlatformException(code: 'invalid_proxy');
        }
        arguments = Map<String, Object?>.of(arguments)..remove('proxyUrl');
        arguments['browserScope'] = sha256.convert(utf8.encode(jsonEncode([
          route.id, route.digest, route.revision, exit.source.name,
          exit.diagnosticMode.name, proxy?.origin, exit.bypassHosts, direct,
        ]))).toString();
        final active = arguments['activeTimeoutMs'] as int?;
        if (active != null) {
          final remaining = active - elapsed.elapsedMilliseconds;
          if (remaining < 10) throw PlatformException(code: 'timeout');
          arguments['activeTimeoutMs'] = remaining;
        }
        arguments['proxyMode'] = direct ? 'direct' : 'custom';
        if (!direct) arguments['proxyUrl'] = proxy!.origin;
      }
    }
    return super.invokeMethod<T>(method, arguments);
  }
}
