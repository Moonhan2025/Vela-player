import '../../media/remote/auth/stream_media_lease.dart';
import '../../media/remote/auth/stream_range_lease.dart';
import '../../media/remote/auth/stream_transport.dart';
import '../../media/stream_rule_adapter.dart';
import '../../media/stream_rule_resolution.dart';
import '../../media/stream_source_collection/validation.dart';
import '../../media/stream_webview_runtime_support.dart';
import '../stream_open_budget.dart';

// Decisions only. Route evidence and cookies remain with StreamRuleRoute.
const accessFailures = {
  'challenge_detected': StreamOpenShardFailure.challengeRequired,
  'site_blocked': StreamOpenShardFailure.siteBlocked,
};

bool joinsAutomaticRace(CompiledStreamRule rule, {required bool verified, required String? restriction}) =>
    !StreamSourceAvailability.classify(
      upstreamDeprecated: isStreamSourceDeprecated(rule.document.payload),
      diagnosticCode: verified && restriction != 'unreachable' ? null : restriction,
    ).skipAutomaticRace;

bool canPlayRule(CompiledStreamRule rule) =>
    rule.compatible &&
    !rule.diagnostics.any((entry) => entry.isError) &&
    rule.stages.containsKey(StreamRuleStageKind.search) &&
    rule.stages.containsKey(StreamRuleStageKind.chapter) &&
    (rule.playReady || rule.requiresWebview);

bool singleAutomaticWebView(String? manualRuleId, Iterable<CompiledStreamRule> rules) =>
    (manualRuleId?.trim().isEmpty ?? true) && rules.length == 1 && rules.single.requiresWebview;

bool staggerProbe(CompiledStreamRule rule, CompiledStreamRule first) =>
    !rule.preferHttpApi && !first.requiresWebview;

bool canVerifyRoute({required bool interactive,
    required String? manualRuleId, required String routeId, required bool attempted}) =>
    interactive && manualRuleId == routeId && !attempted;

// Silent probes bypass this table. In foreground, a WebView-only rule with
// a browser gets its existing bounded static attempt before sniffing.
({bool tryStatic, bool sniff}) pageRoute(CompiledStreamRule rule, {required bool force, required bool hasBrowser}) =>
    switch ((force, rule.requiresWebview, hasBrowser)) {
      (false, true, true) => (tryStatic: true, sniff: true),
      (false, false, _) => (tryStatic: false, sniff: false),
      _ => (tryStatic: false, sniff: true),
    };

({bool announceStatic, String fastPath}) resolutionRoute(CompiledStreamRule rule,
    StreamResolutionMode mode, {required bool hasBrowser}) => (
  announceStatic: mode == StreamResolutionMode.automatic && (!rule.requiresWebview || !hasBrowser),
  fastPath: rule.preferHttpApi && mode != StreamResolutionMode.staticOnly ? 'httpApi' : 'none',
);

String? resolutionAccess(StreamRuleResolutionResult result, String? routeCode) => switch (result.status) {
  StreamRuleResolutionStatus.challengeDetected => 'challenge_detected',
  StreamRuleResolutionStatus.siteBlocked => 'site_blocked',
  _ => result.httpStatusCode == 403 ? 'site_blocked' : routeCode,
};

StreamOpenShardFailure roadFailure(StreamRuleResolutionStatus status, String code, String? access) {
  if (status == StreamRuleResolutionStatus.challengeDetected || code.split(':').first == 'challenge_window_closed') {
    return StreamOpenShardFailure.challengeRequired;
  }
  return accessFailures[access] ?? (status == StreamRuleResolutionStatus.timeout
      ? StreamOpenShardFailure.resolveTimeout : StreamOpenShardFailure.resolveTransport);
}

StreamTransportHostPolicy leaseHostPolicy(StreamAddressPolicy policy, Uri media) =>
    policy.isLoopbackTest && media.scheme.toLowerCase() == 'http'
        ? StreamTransportHostPolicy.explicitAllowlist : StreamTransportHostPolicy.publicHttpsMediaOnly;

int? streamIframeDepth(String code) {
  final value = RegExp(r':iframe:([0-9]|1[0-6])$').firstMatch(code)?[1];
  return value == null ? null : int.parse(value);
}

