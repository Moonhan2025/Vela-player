import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/foundation.dart' show ValueListenable;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:vela_core/vela_core.dart';

import '../../../app/playback_orchestrator/index.dart';
import '../../../media/bangumi/index.dart';
import '../../../config/index.dart' show VelaNetworkSettingsStore;
import '../../../app/stream_play/management_index.dart';
import '../../appearance_tokens_ext.dart';
import '../stream_discovery_view.dart';
import '../search/workspace_search_page.dart';
import '../stream_repository_binding.dart';
import '../stream_repository_view.dart';
import '../stream_rule_binding.dart';
import '../stream_rule_snapshot_worker.dart';
import '../stream_source_snapshot_binding.dart';
import '../series_guide_binding.dart';
import '../work_detail_view.dart';
import '../workspace_transition.dart';

import 'navigation.dart';
import 'session.dart';
import 'store.dart';

enum StreamWorkspaceDestination { discovery, rules }

/// Imperative bridge allowing the shell to open a subject directly inside an
/// embedded [StreamWorkspace] (even before its first mount) and route Escape.
final class StreamWorkspaceController {
  StreamWorkspaceController({this.onOpenIndex});
  final ValueChanged<WorkspaceSearchLocation>? onOpenIndex;
  void Function(BangumiSubjectCandidate subject)? _openSubjectHandler;
  bool Function()? _handleEscapeHandler;
  BangumiSubjectCandidate? _pendingSubject;
  StreamNavigationState? _host;
  StreamDiscoveryPageLoader? get loadSearch => _host?.loadSearch;
  Future<void> searchSources(String query, bool Function() current, VoidCallback selected) async {
    final host = _host;
    if (host != null && current()) await host.searchSources(query, current: current, selected: selected);
  }

  void openSubject(BangumiSubjectCandidate subject) {
    final handler = _openSubjectHandler;
    if (handler != null) {
      _pendingSubject = null;
      handler(subject);
    } else {
      _pendingSubject = subject;
    }
  }

  bool handleEscape() => _handleEscapeHandler?.call() ?? false;

  BangumiSubjectCandidate? _takePendingSubject() {
    final pending = _pendingSubject;
    _pendingSubject = null;
    return pending;
  }

  void _attach(StreamNavigationState host, {
    required void Function(BangumiSubjectCandidate subject) onOpenSubject,
    required bool Function() onHandleEscape,
  }) {
    _host = host;
    _openSubjectHandler = onOpenSubject;
    _handleEscapeHandler = onHandleEscape;
  }

  void _detach(void Function(BangumiSubjectCandidate subject) onOpenSubject) {
    if (_openSubjectHandler == onOpenSubject) {
      _openSubjectHandler = null;
      _host = null;
      _handleEscapeHandler = null;
    }
  }
}

class StreamWorkspace extends StatefulWidget {
  const StreamWorkspace({
    super.key,
    this.onClose,
    this.onWorkBack,
    this.embedded = false,
    this.controller,
    this.onOpenOnlineSources,
    this.onOpenIndex,
    this.initialDestination = StreamWorkspaceDestination.discovery,
    this.repositoryResolver,
    this.workspaceStore,
    this.storeFactory,
    this.pickRuleJsonFiles,
    this.onPlayRequest,
    this.localBinding,
    this.fallbackDetailEpisodeKey,
    this.onPlayIntent,
    this.onPlayLocalTarget,
    this.onPlaybackVerified,
    this.initialDiscoverySection = StreamDiscoverySection.currentSeason,
    this.initialSearchQuery,
    this.repositoryFetcher,
    this.repositoryCapabilities = const StreamRepositoryCapabilities.standard(),
    this.pasteDirectRuleText,
    this.shareEntry,
    this.clock,
    this.webViewChallengeListenable,
    this.onOpenWebViewChallenge,
    this.onCancelWebViewChallenge,
    this.playPhaseListenable,
    this.onCancelPlayPhase,
    this.onFavoritesChanged,
    this.returnRefreshListenable,
    this.sourceProbePool,
    this.topSafeInset = 0.0,
    this.leftSafeInset = 0.0,
  });

