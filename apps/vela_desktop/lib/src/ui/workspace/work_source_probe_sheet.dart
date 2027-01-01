import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../config/index.dart' show VelaNetworkSettings, VelaNetworkSettingsStore, VelaProxyMode, StreamSourceNetworkRoute, StreamRuleProxyMode;
import '../../app/stream_play/management_index.dart' as probe show catalogRuleRevision;
import '../../app/stream_play/management_index.dart';
import '../appearance_tokens_ext.dart';
import '../control_center/control_center_widgets.dart';

import 'stream_source_snapshot_binding.dart' show PreferenceIssue;
@immutable
final class WorkSourceProbePlaySelection {
  const WorkSourceProbePlaySelection({
    required this.ruleId,
    required this.ruleName,
    required this.keyword,
    required this.workIndex,
    required this.item,
    this.openDetail = false,
    this.catalogRuleRevision,
    this.ruleNetworkRevision,
  });

  final String ruleId;
  final String ruleName;
  final String keyword;
  final int workIndex;
  final StreamRuleSearchItem item;
  final bool openDetail;
  final String? catalogRuleRevision;
  final int? ruleNetworkRevision;
  bool get currentRoute => ruleNetworkRevision == VelaNetworkSettingsStore.instance.ruleNetworkRevision;

  bool matches(CompiledStreamRule rule) =>
      currentRoute && ruleId == rule.document.id && catalogRuleRevision == probe.catalogRuleRevision(rule);

  WorkSourceProbePlaySelection bind(CompiledStreamRule rule) =>
      catalogRuleRevision != null ? this : WorkSourceProbePlaySelection(
        ruleId: ruleId, ruleName: ruleName, keyword: keyword, workIndex: workIndex,
        ruleNetworkRevision: ruleNetworkRevision ?? VelaNetworkSettingsStore.instance.ruleNetworkRevision,
        item: item, openDetail: openDetail, catalogRuleRevision: probe.catalogRuleRevision(rule),
      );
}

typedef WorkSourceProbePlayCallback = void Function(
  WorkSourceProbePlaySelection selection,
);

typedef WorkSourceProbeSetPreferredCallback = Future<void> Function(
  String ruleId,
  String ruleName,
);

enum _SourceRowMenuAction { setPreferred, retryRule }

/// Centered modal sheet aggregating live multi-source search results for a
/// work detail page.
class WorkSourceProbeSheet extends StatefulWidget {
  const WorkSourceProbeSheet({
    super.key,
    required this.workTitle,
    required this.rules,
    required this.keywords,
    required this.probePool,
    required this.onPlayItem,
    this.initialCachedResults,
    this.allowProbe,
    this.scopeChanges,
    this.allowOpenDetail = false,
    this.onResultsUpdated,
    this.onSetPreferredRule,
    this.preferredRuleId,
    this.workYear,
    this.target,
  });

  final String workTitle;
  final int? workYear;
  final StreamEpisodeQuery? target;
  final List<CompiledStreamRule> rules;
  final List<String> keywords;
  final StreamSourceProbePool probePool;
  final WorkSourceProbePlayCallback onPlayItem;
  final Listenable? scopeChanges;
  final Map<String, StreamSourceProbeUpdate>? initialCachedResults;
  final bool Function()? allowProbe;
  final bool allowOpenDetail;
  final ValueChanged<Map<String, StreamSourceProbeUpdate>>? onResultsUpdated;
  final WorkSourceProbeSetPreferredCallback? onSetPreferredRule;
  final String? preferredRuleId;

  @override
  State<WorkSourceProbeSheet> createState() => _WorkSourceProbeSheetState();
}

class _WorkSourceProbeSheetState extends State<WorkSourceProbeSheet> {
  final Map<String, StreamSourceProbeUpdate> _results =
      <String, StreamSourceProbeUpdate>{};
  final Set<String> _expandedRuleIds = <String>{};
  final Set<String> _manuallyToggledRuleIds = <String>{};