String resolutionFailureHint(StreamRuleResolutionStatus status, {String? diagnosticCode, int? iframeDepth, int? episodeNumber}) {
  final depth = iframeDepth ?? streamIframeDepth(diagnosticCode ?? '');
  final code = diagnosticCode?.split(':').first;
  final reason = switch (status) {
    _ when code == kWebViewRuntimeMissingErrorCode => kWebViewRuntimeMissingHint,
    _ when code == 'webview_iframe_failed' => '播放器嵌套页连接失败',
    _ when code == 'challenge_window_closed' => '人机验证未完成，请重试',
    StreamRuleResolutionStatus.timeout => '嗅探超时',
    StreamRuleResolutionStatus.challengeDetected => '人机验证未完成',
    StreamRuleResolutionStatus.siteBlocked => '站点拦截（403/503），请切换节点或换源',
    StreamRuleResolutionStatus.noWorkMatch => '片源未收录该番',
    StreamRuleResolutionStatus.noChapters => episodeNumber != null ? '未匹配到第$episodeNumber集' : '片源未匹配到章节',
    StreamRuleResolutionStatus.noMedia => '未嗅探到可用媒体',
    StreamRuleResolutionStatus.unsafeMedia => '媒体地址受限',
    StreamRuleResolutionStatus.httpError => '站点返回错误（403/503）',
    StreamRuleResolutionStatus.parseFailed => '响应解析失败',
    StreamRuleResolutionStatus.browserFailure => '浏览器执行失败',
    StreamRuleResolutionStatus.transportFailure => '网络请求失败',
    StreamRuleResolutionStatus.invalidRule => '规则无效',
    StreamRuleResolutionStatus.invalidSelection => '章节选择无效',
    StreamRuleResolutionStatus.cancelled => '',
    StreamRuleResolutionStatus.ok => '',
  };
  return depth == null ? reason : '$reason（已跟进 $depth 层嵌套页）';
}

String leaseFailureCode(Object error) {
  if (error is StreamMediaLeaseException) {
    final detail = error.detailCode?.trim();
    if (detail != null && detail.isNotEmpty) return 'hls:$detail';
    return 'hls:${error.error.name}';
  }
  if (error is StreamRangeLeaseException) {
    return 'mp4:${error.reason.name}';
  }
  return 'lease_error';
}

String leaseFailureHint(Object error) {
  if (error is StreamMediaLeaseException) {
    final detail = error.detailCode ?? '';
    if (detail.startsWith('http:403')) return '拉流 403 防盗链拒绝';
    if (detail.startsWith('http:')) return '流媒体上游拒绝';
    if (detail.startsWith('playlist:')) return '播放列表格式不支持';
    return switch (error.error) {
      StreamMediaLeaseError.upstreamTimeout => '拉流超时',
      StreamMediaLeaseError.unsupportedEncryption => '流媒体加密不受支持',
      StreamMediaLeaseError.crossOriginReference => '流媒体跨域受限',
      StreamMediaLeaseError.upstreamContentType => '播放列表格式不支持',
      StreamMediaLeaseError.upstreamFailed => '流媒体上游拒绝',
      StreamMediaLeaseError.sourceRejected => '播放源被拒绝',
      _ => '流媒体租约失败',
    };
  }
  if (error is StreamRangeLeaseException) {
    return switch (error.reason) {
      StreamRangeLeaseError.upstreamRejected => '拉流 403 防盗链拒绝',
      StreamRangeLeaseError.timeout => '拉流超时',
      StreamRangeLeaseError.blockedAddress ||
      StreamRangeLeaseError.blockedHeader ||
      StreamRangeLeaseError.forbiddenRequest => '媒体地址或请求头被拒绝',
      StreamRangeLeaseError.entityChanged || StreamRangeLeaseError.protocolError || StreamRangeLeaseError.shortRead => '媒体分片响应异常',
      _ => '固定媒体租约失败',
    };
  }
  return '';
}