  final VoidCallback? onClose;
  final VoidCallback? onWorkBack;
  final bool embedded;
  final StreamWorkspaceController? controller;
  final VoidCallback? onOpenOnlineSources;
  final ValueChanged<WorkspaceSearchLocation>? onOpenIndex;
  final StreamWorkspaceDestination initialDestination;
  final WorkspaceRepositoryResolver? repositoryResolver;
  final StreamWorkspaceStore? workspaceStore;
  final BangumiDiscoveryStore Function()? storeFactory;
  final Future<List<String>?> Function()? pickRuleJsonFiles;
  final ValueChanged<WorkPlayRequest>? onPlayRequest;
  final StreamLocalBinding? localBinding;
  /// Standalone offline detail consumers use epN links. The player shell
  /// supplies its work-scoped key so browsing and direct play share history.
  final String Function(String workId, int? season, int number)? fallbackDetailEpisodeKey;
  final Future<void> Function(StreamPlayIntent intent)? onPlayIntent;
  final Future<void> Function(StreamLocalPlaybackTarget target)?
  onPlayLocalTarget;
  final VoidCallback? onPlaybackVerified;
  final StreamDiscoverySection initialDiscoverySection;
  final String? initialSearchQuery;
  final StreamRepositoryFetcher? repositoryFetcher;
  final StreamRepositoryCapabilities repositoryCapabilities;
  final Future<String?> Function()? pasteDirectRuleText;
  final ValueChanged<String>? shareEntry;
  final DateTime Function()? clock;
  final ValueListenable<WebViewChallengeEvent?>? webViewChallengeListenable;
  final VoidCallback? onOpenWebViewChallenge;
  final VoidCallback? onCancelWebViewChallenge;
  final ValueListenable<StreamPlayPhaseState?>? playPhaseListenable;
  final VoidCallback? onCancelPlayPhase;
  final VoidCallback? onFavoritesChanged;
  final ValueListenable<int>? returnRefreshListenable;
  final StreamSourceProbePool? sourceProbePool;
  final double topSafeInset, leftSafeInset;

  @override
  State<StreamWorkspace> createState() => _StreamWorkspaceState();
}

class _StreamWorkspaceState extends StreamNavigationState {
  final _network = VelaNetworkSettingsStore.instance;

  @override
  BangumiDiscoveryStore get store {
    final first = storeInstance == null;
    final result = super.store;
    if (first) result.memoryChanges.addListener(_scopeChanged);
    return result;
  }

  late int _ruleRevision;

  void _scopeChanged() {
    if (!mounted) return;
    if (_network.ruleNetworkRevision != _ruleRevision) {
      _ruleRevision = _network.ruleNetworkRevision;
      invalidateRuleRoute();
    }
    final model = workModel;
    if (model == null || model.networkScope == store.scope) return;
    selectedWorkChapterKey = null;
    final old = activeSubject;
    if (old != null && old.id > 0) {
      // Keep navigation identity, discard old cover and episode-count evidence.
      activeSubject = BangumiSubjectCandidate(
        id: old.id, name: old.name, nameCn: old.nameCn, type: old.type,
      );
    }
    retryWorkLoading();
  }

  @override
  void initState() {
    super.initState();
    _ruleRevision = _network.ruleNetworkRevision;
    _network.revisionChanges.addListener(_scopeChanged);
    BangumiDiscoveryCache.changes.addListener(_scopeChanged);
    pane = widget.initialDestination == StreamWorkspaceDestination.rules
        ? StreamPane.rules
        : StreamPane.discovery;
    rulesBuilt = pane == StreamPane.rules;
    webViewChallenge = widget.webViewChallengeListenable?.value;
    playPhase = widget.playPhaseListenable?.value;
    widget.webViewChallengeListenable?.addListener(_onWebViewChallengeChanged);
    widget.playPhaseListenable?.addListener(_onPlayPhaseChanged);
    widget.returnRefreshListenable?.addListener(_onPlaybackReturnRefresh);
    widget.controller?._attach(this,
      onOpenSubject: openSubject,
      onHandleEscape: _handleEscape,
    );
    final pendingSubject = widget.controller?._takePendingSubject();
    if (pendingSubject != null) openSubject(pendingSubject, notify: false);
    if (widget.workspaceStore != null || widget.repositoryResolver != null) {
      unawaited(loadLocalState());
    }
  }

