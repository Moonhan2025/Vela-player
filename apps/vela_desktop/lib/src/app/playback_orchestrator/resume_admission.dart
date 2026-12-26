import 'package:vela_core/vela_core.dart';

import '../../media/bangumi/index.dart' show LocalWatchHistoryStore;
import '../stream_play/index.dart' show StreamOpenBusinessFailure;
import '../workspace_library_coordinator.dart';

/// No preferences or bookmarks are published while the library is suspended.
Future<
  ({
    int? start,
    bool explicit,
    ({int positionMs, DateTime at})? bookmark,
    SourceItemKey? key,
  })
>
resolveLocalResume(
  WorkspaceLibraryCoordinator library,
  LogicalEpisodeKey episode,
  DateTime Function() now, {
  int? startPositionMs,
  SourceItemRef? preferredSource,
  ({int positionMs, DateTime at})? bookmark,
  SourceItemKey? sourceKey,
}) async {
  final explicit = startPositionMs != null && startPositionMs > 0;
  final proof = await library.resolveLegacyLocalResumeSource(
    episode,
    preferredSource: explicit ? preferredSource : null,
    preferPreferredSource: explicit,
  );
  if (explicit && (proof != null || sourceKey != null)) {
    return (
      start: null,
      explicit: true,
      bookmark: (positionMs: startPositionMs, at: now()),
      key: sourceKey ?? proof!.sourceKey,
    );
  }
  if (bookmark != null) {
    sourceKey ??= proof?.sourceKey;
  } else if (proof?.positionMs case final int position when position > 0) {
    bookmark = (positionMs: position, at: proof!.at ?? now());
    sourceKey = proof.sourceKey;
  }
  return (
    start: startPositionMs,
    explicit: false,
    bookmark: bookmark,
    key: sourceKey,
  );
}

typedef ChapterProof = ({
  Query query,
  StreamIdentity target,
  StreamIdentity reference,
  EpisodeAlignment alignment,
});

/// Both projections come from one catalogue revision. A match can authorize
/// reuse, but never supplies an item, a history key or a danmaku binding.
final class ChapterAdmission {
  ChapterAdmission(this.engine, this.offline, this.memory);
  final IdentityEngine engine;
  final OfflineIdentity offline;
  final SessionBindings memory;

  StreamOpenBusinessFailure? check(PlaybackQueueEntry row, ChapterProof proof) {
    final query = proof.query;
    final evidence = offline.resolve(query.input);
    final result = engine.resolve(query, memory: memory, offline: evidence);
    final subject = result.subject;
    final season = row.seasonNumber;
    final alignment = proof.alignment;
    const wrong = StreamOpenBusinessFailure.wrongEpisode;
    if (evidence.status == ResolutionStatus.wrongSeason ||
        (season != null &&
            (query.sourceSeason != null && query.sourceSeason != season ||
                alignment.targetSeasonNumber != null &&
                    alignment.targetSeasonNumber != season ||
                subject != null && subject.season != season))) {
      return StreamOpenBusinessFailure.wrongSeason;
    }
    if (result.verdict != Verdict.confirmed ||
        subject == null ||
        !subject.trusted ||
        subject.stale ||
        subject.kind != Kind.regular ||
        season == null ||
        row.episodeNumber == null ||
        row.isNonMainFeature) {
      return wrong;
    }
    final item = row.item;
    final target = proof.target;
    if (target.sourceKey !=
            (endpointId: item.providerId, providerItemId: item.id) ||
        row.logicalEpisodeKey != null &&
            row.logicalEpisodeKey != target.episode ||
        !StreamAdmissionPolicy()
            .decide(target: target, reference: proof.reference)
            .inheritProgress) {
      return wrong;
    }
    final chapter = subject.chapters
        .where((c) => c.number == result.local.singleOrNull)
        .singleOrNull;
    if (chapter == null || chapter.ids[item.providerId] != item.id) {
      return wrong;
    }
    final external = int.tryParse(chapter.ids['bangumi'] ?? '');
    final prior = item.episodeIdentity;
    if (prior != null &&
        (prior.episodeKey != target.episode.episodeKey ||
            (prior.series.librarySeriesId ?? prior.series.canonicalId) !=
                target.episode.resolvedSeriesId)) {
      return wrong;
    }
    if (external == null ||
        prior?.series.bangumiId != null &&
            subject.ids['bangumi'] != prior!.series.bangumiId.toString() ||
        prior?.episodeNumber != null &&
            prior!.episodeNumber != chapter.number) {
      return wrong;
    }
    final actual = alignment.match<String>([
      (
        episodeKey: item.id,
        seasonNumber: season,
        episodeNumber: row.episodeNumber,
        isSpecial: false,
      ),
    ]);
    return actual.byEpisodeKey[item.id] == external ? null : wrong;
  }
}

