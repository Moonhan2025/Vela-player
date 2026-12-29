import 'package:flutter/foundation.dart' show ValueListenable, VoidCallback;
import 'package:vela_core/vela_core.dart' show LogicalEpisodeKey, NativeVideoSurfaceHost;

import '../../playback/win32_plan_b_surface_host.dart' as surface
    show Win32PlanBSurfaceHost, FileDragHoverState;
import '../../playback/libmpv_thumbnail_worker.dart' show LibmpvThumbnailFrameDecoder;
import '../../playback/thumbnail_preview_service.dart' as preview
    show ThumbnailPreviewService, DefaultThumbnailPreviewService;
import '../../playback/win32_ime_guard.dart' as ime
    show PlatformImeGuard, Win32ImeGuard, NoopImeGuard;
import '../danmaku_session/search_index.dart' show DanmakuSettingsView,
    DanmuAnimeSearchResult, DanmuEpisodeInfo, DanmuDirectUrlFetchResult, DanmuManualQuery;
import '../stream_play/management_index.dart' show CompiledStreamRule;
import '../vela_player_controller.dart' show VelaPlayerController;
import 'playback_launch_intent.dart' show StreamPlayIntent, StreamSessionResult;

export 'workspace_probe.dart' show WorkspaceBridgeState, attachWorkspaceProbe, detachWorkspaceProbe;
export 'stream_navigation.dart' show bindDetailRuleReader, detailPreheat;
export 'danmaku_render_view.dart' show DanmakuRenderView, DanmakuCanvasLayout, DanmakuPaintItem;

// Workspace and playback contracts. Session writers stay with their owners.
export '../multi_source_playback_coordinator.dart'
    show MultiSourcePlaybackOutcome, MultiSourcePlaybackResult, MultiSourceSessionSnapshot;
export '../player_startup_coordinator.dart' show MediaOpeningState;
export '../stream_discovery/history_titles.dart' show StreamHistoryTitles, streamFavoriteSubject;
export '../stream_discovery/session_models.dart'
    show StreamSessionOutcome, StreamSessionResult, StreamSourceMode, StreamPlayIntent,
        StreamRecentTitles, streamWorkTitle, streamSubjectTitle, streamWorkSubjectId,
        kStreamRecentLocatorPrefix, isStreamRecentLocator, parseStreamRecentLocator,
        provisionalEpisode, provisionalEpisodeKey, provisionalResumeNumber,
        streamSubjectSeason, streamSubjectYear, streamWorkChapterKey, resolveStreamSubject;
export '../stream_package_assignment.dart'
    show StreamPackageAssignmentInput, StreamPackageAssignmentRevertInput, StreamPackageAssignment;
export '../vela_player_controller.dart' show VelaPlayerController, createDesktopVelaController;
export '../workspace_library_coordinator.dart' show WorkspaceLibraryCoordinator, WorkspaceScanSummary;
export 'workspace_catalog_and_sources.dart'
    show findWorkspaceManualBinding, pickRepresentativeLocalSource,
        WorkspaceCatalogData, readWorkspaceCatalog, saveWorkspaceEndpoint, lastWorkspaceMerge,
        bindWorkspaceSubject, invalidateWorkspaceDanmaku, retryWorkspaceSources,
        StreamPlayChapter, StreamPlayPhase, StreamPlayPhaseState;
export 'workspace_rule_snapshots.dart'
    show WorkspaceRepositoryResolver, WorkspaceRuleSnapshots, StreamRuleSnapshot, StreamRuleSnapshotSaveResult;
export 'workspace_stream_store.dart'
    show workspaceRepositoryResolver, readWorkspaceRules, WorkspaceStreamStorage, WorkspacePackageReview,
        StreamBinding, StreamFavorite,
        StreamPackageAssignmentAction, StreamPackageAssignmentItem, StreamPackageAssignmentState,
        StreamPackageAssignmentTarget, StreamPackageRevertResult, StreamPackageStoredItem,
        StreamRuleSnapshotSaveOutcome, StreamStorageRejected;
export 'watch_commits.dart' show WorkspaceResumeReader,
        StreamProgress, StreamProgressPartition, StreamProgressTimelineKind;
export 'playback_launch_intent.dart' show PlaybackLaunchIntent;
export 'stream_local_projection.dart' show StreamLocalBinding, StreamLocalPlaybackTarget,
    StreamEpisodeCatalog, StreamWorkLocalChaptersLoader, WorkChapterKind, WorkPlayRouteViewData,
    WorkPlaySourceViewData, WorkChapterViewData, formatWorkTime;
