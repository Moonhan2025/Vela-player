import 'dart:async';
import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/foundation.dart' show ValueListenable;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';
// ignore: implementation_imports
import 'package:vela_core/src/library/series_guide.dart';

import '../../app/stream_session_binding.dart';
import '../../media/bangumi_discovery_cache.dart';
import '../../media/bangumi_search_client.dart';
import '../../media/stream_episode_match.dart';
import '../../media/stream_repository_index.dart';
import '../../media/stream_rule_adapter.dart';
import '../../media/stream_rule_import.dart';
import '../../media/stream_source_probe_pool.dart';
import '../../media/webview_media_sniffer.dart';
import '../../storage/sqlite_library_repository.dart';
import '../appearance_tokens_ext.dart';
import 'stream_discovery_binding.dart';
import 'stream_discovery_view.dart';
import 'stream_local_binding.dart';
import 'stream_repository_binding.dart';
import 'stream_repository_view.dart';
import 'stream_resume_binding.dart';
import 'stream_rule_binding.dart';
import 'stream_rule_diagnostic.dart';
import 'stream_source_snapshot_binding.dart';
import 'series_guide_binding.dart';
import 'work_detail_view.dart';
import 'work_source_probe_sheet.dart';

const String kStreamWorkspaceRuleScopeKey = 'workspace:stream_rules';
const String kStreamHomeHintDismissedPreferenceKey =
    'stream.homeHintDismissed';
const String _favoriteWorkPrefix = 'bangumi:';

enum StreamWorkspaceDestination { discovery, rules }

enum _StreamPane { discovery, work, rules }

enum _SourcesTab { local, discover, installed, manage }

final class _AutoContinueToken {
  const _AutoContinueToken({
    required this.generation,
    required this.workId,
    required this.chapterKey,
  });

  final int generation;
  final String workId;
  final String chapterKey;
}

Future<bool> readStreamHomeHintDismissed(
  StreamSourceSnapshotBinding binding,
) async {
  final document = await binding.read();
  if (document == null) return false;
  return document.aggregate.workPreferences[
          kStreamHomeHintDismissedPreferenceKey] ==
      true;
}

Future<bool> persistStreamHomeHintDismissed(
  StreamSourceSnapshotBinding binding,
) async {
  for (var attempt = 0; attempt < 4; attempt++) {
    final preview = await binding.preview((current) {
      final preferences = Map<String, Object?>.from(current.workPreferences);
      preferences[kStreamHomeHintDismissedPreferenceKey] = true;
      return current.copyWith(workPreferences: preferences);
    });
    if (preview == null) return false;
    try {
      final result = await binding.confirm(preview);
      if (result.outcome == StreamRuleSnapshotSaveOutcome.added) return true;
      if (result.outcome != StreamRuleSnapshotSaveOutcome.conflict) return false;
    } catch (_) {
      return false;
    }
  }
  return false;
}

String? _normalizeLegacyRuleSnapshotForStorage(String rawJson) {
  try {
    final decoded = jsonDecode(rawJson);
    if (decoded is! Map) return null;
    final parsed = StreamRuleBindingSnapshot.parseSnapshot(rawJson);
    final rawRules = decoded['rules'];
    if (rawRules is List && rawRules.isNotEmpty && parsed.rules.isEmpty) {
      return null;
    }
    final normalizedRules = <StreamRuleStoredRule>[];
    final versionMaps = <String, Map<String, String>>{};
    for (final rule in parsed.rules) {
      final current = _normalizeStoredVersion(rule.document, rule.enabled);
      final history = <StreamRuleStoredVersion>[];
      final seenVersions = <String>{current.document.version};
      final versionMap = versionMaps.putIfAbsent(
        rule.document.id,
        () => <String, String>{},
      );
      versionMap[rule.document.version] = current.document.version;
      for (final old in rule.history) {
        final normalized = _normalizeStoredVersion(old.document, old.enabled);
        versionMap[old.document.version] = normalized.document.version;
        if (seenVersions.add(normalized.document.version)) {
          history.add(normalized);
        }
      }
      normalizedRules.add(
        StreamRuleStoredRule(
          document: current.document,
          enabled: current.enabled,
          compiled: current.compiled,
          history: history,
        ),
      );
    }
    final remappedRecent = <String, Map<String, DateTime>>{};
    for (final entry in parsed.recentPlayback.entries) {
      final versionMap = versionMaps[entry.key];
      if (versionMap == null) continue;
      final versions = <String, DateTime>{};
      for (final versionEntry in entry.value.entries) {
        final mapped = versionMap[versionEntry.key];
        if (mapped != null) versions[mapped] = versionEntry.value;
      }
      if (versions.isNotEmpty) remappedRecent[entry.key] = versions;
    }
    return StreamRuleBindingSnapshot(
      rules: normalizedRules,
      autoSelectSource: parsed.autoSelectSource,
      recentPlayback: remappedRecent,
    ).toJsonString();
  } catch (_) {
    return null;
  }
}

StreamRuleStoredVersion _normalizeStoredVersion(
  StreamRuleDocument document,
  bool enabled,
) {
  final stripped = _stripFalseWebviewIn(
    Map<String, Object?>.from(document.payload),
  );
  if (stripped is! Map) {
    throw const StreamStorageRejected('invalid_payload', '规则内容无法保存');
  }
  final batch = const StreamRuleImporter().importPayload(
    Map<String, Object?>.from(stripped),
  );
  if (batch.entries.length != 1) {
    throw const StreamStorageRejected('invalid_payload', '规则内容无法保存');
  }
  final entry = batch.entries.single;
  if (entry.disposition != StreamRuleImportDisposition.added ||
      entry.rule == null ||
      entry.compiled == null ||
      entry.rule!.id != document.id) {
    throw const StreamStorageRejected('invalid_payload', '规则内容无法保存');
  }
  return StreamRuleStoredVersion(
    document: entry.rule!,
    enabled: enabled,
    compiled: entry.compiled!,
  );
}

Object? _stripFalseWebviewIn(Object? value) {
  if (value is Map) {
    final result = <String, Object?>{};
    for (final entry in value.entries) {
      final key = entry.key.toString();
      if (key == 'useWebview') {
        if (entry.value == true) {
          result[key] = true;
        }
        continue;
      }
      result[key] = _stripFalseWebviewIn(entry.value);
    }
    return result;
  }
  if (value is List) {
    return <Object?>[for (final item in value) _stripFalseWebviewIn(item)];
  }
  return value;
}

String _normalizeDirectRuleText(String raw) {
  try {
    final decoded = jsonDecode(raw);
    final stripped = _stripFalseWebviewIn(decoded);
    if (stripped is Map || stripped is List) return jsonEncode(stripped);
  } catch (_) {}
  return raw;
}

final class StreamHomeEntry extends StatelessWidget {
  const StreamHomeEntry({
    super.key,
    this.onOpenDiscovery,
    this.onOpenSources,
    this.showHint = false,
    this.onDismissHint,
  });

  final VoidCallback? onOpenDiscovery;
  final VoidCallback? onOpenSources;
  final bool showHint;
  final VoidCallback? onDismissHint;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final buttons = <Widget>[
      if (onOpenDiscovery != null)
        _entryButton(
          tokens: tokens,
          key: const ValueKey<String>('home-stream-discovery-entry'),
          icon: Icons.explore_outlined,
          label: '发现',
          onTap: onOpenDiscovery!,
        ),
      if (onOpenSources != null)
        _entryButton(
          tokens: tokens,
          key: const ValueKey<String>('home-stream-sources-entry'),
          icon: Icons.playlist_add_check_rounded,
          label: '播放来源设置',
          onTap: onOpenSources!,
        ),
    ];
    if (buttons.isEmpty) return const SizedBox.shrink();
    final entries = Wrap(spacing: 8, runSpacing: 6, children: buttons);
    if (!showHint) return entries;
    return Container(
      key: const ValueKey<String>('home-stream-hint'),
      padding: const EdgeInsets.fromLTRB(10, 6, 6, 6),
      decoration: BoxDecoration(
        color: tokens.surfaceColor.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: tokens.accentColor.withValues(alpha: 0.34),
        ),
        boxShadow: const <BoxShadow>[
          BoxShadow(
            color: Color(0x66000000),
            blurRadius: 14,
            offset: Offset(0, 4),
          ),
        ],
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          const Text(
            '在线发现与播放来源按需配置，不预置任何仓库。',
            style: TextStyle(
              color: Colors.white70,
              fontSize: VelaTypographyTokens.caption,
            ),
          ),
          entries,
          if (onDismissHint != null)
            IconButton(
              key: const ValueKey<String>('home-stream-hint-dismiss'),
              tooltip: '关闭提示',
              onPressed: onDismissHint,
              icon: const Icon(Icons.close_rounded, size: 16),
              color: Colors.white60,
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
              padding: EdgeInsets.zero,
            ),
        ],
      ),
    );
  }

  Widget _entryButton({
    required VelaVisualTokens tokens,
    required Key key,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) => OutlinedButton.icon(
    key: key,
    onPressed: onTap,
    icon: Icon(icon, size: 16),
    label: Text(label),
    style: OutlinedButton.styleFrom(
      foregroundColor: Colors.white,
      backgroundColor: tokens.insetSurfaceColor.withValues(alpha: 0.92),
      side: BorderSide(color: Colors.white.withValues(alpha: 0.26)),
      minimumSize: const Size(0, 36),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      textStyle: const TextStyle(
        fontSize: VelaTypographyTokens.label,
        fontWeight: FontWeight.w700,
      ),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
    ),
  );
}