  @override
  void didUpdateWidget(covariant StreamWorkspace oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller?._detach(openSubject);
      widget.controller?._attach(this,
        onOpenSubject: openSubject,
        onHandleEscape: _handleEscape,
      );
      final pendingSubject = widget.controller?._takePendingSubject();
      if (pendingSubject != null) {
        openSubject(pendingSubject);
      }
    }
    if (oldWidget.webViewChallengeListenable !=
        widget.webViewChallengeListenable) {
      oldWidget.webViewChallengeListenable?.removeListener(
        _onWebViewChallengeChanged,
      );
      widget.webViewChallengeListenable?.addListener(
        _onWebViewChallengeChanged,
      );
      _onWebViewChallengeChanged();
    }
    if (oldWidget.playPhaseListenable != widget.playPhaseListenable) {
      oldWidget.playPhaseListenable?.removeListener(_onPlayPhaseChanged);
      widget.playPhaseListenable?.addListener(_onPlayPhaseChanged);
      _onPlayPhaseChanged();
    }
    if (oldWidget.returnRefreshListenable != widget.returnRefreshListenable) {
      oldWidget.returnRefreshListenable?.removeListener(
        _onPlaybackReturnRefresh,
      );
      widget.returnRefreshListenable?.addListener(_onPlaybackReturnRefresh);
    }
  }

  bool _handleEscape() {
    if (!mounted) return false;
    if (seriesGuideOpen) {
      closeSeriesGuide();
      return true;
    }
    if (pane == StreamPane.work) {
      backFromWork();
      return true;
    }
    if (pane == StreamPane.rules && rulesReturn != null) {
      backFromRules();
      return true;
    }
    return false;
  }

  bool _active = true;
  bool _refreshPending = false;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final active = TickerMode.valuesOf(context).enabled;
    if (active == _active) return;
    _active = active;
    if (!active) return;
    _onPlayPhaseChanged();
    _onWebViewChallengeChanged();
    if (_refreshPending) {
      _refreshPending = false;
      _onPlaybackReturnRefresh();
    }
  }

  void _onPlaybackReturnRefresh() {
    if (!_active) {
      _refreshPending = true;
      return;
    }
    if (!mounted || pane != StreamPane.work) return;
    final subject = activeSubject;
    final model = workModel;
    if (subject == null || model == null) return;
    final generation = workGeneration;
    cancelGraph();
    workAbort?.complete();
    final abort = Completer<void>();
    workAbort = abort;
    unawaited(
      loadWorkDetail(
        subject,
        generation,
        abort,
        selectedChapterKey: selectedWorkChapterKey ?? model.selectedChapterKey,
      ),
    );
  }

  void _onWebViewChallengeChanged() {
    if (!_active) return;
    final event = widget.webViewChallengeListenable?.value;
    if (!mounted) return;
    if (event?.sessionId == webViewChallenge?.sessionId &&
        event?.url == webViewChallenge?.url) {
      return;
    }
    webViewChallenge = event;
    final current = workModel;
    if (current == null) return;
    setState(() {
      workModel = copyWorkModel(
        current,
        challenge: _challengeViewData(event),
        clearChallenge: event == null,
      );
    });
  }

  void _onPlayPhaseChanged() {
    if (!_active) return;
    final next = widget.playPhaseListenable?.value;
    if (!mounted || next == playPhase) return;
    setState(() => playPhase = next);
  }

  WorkChallengeViewData? _challengeViewData(WebViewChallengeEvent? event) {
    if (event == null) return null;
    return WorkChallengeViewData(
      sessionId: event.sessionId,
      url: event.url?.toString() ?? '',
    );
  }

  @override
  void dispose() {
    _network.revisionChanges.removeListener(_scopeChanged);
    BangumiDiscoveryCache.changes.removeListener(_scopeChanged);
    storeInstance?.memoryChanges.removeListener(_scopeChanged);
    _rawCache.dispose();
    snapshotBinding?.cache.dispose();
    unawaited(_diagnosticSession.dispose());
    widget.controller?._detach(openSubject);
    widget.webViewChallengeListenable?.removeListener(
      _onWebViewChallengeChanged,
    );
    widget.playPhaseListenable?.removeListener(_onPlayPhaseChanged);
    widget.returnRefreshListenable?.removeListener(_onPlaybackReturnRefresh);
    cancelGraph();
    workAbort?.complete();
    workAbort = null;
    pendingWorkImportRequest = null;
    armedAutoContinue = null;
    completePendingRuleImport(WorkSourceImportOutcome.cancelled);
    storeInstance?.client.close();
    super.dispose();
  }

  Widget _buildWorkPane() {
    final model = workModel;
    if (model == null) return const SizedBox.shrink();
    return WorkDetailView(
      leftSafeInset: widget.leftSafeInset,
      onOpenRelatedSubject: openSubject,
      onShowRelations: showRelations,
      key: ValueKey<String>('stream-work-${model.workId}-${model.generation}'),
      model: model,
      expectedEpisodeCount: activeSubject?.episodeCount,
      onBack: backFromWork,
      playPhase: playPhase,
      onCancelPlayPhase: widget.onCancelPlayPhase,
      onPlayChapter: (request) {
        if (model.networkScope != store.scope || request.generation != workGeneration) return;
        final external = widget.onPlayRequest;
        if (external != null) {
          external(request);
          return;
        }
        unawaited(handleWorkPlay(request));
      },
      onSourceModeChanged: (mode) {
        final current = workModel;
        if (current == null) return;
        setState(() => workModel = copyWorkModel(current, sourceMode: mode));
      },
      onFavoriteChanged: (activeSubject?.id ?? 0) > 0
          ? onWorkFavoriteChanged
          : null,
      onOpenSeriesGuide: (activeSubject?.id ?? 0) > 0 ? openSeriesGuide : null,
      onIntentChanged: (intent) {
        selectedWorkChapterKey = intent.chapterKey;
      },
      onAddPlaySource: handleAddPlaySource,
      onCancelLoading: model.isLoading ? cancelWorkLoading : null,
      onRetryLoading: model.failureMessage != null && activeSubject != null
          ? retryWorkLoading
          : null,
      onOpenChallengeWindow: widget.onOpenWebViewChallenge,
      onCancelChallenge: widget.onCancelWebViewChallenge,
      enabledOnlineSourceCount: enabledOnlineSourceCount,
      onOpenSourceProbeSheet: openWorkSourceProbeSheet,
    );
  }

  String _sourcesTabLabel(SourcesTab tab) => switch (tab) {
    SourcesTab.local => '本地规则',
    SourcesTab.discover => '发现来源',
    SourcesTab.installed => '已安装',
    SourcesTab.manage => '管理仓库',
  };

  StreamRepositoryTab _repositoryTabFor(SourcesTab tab) => switch (tab) {
    SourcesTab.local => StreamRepositoryTab.discover,
    SourcesTab.discover => StreamRepositoryTab.discover,
    SourcesTab.installed => StreamRepositoryTab.installed,
    SourcesTab.manage => StreamRepositoryTab.manage,
  };

  final _diagnosticSession = StreamRuleDiagnosticSession();

  Future<void> _runRuleDiagnostic(
    StreamRuleStoredRule stored,
    StreamRuleDiagnosticInput input,
    StreamRuleDiagnosticProgress onProgress,
  ) async {
    await _diagnosticSession.run(stored.compiled, input, onProgress);
  }

  final _rawCache = RuleSnapshotCache();
  RuleSnapshotCache get _cache => snapshotBinding?.cache ?? _rawCache;
  @override
  Future<String?> readRuleSnapshotString() async {
    final raw = await super.readRuleSnapshotString();
    if (raw != null && mounted && _cache.lookup(raw) == null) {
      await _cache.load(raw, virtualTime: StreamRuleBindingController.usesVirtualTime);
    }
    return raw;
  }

  @override
  StreamRuleBindingSnapshot cachedRuleSnapshot(String? raw) => raw == null
      ? StreamRuleBindingSnapshot.empty()
      : (_cache.lookup(raw)?.top ?? StreamRuleBindingSnapshot.parseSnapshot(raw));

  @override
  StreamSourceSnapshotAggregate cachedRuleAggregate(String? raw) => raw == null
      ? StreamSourceSnapshotAggregate.empty()
      : (_cache.lookup(raw)?.aggregate ?? StreamSourceSnapshotCodec.decode(raw));

  Widget? _localPane;
  Widget? _repositoryPane;
  Widget _retain(bool active, Widget child) => Offstage(
    key: child.key,
    offstage: !active,
    child: TickerMode(
      enabled: active,
      child: ExcludeFocus(excluding: !active, child: child),
    ),
  );

  Widget _buildRulesPane() {
    final local = sourcesTab == SourcesTab.local;
    final active = pane == StreamPane.rules && _active;
    final tokens = VelaAppearanceScope.of(context);
    final showRulesHeader =
        !widget.embedded ||
        widget.initialDestination != StreamWorkspaceDestination.rules ||
        rulesReturn != null;
    return Column(
      children: <Widget>[
        if (showRulesHeader)
          _StreamPaneHeader(
            paneKey: 'stream-workspace-back-rules',
            title: '播放来源设置',
            onBack: backFromRules,
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
          child: SourceTabStrip(
            index: sourcesTab.index,
            children: <Widget>[
              for (final tab in SourcesTab.values)
                ChoiceChip(
                  key: ValueKey<String>('stream-sources-tab-${tab.name}'),
                  label: Text(_sourcesTabLabel(tab)),
                  labelStyle: TextStyle(
                    color: sourcesTab == tab
                        ? (tokens.isLight ? tokens.accentTextColor : tokens.focusRingColor)
                        : tokens.textSecondaryColor,
                    fontWeight: FontWeight.w600, fontSize: VelaTypographyTokens.body,
                  ),
                  selected: sourcesTab == tab, showCheckmark: false,
                  color: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.hovered) && !s.contains(WidgetState.selected) ? tokens.controlHoverFillColor : Colors.transparent),
                  surfaceTintColor: Colors.transparent, shadowColor: Colors.transparent,
                  backgroundColor: Colors.transparent, selectedColor: Colors.transparent,
                  elevation: 0, pressElevation: 0, side: BorderSide.none,
                  chipAnimationStyle: ChipAnimationStyle(
                    selectAnimation: AnimationStyle.noAnimation,
                    avatarDrawerAnimation: AnimationStyle.noAnimation,
                  ),
                  onSelected: (_) {
                    if (sourcesTab != tab) setState(() => sourcesTab = tab);
                  },
                ),
            ],
          ),
        ),
        Expanded(
          child: WorkspaceEntrance(
            identity: sourcesTab,
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (_localPane != null || local)
                  _retain(
                    active && local,
                    _localPane != null && !(active && local)
                        ? _localPane!
                        : (_localPane = KeyedSubtree(
                            key: ValueKey<String>(
                              'stream-rules-rev-$rulesViewRevision',
                            ),
                            child: StreamRuleBindingView(
                              key: const ValueKey<String>(
                                'stream-workspace-rules',
                              ),
                              workspaceCache: _cache,
                              readSnapshot: readRuleSnapshotString,
                              writeSnapshot: (raw) async {
                                final saved = await writeRuleSnapshotString(
                                  raw,
                                );
                                if (saved && mounted) repositoryViewRevision++;
                                return saved;
                              },
                              onPickJsonFiles: widget.pickRuleJsonFiles,
                              onEnabledSourcesChanged: (_) =>
                                  unawaited(refreshConfiguredSources()),
                              onImportResult: (saved) {
                                if (saved) {
                                  unawaited(refreshConfiguredSources());
                                }
                              },
                              onRunRuleDiagnostic: _runRuleDiagnostic,
                              clock: widget.clock,
                            ),
                          )),
                  ),
                if (_repositoryPane != null || !local)
                  _retain(
                    active && !local,
                    _repositoryPane != null && !(active && !local)
                        ? _repositoryPane!
                        : (_repositoryPane = KeyedSubtree(
                            key: ValueKey<String>(
                              'stream-repository-$repositoryViewRevision',
                            ),
                            child: StreamRepositoryBindingView(
                              key: const ValueKey<String>(
                                'stream-workspace-repository',
                              ),
                              repositoryResolver: resolveRepo,
                              onSaved: () => rulesViewRevision++,
                              onMissingSourceCancelledChanged: onMissingSourceCancelledChanged,
                              repositoryFetcher: widget.repositoryFetcher,
                              repositoryCapabilities:
                                  widget.repositoryCapabilities,
                              pickDirectRuleFiles:
                                  widget.pickRuleJsonFiles == null
                                  ? null
                                  : () async {
                                      final payloads = await widget
                                          .pickRuleJsonFiles!
                                          .call();
                                      return payloads
                                          ?.map(normalizeDirectRuleText)
                                          .toList(growable: false);
                                    },
                              pasteDirectRuleText:
                                  widget.pasteDirectRuleText == null
                                  ? null
                                  : () async {
                                      final text = await widget
                                          .pasteDirectRuleText!
                                          .call();
                                      return text == null
                                          ? null
                                          : normalizeDirectRuleText(text);
                                    },
                              shareEntry: widget.shareEntry,
                              onContinueOriginalIntent: onRepositoryContinueIntent,
                              clock: widget.clock,
                              initialTab: _repositoryTabFor(sourcesTab),
                              onTabChanged: (tab) => setState(() {
                                sourcesTab = SourcesTab.values.byName(tab.name);
                              }),
                            ),
                          )),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    discoveryBuilt |= _active && pane == StreamPane.discovery;
    final model = workModel;
    final warning = Color(VelaAccentPalette.amberGold.primaryArgb);
    final insets = EdgeInsets.only(left: widget.leftSafeInset, top: widget.topSafeInset);
    return Material(
      color: widget.embedded
          ? tokens.canvasColor.withValues(alpha: 0)
          : tokens.stageMaskColor,
      child: tokens.workspaceActions(Stack(
        fit: StackFit.expand,
        children: <Widget>[
          if (discoveryBuilt)
            _retain(
              pane == StreamPane.discovery,
              WorkspaceEntrance(
                identity: StreamPane.discovery,
                child: Padding(
                  padding: insets,
                  child: StreamDiscoveryView(
                    key: const ValueKey<String>('stream-discovery-view'),
                    onOpenSubject: openSubject,
                    onManageSources:
                        widget.onOpenOnlineSources ??
                        () => openRules(
                          returnTo: StreamPane.discovery,
                          tab: SourcesTab.discover,
                        ),
                    onBack: widget.embedded ? null : widget.onClose,
                    loadCurrentSeason: loadCurrentSeason,
                    loadCalendar: loadCalendar,
                    loadPopular: loadPopular,
                    loadFavorites: loadFavorites,
                    loadSearch: loadSearch,
                    onOpenIndex: widget.onOpenIndex ?? widget.controller?.onOpenIndex,
                    favoriteIds: favoriteIds,
                    onToggleFavorite: onDiscoveryToggleFavorite,
                    hasConfiguredSources: hasConfiguredSources,
                    initialSection: widget.initialDiscoverySection,
                    initialSearchQuery: widget.initialSearchQuery,
                  ),
                ),
              ),
            ),
          if (workBuilt && workModel != null)
            _retain(
              pane == StreamPane.work,
              WorkspaceEntrance(
                identity: workModel!.workId,
                child: _buildWorkPane(),
              ),
            ),
          if (rulesBuilt)
            _retain(
              pane == StreamPane.rules,
              WorkspaceEntrance(
                identity: StreamPane.rules,
                child: Padding(
                  padding: insets,
                  child: _buildRulesPane(),
                ),
              ),
            ),
          if (pane == StreamPane.work && failedVerification?.generation == workGeneration)
            Positioned(
              right: 24,
              bottom: 24,
              child: FilledButton.icon(
                key: const ValueKey('stream-verify-failed-source'),
                onPressed: failedVerification!.open,
                icon: const Icon(Icons.verified_user_outlined),
                label: const Text('手动验证受限来源'),
              ),
            ),
          if (notice != null)
            Positioned(
              top: 44,
              right: 24,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Container(
                  key: const ValueKey<String>('stream-workspace-notice'),
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                  decoration: BoxDecoration(
                    color: tokens.statusBg(warning),
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                    border: Border.all(color: tokens.statusBorder(warning)),
                    boxShadow: tokens.cardDropShadows,
                  ),
                  child: Text(
                    notice!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: tokens.statusFg(warning),
                      fontSize: VelaTypographyTokens.label,
                    ),
                  ),
                ),
              ),
            ),
          if (seriesGuideOpen && seriesGuideRepository != null && seriesGuideWorkId != null)
            Positioned.fill(
              left: widget.leftSafeInset,
              child: Builder(builder: (entry) => SeriesGuideProductionView.forWork(
                key: const ValueKey<String>('stream-workspace-series-guide'),
                workId: seriesGuideWorkId!,
                currentWork: () => entry.mounted && _active && seriesGuideOpen &&
                    pane == StreamPane.work && identical(model, workModel) &&
                    model != null && model.generation == workGeneration &&
                    model.networkScope == store.scope ? model : null,
                repository: seriesGuideRepository!,
                bangumiStore: store,
                onOpenChapter: handleGuideOpenChapter,
                onOpenWork: handleGuideOpenWork,
                onClose: closeSeriesGuide,
              )),
            ),
        ],
      )),
    );
  }
}

