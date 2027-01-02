import 'dart:async';
import 'dart:io' show File;

import 'package:flutter/foundation.dart' show ValueListenable;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../app/playback_orchestrator/index.dart';
import 'appearance_tokens_ext.dart';
import 'chromatic_mist_background.dart';
import 'empty_stage_home.dart';
import 'vela_micro_widgets.dart' show VelaFocusableButton;
import 'shell/workspace_shell_coordinator.dart';
import 'shell/shell_command_palette_helper.dart';
import 'shell/shell_stream_palette.dart';
import 'workspace/history/history_sections.dart';
import 'workspace/history/history_thumbnail.dart';
import 'workspace/history/workspace_history_page.dart';
import 'workspace/search/workspace_search_page.dart';
import 'workspace/package_review_binding.dart';
import 'workspace/workspace.dart';
import 'workspace/workspace_transition.dart';

/// Keep the legacy shelf for recent files until a workspace source exists.
class HomeLandingSlot extends StatelessWidget {
  const HomeLandingSlot({
    super.key,
    required this.controller,
    required this.appearance,
    required this.thumbnails,
    required this.brandMarkKey,
    required this.hideBrandMark,
    required this.onOpenControlCenter,
    this.ambientTintArgb,
    this.workspaceCoordinator,
    this.standalone = false,
    this.onImportTap,
    this.onOpenCommandPalette,
    this.onOpenDiscoverySubject,
    this.onlineSourcesBuilder,
    this.searchActions, this.blocked = false,
  });

  final VelaPlayerController controller;
  final ValueListenable<AppearancePreferences> appearance;
  final ValueListenable<Map<String, File>> thumbnails;
  final GlobalKey brandMarkKey;
  final bool hideBrandMark;
  final VoidCallback onOpenControlCenter;
  final ValueListenable<int?>? ambientTintArgb;
  final WorkspaceShellCoordinator? workspaceCoordinator;
  final bool standalone;
  final VoidCallback? onImportTap;
  final VoidCallback? onOpenCommandPalette;
  final ValueChanged<BangumiSubjectCandidate>? onOpenDiscoverySubject;
  final WidgetBuilder? onlineSourcesBuilder;
  final ShellSearchActions? searchActions;
  final bool blocked;

  Future<void> _addLocalDirectory(WorkspaceShellCoordinator ws) async {
    ws.selectSourcesSegment(WorkspaceSourcesSegment.local);
    ws.selectTab(WorkspaceTab.sources);
    try {
      final directory = await ws.pickLocalDirectory();
      if (directory == null || directory.trim().isEmpty) return;
      final name = p.basename(directory);
      await ws.saveEndpointDraft(
        WorkspaceSourceDraft(
          protocol: MediaSourceProtocol.localDirectory,
          displayName: name.isEmpty ? '本地目录' : name,
          location: directory,
        ),
      );
    } catch (_) {
      controller.pushToast('添加本地目录失败，请在片源页重试');
    }
  }

