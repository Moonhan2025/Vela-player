import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../app/playback_orchestrator/index.dart';
import '../../../media/bangumi/index.dart';
import '../../../app/stream_play/management_index.dart';
import '../../vela_shell_page.dart';
import '../stream_discovery_binding.dart';
import '../stream_discovery_view.dart';
import '../stream_rule_binding.dart';
import '../stream_source_snapshot_binding.dart';
import '../work_detail_view.dart';

import 'episodes.dart';
import 'store.dart';
import 'view.dart';

const String _favoriteWorkPrefix = 'bangumi:';

enum StreamPane { discovery, work, rules }

enum SourcesTab { local, discover, installed, manage }

final class AutoContinueToken {
  const AutoContinueToken({
    required this.generation,
    required this.workId,
    required this.chapterKey,
  });

  final int generation;
  final String workId;
  final String chapterKey;
}

abstract class StreamSessionState extends State<StreamWorkspace> {
  late StreamPane pane;
  bool discoveryBuilt = false;
  bool rulesBuilt = false;
  bool workBuilt = false;
  StreamPane? rulesReturn;
  SourcesTab sourcesTab = SourcesTab.local;

  String? notice;
  BangumiDiscoveryStore? storeInstance;

  Set<int> favoriteIds = <int>{};
  Map<int, BangumiSubjectCandidate> _favoriteSubjects =
      <int, BangumiSubjectCandidate>{};

  BangumiSubjectCandidate? activeSubject;
  BangumiSubjectDetail? activeSubjectDetail;
  WorkDetailViewModel? _workModel;
  WorkDetailViewModel? get workModel => _workModel;
  set workModel(WorkDetailViewModel? next) {
    if (_workModel != null && _workModel!.sourceMode != next?.sourceMode) {
      onSourceModeChanged();
    }
    _workModel = next;
  }

  void onSourceModeChanged() {}

  void clearRelatedLoading(int generation) {
    final model = workModel;
    if (model != null && model.generation == generation && model.relatedLoading) {
      workModel = copyWorkModel(model, relatedLoading: false);
    }
  }
  Completer<void>? workAbort;
  int workGeneration = 0;

  final _frameRoots = <String, Future<Map<SourceItemKey, SourceItemRef>>>{};

  void clearFrameTargets() => _frameRoots.clear();

  // Resolve paths only for roots with visible local cards. Include original
  // associations behind merges and splits, then verify the effective root.
  Future<Map<SourceItemKey, SourceItemRef>> _frameSources(String root) async {
    final repo = await resolveRepo();
    if (repo == null) return const {};
    return repo.readCatalogSnapshot((view) async {
      final journal = await view.overrides();
      final engine = IdentityResolutionEngine(journal);
      final ids = {
        root,
        for (final decision in journal)
          if (decision.revertedAt == null && engine.resolveSeries(decision.toSeriesId) == root)
            decision.fromSeriesId,
      };
      return {
        for (final id in ids)
          for (final source in await view.sourceItems(seriesCanonicalId: id))
            if (source.kind == MediaSourceKind.localFile && engine.resolve(source) == root)
              source.key: source,
      };
    });
  }

  bool get framesReady =>
      mounted &&
      pane == StreamPane.work &&
      !(context
              .findAncestorWidgetOfExactType<VelaShellPage>()
              ?.controller
              .playbackState
              .isPlaying ??
          false) &&
      !seriesGuideOpen &&
      workAbort == null &&
      playPhase == null &&
      widget.localBinding != null;

  Future<File?> resolveChapterFrame(
    WorkChapterViewData chapter,
    WorkPlaySourceViewData source,
    bool Function() visible,
  ) async {
    final generation = workGeneration;
    final subject = activeSubject;
    final model = workModel;
    final controller = context
        .findAncestorWidgetOfExactType<VelaShellPage>()
        ?.controller;
    if (controller == null || subject == null || model == null) return null;
    bool eligible() =>
        framesReady &&
        generation == workGeneration &&
        visible();
    if (!eligible()) return null;
    final link = streamLocalLink(chapter, source);
    if (link == null) return null;
    final root = link.episode.resolvedSeriesId;
    final targets = await _frameRoots.putIfAbsent(root, () => _frameSources(root));
    if (!eligible()) return null;
    final target = targets[link.source];
    if (target?.episodeKey != link.episode.episodeKey) return null;
    final path = target?.locator;
    if (target?.kind != MediaSourceKind.localFile ||
        path == null ||
        path.isEmpty) {
      return null;
    }
    return resolveLocalStill(
      path: path,
      model: model,
      chapter: chapter,
      source: source,
      eligible: eligible,
      resolver: controller.workspaceLibrary.getCoverResolver(
        libmpvPath: controller.runtimeConfig.resolveLibmpvPath(),
      ),
    );
  }