typedef SourceChapterOpen = ({
  PlaybackQueue queue,
  Duration position,
  bool Function() current,
});

MediaOpenRequest atChapterPosition(
  MediaOpenRequest request,
  Duration position,
) {
  if (request.uri.trim().isEmpty) throw StateError('Missing playable media');
  return MediaOpenRequest(
    uri: request.uri,
    headers: request.headers,
    startPosition: position,
    autoPlay: request.autoPlay,
    externalSubtitles: request.externalSubtitles,
  );
}

/// Binds W1 to the current immutable source directory. Replacement revokes
/// previous callbacks and refreshes. Ordinary lookups must check ownership.
final class SourceChapters {
  SourceChapters(this._open, this._playing, this._danmaku);
  final Future<bool> Function(SourceChapterOpen) _open;
  final MediaItem? Function() _playing;
  final void Function(MediaItem) _danmaku;
  OfflineSession? _session;
  OfflineSession? get session => _session;
  MetadataChain? _chain;
  String? _key;

  // Keep the normal local provider's resume/slot policy until disconnect.
  bool _local = false;
  bool _workspaceOnly = false;
  bool get handlesNavigation =>
      !_workspaceOnly &&
      _session != null &&
      (!_local || _session!.phase != ConnectionPhase.online);

  void bindLocal(
    PlaybackQueue Function() directory,
    LocalWatchHistoryStore history,
  ) {
    final first = directory().current?.item;
    if (first == null || first.kind != MediaSourceKind.localFile) return;
    bind(
      key: first.providerId,
      directory: directory,
      snapshot: (item) {
        final entry = item == null
            ? null
            : history.findByLocator(
                item.locator,
                fileRevision: item.metadata['localFileRevision'],
                partialHash16Mb: item.episodeIdentity?.partialFileHash16Mb,
              );
        final title = entry?.bangumiChineseTitle;
        return (
          progress: entry?.lastPosition ?? Duration.zero,
          manualTitle: entry == null
              ? null
              : history.getManualTitle(entry.episodeKey),
          cached: title == null
              ? null
              : MetadataPatch(
                  first.providerId,
                  title,
                  cover: entry?.bangumiCoverUrl,
                ),
        );
      },
      // This local view has no remote readers or write-back adapter.
      commit: (_) => throw StateError('Local directory is read-only'),
    );
    _local = true;
  }

  void clear() {
    _local = false;
    _session?.lostNetwork();
    _session = null;
    _chain = null;
    _key = null;
  }

