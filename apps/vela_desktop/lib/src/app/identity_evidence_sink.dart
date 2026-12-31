import 'dart:async';

import 'package:vela_core/vela_core.dart';

import '../media/bangumi/index.dart';
import 'danmaku_session/index.dart' show DanmakuSessionCoordinator;
import 'display_info_coordinator.dart';
import 'playback_queue_coordinator.dart';

/// One accumulator per playback generation. The session exposes [identity]
/// read-only. Neither history inheritance nor display alignment submits a
/// second write. Only independent resolver, user and match results enter here.
class IdentityEvidenceSink {
  IdentityEvidenceSink({
    required this.item,
    required this.generation,
    required this.isCurrent,
    required this.queue,
    required this.display,
    required this.danmaku,
    required this.enqueue,
    this.inheritPlayback = true,
  }) : _identity = item.episodeIdentity;

  // A library open already has an authoritative target and slot. Exact
  // identity evidence still applies, including late confirmations.
  final bool inheritPlayback;
  final MediaItem item;
  final int generation;
  final bool Function(int) isCurrent;
  final PlaybackQueueCoordinator queue;
  final DisplayInfoCoordinator display;
  final DanmakuSessionCoordinator danmaku;
  final Future<void> Function(Future<void> Function()) enqueue;

  MediaEpisodeIdentity? _identity;
  MediaEpisodeIdentity? get identity => _identity;
  bool _resolved = false;
  int? _confirmedId;
  int? _manualId;
  bool _manualBindingExplicit = false;

  bool _accepts(int token) => token == generation && isCurrent(token);

  /// The resolver can finish after a manual choice or display match. Combine
  /// these before the one post-open history write, including any exact hit.
  Future<void> resolve(MediaEpisodeIdentity? result, String? initialKey) async {
    if (!isCurrent(generation) || _resolved) return;
    _resolved = true;
    final info = display.infoForItem(item, result);
    final itemRevision = item.metadata['localFileRevision'];
    var recent = queue.historyStore.findByLocator(
      item.locator,
      fileRevision: itemRevision,
      partialHash16Mb: result?.partialFileHash16Mb,
    );
    if (recent == null && itemRevision == null) {
      recent = queue.historyStore.findByLocator(item.locator);
    }
    if (!_manualBindingExplicit) {
      _manualId = recent == null
          ? null
          : queue.historyStore.findManualBangumiBindingForEntry(recent)
              ?.bangumiSubjectId;
      if (_manualId != null) _manualBindingExplicit = true;
    }
    final id = _manualBindingExplicit
        ? _manualId
        : (_confirmedId ?? info?.bangumiSubjectId);
    var merged = result;
    if (merged != null && id != null && id > 0) {
      merged = _merge(merged, id);
    }
    if (recent != null &&
        merged != null &&
        recent.conflictsWithEpisodeIdentity(merged)) {
      await queue.discardConflictingDirectResume(generation);
      if (!isCurrent(generation)) return;
    }
    final inherited = merged == null ? null : queue.claimInheritance(
      item, merged, generation, lateConfirmation: false,
    );
    final metadataInherited = merged == null ||
            (_manualBindingExplicit && _manualId == null)
        ? null
        : inherited ??
            queue.historyStore
                .findMetadataBindingInheritance(
                  merged,
                  excludeLocator: item.locator,
                )
                ?.entry;
    if (merged != null && metadataInherited != null) {
      merged = _merge(
        merged,
        merged.series.bangumiId ?? metadataInherited.bangumiSubjectId,
        source: metadataInherited,
      );
    }
    _identity = merged;
    if (inheritPlayback && inherited != null) await queue.applyInheritance(inherited, generation);
    if (!isCurrent(generation)) return;
    display.alignResolvedIdentity(item, _identity, initialKey);
    if (isCurrent(generation)) display.reflectSubject(item, _identity);
  }