  static Future<File?> resolveLocalStill({
    required String path,
    required WorkDetailViewModel model,
    required WorkChapterViewData chapter,
    required WorkPlaySourceViewData source,
    required bool Function() eligible,
    required LibraryCoverResolver resolver,
  }) async {
    if (!eligible()) return null;
    final stat = await File(path).stat();
    if (stat.type != FileSystemEntityType.file || !eligible()) return null;
    final frame = await resolver.resolveFrameThumbnail(
      LibraryCoverRequest(
        seriesCanonicalId: model.workId,
        seriesTitle: model.title,
        localVideoPath: path,
        allowRemoteFetch: false,
        cacheKeySeed: jsonEncode([
          'episode_still_v1',
          chapter.chapterKey,
          source.sourceId,
          stat.size,
          stat.modified.microsecondsSinceEpoch,
        ]),
      ),
    );
    return eligible() ? frame.file : null;
  }

  WebViewChallengeEvent? webViewChallenge;
  StreamPlayPhaseState? playPhase;
  String? selectedWorkChapterKey;
  int enabledOnlineSourceCount = 0;
  final Map<String, Map<String, StreamSourceProbeUpdate>> workProbeCache =
      <String, Map<String, StreamSourceProbeUpdate>>{};
  final Map<String, String> workPreferredRuleIds = <String, String>{};

  bool hasConfiguredSources = false;
  int rulesViewRevision = 0;
  int repositoryViewRevision = 0;
  Completer<WorkSourceImportOutcome>? pendingRuleImport;
  WorkSourceImportRequest? pendingWorkImportRequest;
  AutoContinueToken? armedAutoContinue;
  bool seriesGuideOpen = false;
  String? seriesGuideWorkId;
  LibraryM4Repository? seriesGuideRepository;

  StreamWorkspaceStore? _workspaceStoreInstance;
  StreamSourceSnapshotBinding? _snapshotBindingInstance;

  bool get _usesSharedSnapshot =>
      widget.workspaceStore == null && widget.repositoryResolver != null;

  StreamWorkspaceStore get workspaceStore => _workspaceStoreInstance ??=
      widget.workspaceStore ?? SqliteStreamWorkspaceStore(resolveRepo);

  StreamSourceSnapshotBinding? get snapshotBinding {
    if (!_usesSharedSnapshot) return null;
    return _snapshotBindingInstance ??= StreamSourceSnapshotBinding(
      repositoryResolver: resolveRepo,
      clock: widget.clock,
    );
  }

  BangumiDiscoveryStore get store {
    final existing = storeInstance;
    if (existing != null) return existing;
    final factory = widget.storeFactory;
    final created = factory != null
        ? factory()
        : BangumiDiscoveryStore(
            client: HttpBangumiSearchClient(),
            diskCache: BangumiDiscoveryCache.instance,
          );
    storeInstance = created;
    return created;
  }

  Future<LibraryM4Repository?> resolveRepo() async {
    final resolver = widget.repositoryResolver;
    if (resolver == null) return null;
    try {
      return await resolver();
    } catch (_) {
      return null;
    }
  }

  bool _localReady = false;
  int favoriteRevision = 0;
  int _favoriteRead = 0;
  int _favoritePage = 0;
  final _savingFavorites = <int>{};

  BangumiSubjectCandidate? _favoriteSubject(StreamFavorite row) {
    final subject = streamFavoriteSubject(row);
    return subject != null && streamSubjectTitle(subject) != null ? subject : null;
  }