  Future<void> _openPackageReview(BuildContext context, WorkspaceSeriesCardModel card) async {
    try {
      final repository = await WorkspacePackageReview.open(controller.workspaceLibrary);
      if (repository == null) {
        controller.pushToast('整理资源包需要本地片库');
        return;
      }
      final selection = await repository.readCatalogSnapshot((view) async {
        final series = await view.series();
        final endpoints = await view.endpoints();
        final sources = await view.sourceItems();
        final overrides = await view.overrides();
        final engine = IdentityResolutionEngine(overrides);
        final rootId = engine.resolveSeries(card.canonicalId);
        LibrarySeriesRecord? record;
        for (final item in series) {
          if (item.canonicalId == rootId || item.canonicalId == card.canonicalId) {
            record = item;
            break;
          }
        }
        final workId = record?.canonicalId ?? rootId;
        final endpointsById = <String, MediaSourceEndpoint>{
          for (final endpoint in endpoints) endpoint.endpointId: endpoint,
        };
        final seriesIds = <String>{card.canonicalId, rootId, workId};
        SourceItemRef? picked;
        MediaSourceEndpoint? pickedEndpoint;
        for (final source in sources) {
          final rawSeries = source.seriesCanonicalId;
          final resolvesToRoot = rawSeries != null && engine.resolveSeries(rawSeries) == rootId;
          if (!seriesIds.contains(rawSeries) && !resolvesToRoot) continue;
          final locator = source.locator?.trim();
          if (source.kind != MediaSourceKind.localFile || locator == null || locator.isEmpty) {
            continue;
          }
          final endpoint = endpointsById[source.endpointId];
          if (endpoint == null) continue;
          if (rawSeries != null) seriesIds.add(rawSeries);
          picked ??= source;
          pickedEndpoint ??= endpoint;
        }
        if (picked == null || pickedEndpoint == null) return null;
        final locator = picked.locator!.trim();
        return PackageReviewPackageSelection.fromWorkspace(
          workId: workId,
          workTitle: record?.displayTitle ?? card.title,
          endpointId: pickedEndpoint.endpointId,
          packageDirectory: p.dirname(locator),
          seriesCanonicalIds: seriesIds,
        );
      });
      if (selection == null) {
        controller.pushToast('未找到该番剧的本地媒体目录');
        return;
      }
      final binding = PackageReviewBinding.workspace(controller.workspaceLibrary);
      final preview = await binding.loadPreview(selection);
      if (!context.mounted) return;
      await showPackageReviewDialog(
        context,
        binding: binding,
        selection: selection,
        preview: preview,
      );
    } catch (_) {
      controller.pushToast('资源包整理预览失败，请稍后重试');
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<AppearancePreferences>(
      valueListenable: appearance,
      builder: (context, prefs, _) {
        final ws = workspaceCoordinator;
        if (ws == null) return _buildLegacyEmptyHome(prefs);
        void show(String id, BangumiSubjectCandidate? subject, {bool play = false}) {
          if (subject == null) return unawaited(play ? ws.playSeries(id) : ws.openSeriesDrawer(id));
          final recent = play ? ws.continueItems.where((c) => c.isOnlineOnly &&
              c.seriesCanonicalId == id).singleOrNull?.onlineRecent : null;
          if (recent != null && controller.recentWatch.contains(recent)) {
            return unawaited(controller.openRecentEntry(recent));
          }
          onOpenDiscoverySubject?.call(subject);
        }
        void details(WorkspaceSeriesCardModel item) => show(item.canonicalId, item.discoverySubject);
        ws.onOpenDiscoverySubject = onOpenDiscoverySubject;
        return ListenableBuilder(
          listenable: ws,
          builder: (context, _) {
            final page = ws.navigation.page;
            if (page == null && ((standalone && ws.activeTab != WorkspaceTab.discovery) ||
                (ws.activeTab == WorkspaceTab.home && ws.isCatalogEmpty &&
                 ws.heroItems.isEmpty && controller.recentWatch.isNotEmpty))) {
              return _buildLegacyEmptyHome(prefs);
            }
            final inheritedScope = context
                .dependOnInheritedWidgetOfExactType<VelaAppearanceScope>();
            final tokens =
                inheritedScope?.tokens ??
                resolveLiveVelaVisualTokens(
                  context,
                  prefs,
                  runtimePreferences: controller.runtimePreferencesListenable.value,
                );
            final isSidebar = prefs.navLayout == WorkspaceNavLayout.sidebar;
            final topInset = isSidebar
                ? WorkspaceWindowChromeStrip.barHeight
                : (prefs.minimalHideTopBar ? 0.0 : WorkspaceTopBar.barHeight);
            // A saved source may still be awaiting its first scan. Show the
            // library's empty view until there are cards for the home feed.
            final awaitingCards =
                !ws.isCatalogEmpty &&
                ws.libraryItems.isEmpty &&
                ws.continueItems.isEmpty &&
                ws.heroItems.isEmpty;
            final content = page != null ? const SizedBox.shrink() : switch (ws.activeTab) {
              WorkspaceTab.home when !awaitingCards => WorkspaceHomeView(
                immersive: isSidebar,
                leadingInset: isSidebar ? WorkspaceSidebar.barWidth : 0.0,
                brandMarkKey: brandMarkKey,
                hideBrandMark: hideBrandMark,
                onOpenLocalVideo: onImportTap,
                onAddLocalDirectory: () => unawaited(_addLocalDirectory(ws)),
                onConnectMediaLibrary: () {
                  ws.selectSourcesSegment(WorkspaceSourcesSegment.local);
                  ws.selectTab(WorkspaceTab.sources);
                },
                onOpenCommandPalette: onOpenCommandPalette,
                layoutMode: prefs.homeLayoutMode,
                backgroundTexture: prefs.backgroundTexture,
                ambientTintEnabled: prefs.effectiveHomeAmbientTint,
                continueItems: ws.continueItems,
                libraryItems: ws.libraryItems,
                heroItems: ws.heroItems,
                selectedHeroIndex: ws.selectedHeroIndex,
                onSelectHeroIndex: ws.selectHeroIndex,
                onPlayContinue: (c) => show(c.seriesCanonicalId,
                    c.isOnlineOnly ? c.discoverySubject : null, play: true),
                onOpenContinueDrawer: (c) => show(c.seriesCanonicalId, c.discoverySubject),
                onPlaySeries: details,
                onOpenSeriesDrawer: details,
                onPlayHero: (c) => show(c.seriesCanonicalId,
                    c.isOnlineOnly ? c.discoverySubject : null, play: true),
                onOpenHeroDrawer: (c) => show(c.seriesCanonicalId, c.discoverySubject),
                onRetryUnavailable: (item) => unawaited(ws.retryUnavailableSeries(item)),
                onHistory: () => unawaited(ws.showHistory(context)),
                onViewAllLibrary: () => ws.selectTab(WorkspaceTab.library),
                onImportTap: onImportTap,
                onOpenSourcesTap: () => ws.selectTab(WorkspaceTab.sources),
                heroBackdropBuilder: controller.workspaceLibrary.heroBackdropBuilder,
              ),
              WorkspaceTab.discovery => const SizedBox.shrink(
                key: ValueKey<String>('workspace-discovery-slot-placeholder'),
              ),
              WorkspaceTab.home || WorkspaceTab.library => WorkspaceLibraryView(
                items: ws.libraryItems,
                catalogBinding: () => ((ws, ws.controller.workspaceLibrary, ws.controller.workspaceLibrary.catalogRevisionListenable.value), ws.libraryItems),
                hasNetworkSources: ws.hasNetworkSources,
                activeFilter: ws.libraryFilter,
                onFilterChanged: ws.setLibraryFilter,
                sort: ws.librarySort,
                onSortChanged: ws.setLibrarySort,
                viewMode: ws.libraryViewMode,
                onViewModeChanged: ws.setLibraryViewMode,
                onPlaySeries: details,
                onOpenDrawer: details,
                onRetryUnavailable: (item) => unawaited(ws.retryUnavailableSeries(item)),
                onImportTap: onImportTap,
                onPackageReview: (item) => unawaited(_openPackageReview(context, item)),
              ),
              WorkspaceTab.sources => _UnifiedSourcesPane(
                segment: ws.activeSourcesSegment,
                onSelectSegment: ws.selectSourcesSegment,
                onlineBuilder: onlineSourcesBuilder,
                localChild: WorkspaceSourcesView(
                  endpoints: ws.endpointModels,
                  selectedEndpointId: ws.selectedEndpointId,
                  onSelectEndpoint: ws.selectEndpoint,
                  onSaveEndpoint: (draft) => unawaited(ws.saveEndpointDraft(draft)),
                  onRemoveEndpoint: (id) => unawaited(ws.removeEndpoint(id)),
                  onToggleEndpointEnabled: (id, enabled) =>
                      unawaited(ws.toggleEndpointEnabled(id, enabled)),
                  onTestConnection: ws.testEndpointConnection,
                  onScanEndpoint: (id) => unawaited(ws.scanEndpoint(id)), onCancelScan: (id) => unawaited(ws.cancelEndpointScan(id)),
                  onConfirmMissingEndpoint: (id) => unawaited(ws.confirmMissingForEndpoint(id)),
                  onScanAll: ws.endpointModels.isEmpty
                      ? null
                      : () => unawaited(ws.scanAllEndpoints()),
                  onPickLocalDirectory: ws.pickLocalDirectory,
                  onPlayPreviewSeries: (item) =>
                      unawaited(ws.playSeries(item.canonicalId, isMovie: item.isMovie)),
                  onOpenPreviewDrawer: details,
                  onViewLibraryForEndpoint: ws.viewLibraryForEndpoint,
                  onOpenOnlineSources: onlineSourcesBuilder == null
                      ? null
                      : () => ws.selectSourcesSegment(WorkspaceSourcesSegment.online),
                ),
              ),
            };
            final isImmersiveHome =
                page == null && isSidebar && ws.activeTab == WorkspaceTab.home && !awaitingCards;
            final masked = ColoredBox(
              key: const ValueKey<String>('workspace-stage-mask'),
              color: tokens.canvasColor,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ChromaticMistBackground(
                    tokens: tokens,
                    allowCoverTint: prefs.effectiveHomeAmbientTint,
                  ),
                  Padding(
                    padding: EdgeInsets.only(
                      top: isImmersiveHome ? 0.0 : topInset,
                      left: isSidebar && !isImmersiveHome ? WorkspaceSidebar.barWidth : 0.0,
                    ),
                    child: Focus(
                      skipTraversal: true,
                      child: _TabStage(
                        key: ObjectKey(controller),
                        tab: page ?? ws.activeTab,
                        ws: ws, actions: searchActions,
                        blocked: blocked || ws.isDrawerOpen || controller.mediaVisible,
                        content: isSidebar && !isImmersiveHome
                            ? KeyedSubtree(
                                key: const ValueKey('workspace-sidebar-inset-stage'),
                                child: content,
                              )
                            : content,
                      ),
                    ),
                  ),
                ],
              ),
            );
            return inheritedScope == null
                ? VelaAppearanceScope(tokens: tokens, child: masked)
                : masked;
          },
        );
      },
    );
  }

  Widget _buildLegacyEmptyHome(AppearancePreferences prefs) {
    final home = ValueListenableBuilder<Map<String, File>>(
      valueListenable: thumbnails,
      builder: (context, thumbs, _) => EmptyStageHome(
        controller: controller,
        thumbnails: thumbs,
        backgroundTexture: prefs.backgroundTexture,
        appearancePreferences: prefs,
        ambientTintArgb: ambientTintArgb,
        brandMarkKey: brandMarkKey,
        hideBrandMark: hideBrandMark,
        onOpenControlCenter: onOpenControlCenter,
      ),
    );
    return home;
  }
}

