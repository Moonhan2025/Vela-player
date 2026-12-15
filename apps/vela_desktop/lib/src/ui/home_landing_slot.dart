import 'dart:async';
import 'dart:io' show File;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../app/vela_player_controller.dart';
import 'appearance_tokens_ext.dart';
import 'empty_stage_home.dart';
import 'shell/workspace_shell_coordinator.dart';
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
    this.onImportTap,
    this.onOpenCommandPalette,
  });

  final VelaPlayerController controller;
  final ValueListenable<AppearancePreferences> appearance;
  final ValueListenable<Map<String, File>> thumbnails;
  final GlobalKey brandMarkKey;
  final bool hideBrandMark;
  final VoidCallback onOpenControlCenter;
  final ValueListenable<int?>? ambientTintArgb;
  final WorkspaceShellCoordinator? workspaceCoordinator;
  final VoidCallback? onImportTap;
  final VoidCallback? onOpenCommandPalette;

  Future<void> _addLocalDirectory(WorkspaceShellCoordinator ws) async {
    ws.selectTab(WorkspaceTab.sources);
    try {
      final directory = await ws.pickLocalDirectory();
      if (directory == null || directory.trim().isEmpty) return;
      final name = p.basename(directory);
      await ws.saveEndpointDraft(WorkspaceSourceDraft(
        protocol: MediaSourceProtocol.localDirectory,
        displayName: name.isEmpty ? '本地目录' : name,
        location: directory,
      ));
    } catch (_) {
      controller.pushToast('添加本地目录失败，请在片源页重试');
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
        return ListenableBuilder(
          listenable: ws,
          builder: (context, _) {
            if (ws.activeTab == WorkspaceTab.home && ws.isCatalogEmpty &&
                controller.recentWatch.isNotEmpty) {
              return _buildLegacyEmptyHome(prefs);
            }
            final inheritedScope =
                context.dependOnInheritedWidgetOfExactType<VelaAppearanceScope>();
            final tokens = inheritedScope?.tokens ??
                VelaVisualTokens.fromPreferences(
                  prefs,
                  runtimePreferences:
                      controller.runtimePreferencesListenable.value,
                );
            final topInset =
                prefs.minimalHideTopBar ? 0.0 : WorkspaceTopBar.barHeight;
            // A saved source may still be awaiting its first scan. Show the
            // library's empty view until there are cards for the home feed.
            final awaitingCards = !ws.isCatalogEmpty && ws.libraryItems.isEmpty &&
                ws.continueItems.isEmpty && ws.heroItems.isEmpty;
            final content = switch (ws.activeTab) {
              WorkspaceTab.home when !awaitingCards => WorkspaceHomeView(
                brandMarkKey: brandMarkKey,
                hideBrandMark: hideBrandMark,
                onOpenLocalVideo: onImportTap,
                onAddLocalDirectory: () => unawaited(_addLocalDirectory(ws)),
                onConnectMediaLibrary: () => ws.selectTab(WorkspaceTab.sources),
                onOpenCommandPalette: onOpenCommandPalette,
                layoutMode: prefs.homeLayoutMode,
                backgroundTexture: prefs.backgroundTexture,
                ambientTintEnabled: prefs.effectiveHomeAmbientTint,
                continueItems: ws.continueItems,
                libraryItems: ws.libraryItems,
                heroItems: ws.heroItems,
                selectedHeroIndex: ws.selectedHeroIndex,
                onSelectHeroIndex: ws.selectHeroIndex,
                onPlayContinue: (item) =>
                    unawaited(ws.playSeries(item.seriesCanonicalId)),
                onOpenContinueDrawer: (item) =>
                    unawaited(ws.openSeriesDrawer(item.seriesCanonicalId)),
                onPlaySeries: (item) => unawaited(
                  ws.playSeries(item.canonicalId, isMovie: item.isMovie),
                ),
                onOpenSeriesDrawer: (item) =>
                    unawaited(ws.openSeriesDrawer(item.canonicalId)),
                onPlayHero: (item) =>
                    unawaited(ws.playSeries(item.seriesCanonicalId)),
                onOpenHeroDrawer: (item) =>
                    unawaited(ws.openSeriesDrawer(item.seriesCanonicalId)),
                onRetryUnavailable: (item) =>
                    unawaited(ws.retryUnavailableSeries(item)),
                onHistory: () => unawaited(ws.showHistory(context)),
                onViewAllLibrary: () => ws.selectTab(WorkspaceTab.library),
                onImportTap: onImportTap,
                onOpenSourcesTap: () => ws.selectTab(WorkspaceTab.sources),
                heroBackdropBuilder:
                    controller.workspaceLibrary.heroBackdropBuilder,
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
                onPlaySeries: (item) => unawaited(
                  ws.playSeries(item.canonicalId, isMovie: item.isMovie),
                ),
                onOpenDrawer: (item) =>
                    unawaited(ws.openSeriesDrawer(item.canonicalId)),
                onRetryUnavailable: (item) =>
                    unawaited(ws.retryUnavailableSeries(item)),
                onImportTap: onImportTap,
              ),
              WorkspaceTab.sources => WorkspaceSourcesView(
                endpoints: ws.endpointModels,
                selectedEndpointId: ws.selectedEndpointId,
                onSelectEndpoint: ws.selectEndpoint,
                onSaveEndpoint: (draft) =>
                    unawaited(ws.saveEndpointDraft(draft)),
                onRemoveEndpoint: (id) => unawaited(ws.removeEndpoint(id)),
                onToggleEndpointEnabled: (id, enabled) =>
                    unawaited(ws.toggleEndpointEnabled(id, enabled)),
                onTestConnection: (id) =>
                    unawaited(ws.testEndpointConnection(id)),
                onScanEndpoint: (id) => unawaited(ws.scanEndpoint(id)),
                onCancelScan: (id) => unawaited(ws.cancelEndpointScan(id)),
                onScanAll: ws.endpointModels.isEmpty
                    ? null
                    : () => unawaited(ws.scanAllEndpoints()),
                onPickLocalDirectory: ws.pickLocalDirectory,
                onPlayPreviewSeries: (item) => unawaited(
                  ws.playSeries(item.canonicalId, isMovie: item.isMovie),
                ),
                onOpenPreviewDrawer: (item) =>
                    unawaited(ws.openSeriesDrawer(item.canonicalId)),
                onViewLibraryForEndpoint: ws.viewLibraryForEndpoint,
              ),
            };
            final masked = ColoredBox(
              key: const ValueKey<String>('workspace-stage-mask'),
              color: tokens.stageMaskColor,
              child: Padding(
                padding: EdgeInsets.only(top: topInset),
                child: WorkspaceTransition(
                  identity: ws.activeTab, index: ws.activeTab.index,
                  child: KeyedSubtree(key: PageStorageKey(ws.activeTab), child: content),
                ),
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

  Widget _buildLegacyEmptyHome(AppearancePreferences prefs) =>
      ValueListenableBuilder<Map<String, File>>(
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
}