  Future<LibraryM4Repository?> _cursorRepository() async {
    if (!_usesSharedSnapshot) return null;
    // Expose memoryChanges before the first resolver await, so even the
    // initial favorites request is retired when the discovery scope clears.
    final discovery = store;
    final repo = await resolveRepo();
    return mounted && repo != null && discovery.supportsFavoritesPage(repo) ? repo : null;
  }

  Future<void> loadLocalState() async {
    _localReady = false;
    final read = ++_favoriteRead;
    try {
      final repo = await _cursorRepository();
      if (!mounted || read != _favoriteRead) return;
      final ids = <int>{};
      final subjects = <int, BangumiSubjectCandidate>{};
      if (repo == null) {
        for (final row in await workspaceStore.listFavorites()) {
          final subject = _favoriteSubject(row);
          if (subject != null && ids.add(subject.id)) subjects[subject.id] = subject;
        }
      } else {
        // Other tabs need membership beyond the first display page. Retain only
        // IDs and discard each bounded batch before reading the next one.
        String? cursor;
        var restarted = false;
        do {
          if (!mounted || read != _favoriteRead) return;
          final page = await store.queryFavoritesPage(
            repository: repo, cursor: cursor, limit: 100,
          );
          if (page.invalidated) {
            if (restarted) throw StateError('Unstable favorite snapshot');
            restarted = true;
            ids.clear();
            cursor = null;
            continue;
          }
          for (final row in page.items) {
            final subject = _favoriteSubject(row);
            if (subject != null) ids.add(subject.id);
          }
          cursor = page.nextCursor;
          if (cursor == null) break;
        } while (true);
      }
      if (!mounted || read != _favoriteRead) return;
      final hasRules = hasConfiguredSourcesIn(await readRuleSnapshotString());
      if (!mounted || read != _favoriteRead) return;
      setState(() {
        _localReady = true;
        favoriteIds = ids;
        _favoriteSubjects = subjects;
        hasConfiguredSources = hasRules;
      });
    } catch (_) {
      if (mounted && read == _favoriteRead) setState(() => notice = '读取本地收藏与规则失败');
    }
  }

  StreamRuleBindingSnapshot cachedRuleSnapshot(String? raw) => raw == null
      ? StreamRuleBindingSnapshot.empty()
      : StreamRuleBindingSnapshot.parseSnapshot(raw);

  StreamSourceSnapshotAggregate cachedRuleAggregate(String? raw) => raw == null
      ? StreamSourceSnapshotAggregate.empty()
      : StreamSourceSnapshotCodec.decode(raw);

  bool hasConfiguredSourcesIn(String? raw) {
    if (raw == null || raw.trim().isEmpty) return false;
    final parsed = cachedRuleSnapshot(raw);
    if (parsed.rules.isNotEmpty) return true;
    final aggregate = cachedRuleAggregate(raw);
    return aggregate.collection.repositories.isNotEmpty ||
        aggregate.collection.directItems.isNotEmpty;
  }

  Future<void> refreshConfiguredSources() async {
    final rawRules = await readRuleSnapshotString();
    final hasRules = hasConfiguredSourcesIn(rawRules);
    if (mounted && hasRules != hasConfiguredSources) {
      setState(() => hasConfiguredSources = hasRules);
    }
  }

  // ------------------------------------------------------------ rule storage

  Future<String?> readRuleSnapshotString() async {
    final snapshot = snapshotBinding;
    if (snapshot != null) return snapshot.readRuleSnapshot();
    return workspaceStore.readRuleSnapshot();
  }

  Future<bool> writeRuleSnapshotString(String rawJson) async {
    final normalized = normalizeLegacyRuleSnapshotForStorage(rawJson);
    if (normalized == null) return false; // Normalization already recorded the cause.
    try {
      final snapshot = snapshotBinding;
      if (snapshot != null) return await snapshot.writeRuleSnapshot(normalized);
      return await workspaceStore.writeRuleSnapshot(normalized);
    } catch (error) {
      return rejectRuleSave(ruleSaveFailureCode(error));
    }
  }

  // ---------------------------------------------------------------- discovery

  Future<StreamDiscoveryPageResult> loadCurrentSeason(
    StreamDiscoveryPageRequest request,
  ) => store.currentSeasonLoader()(request);

  Future<StreamDiscoveryPageResult> loadCalendar(
    StreamDiscoveryPageRequest request,
  ) => store.calendarLoader()(request);