class _UnifiedSourcesPane extends StatefulWidget {
  const _UnifiedSourcesPane({
    required this.segment,
    required this.onSelectSegment,
    required this.localChild,
    this.onlineBuilder,
  });

  final WorkspaceSourcesSegment segment;
  final ValueChanged<WorkspaceSourcesSegment> onSelectSegment;
  final Widget localChild;
  final WidgetBuilder? onlineBuilder;

  @override
  State<_UnifiedSourcesPane> createState() => _UnifiedSourcesPaneState();
}

class _UnifiedSourcesPaneState extends State<_UnifiedSourcesPane> {
  bool _localBuilt = false;
  bool _onlineBuilt = false;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final hasOnline = widget.onlineBuilder != null;
    final activeSegment = hasOnline ? widget.segment : WorkspaceSourcesSegment.local;
    if (activeSegment == WorkspaceSourcesSegment.local) _localBuilt = true;
    if (activeSegment == WorkspaceSourcesSegment.online) _onlineBuilt = true;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (hasOnline)
          Container(
            key: const ValueKey<String>('workspace-sources-segment-bar'),
            padding: const EdgeInsets.fromLTRB(28, 12, 28, 10),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: tokens.hairlineBorderColor)),
            ),
            child: Row(
              children: <Widget>[
                Container(
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    color: tokens.insetSurfaceColor,
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                    border: Border.all(color: tokens.hairlineBorderColor),
                  ),
                  child: SourcesSegmentStrip(
                    segment: activeSegment,
                    onSelectSegment: widget.onSelectSegment,
                  ),
                ),
              ],
            ),
          ),
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              if (_localBuilt)
                _Retained(
                  key: const ValueKey('local'),
                  active: activeSegment == WorkspaceSourcesSegment.local,
                  child: widget.localChild,
                ),
              if (hasOnline && _onlineBuilt)
                _Retained(
                  key: const ValueKey('online'),
                  active: activeSegment == WorkspaceSourcesSegment.online,
                  child: Builder(builder: widget.onlineBuilder!),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class SourcesSegmentStrip extends StatelessWidget {
  const SourcesSegmentStrip({super.key, required this.segment, required this.onSelectSegment});
  final WorkspaceSourcesSegment segment;
  final ValueChanged<WorkspaceSourcesSegment> onSelectSegment;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return WorkspacePill.measured(
      index: segment.index,
      count: WorkspaceSourcesSegment.values.length,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          for (final seg in WorkspaceSourcesSegment.values)
            _SegmentPillButton(
              key: ValueKey<String>('workspace-sources-segment-${seg.name}'),
              label: seg.label,
              selected: segment == seg,
              tokens: tokens,
              onTap: () => onSelectSegment(seg),
            ),
        ],
      ),
      builder: (position, child) => _SegmentBackground(position, tokens.actionAccentColor, child),
    );
  }
}