  final _showUnrelated = <String>{};
  final _rankings = Expando<List<StreamSearchMatch>>();

  late final _target = _searchTarget();

  StreamEpisodeQuery _searchTarget() {
    final work = widget.target;
    final aliases = expandStreamWorkAliases([
      if (work == null) widget.workTitle,
      ...?work?.aliases,
      ...widget.keywords,
    ], seasonNumber: work?.seasonNumber);
    final movie = work == null && MediaTitleSanitizer.hasMovieHint(widget.workTitle);
    return StreamEpisodeQuery(
      aliases: aliases,
      primaryTitle: work?.primaryTitle,
      year: work?.year ?? widget.workYear,
      seasonNumber: work?.seasonNumber ?? streamNamedSeason(aliases),
      partNumber: work?.partNumber,
      kind: work?.kind ?? (movie ? StreamEpisodeKind.movie : StreamEpisodeKind.episode),
      singleFeature: work?.singleFeature ?? movie,
    );
  }

  List<String> get _defaultKeywords => {
    _original,
    ...AnimeAliasCatalog.aliasesFor(_original, seasonNumber: _target.seasonNumber),
    ...widget.keywords,
    ..._target.aliases,
  }.toList();

  List<StreamSearchMatch> _ranked(StreamSourceProbeUpdate update) =>
      _rankings[update] ??=
          matchStreamSearchResults(
            work: _target,
            candidates: update.items.map(streamSearchCandidate).toList(),
          ).matches.toList()..sort((a, b) {
            final rank = _rank(a).compareTo(_rank(b));
            if (rank != 0) return rank;
            final strength = b.strength.compareTo(a.strength);
            return strength != 0 ? strength : a.index.compareTo(b.index);
          });

  static int _rank(StreamSearchMatch match) {
    if (match.tier == StreamMatchTier.exactAllowed) return 0;
    return match.tier == StreamMatchTier.rejected ? 2 : 1;
  }

  int _relatedCount(StreamSourceProbeUpdate update) =>
      _ranked(update).takeWhile((match) => _rank(match) < 2).length;

  int _sourceRank(StreamSourceProbeUpdate update) {
    final first = _ranked(update).firstOrNull;
    return first == null ? 3 : _rank(first);
  }

  static String? _reason(StreamSearchMatch match) => switch (match.reason) {
    StreamMatchReason.exactMatch => null,
    StreamMatchReason.seasonMismatch => '季号不一致',
    StreamMatchReason.yearMismatch => '年份差异超过一年',
    StreamMatchReason.seasonUnconfirmed => '未标明季号',
    StreamMatchReason.kindMismatch => '正片或特别篇类型不符',
    StreamMatchReason.kindUnconfirmed => '未标明作品类型',
    StreamMatchReason.segmentMismatch => '篇章或重制版本不一致',
    StreamMatchReason.titleContainsOnly => '标题仅部分相符',
    StreamMatchReason.titleMismatch ||
    StreamMatchReason.queryInvalid => '标题不匹配',
    _ => '作品信息存在歧义',
  };

  StreamRequestCancellation? _cancellation;
  StreamSubscription<StreamSourceProbeUpdate>? _subscription;
  final Map<String, StreamRequestCancellation> _singleCancellations =
      <String, StreamRequestCancellation>{};
  String? _preferredRuleId;
  bool _savingPreference = false;
  bool get _canSave => !_savingPreference && _preferenceError == null && widget.onSetPreferredRule != null;
  String? _preferenceError;
  bool _autoExpandedFirstHit = false;
  late final TextEditingController _searchController;
  late List<String> _activeKeywords;
  bool _usingManualQuery = false;
  final _retried = <String>{};
  String get _original =>
      StreamSourceProbePool.normalizeKeywords(widget.keywords).firstOrNull ??
      widget.workTitle;

