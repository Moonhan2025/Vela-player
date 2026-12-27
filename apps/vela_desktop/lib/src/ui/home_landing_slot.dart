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
import 'shell/workspace_shell_coordinator.dart';
import 'workspace/package_review_binding.dart';
import 'workspace/workspace.dart';
import 'workspace/workspace_transition.dart';

/// The workspace landing view mounted by the shell when no media is visible.
///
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
        if (ws == null) {
          return _buildLegacyEmptyHome(prefs);
        }
        ws.onOpenDiscoverySubject = onOpenDiscoverySubject;
        return ListenableBuilder(
          listenable: ws,
          builder: (context, _) {
            // A standalone player still needs a blank canvas below discovery.
            if (standalone && ws.activeTab != WorkspaceTab.discovery) {
              return _buildLegacyEmptyHome(prefs);
            }
            if (ws.activeTab == WorkspaceTab.home &&
                ws.isCatalogEmpty &&
                ws.heroItems.isEmpty &&
                controller.recentWatch.isNotEmpty) {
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
            final content = switch (ws.activeTab) {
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
                onPlayContinue: (item) {
                  final subject = item.discoverySubject;
                  if (subject != null && item.isOnlineOnly) {
                    onOpenDiscoverySubject?.call(subject);
                    return;
                  }
                  unawaited(ws.playSeries(item.seriesCanonicalId));
                },
                onOpenContinueDrawer: (item) {
                  final subject = item.discoverySubject;
                  if (subject != null) {
                    onOpenDiscoverySubject?.call(subject);
                    return;
                  }
                  unawaited(ws.openSeriesDrawer(item.seriesCanonicalId));
                },
                onPlaySeries: (item) {
                  final subject = item.discoverySubject;
                  if (subject != null) {
                    onOpenDiscoverySubject?.call(subject);
                    return;
                  }
                  unawaited(ws.openSeriesDrawer(item.canonicalId));
                },
                onOpenSeriesDrawer: (item) {
                  final subject = item.discoverySubject;
                  if (subject != null) {
                    onOpenDiscoverySubject?.call(subject);
                    return;
                  }
                  unawaited(ws.openSeriesDrawer(item.canonicalId));
                },
                onPlayHero: (item) {
                  final subject = item.discoverySubject;
                  if (subject != null && item.isOnlineOnly) {
                    onOpenDiscoverySubject?.call(subject);
                    return;
                  }
                  unawaited(ws.playSeries(item.seriesCanonicalId));
                },
                onOpenHeroDrawer: (item) {
                  final subject = item.discoverySubject;
                  if (subject != null) {
                    onOpenDiscoverySubject?.call(subject);
                    return;
                  }
                  unawaited(ws.openSeriesDrawer(item.seriesCanonicalId));
                },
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
                hasNetworkSources: ws.hasNetworkSources,
                activeFilter: ws.libraryFilter,
                onFilterChanged: ws.setLibraryFilter,
                sort: ws.librarySort,
                onSortChanged: ws.setLibrarySort,
                viewMode: ws.libraryViewMode,
                onViewModeChanged: ws.setLibraryViewMode,
                onPlaySeries: (item) {
                  final subject = item.discoverySubject;
                  if (subject != null) {
                    onOpenDiscoverySubject?.call(subject);
                    return;
                  }
                  unawaited(ws.openSeriesDrawer(item.canonicalId));
                },
                onOpenDrawer: (item) {
                  final subject = item.discoverySubject;
                  if (subject != null) {
                    onOpenDiscoverySubject?.call(subject);
                    return;
                  }
                  unawaited(ws.openSeriesDrawer(item.canonicalId));
                },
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
                  onTestConnection: (id) => unawaited(ws.testEndpointConnection(id)),
                  onScanEndpoint: (id) => unawaited(ws.scanEndpoint(id)),
                  onCancelScan: (id) => unawaited(ws.cancelEndpointScan(id)),
                  onScanAll: ws.endpointModels.isEmpty
                      ? null
                      : () => unawaited(ws.scanAllEndpoints()),
                  onPickLocalDirectory: ws.pickLocalDirectory,
                  onPlayPreviewSeries: (item) =>
                      unawaited(ws.playSeries(item.canonicalId, isMovie: item.isMovie)),
                  onOpenPreviewDrawer: (item) {
                    final subject = item.discoverySubject;
                    if (subject != null) {
                      onOpenDiscoverySubject?.call(subject);
                      return;
                    }
                    unawaited(ws.openSeriesDrawer(item.canonicalId));
                  },
                  onViewLibraryForEndpoint: ws.viewLibraryForEndpoint,
                  onOpenOnlineSources: onlineSourcesBuilder == null
                      ? null
                      : () => ws.selectSourcesSegment(WorkspaceSourcesSegment.online),
                ),
              ),
            };
            final isImmersiveHome =
                isSidebar && ws.activeTab == WorkspaceTab.home && !awaitingCards;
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
                        key: ObjectKey(ws),
                        tab: ws.activeTab,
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
  void initState() {
    super.initState();
    _onlineBuilt = widget.segment == WorkspaceSourcesSegment.online;
  }

  @override
  void didUpdateWidget(covariant _UnifiedSourcesPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.segment == WorkspaceSourcesSegment.online) {
      _onlineBuilt = true;
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final hasOnline = widget.onlineBuilder != null;
    final activeSegment = hasOnline ? widget.segment : WorkspaceSourcesSegment.local;
    if (activeSegment == WorkspaceSourcesSegment.local) _localBuilt = true;
    if (activeSegment == WorkspaceSourcesSegment.online) {
      _onlineBuilt = true;
    }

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
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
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
  const _TabStage({super.key, required this.tab, required this.content});
  final WorkspaceTab tab;
  final Widget content;
  @override
  State<_TabStage> createState() => _TabStageState();
}

class _TabStageState extends State<_TabStage> {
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

  @override
  Widget build(BuildContext context) {
    final active = widget.tab == WorkspaceTab.sources;
    final page = KeyedSubtree(key: PageStorageKey(widget.tab), child: widget.content);
    if (active) sources = page;
    return WorkspaceTransition(
      identity: widget.tab,
      index: widget.tab.index,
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