class _SegmentBackground extends SingleChildRenderObjectWidget {
  const _SegmentBackground(this.position, this.color, Widget child) : super(child: child);
  final double position;
  final Color color;

  @override
  RenderProxyBox createRenderObject(BuildContext context) => _SegmentPaint(position, color);

  @override
  void updateRenderObject(BuildContext context, _SegmentPaint renderObject) {
    renderObject
      ..position = position
      ..color = color
      ..markNeedsPaint();
  }
}

class _SegmentPaint extends RenderProxyBox {
  _SegmentPaint(this.position, this.color);
  double position;
  Color color;

  @override
  void paint(PaintingContext context, Offset offset) {
    // Follow the actual button bounds because the labels have different widths.
    final row = child! as RenderFlex;
    Rect bounds(RenderBox item) =>
        (offset + (item.parentData! as FlexParentData).offset) & item.size;
    final rect = Rect.lerp(bounds(row.firstChild!), bounds(row.lastChild!), position)!;
    context.canvas.drawRRect(
      VelaVisualTokensFlutterX.badgeRadius.toRRect(rect),
      Paint()..color = color,
    );
    super.paint(context, offset);
  }
}

class _SegmentPillButton extends StatelessWidget {
  const _SegmentPillButton({
    super.key,
    required this.label,
    required this.selected,
    required this.tokens,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VelaVisualTokens tokens;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return VelaFocusableButton(
      label: label, selected: selected, onActivate: onTap,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque, excludeFromSemantics: true,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
          child: Text(
            label,
            style: TextStyle(
              color: selected ? tokens.onActionAccentColor : tokens.textSecondaryColor,
              fontSize: VelaTypographyTokens.body,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
        ),
      ),
    );
  }
}

class _TabStage extends StatefulWidget {
  const _TabStage({super.key, required this.tab, required this.content,
    required this.ws, required this.actions, required this.blocked});
  final Object tab;
  final WorkspaceShellCoordinator ws;
  final ShellSearchActions? actions;
  final bool blocked;
  final Widget content;
  @override
  State<_TabStage> createState() => _TabStageState();
}

class _TabStageState extends State<_TabStage> {
  ({Object version, List<HistorySection>? history})? _search;
  Timer? _deadline;
  Object get _version {
    final ws = widget.ws, c = ws.controller, lib = c.workspaceLibrary;
    return (c, c.library, lib.catalogRevisionListenable.value, lib.activityListenable.value,
      ws.paletteSeries, ws.paletteSources, Object.hashAll(c.recentWatch), c.qualitySlots,
      c.activeSlot, c.activeSlotSpec.customSlotId);
  }