  @override
  void initState() {
    super.initState();
    _routeRevision = _network.ruleNetworkRevision;
    _network.listenable.addListener(_routeChanged);
    widget.scopeChanges?.addListener(_scopeChanged);
    _preferredRuleId = widget.preferredRuleId;
    _searchController = TextEditingController(text: _original);
    _activeKeywords = _defaultKeywords;
    final cached = widget.initialCachedResults;
    if (cached != null && _cacheCoversRules(cached)) {
      for (var i = 0; i < widget.rules.length; i++) {
        final rule = widget.rules[i];
        final entry = cached[rule.document.id];
        if (entry != null) {
          _results[rule.document.id] = entry;
        }
      }
      _maybeAutoExpandFirstHit();
    } else {
      _startProbeAll();
    }
  }

  void _scopeChanged() {
    if (!mounted || widget.allowProbe?.call() != false) return;
    _cancelAllInFlight();
    final route = ModalRoute.of(context);
    if (route is DialogRoute && route.isActive) route.navigator?.removeRoute(route);
  }

  @override
  void dispose() {
    widget.scopeChanges?.removeListener(_scopeChanged);
    _network.listenable.removeListener(_routeChanged);
    _cancelAllInFlight();
    _searchController.dispose();
    super.dispose();
  }

  void _submitManualSearch() {
    final trimmed = _searchController.text.trim();
    if (trimmed.isEmpty || trimmed == _original) {
      _searchController.text = _original;
      _usingManualQuery = false;
      _activeKeywords = _defaultKeywords;
    } else {
      _usingManualQuery = true;
      _activeKeywords = <String>[trimmed];
    }
    _startProbeAll();
  }

  bool _cacheCoversRules(Map<String, StreamSourceProbeUpdate> cached) {
    if (widget.rules.isEmpty) return cached.isEmpty;
    for (final rule in widget.rules) {
      final entry = cached[rule.document.id];
      if (entry == null ||
          !entry.isDone ||
          entry.ruleVersion != rule.document.version) {
        return false;
      }
    }
    return true;
  }

  void _cancelAllInFlight() {
    _cancellation?.cancel();
    _cancellation = null;
    unawaited(_subscription?.cancel());
    _subscription = null;
    for (final cancel in _singleCancellations.values) {
      cancel.cancel();
    }
    _singleCancellations.clear();
    _retried.clear();
  }

  void _notifyCache() {
    if (_usingManualQuery) return;
    widget.onResultsUpdated?.call(
      Map<String, StreamSourceProbeUpdate>.unmodifiable(_results),
    );
  }

  final _network = VelaNetworkSettingsStore.instance;
  late int _routeRevision;
  VelaNetworkSettings get _route => _network.value;
  void _routeChanged() {
    if (_routeRevision == _network.ruleNetworkRevision) return;
    _routeRevision = _network.ruleNetworkRevision;
    widget.onResultsUpdated?.call(const {});
    _submitManualSearch();
  }