  Future<StreamDiscoveryPageResult> loadPopular(
    StreamDiscoveryPageRequest request,
  ) => store.popularLoader()(request);

  Future<StreamDiscoveryPageResult> loadSearch(
    StreamDiscoveryPageRequest request,
  ) => store.searchLoader()(request);

  Future<StreamDiscoveryPageResult> loadFavorites(
    StreamDiscoveryPageRequest request,
  ) async {
    final generation = ++_favoritePage;
    var aborted = false;
    request.abortTrigger.then((_) => aborted = true);
    bool current() => mounted && !aborted && generation == _favoritePage;
    const cancelled = StreamDiscoveryPageResult(
      items: [], status: StreamDiscoveryPageStatus.cancelled,
    );
    final repo = await _cursorRepository();
    if (!current()) return cancelled;
    if (repo == null) {
      return StreamDiscoveryPageResult(
        items: request.page == 0 ? List.unmodifiable(_favoriteSubjects.values) : const [],
        status: StreamDiscoveryPageStatus.complete,
      );
    }
    final page = await store.queryFavoritesPage(
      repository: repo, cursor: request.cursor, limit: request.pageSize,
    );
    if (!current()) return cancelled;
    final subjects = <int, BangumiSubjectCandidate>{};
    if (page.invalidated) {
      unawaited(loadLocalState());
    } else {
      for (final row in page.items) {
        final subject = _favoriteSubject(row);
        if (subject != null) subjects.putIfAbsent(subject.id, () => subject);
      }
    }
    if (!favoriteIds.containsAll(subjects.keys)) {
      setState(() => favoriteIds = {...favoriteIds, ...subjects.keys});
    }
    return StreamDiscoveryPageResult(
      items: List.unmodifiable(subjects.values),
      status: StreamDiscoveryPageStatus.complete,
      invalidated: page.invalidated,
      nextCursor: page.nextCursor,
      hasMore: page.nextCursor != null,
    );
  }

  void onDiscoveryToggleFavorite(BangumiSubjectCandidate subject) {
    final add = !favoriteIds.contains(subject.id);
    unawaited(setFavorite(subject, add));
  }

  Future<void> setFavorite(BangumiSubjectCandidate subject, bool add) async {
    if (add && streamSubjectTitle(subject) == null) {
      if (mounted) setState(() => notice = '作品名称尚未加载，请稍后重试');
      return;
    }
    final wasFavorite = favoriteIds.contains(subject.id);
    if (wasFavorite == add || !_savingFavorites.add(subject.id)) return;
    // Commit the ordered collection only after persistence succeeds. On failure
    // publish the original IDs again to undo the card's optimistic toggle.
    final ok = await _persistFavorite(subject, add);
    _savingFavorites.remove(subject.id);
    if (!mounted) return;
    if (!ok) {
      setState(() {
        favoriteIds = {...favoriteIds};
        notice = '收藏保存失败，请重试';
        if (activeSubject?.id == subject.id && workModel != null) {
          workModel = copyWorkModel(workModel!, isFavorite: wasFavorite);
        }
      });
      return;
    }
    setState(() {
      _favoritePage++;
      _favoriteRead++;
      favoriteRevision++;
      notice = null;
      favoriteIds = {...favoriteIds};
      if (add) {
        favoriteIds.add(subject.id);
        _favoriteSubjects[subject.id] = subject;
      } else {
        favoriteIds.remove(subject.id);
        _favoriteSubjects.remove(subject.id);
      }
    });
    if (!_localReady) unawaited(loadLocalState());
    widget.onFavoritesChanged?.call();
    if (pane == StreamPane.work &&
        activeSubject?.id == subject.id &&
        workModel != null) {
      setState(() {
        workModel = copyWorkModel(workModel!, isFavorite: add);
      });
    }
  }