export '../playback_event_coordinator.dart' show VelaToastMessage;
export '../audio_coordinator.dart' show AudioCoordinator;
export 'series_guide_repository.dart'
    show SeriesGuideConfirmedWork, SeriesGuideManualState, SeriesGuideSqliteRepositoryAdapter;

// The injection points and the lifecycle type checks retain the host types.
// Decoder construction stays inside the preview service.
typedef PlatformImeGuard = ime.PlatformImeGuard;
typedef Win32ImeGuard = ime.Win32ImeGuard;
typedef ThumbnailPreviewService = preview.ThumbnailPreviewService;
typedef DefaultThumbnailPreviewService = preview.DefaultThumbnailPreviewService;

PlatformImeGuard createShellImeGuard({required bool useWin32}) =>
    useWin32 ? ime.Win32ImeGuard() : const ime.NoopImeGuard();

ThumbnailPreviewService createShellThumbnailService(String? libmpvPath) =>
    preview.DefaultThumbnailPreviewService(libmpvPath: libmpvPath);

/// Read the active attempt at dispatch time. Neither the session writer nor
/// writable notifiers cross the boundary into the feedback and source panels.
({
  ValueListenable<StreamSessionResult?> navigationResult,
  ValueListenable<Object?> challenge,
  StreamPlayIntent? Function() lastIntent,
  StreamPlayIntent? Function() confirmedIntent,
  int Function() attempt,
  Future<List<CompiledStreamRule>?> Function()? Function() readEnabledRules,
  Future<StreamSessionResult> Function(StreamPlayIntent) navigate,
  Future<bool> Function(LogicalEpisodeKey) openLogicalEpisode,
  Future<void> Function() openWebViewChallengeWindow,
  VoidCallback dismissNavigationResult,
}) shellEpisodeNavigation(VelaPlayerController controller) {
  final session = controller.streamPlaybackSession;
  final binding = session.streamSessionBinding;
  return (
    navigationResult: binding.navigationResult,
    challenge: binding.challenge,
    lastIntent: () => binding.lastIntent,
    confirmedIntent: () => binding.confirmedIntent,
    attempt: () => binding.attempt,
    readEnabledRules: () => binding.readEnabledRules,
    navigate: (intent) => session.selectStream(() => binding.navigate(intent)),
    openLogicalEpisode: (episode) => session.selectStream(() => binding.openLogicalEpisode(episode, automatic: false)),
    openWebViewChallengeWindow: binding.openWebViewChallengeWindow,
    dismissNavigationResult: binding.dismissNavigationResult,
  );
}

typedef FileDragHoverState = surface.FileDragHoverState;

ValueListenable<FileDragHoverState>? homeFileDragHover(NativeVideoSurfaceHost host) =>
    host is surface.Win32PlanBSurfaceHost ? host.fileDragHoverListenable : null;

const captureRecentCover = LibmpvThumbnailFrameDecoder.writeRecentCoverJpeg;

extension ControlCenterDanmaku on VelaPlayerController {
  DanmakuSettingsView get danmakuSettings => DanmakuSettingsView(danmakuSessionCoordinator.sourceSettings);
}

extension DialogDanmaku on VelaPlayerController {
  ({
    int mediaGeneration, List<String> Function() titles, bool commentRateLimited,
    Future<List<DanmuAnimeSearchResult>> Function(String, {
      required DanmuManualQuery query,
      required void Function(List<DanmuAnimeSearchResult>) onPartialResults,
    }) search,
    Future<List<DanmuEpisodeInfo>> Function(String, {
      required String? serverUrl, required DanmuManualQuery query,
    }) episodes,
    Future<bool> Function({
      required int episodeId, required String label, required String? serverUrl,
      required String? serverLabel, required Object? sidecarSessionId, required String catalogId,
      required int? bangumiId, required String bangumiTitle, required int? providerEpisodeNumber,
      required bool inheritSeries,
    }) bind,
    Future<bool> Function() restoreAutomaticMatch,
    Future<DanmuDirectUrlFetchResult> Function(String) loadCommentsByDirectUrl,
  }) get danmakuSearch {
    final session = danmakuSessionCoordinator;
    return (
      mediaGeneration: session.mediaGeneration, titles: () => session.danmakuSearchTitles,
      commentRateLimited: session.commentRateLimited, search: session.searchDanmakuAnime,
      episodes: session.fetchDanmakuEpisodes, bind: session.bindDanmakuEpisode,
      restoreAutomaticMatch: session.restoreAutomaticMatch, loadCommentsByDirectUrl: session.loadCommentsByDirectUrl,
    );
  }
}