String streamFailureMessage(StreamOpenResult result, {int? episodeNumber}) {
  final raw = result.failureHint?.trim();
  final depth = RegExp(r':iframe:([0-9]|1[0-6])$').firstMatch(raw ?? '')?[1] ??
      RegExp(r'已跟进 ([0-9]|1[0-6]) 层嵌套页').firstMatch(raw ?? '')?[1];
  final isRuntimeMissing = raw != null &&
      (raw.split(':').first == kWebViewRuntimeMissingErrorCode ||
          raw.contains('WebView2'));
  final hint = isRuntimeMissing
      ? (raw.contains('WebView2') ? raw : kWebViewRuntimeMissingHint)
      : (depth == null || raw!.contains('已跟进') ? raw : '播放器位于第$depth层页面');
  final business = result.businessFailures.toSet();
  if (business.length > 1) business.remove(StreamOpenBusinessFailure.rejected);
  final page = depth == null ? '' : '（已跟进 $depth 层嵌套页）';
  final failure = result.primaryFailure;
  if (failure == StreamOpenShardFailure.outputTimeout) return '播放器输出超时，请重试';
  if (failure == StreamOpenShardFailure.outputInvalid) return '播放器输出异常，请重试或换源';
  if (failure == StreamOpenShardFailure.unloadBarrierFailed) return '播放器卸载失败，请重试';
  if (isRuntimeMissing &&
      (failure == null ||
          failure == StreamOpenShardFailure.resolveTransport ||
          failure == StreamOpenShardFailure.probeTransport ||
          failure == StreamOpenShardFailure.resolveTimeout ||
          failure == StreamOpenShardFailure.totalTimeout)) {
    return hint!.contains('已跟进') || depth == null ? hint : '$hint$page';
  }
  if (failure == StreamOpenShardFailure.leaseTransport) {
    return hint == null || hint.isEmpty ? '播放来源暂时不可用，请重试或换源' : '播放来源暂时不可用（$hint），请重试或换源';
  }
  if (failure == StreamOpenShardFailure.challengeRequired) {
    return '站点需要人机验证$page，请手动选源完成验证或切换其他来源';
  }
  if (failure == StreamOpenShardFailure.siteBlocked) return '站点拦截访问（403/503）$page，请切换其他来源';
  if (failure == StreamOpenShardFailure.totalTimeout) return depth == null ? '在线播放准备超时，请重试' : '在线播放准备超时（$hint），请重试';
  if (failure == StreamOpenShardFailure.resolveTimeout) {
    final reason = hint == null || hint.isEmpty ? '嗅探超时' : hint;
    return '在线播放准备超时（$reason），请重试';
  }
  if (failure == StreamOpenShardFailure.resolveTransport) {
    return hint == null || hint.isEmpty ? '媒体解析失败，请重试或换源' : '在线播放地址解析失败（$hint），请重试';
  }
  if (failure == StreamOpenShardFailure.probeTimeout) return '目录查询超时$page，请重试或换源';
  if (failure == StreamOpenShardFailure.probeTransport) return '搜索请求失败$page，来源暂时不可用';
  if (failure != null) return '在线播放失败$page，请重试或换源';
  if (!business.contains(StreamOpenBusinessFailure.unavailable) &&
      !business.contains(StreamOpenBusinessFailure.rejected)) {
    if (business.contains(StreamOpenBusinessFailure.wrongSeason) && !business.contains(StreamOpenBusinessFailure.wrongEpisode)) {
      return '仅找到其他季，请手动选择作品';
    }
    if (business.length == 1 && business.contains(StreamOpenBusinessFailure.wrongWork)) return '片源未收录该番';
    if (business.contains(StreamOpenBusinessFailure.wrongEpisode) ||
        business.contains(StreamOpenBusinessFailure.noQualifiedCandidate)) {
      return episodeNumber != null ? '片源中未匹配到第$episodeNumber集' : '片源中未找到匹配的当前章节';
    }
  }
  if (business.contains(StreamOpenBusinessFailure.authenticationRequired) ||
      business.contains(StreamOpenBusinessFailure.authenticationRefreshFailed)) {
    return '播放来源需要认证';
  }
  if (business.contains(StreamOpenBusinessFailure.crossVersionBlocked)) {
    return '当前版本无法安全继承播放进度';
  }
  if (business.contains(StreamOpenBusinessFailure.unavailable)) {
    return hint != null && hint.isNotEmpty ? hint : '站点拦截或来源暂时不可用（403/503）';
  }
  if (business.contains(StreamOpenBusinessFailure.rejected)) {
    return '来源暂时不可用，请重试或换源';
  }
  final total = result.stats.qualifiedAttempts;
  if (total > 0) {
    return hint == null || hint.isEmpty ? '在线播放准备失败，请重试' : '在线播放准备失败（$hint），请重试';
  }
  return '没有可用的在线播放来源，请检查规则与线路';
}