  Future<bool> _persistFavorite(
    BangumiSubjectCandidate subject,
    bool add,
  ) async {
    try {
      if (add) {
        await workspaceStore.addFavorite(
          workId: '$_favoriteWorkPrefix${subject.id}',
          label: subjectLabel(subject),
          payload: _subjectPayload(subject),
        );
      } else {
        await workspaceStore.removeFavorite(
          '$_favoriteWorkPrefix${subject.id}',
        );
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  String subjectLabel(BangumiSubjectCandidate subject) =>
      streamSubjectTitle(subject) ?? '';

  Map<String, Object?> _subjectPayload(BangumiSubjectCandidate subject) =>
      <String, Object?>{
        'bangumiId': subject.id,
        'name': streamWorkTitle(subject.name) ?? '',
        'nameCn': streamWorkTitle(subject.nameCn) ?? '',
        if (subject.type != 2) 'type': subject.type,
        if (subject.episodeCount != null) 'episodeCount': subject.episodeCount,
        if (subject.aliases.isNotEmpty) 'aliases': subject.aliases.map(streamWorkTitle).whereType<String>().toList(),
        if (subject.coverUrl != null && subject.coverUrl!.trim().isNotEmpty)
          'coverUrl': subject.coverUrl,
      };

  void completePendingRuleImport(WorkSourceImportOutcome outcome) {
    final pending = pendingRuleImport;
    pendingRuleImport = null;
    pendingWorkImportRequest = null;
    if (pending == null || pending.isCompleted) return;
    pending.complete(outcome);
  }

  List<WorkSeasonViewData> _applyEpisodeStills(
    List<WorkSeasonViewData> seasons,
    Map<int, String>? stills,
  ) => applyStreamEpisodeStills(seasons, stills);

  WorkDetailViewModel copyWorkModel(
    WorkDetailViewModel model, {
    bool? isFavorite,
    String? workId,
    String? selectedChapterKey,
    List<WorkSeasonViewData>? seasons,
    WorkSourceMode? sourceMode,
    bool? isLoading,
    String? failureMessage,
    bool clearFailureMessage = false,
    String? loadingStageLabel,
    double? loadingProgress,
    bool clearLoadingStage = false,
    WorkChallengeViewData? challenge,
    bool clearChallenge = false,
    BangumiSubjectDetail? subjectDetail,
    Map<String, List<BangumiSubjectCandidate>>? relatedGroups,
    bool? relatedLoading,
    bool? relatedFailed,
    Map<int, String>? episodeStills,
  }) {
    final subject = activeSubject;
    final resolved = subject != null && subjectDetail?.subjectId == subject.id
        ? resolveStreamSubject(subject, subjectDetail)
        : null;
    final title = resolved == null ? model.title : subjectLabel(resolved);
    return WorkDetailViewModel(
      workId: workId ?? model.workId,
      relatedGroups: relatedGroups ?? model.relatedGroups,
      relatedLoading: relatedLoading ?? model.relatedLoading,
      relatedFailed: relatedFailed ?? model.relatedFailed,
      title: title,
      originalTitle: resolved == null
          ? model.originalTitle
          : (resolved.name == title ? null : resolved.name),
      subtitle: model.subtitle,
      metadata: model.metadata,
      posterFile: model.posterFile,
      fallbackThumbnailFile: model.fallbackThumbnailFile,
      posterUrl: model.posterUrl,
      gradientPlaceholder: model.gradientPlaceholder,
      isFavorite: isFavorite ?? model.isFavorite,
      sourceMode: sourceMode ?? model.sourceMode,
      seasons: seasons ?? _applyEpisodeStills(model.seasons, episodeStills),
      selectedSeasonKey: seasons?.firstOrNull?.seasonKey ?? model.selectedSeasonKey,
      selectedChapterKey: selectedChapterKey ?? model.selectedChapterKey,
      initialScrollOffset: model.initialScrollOffset,
      resume: model.resume,
      isMovie: model.isMovie,
      generation: model.generation,
      isLoading: isLoading ?? model.isLoading,
      loadingStageLabel: clearLoadingStage
          ? loadingStageLabel
          : (loadingStageLabel ?? model.loadingStageLabel),
      loadingProgress: clearLoadingStage
          ? loadingProgress
          : (loadingProgress ?? model.loadingProgress),
      failureMessage: clearFailureMessage
          ? failureMessage
          : (failureMessage ?? model.failureMessage),
      correction: model.correction,
      challenge: clearChallenge ? null : (challenge ?? model.challenge),
      subjectDetail: resolved == null ? model.subjectDetail : subjectDetail,
    );
  }

  // --------------------------------------------------------------------- build
}
