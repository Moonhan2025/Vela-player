import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:vela_core/vela_core.dart';

import '../../danmaku/danmu_api_sidecar_client.dart';
import '../../danmaku/danmaku_binding_store.dart';
import '../../danmaku/vela_danmaku_pipeline.dart';

import 'binding_evidence.dart';
import 'danmaku_preferences.dart';
import 'session_lifecycle.dart';

/// Source status, feedback and user settings. Keep sidecar resets and proxy changes
/// separate from automatic fetches and the playback generation.
final class SourceSettings {
  SourceSettings(this._session, this._preferences);

  final SessionLifecycle _session;
  final DanmakuPreferences _preferences;

  SidecarLifecycle? get sidecarLifecycle {
    final pipeline = _session.pipeline;
    return pipeline is VelaDanmakuPipeline ? pipeline.sidecarLifecycle : null;
  }

  /// Last danmu_api sidecar launch/probe error, empty when healthy.
  String get danmakuSidecarError {
    final reason = sidecarLifecycle?.lastError ?? '';
    return reason.isEmpty ? '' : '弹幕服务启动失败，请稍后重试';
  }

  void reportRateLimit({bool series = false, bool episode = false, bool scheduled = false}) {
    if (series || episode) {
      final retained = episode ? '已保留本集绑定' : '已保留本季绑定';
      _session.publishToast('已绑定的弹幕来源暂时限流',
          subtitle: '$retained，${scheduled ? "稍后自动重试" : "请稍后重试"}', kind: VelaToastKind.warning);
      return;
    }
    if (scheduled) {
      _session.publishToast('弹幕请求过于频繁', subtitle: '稍后自动重试，无需更换片名', kind: VelaToastKind.warning);
      return;
    }
    _session.publishToast('弹幕请求过于频繁', subtitle: '请稍后重试，无需更换片名', kind: VelaToastKind.warning);
  }

  void reportFetchFailure({required bool tls, required bool series, required bool episode}) {
    final retained = episode ? '已保留本集绑定，' : series ? '已保留本季绑定，' : '';
    _session.publishToast(tls ? '弹幕上游 TLS 获取失败' : '暂时无法获取本集弹幕',
        subtitle: '$retained请稍后重新获取', kind: VelaToastKind.warning);
  }

  void reportManualFetchFailure() {
    if (!reportStartupFailure()) {
      _session.publishToast('暂时无法获取已绑定的弹幕', subtitle: '已保留手动绑定，请稍后重新获取', kind: VelaToastKind.warning);
    }
  }

  void notifyStartupFailure() {
    _session.publishToast('弹幕服务启动失败', subtitle: '弹幕服务未就绪，请稍后重试', kind: VelaToastKind.warning);
  }

  bool reportStartupFailure() {
    final client = sidecarLifecycle;
    if (client is! DanmuApiSidecarClient || client.lastFailureKind == SidecarFailureKind.none) {
      return false;
    }
    notifyStartupFailure();
    return true;
  }

  Map<String, DanmakuAlignmentResult> get danmakuAlignmentResults {
    final pipeline = _session.pipeline;
    return pipeline is VelaDanmakuPipeline ? pipeline.alignmentResults : const {};
  }

  Duration? get firstTimelinePublishedDuration {
    final pipeline = _session.pipeline;
    return pipeline is VelaDanmakuPipeline ? pipeline.firstTimelinePublishedDuration : null;
  }

  int get firstScreenRemoteRequestCount {
    final pipeline = _session.pipeline;
    return pipeline is VelaDanmakuPipeline ? pipeline.firstScreenRemoteRequestCount : 0;
  }

  int get opportunisticRefreshCount {
    final pipeline = _session.pipeline;
    return pipeline is VelaDanmakuPipeline ? pipeline.opportunisticRefreshCount : 0;
  }

  Future<OfflineDanmakuArchiveStats> getOfflineArchiveStats() async {
    final pipeline = _session.pipeline;
    if (pipeline is VelaDanmakuPipeline) {
      return pipeline.getOfflineArchiveStats();
    }
    return OfflineDanmakuArchiveStats(
      uniqueBodyCount: 0,
      indexEntryCount: 0,
      uniquePhysicalBytes: 0,
      totalCommentCount: 0,
      maxBytes: _preferences.offlineArchiveMaxBytes,
    );
  }