  /// [snapshot] supplies only the exact source's bookmark. For an inferred
  /// match [proof] must supply independent chapter and partition evidence.
  void bind({
    required String key,
    required PlaybackQueue Function() directory,
    required WatchSnapshot Function(MediaItem? item) snapshot,
    required void Function(MetadataPatch) commit,
    MetadataChain? metadataChain,
    bool workspaceOnly = false,
    Map<MetadataSourceTier, MetadataRead> readers = const {},
    List<String> Function()? calendar,
    Iterable<MediaItem> Function(String)? searchIndex,
    ({IdentityEngine engine, OfflineIdentity offline, SessionBindings memory})?
    catalog,
    ChapterProof? Function(MediaItem)? proof,
  }) {
    clear();
    _workspaceOnly = workspaceOnly;
    final admission = catalog == null
        ? null
        : ChapterAdmission(catalog.engine, catalog.offline, catalog.memory);
    final chain = metadataChain ?? MetadataChain(readers);
    _key = key;
    _chain = chain;
    late final OfflineSession owner;
    bool live() => identical(owner, _session);
    PlaybackQueue queue() {
      if (!live()) return const PlaybackQueue.empty();
      final source = directory();
      final playing = _playing();
      if (playing == null) return source;
      final index = source.entries.indexWhere(
        (e) => identical(e.item, playing),
      );
      return index < 0 || index == source.currentIndex
          ? source
          : PlaybackQueue(entries: source.entries, currentIndex: index);
    }

    Future<bool> dispatch(ChapterAction action) async {
      // The workspace displays the queue but never admits raw chapter opens.
      if (workspaceOnly) return false;
      final item = action.item;
      final source = queue();
      final index = source.entries.indexWhere((e) => identical(e.item, item));
      if (index < 0 ||
          item.id.isEmpty ||
          item.providerId.isEmpty ||
          item.locator.trim().isEmpty) {
        return false;
      }
      final row = source.entries[index];
      final evidence = _selecting ? null : proof?.call(item);
      if (!_selecting && (proof != null || admission != null)) {
        if (admission == null ||
            evidence == null ||
            admission.check(row, evidence) != null) {
          return false;
        }
      }
      final revision = admission?.memory.revision;
      bool current() {
        if (!live() || revision != admission?.memory.revision) return false;
        final rows = directory().entries;
        if (index >= rows.length || !identical(rows[index].item, item)) {
          return false;
        }
        if (evidence == null) return true;
        final latest = proof!(item);
        return identical(rows[index], row) &&
            latest?.target == evidence.target &&
            latest?.reference == evidence.reference;
      }

      if (!current()) return false;
      return _open((
        queue: PlaybackQueue(entries: source.entries, currentIndex: index),
        position: action.position,
        current: current,
      ));
    }

    owner = OfflineSession(
      key: key,
      chain: chain,
      snapshot: () => snapshot(queue().current?.item),
      commit: (patch) {
        if (live()) commit(patch);
      },
      queue: queue,
      calendar: calendar ?? () => const [],
      searchSource: (text) => queue().entries
          .map((e) => e.item)
          .where((item) => item.displayTitle.contains(text)),
      searchIndex: searchIndex ?? (_) => const [],
      open: (action) {
        if (live()) _sent = dispatch(action);
      },
      startDanmaku: (item) {
        final active = _playing();
        if (!live() || active == null) return;
        if (identical(active, item) ||
            (_local && active.locator == item.locator)) {
          _danmaku(active);
        }
      },
    );
    _session = owner;
  }

  Future<MetadataResult?> lookup() async {
    final owner = _session;
    if (owner == null) return null;
    final result = await _chain!.lookup(
      _key!,
      offline: owner.phase == ConnectionPhase.offline,
    );
    return identical(owner, _session) ? result : null;
  }

  // OfflineSession emits a synchronous action or none. Return only the future
  // emitted by this call, never a pending operation from an earlier selection.
  Future<bool>? _sent;
  bool _selecting = false;
  Future<bool> _issue(
    void Function(OfflineSession) command, {
    bool selecting = false,
  }) {
    final owner = _session;
    if (owner == null) return Future.value(false);
    _sent = null;
    _selecting = selecting;
    try {
      command(owner);
      return _sent ?? Future.value(false);
    } finally {
      _sent = null;
      _selecting = false;
    }
  }

  Future<bool> resume() => _issue((s) => s.resume());
  Future<bool> select(int index) =>
      _issue((s) => s.select(index), selecting: true);
  Future<bool> autoNext() => _issue((s) => s.autoNext());
}
