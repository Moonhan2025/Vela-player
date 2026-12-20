import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../app/stream_session_binding.dart';
import '../../../media/bangumi_discovery_cache.dart';
import '../../../media/local_library/library_cover_resolver.dart';
import '../../../media/bangumi_search_client.dart';
import '../../../media/stream_source_probe_pool.dart';
import '../../../media/webview_media_sniffer.dart';
import '../../../storage/sqlite_library_repository.dart';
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
  WorkDetailViewModel? workModel;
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
  SqliteLibraryRepository? seriesGuideRepository;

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

  Future<SqliteLibraryRepository?> resolveRepo() async {
    final resolver = widget.repositoryResolver;
    if (resolver == null) return null;
    try {
      return await resolver();
    } catch (_) {
      return null;
    }
  }

  Future<void> loadLocalState() async {
    try {
      final favorites = await workspaceStore.listFavorites(limit: 500);
      final ids = <int>{};
      final subjects = <int, BangumiSubjectCandidate>{};
      for (final favorite in favorites) {
        if (favorite.chapterKey.isNotEmpty) continue;
        final subject = _favoriteSubject(favorite);
        if (subject == null) continue;
        ids.add(subject.id);
        subjects[subject.id] = subject;
      }
      final rawRules = await readRuleSnapshotString();
      final hasRules = hasConfiguredSourcesIn(rawRules);
      if (!mounted) return;
      setState(() {
        favoriteIds = ids;
        _favoriteSubjects = subjects;
        hasConfiguredSources = hasRules;
      });
    } catch (_) {
      if (mounted) setState(() => notice = '读取本地收藏与规则失败');
    }
  }

  bool hasConfiguredSourcesIn(String? raw) {
    if (raw == null || raw.trim().isEmpty) return false;
    final parsed = StreamRuleBindingSnapshot.parseSnapshot(raw);
    if (parsed.rules.isNotEmpty) return true;
    final aggregate = StreamSourceSnapshotCodec.decode(raw);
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
    if (normalized == null) return false;
    final snapshot = snapshotBinding;
    if (snapshot != null) return snapshot.writeRuleSnapshot(normalized);
    return workspaceStore.writeRuleSnapshot(normalized);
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
    if (request.page != 0) {
      return const StreamDiscoveryPageResult(
        items: <BangumiSubjectCandidate>[],
        status: StreamDiscoveryPageStatus.complete,
      );
    }
    return StreamDiscoveryPageResult(
      items: List<BangumiSubjectCandidate>.unmodifiable(
        _favoriteSubjects.values,
      ),
      status: StreamDiscoveryPageStatus.complete,
    );
  }

  void onDiscoveryToggleFavorite(BangumiSubjectCandidate subject) {
    final add = !favoriteIds.contains(subject.id);
    unawaited(setFavorite(subject, add));
  }

  Future<void> setFavorite(BangumiSubjectCandidate subject, bool add) async {
    final wasFavorite = favoriteIds.contains(subject.id);
    if (wasFavorite == add) return;
    void apply(bool value) {
      if (value) {
        favoriteIds.add(subject.id);
        _favoriteSubjects[subject.id] = subject;
      } else {
        favoriteIds.remove(subject.id);
        _favoriteSubjects.remove(subject.id);
      }
    }

    if (mounted) {
      setState(() {
        apply(add);
        notice = null;
      });
    }
    final ok = await _persistFavorite(subject, add);
    if (!mounted) return;
    if (!ok) {
      setState(() {
        apply(!add);
        notice = '收藏保存失败，请重试';
        if (activeSubject?.id == subject.id && workModel != null) {
          workModel = copyWorkModel(workModel!, isFavorite: wasFavorite);
        }
      });
      return;
    }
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

  String subjectLabel(BangumiSubjectCandidate subject) {
    final cn = subject.nameCn.trim();
    if (cn.isNotEmpty) return cn;
    final name = subject.name.trim();
    return name.isNotEmpty ? name : '未命名作品';
  }

  Map<String, Object?> _subjectPayload(BangumiSubjectCandidate subject) =>
      <String, Object?>{
        'bangumiId': subject.id,
        'name': subject.name,
        'nameCn': subject.nameCn,
        if (subject.type != 2) 'type': subject.type,
        if (subject.episodeCount != null) 'episodeCount': subject.episodeCount,
        if (subject.aliases.isNotEmpty) 'aliases': subject.aliases,
        if (subject.coverUrl != null && subject.coverUrl!.trim().isNotEmpty)
          'coverUrl': subject.coverUrl,
      };

  BangumiSubjectCandidate? _favoriteSubject(StreamFavorite favorite) {
    if (!favorite.workId.startsWith(_favoriteWorkPrefix)) return null;
    final idText = favorite.workId.substring(_favoriteWorkPrefix.length);
    final id = int.tryParse(idText);
    if (id == null || id <= 0) return null;
    final payload = favorite.payload;
    final nameRaw = payload['name'];
    final label = favorite.label.trim();
    final fallbackName = label.isNotEmpty ? label : '未命名作品';
    final name = nameRaw is String && nameRaw.trim().isNotEmpty
        ? nameRaw.trim()
        : fallbackName;
    final nameCnRaw = payload['nameCn'];
    final nameCn = nameCnRaw is String ? nameCnRaw.trim() : '';
    final typeRaw = payload['type'];
    final episodeCountRaw = payload['episodeCount'];
    final coverRaw = payload['coverUrl'];
    final aliasesRaw = payload['aliases'];
    return BangumiSubjectCandidate(
      id: id,
      name: name,
      nameCn: nameCn,
      type: typeRaw is int ? typeRaw : 2,
      episodeCount: episodeCountRaw is int ? episodeCountRaw : null,
      aliases: aliasesRaw is List
          ? aliasesRaw.whereType<String>().toList(growable: false)
          : const <String>[],
      coverUrl: coverRaw is String && coverRaw.trim().isNotEmpty
          ? coverRaw.trim()
          : null,
    );
  }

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
    Map<int, String>? episodeStills,
  }) {
    final subject = activeSubject;
    final resolved = subject != null && subjectDetail?.subjectId == subject.id
        ? resolveStreamSubject(subject, subjectDetail)
        : null;
    final title = resolved == null ? model.title : subjectLabel(resolved);
    return WorkDetailViewModel(
      workId: model.workId,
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
      seasons: _applyEpisodeStills(model.seasons, episodeStills),
      selectedSeasonKey: model.selectedSeasonKey,
      selectedChapterKey: model.selectedChapterKey,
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