abstract interface class StreamWorkspaceStore {
  Future<List<StreamFavorite>> listFavorites({int limit = 500});
  Future<void> addFavorite({
    required String workId,
    required String label,
    required Map<String, Object?> payload,
  });
  Future<void> removeFavorite(String workId);
  Future<String?> readRuleSnapshot();
  Future<bool> writeRuleSnapshot(String rawJson);
}

final class SqliteStreamWorkspaceStore implements StreamWorkspaceStore {
  SqliteStreamWorkspaceStore(
    this._resolveRepository, {
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now {
    _snapshotBinding = StreamSourceSnapshotBinding(
      repositoryResolver: _resolveRepository,
      clock: _clock,
    );
  }

  final Future<SqliteLibraryRepository?> Function() _resolveRepository;
  final DateTime Function() _clock;
  late final StreamSourceSnapshotBinding _snapshotBinding;
  String? _memoryRuleSnapshot;

  @override
  Future<List<StreamFavorite>> listFavorites({int limit = 500}) async {
    final repo = await _resolveRepository();
    if (repo == null) return const <StreamFavorite>[];
    return repo.listStreamFavorites(limit: limit);
  }

  @override
  Future<void> addFavorite({
    required String workId,
    required String label,
    required Map<String, Object?> payload,
  }) async {
    final repo = await _resolveRepository();
    if (repo == null) return;
    await repo.addStreamFavorite(
      workId: workId,
      label: label,
      payload: payload,
      now: _clock(),
    );
  }

  @override
  Future<void> removeFavorite(String workId) async {
    final repo = await _resolveRepository();
    if (repo == null) return;
    await repo.removeStreamFavorite(workId);
  }

  @override
  Future<String?> readRuleSnapshot() async {
    final repo = await _resolveRepository();
    if (repo == null) return _memoryRuleSnapshot;
    try {
      return await _snapshotBinding.readRuleSnapshot();
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> writeRuleSnapshot(String rawJson) async {
    final normalized = _normalizeLegacyRuleSnapshotForStorage(rawJson);
    if (normalized == null) return false;
    final repo = await _resolveRepository();
    if (repo == null) {
      _memoryRuleSnapshot = normalized;
      return true;
    }
    try {
      return await _snapshotBinding.writeRuleSnapshot(normalized);
    } catch (_) {
      return false;
    }
  }
}

/// Imperative bridge allowing the shell to open a subject directly inside an
/// embedded [StreamWorkspace] (even before its first mount) and route Escape.
final class StreamWorkspaceController {
  void Function(BangumiSubjectCandidate subject)? _openSubjectHandler;
  bool Function()? _handleEscapeHandler;
  BangumiSubjectCandidate? _pendingSubject;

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

  void _attach({
    required void Function(BangumiSubjectCandidate subject) onOpenSubject,
    required bool Function() onHandleEscape,
  }) {
    _openSubjectHandler = onOpenSubject;
    _handleEscapeHandler = onHandleEscape;
  }

  void _detach(void Function(BangumiSubjectCandidate subject) onOpenSubject) {
    if (identical(_openSubjectHandler, onOpenSubject)) {
      _openSubjectHandler = null;
      _handleEscapeHandler = null;
    }
  }
}

/// Applies remote AniZip episode stills onto main-episode chapters.
///
/// Supports cross-season Bangumi cumulative episode numbers (e.g., 26–37)
/// mapped against AniZip's per-season relative episode numbers (1–12) by
/// falling back through `episodeNumber` -> `seasonEpisodeNumber` -> 1-based
/// main-episode index within each season.
List<WorkSeasonViewData> applyStreamEpisodeStills(
  List<WorkSeasonViewData> seasons,
  Map<int, String>? stills,
) {
  if (stills == null || stills.isEmpty) return seasons;
  var changed = false;
  final mappedSeasons = <WorkSeasonViewData>[];
  for (final season in seasons) {
    var seasonChanged = false;
    var mainEpisodeIndex = 0;
    final mappedChapters = <WorkChapterViewData>[];
    for (final chapter in season.chapters) {
      String? stillUrl;
      if (chapter.kind == WorkChapterKind.main) {
        mainEpisodeIndex++;
        final epNum = chapter.episodeNumber;
        final seasonEpNum = chapter.seasonEpisodeNumber;
        stillUrl = (epNum != null ? stills[epNum] : null) ??
            (seasonEpNum != null ? stills[seasonEpNum] : null) ??
            stills[mainEpisodeIndex];
      }
      if (stillUrl != null &&
          stillUrl.isNotEmpty &&
          (chapter.stillUrl == null || chapter.stillUrl!.isEmpty)) {
        seasonChanged = true;
        changed = true;
        mappedChapters.add(
          WorkChapterViewData(
            chapterKey: chapter.chapterKey,
            title: chapter.title,
            episodeNumber: chapter.episodeNumber,
            seasonEpisodeNumber: chapter.seasonEpisodeNumber,
            kind: chapter.kind,
            durationLabel: chapter.durationLabel,
            stillUrl: stillUrl,
            thumbnailFile: chapter.thumbnailFile,
            progress: chapter.progress,
            completed: chapter.completed,
            isCurrent: chapter.isCurrent,
            preferredSourceId: chapter.preferredSourceId,
            preferredRouteId: chapter.preferredRouteId,
            sources: chapter.sources,
          ),
        );
      } else {
        mappedChapters.add(chapter);
      }
    }
    mappedSeasons.add(
      seasonChanged
          ? WorkSeasonViewData(
              seasonKey: season.seasonKey,
              label: season.label,
              chapters: mappedChapters,
            )
          : season,
    );
  }
  return changed ? mappedSeasons : seasons;
}

class StreamWorkspace extends StatefulWidget {
  const StreamWorkspace({
    super.key,
    this.onClose,
    this.onWorkBack,
    this.embedded = false,
    this.controller,
    this.onOpenOnlineSources,
    this.initialDestination = StreamWorkspaceDestination.discovery,
    this.repositoryResolver,
    this.workspaceStore,
    this.storeFactory,
    this.pickRuleJsonFiles,
    this.onPlayRequest,
    this.localBinding,
    this.onPlayIntent,
    this.onPlayLocalTarget,
    this.onPlaybackVerified,
    this.initialDiscoverySection = StreamDiscoverySection.currentSeason,
    this.initialSearchQuery,
    this.repositoryFetcher,
    this.repositoryCapabilities =
        const StreamRepositoryCapabilities.standard(),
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
  });

  final VoidCallback? onClose;
  final VoidCallback? onWorkBack;
  final bool embedded;
  final StreamWorkspaceController? controller;
  final VoidCallback? onOpenOnlineSources;
  final StreamWorkspaceDestination initialDestination;
  final Future<SqliteLibraryRepository?> Function()? repositoryResolver;
  final StreamWorkspaceStore? workspaceStore;
  final BangumiDiscoveryStore Function()? storeFactory;
  final Future<List<String>?> Function()? pickRuleJsonFiles;
  final ValueChanged<WorkPlayRequest>? onPlayRequest;
  final StreamLocalBinding? localBinding;
  final Future<void> Function(StreamPlayIntent intent)? onPlayIntent;
  final Future<void> Function(StreamLocalPlaybackTarget target)? onPlayLocalTarget;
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
  final double topSafeInset;

  @override
  State<StreamWorkspace> createState() => _StreamWorkspaceState();
}

class _StreamWorkspaceState extends State<StreamWorkspace> {
  late _StreamPane _pane;
  bool _discoveryBuilt = false;
  bool _rulesBuilt = false;
  bool _workBuilt = false;
  _StreamPane? _rulesReturn;
  _SourcesTab _sourcesTab = _SourcesTab.local;

  String? _notice;
  BangumiDiscoveryStore? _storeInstance;

  Set<int> _favoriteIds = <int>{};
  Map<int, BangumiSubjectCandidate> _favoriteSubjects =
      <int, BangumiSubjectCandidate>{};

  BangumiSubjectCandidate? _activeSubject;
  BangumiSubjectDetail? _activeSubjectDetail;
  Map<int, String> _activeEpisodeStills = const <int, String>{};
  WorkDetailViewModel? _workModel;
  Completer<void>? _workAbort;
  int _workGeneration = 0;
  WebViewChallengeEvent? _webViewChallenge;
  StreamPlayPhaseState? _playPhase;
  String? _selectedWorkChapterKey;
  int _enabledOnlineSourceCount = 0;
  final Map<String, Map<String, StreamSourceProbeUpdate>> _workProbeCache =
      <String, Map<String, StreamSourceProbeUpdate>>{};
  final Map<String, String> _workPreferredRuleIds = <String, String>{};

  bool _hasConfiguredSources = false;
  int _rulesViewRevision = 0;
  int _repositoryViewRevision = 0;
  Completer<WorkSourceImportOutcome>? _pendingRuleImport;
  WorkSourceImportRequest? _pendingWorkImportRequest;
  _AutoContinueToken? _armedAutoContinue;
  bool _seriesGuideOpen = false;
  String? _seriesGuideWorkId;
  SqliteLibraryRepository? _seriesGuideRepository;

  StreamWorkspaceStore? _workspaceStoreInstance;
  StreamSourceSnapshotBinding? _snapshotBindingInstance;

  bool get _usesSharedSnapshot =>
      widget.workspaceStore == null && widget.repositoryResolver != null;

  StreamWorkspaceStore get _workspaceStore => _workspaceStoreInstance ??=
      widget.workspaceStore ?? SqliteStreamWorkspaceStore(_resolveRepo);

  StreamSourceSnapshotBinding? get _snapshotBinding {
    if (!_usesSharedSnapshot) return null;
    return _snapshotBindingInstance ??= StreamSourceSnapshotBinding(
      repositoryResolver: _resolveRepo,
      clock: widget.clock,
    );
  }

  BangumiDiscoveryStore get _store {
    final existing = _storeInstance;
    if (existing != null) return existing;
    final factory = widget.storeFactory;
    final created = factory != null
        ? factory()
        : BangumiDiscoveryStore(
            client: HttpBangumiSearchClient(),
            diskCache: BangumiDiscoveryCache.instance,
          );
    _storeInstance = created;
    return created;
  }

  @override
  void initState() {
    super.initState();
    _pane = widget.initialDestination == StreamWorkspaceDestination.rules
        ? _StreamPane.rules
        : _StreamPane.discovery;
    _discoveryBuilt = _pane == _StreamPane.discovery;
    _rulesBuilt = _pane == _StreamPane.rules;
    _webViewChallenge = widget.webViewChallengeListenable?.value;
    _playPhase = widget.playPhaseListenable?.value;
    widget.webViewChallengeListenable?.addListener(_onWebViewChallengeChanged);
    widget.playPhaseListenable?.addListener(_onPlayPhaseChanged);
    widget.returnRefreshListenable?.addListener(_onPlaybackReturnRefresh);
    widget.controller?._attach(
      onOpenSubject: _openSubject,
      onHandleEscape: _handleEscape,
    );
    final pendingSubject = widget.controller?._takePendingSubject();
    if (pendingSubject != null) {
      _openSubject(pendingSubject, notify: false);
    }
    if (widget.workspaceStore != null || widget.repositoryResolver != null) {
      unawaited(_loadLocalState());
    }
  }

  @override
  void didUpdateWidget(covariant StreamWorkspace oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller?._detach(_openSubject);
      widget.controller?._attach(
        onOpenSubject: _openSubject,
        onHandleEscape: _handleEscape,
      );
      final pendingSubject = widget.controller?._takePendingSubject();
      if (pendingSubject != null) {
        _openSubject(pendingSubject);
      }
    }
    if (oldWidget.webViewChallengeListenable != widget.webViewChallengeListenable) {
      oldWidget.webViewChallengeListenable?.removeListener(
        _onWebViewChallengeChanged,
      );
      widget.webViewChallengeListenable?.addListener(_onWebViewChallengeChanged);
      _onWebViewChallengeChanged();
    }
    if (oldWidget.playPhaseListenable != widget.playPhaseListenable) {
      oldWidget.playPhaseListenable?.removeListener(_onPlayPhaseChanged);
      widget.playPhaseListenable?.addListener(_onPlayPhaseChanged);
      _onPlayPhaseChanged();
    }
    if (oldWidget.returnRefreshListenable != widget.returnRefreshListenable) {
      oldWidget.returnRefreshListenable?.removeListener(_onPlaybackReturnRefresh);
      widget.returnRefreshListenable?.addListener(_onPlaybackReturnRefresh);
    }
  }

  bool _handleEscape() {
    if (!mounted) return false;
    if (_seriesGuideOpen) {
      _closeSeriesGuide();
      return true;
    }
    if (_pane == _StreamPane.work) {
      _backFromWork();
      return true;
    }
    if (_pane == _StreamPane.rules && _rulesReturn != null) {
      _backFromRules();
      return true;
    }
    return false;
  }

  void _onPlaybackReturnRefresh() {
    if (!mounted || _pane != _StreamPane.work) return;
    final subject = _activeSubject;
    final model = _workModel;
    if (subject == null || model == null) return;
    final generation = _workGeneration;
    final abort = Completer<void>();
    unawaited(
      _loadWorkDetail(
        subject,
        generation,
        abort,
        selectedChapterKey: model.selectedChapterKey,
      ),
    );
  }

  void _onWebViewChallengeChanged() {
    final event = widget.webViewChallengeListenable?.value;
    if (!mounted) return;
    if (event?.sessionId == _webViewChallenge?.sessionId &&
        event?.url == _webViewChallenge?.url) {
      return;
    }
    _webViewChallenge = event;
    final current = _workModel;
    if (current == null) return;
    setState(() {
      _workModel = _copyWorkModel(
        current,
        challenge: _challengeViewData(event),
        clearChallenge: event == null,
      );
    });
  }

  void _onPlayPhaseChanged() {
    final next = widget.playPhaseListenable?.value;
    if (!mounted || next == _playPhase) return;
    setState(() => _playPhase = next);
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
    widget.controller?._detach(_openSubject);
    widget.webViewChallengeListenable?.removeListener(_onWebViewChallengeChanged);
    widget.playPhaseListenable?.removeListener(_onPlayPhaseChanged);
    widget.returnRefreshListenable?.removeListener(_onPlaybackReturnRefresh);
    _workAbort?.complete();
    _workAbort = null;
    _pendingWorkImportRequest = null;
    _armedAutoContinue = null;
    _completePendingRuleImport(WorkSourceImportOutcome.cancelled);
    _storeInstance?.client.close();
    super.dispose();
  }

  Future<SqliteLibraryRepository?> _resolveRepo() async {
    final resolver = widget.repositoryResolver;
    if (resolver == null) return null;
    try {
      return await resolver();
    } catch (_) {
      return null;
    }
  }

  Future<void> _loadLocalState() async {
    try {
      final favorites = await _workspaceStore.listFavorites(limit: 500);
      final ids = <int>{};
      final subjects = <int, BangumiSubjectCandidate>{};
      for (final favorite in favorites) {
        if (favorite.chapterKey.isNotEmpty) continue;
        final subject = _favoriteSubject(favorite);
        if (subject == null) continue;
        ids.add(subject.id);
        subjects[subject.id] = subject;
      }
      final rawRules = await _readRuleSnapshotString();
      final hasRules = _hasConfiguredSourcesIn(rawRules);
      if (!mounted) return;
      setState(() {
        _favoriteIds = ids;
        _favoriteSubjects = subjects;
        _hasConfiguredSources = hasRules;
      });
    } catch (_) {
      if (mounted) setState(() => _notice = '读取本地收藏与规则失败');
    }
  }

  bool _hasConfiguredSourcesIn(String? raw) {
    if (raw == null || raw.trim().isEmpty) return false;
    final parsed = StreamRuleBindingSnapshot.parseSnapshot(raw);
    if (parsed.rules.isNotEmpty) return true;
    final aggregate = StreamSourceSnapshotCodec.decode(raw);
    return aggregate.collection.repositories.isNotEmpty ||
        aggregate.collection.directItems.isNotEmpty;
  }

  Future<void> _refreshConfiguredSources() async {
    final rawRules = await _readRuleSnapshotString();
    final hasRules = _hasConfiguredSourcesIn(rawRules);
    if (mounted && hasRules != _hasConfiguredSources) {
      setState(() => _hasConfiguredSources = hasRules);
    }
  }

  // ------------------------------------------------------------ rule storage

  Future<String?> _readRuleSnapshotString() async {
    final snapshot = _snapshotBinding;
    if (snapshot != null) return snapshot.readRuleSnapshot();
    return _workspaceStore.readRuleSnapshot();
  }

  Future<bool> _writeRuleSnapshotString(String rawJson) async {
    final normalized = _normalizeLegacyRuleSnapshotForStorage(rawJson);
    if (normalized == null) return false;
    final snapshot = _snapshotBinding;
    if (snapshot != null) return snapshot.writeRuleSnapshot(normalized);
    return _workspaceStore.writeRuleSnapshot(normalized);
  }

  // ---------------------------------------------------------------- discovery

  Future<StreamDiscoveryPageResult> _loadCurrentSeason(
    StreamDiscoveryPageRequest request,
  ) => _store.currentSeasonLoader()(request);

  Future<StreamDiscoveryPageResult> _loadCalendar(
    StreamDiscoveryPageRequest request,
  ) => _store.calendarLoader()(request);

  Future<StreamDiscoveryPageResult> _loadPopular(
    StreamDiscoveryPageRequest request,
  ) => _store.popularLoader()(request);

  Future<StreamDiscoveryPageResult> _loadSearch(
    StreamDiscoveryPageRequest request,
  ) => _store.searchLoader()(request);

  Future<StreamDiscoveryPageResult> _loadFavorites(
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

  void _onDiscoveryToggleFavorite(BangumiSubjectCandidate subject) {
    final add = !_favoriteIds.contains(subject.id);
    unawaited(_setFavorite(subject, add));
  }

  Future<void> _setFavorite(
    BangumiSubjectCandidate subject,
    bool add,
  ) async {
    final wasFavorite = _favoriteIds.contains(subject.id);
    if (wasFavorite == add) return;
    void apply(bool value) {
      if (value) {
        _favoriteIds.add(subject.id);
        _favoriteSubjects[subject.id] = subject;
      } else {
        _favoriteIds.remove(subject.id);
        _favoriteSubjects.remove(subject.id);
      }
    }

    if (mounted) {
      setState(() {
        apply(add);
        _notice = null;
      });
    }
    final ok = await _persistFavorite(subject, add);
    if (!mounted) return;
    if (!ok) {
      setState(() {
        apply(!add);
        _notice = '收藏保存失败，请重试';
        if (_activeSubject?.id == subject.id && _workModel != null) {
          _workModel = _copyWorkModel(_workModel!, isFavorite: wasFavorite);
        }
      });
      return;
    }
    widget.onFavoritesChanged?.call();
    if (_pane == _StreamPane.work &&
        _activeSubject?.id == subject.id &&
        _workModel != null) {
      setState(() {
        _workModel = _copyWorkModel(_workModel!, isFavorite: add);
      });
    }
  }

  Future<bool> _persistFavorite(
    BangumiSubjectCandidate subject,
    bool add,
  ) async {
    try {
      if (add) {
        await _workspaceStore.addFavorite(
          workId: '$_favoriteWorkPrefix${subject.id}',
          label: _subjectLabel(subject),
          payload: _subjectPayload(subject),
        );
      } else {
        await _workspaceStore.removeFavorite(
          '$_favoriteWorkPrefix${subject.id}',
        );
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  String _subjectLabel(BangumiSubjectCandidate subject) {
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

  void _openRules({
    required _StreamPane returnTo,
    _SourcesTab tab = _SourcesTab.local,
  }) {
    _repositoryViewRevision++;
    setState(() {
      _rulesReturn = returnTo;
      _rulesBuilt = true;
      _sourcesTab = tab;
      _pane = _StreamPane.rules;
    });
  }

  void _backFromRules() {
    _workAbort?.complete();
    _workAbort = null;
    _pendingWorkImportRequest = null;
    _armedAutoContinue = null;
    _completePendingRuleImport(WorkSourceImportOutcome.cancelled);
    final target = _rulesReturn;
    if (target == null) {
      widget.onClose?.call();
      return;
    }
    setState(() {
      _pane = target;
      _rulesReturn = null;
    });
    if (target == _StreamPane.discovery) {
      unawaited(_refreshConfiguredSources());
    }
  }

  // --------------------------------------------------------------------- work

  void _openSubject(BangumiSubjectCandidate subject, {bool notify = true}) {
    _completePendingRuleImport(WorkSourceImportOutcome.cancelled);
    _pendingWorkImportRequest = null;
    _armedAutoContinue = null;
    final generation = ++_workGeneration;
    _workAbort?.complete();
    final abort = Completer<void>();
    _workAbort = abort;
    final favorite = _favoriteIds.contains(subject.id);
    void apply() {
      _activeSubject = subject;
      _activeSubjectDetail = null;
      _activeEpisodeStills = const <int, String>{};
      _workModel = buildStreamWorkLoadingModel(
        subject: subject,
        isFavorite: favorite,
        generation: generation,
      );
      _workBuilt = true;
      _pane = _StreamPane.work;
      _notice = null;
      _seriesGuideOpen = false;
      _seriesGuideWorkId = null;
      _seriesGuideRepository = null;
    }
    if (notify) {
      setState(apply);
    } else {
      apply();
    }
    unawaited(_loadWorkDetail(subject, generation, abort));
    unawaited(_loadSubjectDetail(subject.id, generation, abort));
    unawaited(_loadEpisodeStills(subject, generation, abort));
  }

  Future<void> _loadSubjectDetail(
    int subjectId,
    int generation,
    Completer<void> abort,
  ) async {
    final client = _store.client;
    try {
      final detail = await client.fetchSubjectDetail(
        subjectId,
        abortTrigger: abort.future,
      );
      if (!mounted ||
          detail == null ||
          generation != _workGeneration ||
          _activeSubject?.id != subjectId) {
        return;
      }
      _activeSubjectDetail = detail;
      final current = _workModel;
      if (current == null) return;
      setState(() {
        _workModel = _copyWorkModel(current, subjectDetail: detail);
      });
    } catch (_) {}
  }

  Future<void> _loadEpisodeStills(
    BangumiSubjectCandidate subject,
    int generation,
    Completer<void> abort,
  ) async {
    try {
      final stills = await _store.client.fetchEpisodeStills(
        subject.id,
        name: subject.name,
        nameCn: subject.nameCn,
        abortTrigger: abort.future,
      );
      if (!mounted ||
          stills.isEmpty ||
          generation != _workGeneration ||
          _activeSubject?.id != subject.id) {
        return;
      }
      _activeEpisodeStills = stills;
      final current = _workModel;
      if (current == null) return;
      setState(() {
        _workModel = _copyWorkModel(current, episodeStills: stills);
      });
    } catch (_) {}
  }

  Future<WorkDetailViewModel?> _loadWorkDetail(
    BangumiSubjectCandidate subject,
    int generation,
    Completer<void> abort, {
    String? selectedChapterKey,
  }) async {
    try {
      final localBinding = widget.localBinding;
      final repository = await _resolveRepo();
      final resumeBinding = repository == null
          ? null
          : StreamResumeBinding.repository(
              repository,
              localBinding: localBinding,
              metadataStore: _store,
            );
      final rawRuleSnapshot = await _readRuleSnapshotString();
      final ruleSnapshot = StreamRuleBindingSnapshot.parseSnapshot(
        rawRuleSnapshot,
      );
      final ruleSources = _buildRuleSources(ruleSnapshot);
      final localChapters = <String, WorkChapterViewData>{};
      Future<List<WorkChapterViewData>> loadLocalChapters(
        BangumiSubjectCandidate s,
        List<BangumiEpisodeEntry> catalog,
        Future<void>? abortTrigger,
      ) async {
        if (localBinding == null) return const <WorkChapterViewData>[];
        final loaded = await localBinding.localChaptersLoader(
          s,
          catalog,
          abortTrigger,
        );
        for (final chapter in loaded) {
          localChapters[chapter.chapterKey] = chapter;
        }
        return loaded;
      }

      Future<List<WorkPlaySourceViewData>> loadSources(
        BangumiSubjectCandidate s,
        BangumiEpisodeEntry episode,
        Future<void>? abortTrigger,
      ) async {
        final key = streamWorkChapterKey(s.id, episode.externalId);
        final local =
            localChapters[key]?.sources ?? const <WorkPlaySourceViewData>[];
        if (ruleSources.isEmpty) return local;
        return <WorkPlaySourceViewData>[...local, ...ruleSources];
      }

      final model = await loadStreamWorkDetail(
        store: _store,
        subject: subject,
        generation: generation,
        isFavorite: _favoriteIds.contains(subject.id),
        abortTrigger: abort.future,
        localChaptersLoader: localBinding == null ? null : loadLocalChapters,
        sourcesLoader: loadSources,
        resumeLoader: resumeBinding?.workResumeLoader,
        selectedChapterKey: selectedChapterKey,
      );
      if (!mounted ||
          generation != _workGeneration ||
          _activeSubject?.id != subject.id) {
        return null;
      }
      final loadedModel = _copyWorkModel(
        model,
        isFavorite: _favoriteIds.contains(subject.id),
        subjectDetail: _activeSubjectDetail,
        episodeStills: _activeEpisodeStills,
      );
      final enabledCount = _playableRulesFromSnapshot(ruleSnapshot).length;
      setState(() {
        _hasConfiguredSources = _hasConfiguredSourcesIn(rawRuleSnapshot);
        _enabledOnlineSourceCount = enabledCount;
        _selectedWorkChapterKey =
            loadedModel.selectedChapterKey ??
            loadedModel.allChapters.firstOrNull?.chapterKey;
        _workModel = loadedModel;
        _workAbort = null;
      });
      return loadedModel;
    } catch (_) {
      if (!mounted ||
          generation != _workGeneration ||
          _activeSubject?.id != subject.id) {
        return null;
      }
      final previous = _workModel;
      if (previous == null) return null;
      setState(() {
        _workModel = _copyWorkModel(
          previous,
          isLoading: false,
          clearLoadingStage: true,
          failureMessage: '作品详情加载失败，请重试',
        );
        _workAbort = null;
      });
      return null;
    }
  }

  List<WorkPlaySourceViewData> _buildRuleSources(
    StreamRuleBindingSnapshot snapshot,
  ) {
    return <WorkPlaySourceViewData>[
      for (final source in snapshot.enabledSources)
        WorkPlaySourceViewData(
          sourceId: encodeStreamRuleSourceId(source.ruleId, source.version),
          displayName: source.name.trim().isEmpty
              ? source.ruleId
              : source.name.trim(),
          detailLabel:
              source.compiled.compatible &&
                  (source.compiled.playReady ||
                      source.compiled.requiresWebview)
              ? '在线播放'
              : '不可用',
          isLocal: false,
          availability:
              source.compiled.compatible &&
                  (source.compiled.playReady ||
                      source.compiled.requiresWebview)
              ? SourceItemAvailability.available
              : SourceItemAvailability.disabled,
          routes: const <WorkPlayRouteViewData>[
            WorkPlayRouteViewData(routeId: 'stream-auto', label: '自动线路'),
          ],
        ),
    ];
  }

  Future<void> _openSeriesGuide() async {
    final model = _workModel;
    if (model == null) return;
    final repository = await _resolveRepo();
    if (!mounted) return;
    if (repository == null) {
      setState(() => _notice = '系列指南需要本地片库');
      return;
    }
    setState(() {
      _seriesGuideOpen = true;
      _seriesGuideWorkId = model.workId;
      _seriesGuideRepository = repository;
      _notice = null;
    });
  }

  void _closeSeriesGuide() {
    if (!_seriesGuideOpen) return;
    setState(() {
      _seriesGuideOpen = false;
      _seriesGuideWorkId = null;
      _seriesGuideRepository = null;
    });
  }

  Future<void> _handleGuideOpenChapter(
    SeriesGuideChapterOpenRequest request,
  ) async {
    final model = _workModel;
    if (model == null) {
      _closeSeriesGuide();
      return;
    }
    final chapter = model.chapterByKey(request.episodeKey);
    _closeSeriesGuide();
    if (chapter == null) {
      if (mounted) setState(() => _notice = '指南章节已返回作品详情');
      return;
    }
    await _handleWorkPlay(
      WorkPlayRequest(
        workId: model.workId,
        seasonKey:
            model.seasonKeyOfChapter(chapter.chapterKey) ??
            model.selectedSeasonKey,
        chapterKey: chapter.chapterKey,
        generation: model.generation,
        startPositionMs: 0,
        reason: WorkPlayReason.chapterTap,
      ),
    );
  }

  Future<void> _handleGuideOpenWork(String localWorkId) async {
    final model = _workModel;
    _closeSeriesGuide();
    if (model == null || localWorkId == model.workId) return;
    if (mounted) setState(() => _notice = '已返回当前作品详情');
  }

  Future<void> _handleWorkPlay(WorkPlayRequest request) async {
    final subject = _activeSubject;
    final model = _workModel;
    if (subject == null || model == null) return;
    if (request.generation != _workGeneration ||
        request.workId != model.workId) {
      _armedAutoContinue = null;
      return;
    }
    final autoContinue =
        request.reason == WorkPlayReason.autoContinueAfterImport;
    if (autoContinue) {
      final armed = _armedAutoContinue;
      _armedAutoContinue = null;
      if (armed == null ||
          armed.generation != request.generation ||
          armed.workId != request.workId ||
          armed.chapterKey != request.chapterKey) {
        return;
      }
    } else {
      _armedAutoContinue = null;
    }
    final sourceId = request.sourceId;
    if (sourceId != null && sourceId.startsWith('ls:')) {
      final binding = widget.localBinding;
      final callback = widget.onPlayLocalTarget;
      if (binding == null || callback == null) {
        if (mounted) setState(() => _notice = '本地来源暂不支持播放');
        return;
      }
      final target = await binding.resolvePlaybackTarget(
        subjectId: subject.id,
        chapterKey: request.chapterKey,
        sourceId: sourceId,
        routeId: request.routeId,
      );
      if (!mounted) return;
      if (target == null) {
        setState(() => _notice = '本地来源不可用，请重新扫描或选择在线来源');
        return;
      }
      setState(() => _notice = null);
      await callback(target);
      return;
    }
    final snapshot = StreamRuleBindingSnapshot.parseSnapshot(
      await _readRuleSnapshotString(),
    );
    final playable = <CompiledStreamRule>[
      for (final source in snapshot.enabledSources)
        if (source.compiled.compatible &&
            (source.compiled.playReady || source.compiled.requiresWebview))
          source.compiled,
    ];
    if (playable.isEmpty) {
      if (mounted) {
        setState(() => _notice = '尚未配置可用的在线播放来源，请先在播放来源设置中导入并启用规则');
      }
      return;
    }
    var manualRuleId = decodeStreamRuleSourceId(sourceId)?.ruleId;
    if (sourceId != null) {
      if (manualRuleId == null ||
          !playable.any((rule) => rule.document.id == manualRuleId)) {
        if (mounted) {
          setState(() => _notice = '所选播放来源不可用，请重新选择');
        }
        return;
      }
    } else if (autoContinue && playable.isNotEmpty) {
      manualRuleId = playable.last.document.id;
    } else if (!snapshot.autoSelectSource) {
      if (mounted) setState(() => _notice = '请选择播放来源');
      return;
    }
    final chapters = _buildPlayChapters(subject, model);
    StreamPlayChapter? selected;
    for (final chapter in chapters) {
      if (chapter.episode.episodeKey == request.chapterKey) {
        selected = chapter;
        break;
      }
    }
    if (selected == null) {
      if (mounted) setState(() => _notice = '该章节暂不支持在线播放');
      return;
    }
    final callback = widget.onPlayIntent;
    if (callback == null) {
      if (mounted) setState(() => _notice = '在线播放尚未接入播放器');
      return;
    }
    final explicitStartMs = switch (request.reason) {
      WorkPlayReason.startFromBeginning => 0,
      WorkPlayReason.continueWatching => request.startPositionMs,
      WorkPlayReason.explicitNearby =>
        request.startPositionMs > 0 ? request.startPositionMs : null,
      WorkPlayReason.chapterTap =>
        request.startPositionMs > 0 ? request.startPositionMs : null,
      WorkPlayReason.autoContinueAfterImport => null,
    };
    final intent = StreamPlayIntent(
      workId: model.workId,
      chapters: chapters,
      selectedEpisode: selected.episode,
      rules: playable,
      autoSelectSource: snapshot.autoSelectSource,
      manualRuleId: manualRuleId,
      manualRoadName: decodeStreamRoadRouteId(request.routeId),
      manualRoadIndex: null,
      explicitNearbyAttempt: request.reason == WorkPlayReason.explicitNearby,
      automatic: false,
      isPlaying: false,
      startPositionMs: explicitStartMs,
      onVerifiedPlayback: _recordVerifiedPlayback,
    );
    if (mounted) setState(() => _notice = null);
    await callback(intent);
  }

  List<CompiledStreamRule> _playableRulesFromSnapshot(
    StreamRuleBindingSnapshot snapshot,
  ) => <CompiledStreamRule>[
    for (final source in snapshot.enabledSources)
      if (source.compiled.compatible &&
          (source.compiled.playReady || source.compiled.requiresWebview))
        source.compiled,
  ];

  List<String> _probeKeywordsForWork(
    BangumiSubjectCandidate subject,
    WorkDetailViewModel model,
  ) {
    final primary = model.title.trim().isNotEmpty
        ? model.title.trim()
        : (subject.nameCn.trim().isNotEmpty
              ? subject.nameCn.trim()
              : subject.name.trim());
    final stripped = stripStreamSeasonBaseAlias(primary);
    final fallbackOriginal = subject.name.trim();
    return StreamSourceProbePool.normalizeKeywords(<String?>[
      primary,
      stripped,
      fallbackOriginal,
    ]);
  }

  Future<void> _openWorkSourceProbeSheet() async {
    final subject = _activeSubject;
    final model = _workModel;
    if (subject == null || model == null) return;
    final rawSnapshot = await _readRuleSnapshotString();
    final snapshot = StreamRuleBindingSnapshot.parseSnapshot(rawSnapshot);
    final playable = _playableRulesFromSnapshot(snapshot);
    if (!mounted) return;
    if (_enabledOnlineSourceCount != playable.length) {
      setState(() => _enabledOnlineSourceCount = playable.length);
    }
    final keywords = _probeKeywordsForWork(subject, model);
    final pool = widget.sourceProbePool ?? const StreamSourceProbePool();
    await showDialog<void>(
      context: context,
      barrierColor: const Color(0x88000000),
      builder: (_) => WorkSourceProbeSheet(
        workTitle: model.title,
        rules: playable,
        keywords: keywords,
        probePool: pool,
        initialCachedResults: _workProbeCache[model.workId],
        preferredRuleId: _workPreferredRuleIds[model.workId],
        onResultsUpdated: (results) {
          _workProbeCache[model.workId] = results;
        },
        onSetPreferredRule: (ruleId, ruleName) async {
          await _setWorkPreferredRule(model.workId, ruleId, ruleName);
        },
        onPlayItem: (selection) {
          unawaited(
            _handleDirectProbePlay(
              subject: subject,
              model: model,
              playable: playable,
              snapshot: snapshot,
              selection: selection,
            ),
          );
        },
      ),
    );
  }

  Future<void> _setWorkPreferredRule(
    String workId,
    String ruleId,
    String ruleName,
  ) async {
    _workPreferredRuleIds[workId] = ruleId;
    final binding = _snapshotBinding;
    if (binding != null) {
      for (var attempt = 0; attempt < 3; attempt++) {
        final preview = await binding.preview((current) {
          final prefs = Map<String, Object?>.from(current.workPreferences);
          prefs['workPreferredRule:$workId'] = ruleId;
          return current.copyWith(workPreferences: prefs);
        });
        if (preview == null) break;
        try {
          final saved = await binding.confirm(preview);
          if (saved.outcome == StreamRuleSnapshotSaveOutcome.added) break;
          if (saved.outcome != StreamRuleSnapshotSaveOutcome.conflict) break;
        } catch (_) {
          break;
        }
      }
    }
    if (mounted) {
      setState(() => _notice = '已将「$ruleName」设为本作品偏好来源');
    }
  }

  Future<void> _handleDirectProbePlay({
    required BangumiSubjectCandidate subject,
    required WorkDetailViewModel model,
    required List<CompiledStreamRule> playable,
    required StreamRuleBindingSnapshot snapshot,
    required WorkSourceProbePlaySelection selection,
  }) async {
    final chapterKey =
        _selectedWorkChapterKey ??
        model.selectedChapterKey ??
        model.allChapters.firstOrNull?.chapterKey;
    if (chapterKey == null) {
      if (mounted) setState(() => _notice = '该作品暂无可播放章节');
      return;
    }
    final chapters = _buildPlayChapters(subject, model);
    StreamPlayChapter? selected;
    for (final chapter in chapters) {
      if (chapter.episode.episodeKey == chapterKey) {
        selected = chapter;
        break;
      }
    }
    selected ??= chapters.firstOrNull;
    if (selected == null) {
      if (mounted) setState(() => _notice = '该章节暂不支持在线播放');
      return;
    }
    final callback = widget.onPlayIntent;
    if (callback == null) {
      if (mounted) setState(() => _notice = '在线播放尚未接入播放器');
      return;
    }
    final intent = StreamPlayIntent(
      workId: model.workId,
      chapters: chapters,
      selectedEpisode: selected.episode,
      rules: playable,
      autoSelectSource: false,
      manualRuleId: selection.ruleId,
      manualWorkKeyword: selection.keyword,
      manualWorkIndex: selection.workIndex,
      manualWorkItem: selection.item,
      explicitNearbyAttempt: false,
      automatic: false,
      isPlaying: false,
      onVerifiedPlayback: _recordVerifiedPlayback,
    );
    if (mounted) setState(() => _notice = null);
    await callback(intent);
  }

  List<StreamPlayChapter> _buildPlayChapters(
    BangumiSubjectCandidate subject,
    WorkDetailViewModel model,
  ) {
    final aliases = _workAliases(subject, model);
    final seasonEpisodeOrdinals = buildSeasonEpisodeOrdinals(<({
      String key,
      int? episodeNumber,
      StreamEpisodeKind kind,
    })>[
      for (final chapter in model.allChapters)
        (
          key: chapter.chapterKey,
          episodeNumber: chapter.episodeNumber,
          kind: _streamEpisodeKind(chapter, model.isMovie),
        ),
    ]);
    final seriesTitle = model.title.trim().isNotEmpty
        ? model.title.trim()
        : _subjectLabel(subject);
    final chapters = <StreamPlayChapter>[];
    for (final chapter in model.allChapters) {
      final season = _inferSeason(subject, model, chapter: chapter);
      final kind = _streamEpisodeKind(chapter, model.isMovie);
      final episodeNumber = kind == StreamEpisodeKind.movie
          ? null
          : chapter.episodeNumber;
      final relativeEpisodeNumber = season >= 2 &&
              kind == StreamEpisodeKind.episode &&
              episodeNumber != null
          ? (chapter.seasonEpisodeNumber ??
              seasonEpisodeOrdinals[chapter.chapterKey])
          : null;
      final seasonEpisodeNumber =
          relativeEpisodeNumber != null &&
                  relativeEpisodeNumber != episodeNumber
              ? relativeEpisodeNumber
              : null;
      final title = chapter.displayTitle;
      chapters.add(
        StreamPlayChapter(
          episode: LogicalEpisodeKey(model.workId, chapter.chapterKey),
          query: StreamEpisodeQuery(
            aliases: aliases,
            seasonNumber: season,
            kind: kind,
            episodeNumber: episodeNumber,
            seasonEpisodeNumber: seasonEpisodeNumber,
            episodeTitle: title,
            segmentPart: StreamSegmentPart.none,
          ),
          displayTitle: title,
          seriesTitle: seriesTitle,
          seasonNumber: season,
          episodeNumber: episodeNumber,
          isNonMainFeature: chapter.kind != WorkChapterKind.main,
          duration: _parseDuration(chapter.durationLabel),
        ),
      );
    }
    return chapters;
  }

  List<String> _workAliases(
    BangumiSubjectCandidate subject,
    WorkDetailViewModel model,
  ) {
    final aliases = expandStreamSearchAliases(<String?>[
      subject.nameCn,
      subject.name,
      ...subject.aliases,
      model.title,
      model.originalTitle,
    ]).toList();
    if (aliases.isEmpty) {
      final fallback = _subjectLabel(subject).trim();
      if (fallback.isNotEmpty) aliases.add(fallback);
    }
    return List<String>.unmodifiable(aliases);
  }

  StreamEpisodeKind _streamEpisodeKind(
    WorkChapterViewData chapter,
    bool isMovie,
  ) {
    if (isMovie) return StreamEpisodeKind.movie;
    final title = chapter.displayTitle;
    if (RegExp(r'总集|回顾|recap', caseSensitive: false).hasMatch(title)) {
      return StreamEpisodeKind.recap;
    }
    if (RegExp(r'\b(?:ova|oad)\b', caseSensitive: false).hasMatch(title) ||
        RegExp(r'特典|番外').hasMatch(title)) {
      return StreamEpisodeKind.ova;
    }
    if (RegExp(r'剧场版|电影|全片').hasMatch(title)) {
      return StreamEpisodeKind.movie;
    }
    return switch (chapter.kind) {
      WorkChapterKind.main => StreamEpisodeKind.episode,
      WorkChapterKind.recap => StreamEpisodeKind.recap,
      WorkChapterKind.special => StreamEpisodeKind.special,
    };
  }

  int _inferSeason(
    BangumiSubjectCandidate subject,
    WorkDetailViewModel model, {
    WorkChapterViewData? chapter,
  }) => inferStreamSeason(subject, model, chapter: chapter);

  Duration? _parseDuration(String? label) {
    final text = label?.trim();
    if (text == null || text.isEmpty) return null;
    final parts = text.split(':');
    if (parts.length < 2 || parts.length > 3) return null;
    final numbers = <int>[];
    for (final part in parts) {
      final value = int.tryParse(part.trim());
      if (value == null || value < 0) return null;
      numbers.add(value);
    }
    if (numbers.length == 2) {
      return Duration(minutes: numbers[0], seconds: numbers[1]);
    }
    return Duration(
      hours: numbers[0],
      minutes: numbers[1],
      seconds: numbers[2],
    );
  }

  Future<void> _recordVerifiedPlayback(
    String ruleId,
    String ruleVersion,
    Uri outputUri,
  ) async {
    if (mounted) widget.onPlaybackVerified?.call();
    final playedAt = (widget.clock ?? DateTime.now)().toUtc();
    final snapshot = _snapshotBinding;
    var saved = false;
    if (snapshot != null) {
      try {
        saved = await snapshot.recordVerifiedPlayback(
          ruleId: ruleId,
          ruleVersion: ruleVersion,
          playedAt: playedAt,
        );
      } catch (_) {
        return;
      }
    } else {
      try {
        final raw = await _workspaceStore.readRuleSnapshot();
        final current = StreamRuleBindingSnapshot.parseSnapshot(raw);
        final updated = recordVerifiedStreamRulePlayback(
          current,
          ruleId: ruleId,
          ruleVersion: ruleVersion,
          outputUri: outputUri,
          playedAt: playedAt,
        );
        if (identical(updated, current)) return;
        saved = await _workspaceStore.writeRuleSnapshot(
          updated.toJsonString(),
        );
      } catch (_) {
        return;
      }
    }
    if (saved && mounted) {
      setState(() => _rulesViewRevision++);
    }
  }

  void _backFromWork() {
    _workAbort?.complete();
    _workAbort = null;
    _completePendingRuleImport(WorkSourceImportOutcome.cancelled);
    _pendingWorkImportRequest = null;
    _armedAutoContinue = null;
    setState(() {
      _workGeneration++;
      _workBuilt = false;
      _activeSubject = null;
      _activeSubjectDetail = null;
      _activeEpisodeStills = const <int, String>{};
      _workModel = null;
      _seriesGuideOpen = false;
      _seriesGuideWorkId = null;
      _seriesGuideRepository = null;
      if (!_discoveryBuilt) _discoveryBuilt = true;
      _pane = _StreamPane.discovery;
    });
    widget.onWorkBack?.call();
  }

  void _cancelWorkLoading() {
    _workAbort?.complete();
    _workAbort = null;
    final model = _workModel;
    if (!mounted || model == null) return;
    setState(() {
      _workModel = _copyWorkModel(
        model,
        isLoading: false,
        clearLoadingStage: true,
        failureMessage: '已取消加载',
      );
    });
  }

  void _retryWorkLoading() {
    final subject = _activeSubject;
    if (subject == null) return;
    _completePendingRuleImport(WorkSourceImportOutcome.cancelled);
    _pendingWorkImportRequest = null;
    _armedAutoContinue = null;
    final generation = ++_workGeneration;
    _workAbort?.complete();
    final abort = Completer<void>();
    _workAbort = abort;
    setState(() {
      _activeSubjectDetail = null;
      _activeEpisodeStills = const <int, String>{};
      _workModel = buildStreamWorkLoadingModel(
        subject: subject,
        isFavorite: _favoriteIds.contains(subject.id),
        generation: generation,
      );
    });
    unawaited(_loadWorkDetail(subject, generation, abort));
    unawaited(_loadSubjectDetail(subject.id, generation, abort));
    unawaited(_loadEpisodeStills(subject, generation, abort));
  }

  void _onWorkFavoriteChanged(bool value) {
    final subject = _activeSubject;
    if (subject == null) return;
    unawaited(_setFavorite(subject, value));
  }

  Future<WorkSourceImportOutcome> _handleAddPlaySource(
    WorkSourceImportRequest request,
  ) {
    final model = _workModel;
    if (_pane != _StreamPane.work ||
        request.generation != _workGeneration ||
        _activeSubject == null ||
        model == null ||
        model.workId != request.workId ||
        model.chapterByKey(request.chapterKey) == null) {
      return Future<WorkSourceImportOutcome>.value(
        WorkSourceImportOutcome.cancelled,
      );
    }
    _completePendingRuleImport(WorkSourceImportOutcome.cancelled);
    _armedAutoContinue = null;
    _pendingWorkImportRequest = request;
    final completer = Completer<WorkSourceImportOutcome>();
    _pendingRuleImport = completer;
    _openRules(returnTo: _StreamPane.work, tab: _SourcesTab.discover);
    return completer.future;
  }

  void _onRepositoryContinueIntent() {
    unawaited(_handleContinueOriginalIntent());
  }

  Future<void> _handleContinueOriginalIntent() async {
    final request = _pendingWorkImportRequest;
    final pending = _pendingRuleImport;
    if (request == null || pending == null || pending.isCompleted) return;
    if (!mounted ||
        _pane != _StreamPane.rules ||
        _rulesReturn != _StreamPane.work ||
        request.generation != _workGeneration ||
        _activeSubject == null ||
        _workModel?.chapterByKey(request.chapterKey) == null) {
      _completePendingRuleImport(WorkSourceImportOutcome.cancelled);
      return;
    }
    final subject = _activeSubject!;
    final generation = request.generation;
    _workAbort?.complete();
    final abort = Completer<void>();
    _workAbort = abort;
    final loaded = await _loadWorkDetail(subject, generation, abort);
    if (!mounted ||
        generation != _workGeneration ||
        _pendingWorkImportRequest != request ||
        _pendingRuleImport != pending ||
        pending.isCompleted) {
      if (mounted &&
          _pendingWorkImportRequest == request &&
          _pendingRuleImport == pending &&
          !pending.isCompleted) {
        _completePendingRuleImport(WorkSourceImportOutcome.cancelled);
      }
      return;
    }
    if (loaded == null) {
      setState(() {
        _pane = _StreamPane.work;
        _rulesReturn = null;
      });
      _completePendingRuleImport(WorkSourceImportOutcome.failed);
      return;
    }
    final token = _AutoContinueToken(
      generation: generation,
      workId: request.workId,
      chapterKey: request.chapterKey,
    );
    _armedAutoContinue = token;
    setState(() {
      _pane = _StreamPane.work;
      _rulesReturn = null;
    });
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted ||
        _pendingWorkImportRequest != request ||
        _pendingRuleImport != pending ||
        pending.isCompleted) {
      if (identical(_armedAutoContinue, token)) _armedAutoContinue = null;
      return;
    }
    _completePendingRuleImport(WorkSourceImportOutcome.succeeded);
  }

  void _completePendingRuleImport(WorkSourceImportOutcome outcome) {
    final pending = _pendingRuleImport;
    _pendingRuleImport = null;
    _pendingWorkImportRequest = null;
    if (pending == null || pending.isCompleted) return;
    pending.complete(outcome);
  }

  List<WorkSeasonViewData> _applyEpisodeStills(
    List<WorkSeasonViewData> seasons,
    Map<int, String>? stills,
  ) => applyStreamEpisodeStills(seasons, stills);

  WorkDetailViewModel _copyWorkModel(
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
  }) => WorkDetailViewModel(
    workId: model.workId,
    title: model.title,
    originalTitle: model.originalTitle,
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
    subjectDetail: subjectDetail ?? model.subjectDetail,
  );

  // --------------------------------------------------------------------- build

  Widget _buildWorkPane() {
    final model = _workModel;
    if (model == null) return const SizedBox.shrink();
    return WorkDetailView(
      key: ValueKey<String>(
        'stream-work-${model.workId}-${model.generation}',
      ),
      model: model,
      onBack: _backFromWork,
      playPhase: _playPhase,
      onCancelPlayPhase: widget.onCancelPlayPhase,
      onPlayChapter: (request) {
        final external = widget.onPlayRequest;
        if (external != null) {
          external(request);
          return;
        }
        unawaited(_handleWorkPlay(request));
      },
      onSourceModeChanged: (mode) {
        final current = _workModel;
        if (current == null) return;
        setState(() => _workModel = _copyWorkModel(current, sourceMode: mode));
      },
      onFavoriteChanged: _onWorkFavoriteChanged,
      onOpenSeriesGuide: _openSeriesGuide,
      onIntentChanged: (intent) {
        _selectedWorkChapterKey = intent.chapterKey;
      },
      onAddPlaySource: _handleAddPlaySource,
      onCancelLoading: model.isLoading ? _cancelWorkLoading : null,
      onRetryLoading: model.failureMessage != null && _activeSubject != null
          ? _retryWorkLoading
          : null,
      onOpenChallengeWindow: widget.onOpenWebViewChallenge,
      onCancelChallenge: widget.onCancelWebViewChallenge,
      enabledOnlineSourceCount: _enabledOnlineSourceCount,
      onOpenSourceProbeSheet: _openWorkSourceProbeSheet,
    );
  }

  String _sourcesTabLabel(_SourcesTab tab) => switch (tab) {
    _SourcesTab.local => '本地规则',
    _SourcesTab.discover => '发现来源',
    _SourcesTab.installed => '已安装',
    _SourcesTab.manage => '管理仓库',
  };

  StreamRepositoryTab _repositoryTabFor(_SourcesTab tab) => switch (tab) {
    _SourcesTab.local => StreamRepositoryTab.discover,
    _SourcesTab.discover => StreamRepositoryTab.discover,
    _SourcesTab.installed => StreamRepositoryTab.installed,
    _SourcesTab.manage => StreamRepositoryTab.manage,
  };

  Future<void> _runRuleDiagnostic(
    StreamRuleStoredRule stored,
    StreamRuleDiagnosticInput input,
    StreamRuleDiagnosticProgress onProgress,
  ) async {
    final sniffer = MethodChannelWebViewSniffer();
    try {
      await runStreamRuleDiagnostic(
        rule: stored.compiled,
        input: input,
        onProgress: onProgress,
        webViewSniffer: sniffer,
      );
    } finally {
      await sniffer.dispose();
    }
  }

  Widget _buildRulesPane() {
    final tokens = VelaAppearanceScope.of(context);
    final showRulesHeader = !widget.embedded ||
        widget.initialDestination != StreamWorkspaceDestination.rules ||
        _rulesReturn != null;
    return Column(
      children: <Widget>[
        if (showRulesHeader)
          _StreamPaneHeader(
            paneKey: 'stream-workspace-back-rules',
            title: '播放来源设置',
            onBack: _backFromRules,
          ),
        Container(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          decoration: BoxDecoration(
            color: tokens.surfaceColor.withValues(alpha: 0.72),
            border: Border(
              bottom: BorderSide(color: tokens.hairlineBorderColor),
            ),
          ),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              for (final tab in _SourcesTab.values)
                ChoiceChip(
                  key: ValueKey<String>('stream-sources-tab-${tab.name}'),
                  label: Text(_sourcesTabLabel(tab)),
                  selected: _sourcesTab == tab,
                  onSelected: (_) {
                    if (_sourcesTab == tab) return;
                    setState(() {
                      _sourcesTab = tab;
                      _repositoryViewRevision++;
                    });
                  },
                ),
            ],
          ),
        ),
        Expanded(
          child: _sourcesTab == _SourcesTab.local
              ? KeyedSubtree(
                  key: ValueKey<String>('stream-rules-rev-$_rulesViewRevision'),
                  child: StreamRuleBindingView(
                    key: const ValueKey<String>('stream-workspace-rules'),
                    readSnapshot: _readRuleSnapshotString,
                    writeSnapshot: _writeRuleSnapshotString,
                    onPickJsonFiles: widget.pickRuleJsonFiles,
                    onEnabledSourcesChanged: (_) =>
                        unawaited(_refreshConfiguredSources()),
                    onImportResult: (saved) {
                      if (saved) {
                        unawaited(_refreshConfiguredSources());
                      }
                    },
                    onRunRuleDiagnostic: _runRuleDiagnostic,
                    clock: widget.clock,
                  ),
                )
              : KeyedSubtree(
                  key: ValueKey<String>(
                    'stream-repository-${_sourcesTab.name}-$_repositoryViewRevision',
                  ),
                  child: StreamRepositoryBindingView(
                    key: const ValueKey<String>(
                      'stream-workspace-repository',
                    ),
                    repositoryResolver: _resolveRepo,
                    repositoryFetcher: widget.repositoryFetcher,
                    repositoryCapabilities: widget.repositoryCapabilities,
                    pickDirectRuleFiles: widget.pickRuleJsonFiles == null
                        ? null
                        : () async {
                            final payloads =
                                await widget.pickRuleJsonFiles!.call();
                            return payloads
                                ?.map(_normalizeDirectRuleText)
                                .toList(growable: false);
                          },
                    pasteDirectRuleText: widget.pasteDirectRuleText == null
                        ? null
                        : () async {
                            final text =
                                await widget.pasteDirectRuleText!.call();
                            return text == null
                                ? null
                                : _normalizeDirectRuleText(text);
                          },
                    shareEntry: widget.shareEntry,
                    onContinueOriginalIntent: _onRepositoryContinueIntent,
                    clock: widget.clock,
                    initialTab: _repositoryTabFor(_sourcesTab),
                  ),
                ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return Material(
      color: widget.topSafeInset > 0
          ? Colors.transparent
          : tokens.stageMaskColor,
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          if (_discoveryBuilt)
            Offstage(
              offstage: _pane != _StreamPane.discovery,
              child: TickerMode(
                enabled: _pane == _StreamPane.discovery,
                child: Padding(
                  padding: EdgeInsets.only(top: widget.topSafeInset),
                  child: StreamDiscoveryView(
                    key: const ValueKey<String>('stream-discovery-view'),
                    onOpenSubject: _openSubject,
                    onManageSources: widget.onOpenOnlineSources ??
                        () => _openRules(
                          returnTo: _StreamPane.discovery,
                          tab: _SourcesTab.discover,
                        ),
                    onBack: widget.embedded ? null : widget.onClose,
                    loadCurrentSeason: _loadCurrentSeason,
                    loadCalendar: _loadCalendar,
                    loadPopular: _loadPopular,
                    loadFavorites: _loadFavorites,
                    loadSearch: _loadSearch,
                    favoriteIds: _favoriteIds,
                    onToggleFavorite: _onDiscoveryToggleFavorite,
                    hasConfiguredSources: _hasConfiguredSources,
                    initialSection: widget.initialDiscoverySection,
                    initialSearchQuery: widget.initialSearchQuery,
                  ),
                ),
              ),
            ),
          if (_workBuilt && _workModel != null)
            Offstage(
              offstage: _pane != _StreamPane.work,
              child: TickerMode(
                enabled: _pane == _StreamPane.work,
                child: _buildWorkPane(),
              ),
            ),
          if (_rulesBuilt)
            Offstage(
              offstage: _pane != _StreamPane.rules,
              child: TickerMode(
                enabled: _pane == _StreamPane.rules,
                child: Padding(
                  padding: EdgeInsets.only(top: widget.topSafeInset),
                  child: _buildRulesPane(),
                ),
              ),
            ),
          if (_notice != null)
            Positioned(
              top: 44,
              right: 24,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Container(
                  key: const ValueKey<String>('stream-workspace-notice'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 9,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFF2B2012).withValues(alpha: 0.96),
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                    border: Border.all(color: const Color(0x70FFB74D)),
                    boxShadow: const <BoxShadow>[
                      BoxShadow(
                        color: Color(0x66000000),
                        blurRadius: 16,
                        offset: Offset(0, 6),
                      ),
                    ],
                  ),
                  child: Text(
                    _notice!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: VelaTypographyTokens.label,
                    ),
                  ),
                ),
              ),
            ),
          if (_seriesGuideOpen &&
              _seriesGuideRepository != null &&
              _seriesGuideWorkId != null)
            Positioned.fill(
              child: SeriesGuideProductionView(
                key: const ValueKey<String>('stream-workspace-series-guide'),
                scope: SeriesGuideScope(
                  SeriesGuideScopeKind.work,
                  _seriesGuideWorkId!,
                ),
                repository: _seriesGuideRepository!,
                bangumiStore: _store,
                onOpenChapter: _handleGuideOpenChapter,
                onOpenWork: _handleGuideOpenWork,
                onClose: _closeSeriesGuide,
              ),
            ),
        ],
      ),
    );
  }
}

int inferStreamSeason(
  BangumiSubjectCandidate subject,
  WorkDetailViewModel model, {
  WorkChapterViewData? chapter,
}) {
  if (chapter != null) {
    final seasonKey = model.seasonKeyOfChapter(chapter.chapterKey);
    if (seasonKey != null) {
      final season = model.seasonByKey(seasonKey);
      if (season != null) {
        final parsed = parseStreamSeasonText(
          '${season.label} ${season.seasonKey}',
        );
        if (parsed != null) return parsed;
      }
      if (model.seasons.length > 1) {
        final index = model.seasons.indexWhere(
          (item) => item.seasonKey == seasonKey,
        );
        if (index >= 0) return index + 1;
      }
    }
  }
  final corpus = <String>[
    subject.nameCn,
    subject.name,
    ...subject.aliases,
    model.title,
    if (model.originalTitle != null) model.originalTitle!,
  ].where((value) => value.trim().isNotEmpty).join(' ');
  final parsed = parseStreamSeasonText(corpus);
  if (parsed != null) return parsed;
  if (chapter != null &&
      chapter.seasonEpisodeNumber != null &&
      chapter.episodeNumber != null &&
      chapter.seasonEpisodeNumber! > 0 &&
      chapter.seasonEpisodeNumber != chapter.episodeNumber) {
    return 2;
  }
  return 1;
}

int? parseStreamSeasonText(String corpus) {
  if (corpus.trim().isEmpty) return null;
  final patterns = <RegExp>[
    RegExp(r'第\s*([0-9零〇一二两兩三四五六七八九十百]+)\s*[季期]'),
    RegExp(r'(?<![0-9])([0-9]{1,2})\s*期'),
    RegExp(r'\bS(?:eason)?\s*0*(\d{1,2})\b', caseSensitive: false),
    RegExp(r'\b(\d{1,2})(?:st|nd|rd|th)\s+Season\b', caseSensitive: false),
    RegExp(
      r'(?<![a-z0-9])part\s*[._-]?\s*([0-9]{1,2})(?![0-9])',
      caseSensitive: false,
    ),
  ];
  for (final pattern in patterns) {
    final match = pattern.firstMatch(corpus);
    if (match == null) continue;
    final parsed = _parseStreamSeasonToken(match.group(1) ?? '');
    if (parsed != null && parsed > 0) return parsed;
  }
  if (RegExp(r'(?:(?<![a-z])ii(?![a-z])|[Ⅱⅱ])', caseSensitive: false)
      .hasMatch(corpus)) {
    return 2;
  }
  return null;
}

int? _parseStreamSeasonToken(String raw) {
  final token = raw.trim();
  if (token.isEmpty) return null;
  final direct = int.tryParse(token);
  if (direct != null) return direct;
  const digits = <String, int>{
    '零': 0,
    '〇': 0,
    '一': 1,
    '二': 2,
    '两': 2,
    '三': 3,
    '四': 4,
    '五': 5,
    '六': 6,
    '七': 7,
    '八': 8,
    '九': 9,
  };
  var total = 0;
  var current = 0;
  var seen = false;
  for (final rune in token.runes) {
    final char = String.fromCharCode(rune);
    final digit = digits[char];
    if (digit != null) {
      current = digit;
      seen = true;
      continue;
    }
    if (char == '十') {
      final tens = current == 0 ? 1 : current;
      total += tens * 10;
      current = 0;
      seen = true;
      continue;
    }
    if (char == '百') {
      final hundreds = current == 0 ? 1 : current;
      total += hundreds * 100;
      current = 0;
      seen = true;
      continue;
    }
    return null;
  }
  if (!seen) return null;
  return total + current;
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
        border: Border(
          bottom: BorderSide(color: tokens.hairlineBorderColor),
        ),
      ),
      child: Row(
        children: <Widget>[
          TextButton.icon(
            key: ValueKey<String>(paneKey),
            onPressed: onBack,
            icon: const Icon(Icons.arrow_back_rounded, size: 18),
            label: const Text('返回'),
            style: TextButton.styleFrom(foregroundColor: Colors.white70),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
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