  bool _saveFailed = false;
  Widget _routeBar(VelaVisualTokens tokens) {
    final direct = _route.streamRuleProxyMode == StreamRuleProxyMode.direct;
    final global = switch (_route.proxyMode) {
      VelaProxyMode.system => '系统代理',
      VelaProxyMode.direct => '全局直连',
      VelaProxyMode.custom => '自定义代理',
    };
    final override = widget.rules.any(
      (r) => _route.routeForRule(r.document.id) != StreamSourceNetworkRoute.followGlobal,
    );
    final label = direct ? '强制直连' : '跟随代理（$global）';
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      child: Row(
        children: [
          Expanded(
            child: Text(
              '${_saveFailed ? '保存失败 · ' : ''}在线规则网络路线 · $label${override ? ' · 部分规则独立设置' : ''}',
              style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          TextButton(
            key: const ValueKey('probe-route-toggle'),
            style: tokens.workspaceActionStyle,
            onPressed: () async {
              try {
                await _network.mutate(
                  (current) => current.copyWith(
                    streamRuleProxyMode: direct
                        ? StreamRuleProxyMode.followGlobal
                        : StreamRuleProxyMode.direct,
                  ),
                );
                if (mounted && _saveFailed) setState(() => _saveFailed = false);
              } catch (_) {
                if (mounted) setState(() => _saveFailed = true);
              }
            },
            child: Text(direct ? '跟随代理' : '强制直连'),
          ),
        ],
      ),
    );
  }

  void _startProbeAll() {
    _cancelAllInFlight();
    if (widget.allowProbe?.call() == false) return;
    _results.clear();
    _expandedRuleIds.clear();
    _showUnrelated.clear();
    _manuallyToggledRuleIds.clear();
    _autoExpandedFirstHit = false;

    for (var i = 0; i < widget.rules.length; i++) {
      final rule = widget.rules[i];
      _results[rule.document.id] = StreamSourceProbeUpdate(
        ruleId: rule.document.id,
        ruleName: _ruleDisplayName(rule),
        ruleVersion: rule.document.version,
        priorityIndex: i,
        status: StreamSourceProbeStatus.probing,
      );
    }

    if (widget.rules.isEmpty) {
      if (mounted) setState(() {});
      _notifyCache();
      return;
    }

    final cancel = StreamRequestCancellation();
    _cancellation = cancel;
    final stream = widget.probePool.probeAll(
      rules: widget.rules,
      keywords: _activeKeywords,
      target: _target,
      cancellation: cancel,
    );
    _subscription = stream.listen(
      (update) {
        if (!mounted || cancel.isCancelled || _retried.contains(update.ruleId)) {
          return;
        }
        setState(() {
          _results[update.ruleId] = update;
          _maybeAutoExpandFirstHit();
        });
        _notifyCache();
      },
      onDone: () {
        if (!mounted || cancel.isCancelled) return;
        setState(() {});
        _notifyCache();
      },
    );
    if (mounted) setState(() {});
  }

  Future<void> _retrySingleRule(
    CompiledStreamRule rule,
    int priorityIndex,
  ) async {
    if (widget.allowProbe?.call() == false) return;
    final ruleId = rule.document.id;
    if (_singleCancellations.containsKey(ruleId)) return;
    _retried.add(ruleId);
    _showUnrelated.remove(ruleId);
    final cancel = StreamRequestCancellation();
    _singleCancellations[ruleId] = cancel;

    setState(() {
      _results[ruleId] = StreamSourceProbeUpdate(
        ruleId: ruleId,
        ruleName: _ruleDisplayName(rule),
        ruleVersion: rule.document.version,
        priorityIndex: priorityIndex,
        status: StreamSourceProbeStatus.probing,
      );
    });

    final update = await widget.probePool.probeSingle(
      rule,
      keywords: _activeKeywords,
      target: _target,
      priorityIndex: priorityIndex,
      cancellation: cancel,
    );
    if (!mounted || cancel.isCancelled) return;
    _singleCancellations.remove(ruleId);
    setState(() {
      _results[ruleId] = update;
      _maybeAutoExpandFirstHit();
    });
    _notifyCache();
  }

  void _maybeAutoExpandFirstHit() {
    if (_autoExpandedFirstHit) return;
    final sorted = _sortedUpdates();
    for (final update in sorted) {
      if (update.status == StreamSourceProbeStatus.hit &&
          _relatedCount(update) > 0) {
        if (!_manuallyToggledRuleIds.contains(update.ruleId)) {
          _expandedRuleIds.add(update.ruleId);
        }
        _autoExpandedFirstHit = true;
        break;
      }
    }
  }

  List<StreamSourceProbeUpdate> _sortedUpdates() {
    final list = _results.values.toList(growable: false)
      ..sort((a, b) {
        final rank = _sourceRank(a).compareTo(_sourceRank(b));
        return rank != 0 ? rank : compareStreamSourceProbeUpdates(a, b);
      });
    return list;
  }

  void _toggleExpanded(String ruleId) {
    setState(() {
      _manuallyToggledRuleIds.add(ruleId);
      if (_expandedRuleIds.contains(ruleId)) {
        _expandedRuleIds.remove(ruleId);
      } else {
        _expandedRuleIds.add(ruleId);
      }
    });
  }

  void _handleSelectPlayItem(
    StreamSourceProbeUpdate update,
    int workIndex,
    StreamRuleSearchItem item, {
    bool openDetail = false,
  }) {
    if (widget.allowProbe?.call() == false || _routeRevision != _network.ruleNetworkRevision ||
        !identical(_results[update.ruleId], update)) {
      return;
    }
    final rule = widget.rules.where((r) => r.document.id == update.ruleId).singleOrNull;
    if (rule == null || rule.document.version != update.ruleVersion) return;
    final keyword = update.matchedKeyword?.trim();
    final fallbackKeyword = _activeKeywords.isNotEmpty
        ? _activeKeywords.first.trim()
        : widget.workTitle.trim();
    final effectiveKeyword = (keyword != null && keyword.isNotEmpty)
        ? keyword
        : fallbackKeyword;
    if (ModalRoute.of(context)?.isCurrent == false) return;
    _cancelAllInFlight();
    Navigator.of(context).pop();
    widget.onPlayItem(
      WorkSourceProbePlaySelection(
        ruleId: update.ruleId,
        ruleName: update.ruleName,
        keyword: effectiveKeyword,
        workIndex: workIndex,
        item: item,
        openDetail: openDetail,
        ruleNetworkRevision: _routeRevision,
        catalogRuleRevision: probe.catalogRuleRevision(rule),
      ),
    );
  }

  Future<void> _handleSetPreferred(String ruleId, String ruleName) async {
    final save = widget.onSetPreferredRule;
    if (save == null || !_canSave || widget.allowProbe?.call() == false) return;
    setState(() => _savingPreference = true);
    try {
      await save(ruleId, ruleName).timeout(const Duration(seconds: 30));
      if (!mounted || widget.allowProbe?.call() == false) return;
      _preferredRuleId = ruleId;
      _preferenceError = null;
    } catch (error) {
      if (mounted) _preferenceError = error is PreferenceIssue ? error.message : '未确认偏好保存结果，请重新打开核对';
    } finally {
      if (mounted) setState(() => _savingPreference = false);
    }
  }

  static String _ruleDisplayName(CompiledStreamRule rule) {
    final name = rule.document.name.trim();
    return name.isEmpty ? rule.document.id : name;
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final viewport = MediaQuery.sizeOf(context);
    final maxHeight = (viewport.height * 0.85).clamp(320.0, 680.0);
    final sorted = _sortedUpdates();
    final totalSources = widget.rules.length;
    final doneSources = sorted.where((item) => item.isDone).length;
    final totalItems = sorted.fold<int>(
      0,
      (sum, item) => sum + _relatedCount(item),
    );
    final isProbing = totalSources > 0 && doneSources < totalSources;

    final subtitle = isProbing
        ? '$totalSources 个来源 · $totalItems 个结果 · 检索中 $doneSources/$totalSources'
        : '$totalSources 个来源 · $totalItems 个结果';

    return Dialog(
      backgroundColor: tokens.surfaceColor.withValues(alpha: 0),
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minWidth: viewport.width < 560 ? 300 : 520,
          maxWidth: 560,
          maxHeight: maxHeight,
        ),
        child: Container(
          key: const ValueKey<String>('work-source-probe-sheet'),
          decoration: BoxDecoration(
            color: tokens.overlaySurfaceColor,
            borderRadius: VelaVisualTokensFlutterX.dialogRadius,
            border: tokens.overlayBorder,
            boxShadow: tokens.elevatedDropShadows,
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _buildHeader(tokens, subtitle, isProbing),
              if (_savingPreference || _preferenceError != null)
                Text(
                  _savingPreference ? '正在保存偏好…' : _preferenceError!,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: _savingPreference ? tokens.textSecondaryColor
                      : tokens.statusFg(kControlCenterWarning), fontSize: 12),
                ),
              _routeBar(tokens),
              _buildSearchBar(tokens),
              if (isProbing)
                LinearProgressIndicator(
                  minHeight: 2,
                  value: totalSources == 0 ? null : doneSources / totalSources,
                  color: tokens.accentColor,
                  backgroundColor: tokens.controlFillColor,
                )
              else
                Divider(height: 1, color: tokens.hairlineBorderColor),
              Flexible(
                child: sorted.isEmpty
                    ? _buildEmptyState(tokens)
                    : ListView.separated(
                        key: const ValueKey<String>('work-source-probe-list'),
                        shrinkWrap: true,
                        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                        itemCount: sorted.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 8),
                        itemBuilder: (context, index) {
                          return _buildSourceRow(tokens, sorted[index]);
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSearchBar(VelaVisualTokens tokens) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: Row(
        children: <Widget>[
          Expanded(
            child: SizedBox(
              height: 36,
              child: TextField(
                key: const ValueKey<String>('work-source-probe-search-input'),
                controller: _searchController,
                textInputAction: TextInputAction.search,
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => _submitManualSearch(),
                style: TextStyle(color: tokens.textPrimaryColor, fontSize: 13),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: '输入关键词重新检索源站…',
                  hintStyle: TextStyle(
                    color: tokens.textMutedColor,
                    fontSize: 12.5,
                  ),
                  filled: true,
                  fillColor: tokens.controlFillColor,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  prefixIcon: Icon(
                    Icons.search_rounded,
                    size: 16,
                    color: tokens.textSecondaryColor,
                  ),
                  prefixIconConstraints: const BoxConstraints(
                    minWidth: 32,
                    minHeight: 32,
                  ),
                  suffixIcon: _searchController.text.isEmpty
                      ? null
                      : IconButton(
                          key: const ValueKey<String>(
                            'work-source-probe-search-clear',
                          ),
                          tooltip: '清空关键词',
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: 28,
                            minHeight: 28,
                          ),
                          onPressed: () {
                            _searchController.clear();
                            _submitManualSearch();
                          },
                          icon: Icon(
                            Icons.close_rounded,
                            size: 15,
                            color: tokens.textSecondaryColor,
                          ),
                        ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                    borderSide: BorderSide(color: tokens.hairlineBorderColor),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                    borderSide: BorderSide(
                      color: tokens.accentColor.withValues(alpha: 0.72),
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            height: 36,
            child: FilledButton(
              key: const ValueKey<String>('work-source-probe-search-submit'),
              onPressed: _submitManualSearch,
              style: FilledButton.styleFrom(
                backgroundColor: tokens.actionAccentColor,
                foregroundColor: tokens.onActionAccentColor,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                shape: const RoundedRectangleBorder(
                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                ),
              ),
              child: const Text(
                '搜索',
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHeader(
    VelaVisualTokens tokens,
    String subtitle,
    bool isProbing,
  ) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 12, 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '播放来源',
                  style: TextStyle(
                    color: tokens.textPrimaryColor,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 3),
                Row(
                  children: <Widget>[
                    if (isProbing) ...<Widget>[
                      SizedBox(
                        width: 11,
                        height: 11,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.8,
                          color: tokens.accentColor,
                        ),
                      ),
                      const SizedBox(width: 6),
                    ],
                    Expanded(
                      child: Text(
                        subtitle,
                        key: const ValueKey<String>(
                          'work-source-probe-subtitle',
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          IconButton(
            key: const ValueKey<String>('work-source-probe-refresh'),
            tooltip: '重新检索',
            icon: const Icon(Icons.refresh_rounded, size: 19),
            color: tokens.textSecondaryColor,
            onPressed: _startProbeAll,
          ),
          IconButton(
            key: const ValueKey<String>('work-source-probe-close'),
            tooltip: '关闭',
            icon: const Icon(Icons.close_rounded, size: 19),
            color: tokens.textSecondaryColor,
            onPressed: () {
              _cancelAllInFlight();
              Navigator.of(context).pop();
            },
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState(VelaVisualTokens tokens) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 32),
      child: Text(
        '尚未启用任何在线播放来源规则，请先在播放来源设置中导入并启用规则。',
        textAlign: TextAlign.center,
        style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
      ),
    );
  }

  Widget _buildSourceRow(
    VelaVisualTokens tokens,
    StreamSourceProbeUpdate update,
  ) {
    final hasItems =
        update.status == StreamSourceProbeStatus.hit && update.items.isNotEmpty;
    final ranked = _ranked(update);
    final count = _relatedCount(update);
    final showNoise = _showUnrelated.contains(update.ruleId);
    final isExpanded = hasItems && _expandedRuleIds.contains(update.ruleId);
    final isPreferred = _preferredRuleId == update.ruleId;
    final badge = tokens.statusColors(tokens.accentColor);

    return Container(
      key: ValueKey<String>('work-source-probe-row-${update.ruleId}'),
      decoration: BoxDecoration(
        color: tokens.insetSurfaceColor,
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(
          color: count > 0
              ? tokens.accentColor.withValues(alpha: 0.28)
              : tokens.hairlineBorderColor,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          InkWell(
            key: ValueKey<String>('work-source-probe-header-${update.ruleId}'),
            onTap: hasItems ? () => _toggleExpanded(update.ruleId) : null,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Row(
                      children: <Widget>[
                        Flexible(
                          child: Text(
                            update.ruleName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: tokens.textPrimaryColor,
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        if (isPreferred) ...<Widget>[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1.5,
                            ),
                            decoration: BoxDecoration(
                              color: badge.bg,
                              borderRadius:
                                  VelaVisualTokensFlutterX.badgeRadius,
                            ),
                            child: Text(
                              '偏好',
                              style: TextStyle(
                                color: badge.fg,
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  _buildStatusBadge(tokens, update),
                  const SizedBox(width: 4),
                  Icon(
                    isExpanded
                        ? Icons.keyboard_arrow_up_rounded
                        : Icons.keyboard_arrow_down_rounded,
                    size: 18,
                    color: hasItems ? tokens.textSecondaryColor : tokens.textMutedColor,
                  ),
                  PopupMenuButton<_SourceRowMenuAction>(
                    key: ValueKey<String>(
                      'work-source-probe-menu-${update.ruleId}',
                    ),
                    tooltip: '更多操作',
                    icon: Icon(
                      Icons.more_horiz_rounded,
                      size: 18,
                      color: tokens.textSecondaryColor,
                    ),
                    color: tokens.surfaceColor,
                    onSelected: (action) {
                      if (action == _SourceRowMenuAction.setPreferred) {
                        unawaited(_handleSetPreferred(update.ruleId, update.ruleName));
                      } else {
                        final rule = widget.rules.where((r) => r.document.id == update.ruleId).singleOrNull;
                        if (rule != null && rule.document.version == update.ruleVersion) {
                          unawaited(_retrySingleRule(rule, update.priorityIndex));
                        }
                      }
                    },
                    itemBuilder: (_) => <PopupMenuEntry<_SourceRowMenuAction>>[
                      PopupMenuItem<_SourceRowMenuAction>(
                        value: _SourceRowMenuAction.setPreferred,
                        enabled: _canSave,
                        child: Text(
                          '设为本作品偏好来源',
                          style: TextStyle(color: !_canSave
                              ? tokens.textDisabledColor : tokens.textPrimaryColor, fontSize: 13),
                        ),
                      ),
                      PopupMenuItem<_SourceRowMenuAction>(
                        value: _SourceRowMenuAction.retryRule,
                        enabled: !_singleCancellations.containsKey(update.ruleId),
                        child: Text(
                          '重新检索该源',
                          style: TextStyle(color: _singleCancellations.containsKey(update.ruleId)
                              ? tokens.textDisabledColor : tokens.textPrimaryColor, fontSize: 13),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          if (isExpanded) ...<Widget>[
            Divider(height: 1, color: tokens.hairlineBorderColor),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  for (final match in ranked.take(count))
                    _buildWorkItemCard(tokens, update, match),
                  if (count > 0 && count < ranked.length)
                    TextButton(
                      style: tokens.workspaceActionStyle,
                      onPressed: () => setState(() {
                        if (showNoise) {
                          _showUnrelated.remove(update.ruleId);
                        } else {
                          _showUnrelated.add(update.ruleId);
                        }
                      }),
                      child: Text(
                        showNoise
                            ? '收起无关结果'
                            : '展开无关结果（${ranked.length - count}）',
                      ),
                    ),
                  if (count == 0 || showNoise)
                    for (final match in ranked.skip(count))
                      _buildWorkItemCard(tokens, update, match),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildStatusBadge(
    VelaVisualTokens tokens,
    StreamSourceProbeUpdate update,
  ) {
    switch (update.status) {
      case StreamSourceProbeStatus.hit:
        return Text(
          _relatedCount(update) == 0
              ? '仅无关结果（${update.items.length}）'
              : '${_relatedCount(update)} 个结果',
          style: TextStyle(
            color: tokens.statusFg(tokens.accentColor),
            fontSize: 12,
            fontWeight: FontWeight.w600,
          ),
        );
      case StreamSourceProbeStatus.probing:
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            SizedBox(
              width: 11,
              height: 11,
              child: CircularProgressIndicator(
                strokeWidth: 1.6,
                color: tokens.textSecondaryColor,
              ),
            ),
            const SizedBox(width: 5),
            Text(
              '检索中…',
              style: TextStyle(color: tokens.textSecondaryColor, fontSize: 12),
            ),
          ],
        );
      case StreamSourceProbeStatus.empty:
        return Text(
          '无结果',
          style: TextStyle(color: tokens.textMutedColor, fontSize: 12),
        );
      case StreamSourceProbeStatus.failed:
        final reason = update.failureReason?.trim();
        final label = (reason == null || reason.isEmpty)
            ? '检索失败'
            : '检索失败 · $reason';
        return ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 180),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: tokens.statusFg(kControlCenterWarning), fontSize: 12),
          ),
        );
    }
  }

  Widget _buildWorkItemCard(
    VelaVisualTokens tokens,
    StreamSourceProbeUpdate update,
    StreamSearchMatch match,
  ) {
    final workIndex = match.index;
    final item = update.items[workIndex];
    final reason = _reason(match);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: tokens.surfaceColor.withValues(alpha: 0.72),
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey<String>(
            'work-source-probe-item-${update.ruleId}-$workIndex',
          ),
          onTap: () => _handleSelectPlayItem(update, workIndex, item, openDetail: widget.allowOpenDetail),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              borderRadius: VelaVisualTokensFlutterX.controlRadius,
              border: Border.all(color: tokens.hairlineBorderColor),
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: tokens.textPrimaryColor,
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      if (reason != null)
                        Text(
                          '$reason · 点击手动选择',
                          style: TextStyle(
                            color: tokens.statusFg(kControlCenterWarning),
                            fontSize: 11.5,
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                GestureDetector(
                  onTap: () => _handleSelectPlayItem(update, workIndex, item),
                  child: Container(
                    key: ValueKey<String>(
                      'work-source-probe-play-${update.ruleId}-$workIndex',
                    ),
                    width: 28,
                    height: 28,
                    decoration: BoxDecoration(
                      color: tokens.accentColor,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      Icons.play_arrow_rounded,
                      size: 17,
                      color: tokens.onAccentColor,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