  Future<void> clearOfflineArchive({bool protectActive = false}) async {
    final pipeline = _session.pipeline;
    if (pipeline is VelaDanmakuPipeline) {
      await pipeline.clearOfflineArchive(protectActive: protectActive);
    }
    if (!_session.disposed) {
      _session.settingsChanged();
      _session.onChanged();
    }
  }

  /// Adds a keyword block rule from inline selection and returns its created
  /// `ruleId` for targeted undo.
  Future<String?> blockDanmakuKeyword(String rawText, {String note = ''}) async {
    if (_session.disposed) return null;
    final outcome = await _session.blockRules.addRuleWithId(
      pattern: stripDanmakuMergeSuffix(rawText),
      kind: DanmakuBlockRuleKind.keyword,
      note: note,
    );
    if (!outcome.result.isValid || outcome.ruleId == null) {
      if (outcome.result.errorMessage != null) {
        _session.publishToast(outcome.result.errorMessage!, kind: VelaToastKind.warning);
      }
      return null;
    }
    final ruleId = outcome.ruleId!;
    _publishRuleUndoToast('已屏蔽关键词', subtitle: stripDanmakuMergeSuffix(rawText), ruleId: ruleId);
    return ruleId;
  }

  /// Adds a similar-text block rule (`DanmakuBlockRuleKind.similar`) from
  /// inline selection and returns its created `ruleId` for targeted undo.
  Future<String?> blockDanmakuSimilar(
    String rawText, {
    double similarityThreshold = DanmakuBlockRule.defaultSimilarityThreshold,
    String note = '',
  }) async {
    if (_session.disposed) return null;
    final outcome = await _session.blockRules.addRuleWithId(
      pattern: stripDanmakuMergeSuffix(rawText),
      kind: DanmakuBlockRuleKind.similar,
      similarityThreshold: similarityThreshold,
      note: note,
    );
    if (!outcome.result.isValid || outcome.ruleId == null) {
      if (outcome.result.errorMessage != null) {
        _session.publishToast(outcome.result.errorMessage!, kind: VelaToastKind.warning);
      }
      return null;
    }
    final ruleId = outcome.ruleId!;
    _publishRuleUndoToast('已屏蔽相似弹幕', subtitle: stripDanmakuMergeSuffix(rawText), ruleId: ruleId);
    return ruleId;
  }

  /// Removes ONLY [ruleId], preserving any rules added between blocking and undo.
  Future<void> undoBlockRule(String ruleId) async {
    if (_session.disposed || ruleId.trim().isEmpty) return;
    await _session.blockRules.removeRule(ruleId);
  }

  void _publishRuleUndoToast(String title, {String? subtitle, required String ruleId}) {
    final actionToast = _session.publishActionToast;
    if (actionToast != null) {
      actionToast(
        title,
        subtitle: subtitle,
        kind: VelaToastKind.info,
        actionLabel: '撤销',
        onAction: () => unawaited(undoBlockRule(ruleId)),
      );
      return;
    }
    _session.publishToast(title, subtitle: subtitle, kind: VelaToastKind.info);
  }