class _StreamPaneHeader extends StatelessWidget {
  const _StreamPaneHeader({
    required this.paneKey,
    required this.title,
    required this.onBack,
  });

  final String paneKey;
  final String title;
  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: tokens.surfaceColor,
        border: Border(bottom: BorderSide(color: tokens.hairlineBorderColor)),
      ),
      child: Row(
        children: <Widget>[
          TextButton.icon(
            key: ValueKey<String>(paneKey),
            onPressed: onBack,
            icon: const Icon(Icons.arrow_back_rounded, size: 18),
            label: const Text('返回'),
            style: TextButton.styleFrom(foregroundColor: tokens.textSecondaryColor),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: tokens.textPrimaryColor,
                fontSize: VelaTypographyTokens.title,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Keep chip widths and wrapping under text scaling. Paint the moving accent
/// from the actual chip bounds, without measuring in a post-frame callback.
class SourceTabStrip extends StatelessWidget {
  const SourceTabStrip({
    super.key,
    required this.index,
    required this.children,
  });
  final int index;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final disabled = workspaceMotionDisabled(context);
    final color = VelaAppearanceScope.of(context).controlActiveFillColor;
    return Theme(data: Theme.of(context).copyWith(canvasColor: Colors.transparent), child: TweenAnimationBuilder<double>(
      key: ValueKey(disabled),
      tween: Tween(end: index.toDouble()),
      curve: Curves.easeOutCubic,
      duration: disabled ? Duration.zero : const Duration(milliseconds: 180),
      child: Wrap(spacing: 8, runSpacing: 8, children: children),
      builder: (context, position, child) =>
          _SourceIndicator(position, color, child!),
    ));
  }
}

class _SourceIndicator extends SingleChildRenderObjectWidget {
  const _SourceIndicator(this.position, this.color, Widget child)
    : super(child: child);
  final double position;
  final Color color;

  @override
  RenderProxyBox createRenderObject(BuildContext context) =>
      _SourcePaint(position, color);

  @override
  void updateRenderObject(BuildContext context, _SourcePaint renderObject) {
    renderObject
      ..position = position
      ..color = color
      ..markNeedsPaint();
  }
}

class _SourcePaint extends RenderProxyBox {
  _SourcePaint(this.position, this.color);
  double position;
  Color color;

  @override
  void paint(PaintingContext context, Offset offset) {
    final wrap = child! as RenderWrap;
    final items = wrap.getChildrenAsList();
    Rect bounds(int index) {
      final item = items[index];
      final origin = (item.parentData! as BoxParentData).offset;
      return (offset + origin) & item.size;
    }

    final rect = Rect.lerp(
      bounds(position.floor()),
      bounds(position.ceil()),
      position % 1,
    )!;
    context.canvas.drawRRect(
      RRect.fromRectAndRadius(
        rect.deflate(2),
        const Radius.circular(VelaVisualTokens.radiusControl),
      ),
      Paint()..color = color,
    );
    super.paint(context, offset);
  }
}