  void _syncSearch() {
    final next = widget.tab == WorkspacePage.search && !widget.blocked ? _version : null;
    if (_search?.version == next) return;
    _deadline?.cancel();
    _search = next == null ? null : (version: next, history: null);
    if (next == null) return;
    void failed() => widget.ws.controller.pushToast('未能加载观看记录，请重新进入搜索');
    final timer = _deadline = Timer(const Duration(seconds: 15), failed);
    unawaited(widget.ws.projectedRows().then<void>((rows) {
      if (mounted && timer.isActive) setState(() => _search = (version: next, history: historySections(rows, now: DateTime.now())));
    }, onError: (Object _) { if (timer.isActive) failed(); }).whenComplete(timer.cancel));
  }

  @override
  void dispose() {
    _deadline?.cancel();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _syncSearch();
  }

  Widget? sources;
  Key? _returnControl;

  Key? _heroControl(FocusNode? node) {
    Key? key;
    node?.context?.visitAncestorElements((element) {
      final candidate = element.widget.key;
      if (candidate is ValueKey<String> && candidate.value.startsWith('workspace-hero-')) {
        key = candidate;
      }
      return key == null && element.widget is! _TabStage;
    });
    return key;
  }

  @override
  void didUpdateWidget(_TabStage oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncSearch();
    if (oldWidget.tab == widget.tab) return;
    final page = Focus.of(context, createDependency: false);
    final target = _returnControl;
    _returnControl = null;
    final fromLanding = oldWidget.tab == WorkspaceTab.home || oldWidget.tab == WorkspaceTab.library;
    if (fromLanding && widget.tab == WorkspaceTab.discovery && page.hasFocus) {
      // Hold focus while the source detaches, before Flutter falls back to window chrome.
      _returnControl = _heroControl(FocusManager.instance.primaryFocus);
      page.requestFocus();
    } else if (target != null && widget.tab == WorkspaceTab.home) {
      WidgetsBinding.instance.endOfFrame.then((_) {
        if (!mounted || !page.hasPrimaryFocus || widget.tab != WorkspaceTab.home) return;
        page.traversalDescendants.where((n) => _heroControl(n) == target).firstOrNull?.requestFocus();
      });
    }
  }