  Future<void> sendDanmaku({
    required String text,
    DanmakuMode mode = DanmakuMode.scrollRtl,
    int colorArgb = 0xFFFFFFFF,
    double fontSize = 25.0,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    final generation = _session.generation;
    final key = bindingKeyFor(_session.item, _session.identity);
    final pipeline = _session.pipeline;
    if (pipeline is VelaDanmakuPipeline && !pipeline.ownsPersonalKey(key)) {
      _session.publishToast('弹幕尚未加载完成，请稍后重试', kind: VelaToastKind.warning);
      return;
    }
    final episodeKey = key.episodeKey;
    final res = await _session.pipeline.sendComment(
      DanmakuSendRequest(
        episodeKey: episodeKey,
        timestamp: _session.readPosition(),
        text: trimmed,
        mode: mode,
        colorArgb: colorArgb,
        fontSize: fontSize,
      ),
    );
    if (!_session.isCurrent(generation)) return;
    _session.publishToast(
      res.persistedLocally ? '已保存到本地' : '弹幕保存失败，请重试',
      subtitle: trimmed,
      kind: res.persistedLocally ? VelaToastKind.success : VelaToastKind.warning,
    );
  }

  Future<void> toggleSourceEnabled(String sourceId, bool enabled) async {
    if (!enabled && sourceId == 'danmu_api') _session.cancelQuotaRecovery();
    await _session.pipeline.setSourceEnabled(sourceId, enabled);
    if (sourceId == VelaDanmakuPipeline.supplementalSourceId) {
      final pipeline = _session.pipeline;
      if (!_session.disposed && pipeline is VelaDanmakuPipeline) {
        _session.replaceSources(pipeline.currentSources);
        _session.settingsChanged();
        _session.onChanged();
      }
      return;
    }
    final store = _session.bindings;
    if (store is DiskDanmakuBindingStore) {
      await store.setDanmakuSourceEnabled(sourceId, enabled);
    }
  }

  int get maxVisibleLanes {
    final pipeline = _session.pipeline;
    return pipeline is VelaDanmakuPipeline ? pipeline.filterConfig.maxVisibleLanes : 12;
  }

  void restoreSourceStates(List<DanmakuSourceStateEntry> states) {
    final pipeline = _session.pipeline;
    if (pipeline is VelaDanmakuPipeline) pipeline.applySourceStates(states);
  }

  DanmuApiSidecarClient? get _client {
    final client = sidecarLifecycle;
    return client is DanmuApiSidecarClient ? client : null;
  }

  Future<List<DanmakuSourceStatusSnapshot>>? fetchSourceHealthSnapshots() => _client?.fetchSourceHealthSnapshots();

  Future<DanmuBreakerResetReport>? resetBreakersAndReadBack() => _client?.resetBreakersAndReadBack();

  Future<DanmuProxyApplyResult>? applyOutboundProxy(DanmakuOutboundProxyConfig config) =>
      _client?.applyOutboundProxy(config);

  Future<void> applyValidatedProxy(
    DanmakuOutboundProxyConfig config, {
    required Future<void> Function(DanmakuOutboundProxyConfig) persist,
  }) async {
    final validation = config.validate();
    if (!validation.isValid) {
      throw ArgumentError(validation.errorCode ?? 'invalid_proxy');
    }
    final pending = applyOutboundProxy(config);
    if (pending != null) {
      final result = await pending;
      const rejectedCodes = <String>{
        'empty_proxy_url',
        'invalid_characters',
        'query_or_fragment_forbidden',
        'invalid_proxy_url',
        'unsupported_scheme',
        'path_forbidden',
        'userinfo_forbidden',
        'proxy_credentials_forbidden',
        'embedded_credentials_forbidden',
        'invalid_port',
        'missing_port',
        'disposed',
      };
      if (!result.applied &&
          result.warningCode != null &&
          rejectedCodes.contains(result.warningCode)) {
        throw StateError(result.warningCode!);
      }
    }
    await persist(config);
  }

  Future<void> setManagedSourceEnabled(String sourceKey, bool enabled) async {
    await toggleSourceEnabled(sourceKey, enabled);
    await syncManagedSource(sourceKey, enabled);
  }

  Future<void> syncManagedSource(String sourceKey, bool enabled) async {
    final client = _client;
    if (client != null && !sourceKey.startsWith('endpoint:')) {
      await client.setManagedSourceEnabled(sourceKey, enabled);
    }
  }
}

const supplementalDanmakuSourceId = VelaDanmakuPipeline.supplementalSourceId;

/// The settings pane can be mounted without the shell's admin callbacks.
final class DanmakuSourceControls {
  DanmakuSourceControls._(this._client);
  final DanmuApiSidecarClient _client;

  static DanmakuSourceControls? from(DanmakuPipeline pipeline) {
    if (pipeline is! VelaDanmakuPipeline) return null;
    final client = pipeline.sidecarLifecycle;
    return client is DanmuApiSidecarClient ? DanmakuSourceControls._(client) : null;
  }

  DanmakuOutboundProxyConfig get currentOutboundProxy => _client.currentOutboundProxy;
  Future<List<DanmakuSourceStatusSnapshot>> fetchSourceHealthSnapshots() => _client.fetchSourceHealthSnapshots();
  Future<void> setManagedSourceEnabled(String key, bool enabled) => _client.setManagedSourceEnabled(key, enabled);
  Future<DanmuBreakerResetReport> resetBreakersAndReadBack() => _client.resetBreakersAndReadBack();
  Future<DanmuProxyApplyResult> applyOutboundProxy(DanmakuOutboundProxyConfig config) =>
      _client.applyOutboundProxy(config);