  /// Display results also carry titles that can rescue a failed sidecar
  /// lookup even when they do not carry a new subject ID.
  void backfill(int token, MediaDisplayInfo info, String path) {
    if (!_accepts(token) ||
        DisplayInfoCoordinator.normalizeLocator(path) !=
            DisplayInfoCoordinator.normalizeLocator(item.locator)) {
      return;
    }
    final id = info.bangumiSubjectId;
    if ((_manualBindingExplicit || _manualId != null) && _manualId != id) return;
    final previous = _identity;
    final changed = id != null && id > 0 ? _commit(id) : null;
    final subject = _identity?.series.bangumiId;
    display.publishBackfill(id == null && subject != null
        ? info.copyWith(bangumiSubjectId: subject)
        : info);
    _refreshBinding(changed);
    if (_accepts(token) && (info.source == DisplayTitleSource.bangumiMatched ||
        info.source == DisplayTitleSource.manualOverride)) {
      unawaited(danmaku.retryWithDisplayInfo(info: info, rawPath: path, previous: previous));
    }
  }

  /// The history store already updated the whole series. Reflect only the
  /// active member and never feed a correction back into the series write.
  void correct(int token, int? id) {
    if (!_accepts(token)) return;
    _manualId = id;
    _manualBindingExplicit = true;
    _refreshBinding(_commit(id, corrected: true));
  }

  void _refreshBinding(MediaEpisodeIdentity? changed) {
    if (changed != null && isCurrent(generation) && identical(_identity, changed)) {
      danmaku.refreshIdentity(changed, generation);
    }
  }

  MediaEpisodeIdentity? _commit(int? id, {bool corrected = false}) {
    _confirmedId = id;
    final current = _identity;
    if (current == null || current.series.bangumiId == id) return null;

    var merged = _merge(current, id);
    final inherited = !_resolved || id == null ? null : queue.claimInheritance(
      item, merged, generation, lateConfirmation: true,
    );
    final metadataInherited = inherited ??
        (!corrected && id != null
            ? queue.historyStore
                .findMetadataBindingInheritance(
                  merged,
                  excludeLocator: item.locator,
                )
                ?.entry
            : null);
    if (metadataInherited != null) {
      merged = _merge(
        merged,
        id ?? metadataInherited.bangumiSubjectId,
        source: metadataInherited,
      );
    }
    _identity = merged;
    if (!_resolved) return null;

    final recent = queue.historyStore.findByLocator(
      item.locator,
      fileRevision: item.metadata['localFileRevision'],
      partialHash16Mb: merged.partialFileHash16Mb,
    );
    if (!corrected &&
        recent != null &&
        !recent.conflictsWithEpisodeIdentity(merged)) {
      unawaited(queue.historyStore.updateRecentMetadata(
        item.locator,
        expectedThumbnailSourceKey: recent.thumbnailSourceKey,
        bangumiSubjectId: id,
        seriesKey: merged.series.seriesKey,
        episodeNumber: merged.episodeNumber,
      ));
    }
    if (inheritPlayback && (inherited != null || !corrected)) {
      unawaited(enqueue(() async {
        if (!isCurrent(generation) || !identical(_identity, merged)) return;
        if (inherited != null) {
          await queue.applyInheritance(inherited, generation);
          if (!isCurrent(generation)) return;
        }
        await queue.persistCurrentWatchProgress(force: true);
      }));
    }
    return merged;
  }

  /// Confirmed evidence from the inherited record fills the gaps; guessed
  /// fields are never synthesized here.
  static MediaEpisodeIdentity _merge(
    MediaEpisodeIdentity identity,
    int? id, {
    RecentWatchEntry? source,
  }) {
    final series = identity.series;
    final key = series.seriesKey ?? source?.seriesKey;
    final number = identity.episodeNumber ?? source?.episodeNumber;
    if (key == series.seriesKey && number == identity.episodeNumber &&
        id == series.bangumiId) {
      return identity;
    }
    return MediaEpisodeIdentity(
      episodeKey: identity.episodeKey,
      series: MediaIdentity(
        canonicalId: series.canonicalId,
        title: series.title,
        bangumiId: id,
        seriesKey: key,
        tmdbId: series.tmdbId,
        dandanAnimeId: series.dandanAnimeId,
        coverUri: series.coverUri,
        librarySeriesId: series.librarySeriesId,
        externalIds: Map.unmodifiable({
          for (final entry in series.externalIds.entries)
            if (entry.key != 'bangumi') entry.key: entry.value,
          if (id != null) 'bangumi': '$id',
        }),
      ),
      episodeIndex: source == null ? identity.episodeIndex : number ?? identity.episodeIndex,
      episodeNumber: number,
      episodeTitle: identity.episodeTitle,
      dandanEpisodeId: identity.dandanEpisodeId,
      partialFileHash16Mb: identity.partialFileHash16Mb,
    );
  }
}