  Widget _content() {
    final ws = widget.ws, c = ws.controller, nav = ws.navigation;
    if (widget.tab == WorkspacePage.history) {
      final library = ws.libraryItems;
      return WorkspaceHistoryPage(binding: (c, c.library), revision: _version, active: !widget.blocked,
        load: ws.projectedRows, onBack: nav.back,
        lookup: (r) async => historyPosterCard(r, library), posterRevision: Object.hashAll(library),
        detailsFor: (row) {
          final card = historyLibraryCard(row, library);
          if (card == null) return null;
          final subject = card.discoverySubject;
          if (subject != null) return () async => ws.onOpenDiscoverySubject?.call(subject);
          return row.online ? null : () => ws.openSeriesDrawer(card.canonicalId);
        });
    }
    final search = _search;
    if (search == null) return widget.content;
    return WorkspaceSearchPage(key: nav.searchKey, actions: widget.actions!, restore: nav.location,
      version: search.version, history: search.history, library: ws.libraryItems, onClose: nav.back,
      isCurrent: () => mounted && nav.page == WorkspacePage.search && !widget.blocked && search.version == _version,
      entries: buildShellCommandPaletteEntries(c, seriesItems: ws.paletteSeries,
          sourceItems: ws.paletteSources, extraEntries: streamPaletteEntries));
  }

  @override
  Widget build(BuildContext context) {
    final active = widget.tab == WorkspaceTab.sources;
    final page = KeyedSubtree(key: PageStorageKey(widget.tab), child: _content());
    if (active) sources = page;
    return WorkspaceEntrance(
      identity: widget.tab,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (sources != null)
            _Retained(key: const ValueKey('sources'), active: active, child: sources!),
          if (!active) page,
        ],
      ),
    );
  }
}

class _Retained extends StatefulWidget {
  const _Retained({super.key, required this.active, required this.child});
  final bool active;
  final Widget child;
  @override
  State<_Retained> createState() => _RetainedState();
}

class _RetainedState extends State<_Retained> {
  late Widget child = widget.child;
  @override
  Widget build(BuildContext context) {
    final active = widget.active && TickerMode.valuesOf(context).enabled;
    if (active) child = widget.child;
    return Offstage(
      offstage: !active,
      child: TickerMode(
        enabled: active,
        child: ExcludeFocus(excluding: !active, child: child),
      ),
    );
  }
}