  Future<({bool ok, int latencyMs, String? message})> testExternalEndpoint(String endpointUrl) async {
    final watch = Stopwatch()..start();
    try {
      final ok = await _client.probeEndpointHealth(endpointUrl);
      watch.stop();
      return (
        ok: ok,
        latencyMs: watch.elapsedMilliseconds,
        message: ok ? '连通成功（${watch.elapsedMilliseconds} ms）' : '服务未响应或接口不兼容',
      );
    } catch (_) {
      watch.stop();
      return (ok: false, latencyMs: watch.elapsedMilliseconds, message: '连接失败，请检查地址与网络');
    }
  }

  Future<void> switchActiveEndpoint(String activeEndpoint, List<DanmakuSourcePreset> remoteServers) =>
      _client.switchActiveEndpoint(
        activeEndpoint,
        [for (final server in remoteServers) if (!server.isDefault && server.enabled) (url: server.endpointUrl, label: server.name)],
      );
}

/// Invalidate pending loads synchronously before the optimistic UI update.
bool prepareDanmakuSourceToggle(DanmakuPipeline pipeline, DanmakuSourceStatusSnapshot source,
    {required bool hasCallback}) {
  if (!source.providerManaged) return true;
  if (!hasCallback && DanmakuSourceControls.from(pipeline) == null) return false;
  if (pipeline is VelaDanmakuPipeline) pipeline.advanceSourceRevision();
  return true;
}

Stream<SidecarLifecycleState>? danmakuStatusChanges(DanmakuPipeline pipeline) =>
    pipeline is VelaDanmakuPipeline ? pipeline.sidecarStateChanges : null;

({SidecarLifecycleState? state, bool usingFallbackPort, int? activePort, bool unhardenedSidecarDetected})
    danmakuDiagnostics(SidecarLifecycle? service) => (
  state: service?.state,
  usingFallbackPort: service is DanmuApiSidecarClient && service.usingFallbackPort,
  activePort: service is DanmuApiSidecarClient ? service.activePort : null,
  unhardenedSidecarDetected: service is DanmuApiSidecarClient && service.unhardenedSidecarDetected,
);

/// Settings exposed to the standalone pane, including its archive and block
/// rule editors. The underlying preferences and rule store stay in the session.
extension type DanmakuSettingsView(SourceSettings _sources) {
  bool get inlineInteractionEnabled => _sources._preferences.inlineInteractionEnabled;
  bool get hdrAdaptiveEnabled => _sources._preferences.hdrAdaptiveEnabled;
  double get hdrAdaptiveStrength => _sources._preferences.hdrAdaptiveStrength;
  int get offlineArchiveMaxBytes => _sources._preferences.offlineArchiveMaxBytes;

  Future<void> setInlineInteractionEnabled(bool enabled) => _sources._preferences.setInlineInteractionEnabled(enabled);
  Future<void> setHdrAdaptiveEnabled(bool enabled) => _sources._preferences.setHdrAdaptiveEnabled(enabled);
  Future<void> setHdrAdaptiveStrength(double value) => _sources._preferences.setHdrAdaptiveStrength(value);
  Future<void> setOfflineArchiveMaxBytes(int value) => _sources._preferences.setOfflineArchiveMaxBytes(value);
  Future<OfflineDanmakuArchiveStats> getOfflineArchiveStats() => _sources.getOfflineArchiveStats();
  Future<void> clearOfflineArchive() => _sources.clearOfflineArchive();

  ValueListenable<DanmakuBlockListConfig> get configListenable => _sources._session.blockRules.configListenable;
  Future<void> setSpoilerFirewallEnabled(bool enabled) => _sources._session.blockRules.setSpoilerFirewallEnabled(enabled);
  Future<DanmakuRegexValidationResult> addRule({required String pattern, required bool isRegex}) =>
      _sources._session.blockRules.addRule(pattern: pattern, isRegex: isRegex);
  Future<void> toggleRule(String id, bool enabled) => _sources._session.blockRules.toggleRule(id, enabled);
  Future<void> removeRule(String id) => _sources._session.blockRules.removeRule(id);
}
