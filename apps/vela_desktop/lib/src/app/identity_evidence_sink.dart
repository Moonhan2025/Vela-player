import 'dart:async';

import 'package:vela_core/vela_core.dart';

import '../media/local_file_media_source_provider.dart';
import 'danmaku_session_coordinator.dart';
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

  bool _accepts(int token) => token == generation && isCurrent(token);

  /// The resolver can finish after a manual choice or display match. Combine
  /// these before the one post-open history write, including any exact hit.
  Future<void> resolve(MediaEpisodeIdentity? result, String? initialKey) async {
    if (!isCurrent(generation) || _resolved) return;
    _resolved = true;
    final info = display.infoForItem(item, result);
    final recent = queue.historyStore.findByLocator(item.locator);
    if (recent != null) {
      _manualId = queue.historyStore.findManualBangumiBindingForEntry(recent)
          ?.bangumiSubjectId;
    }
    final id = _manualId ?? _confirmedId ?? info?.bangumiSubjectId;
    var merged = result;
    if (merged != null && id != null && id > 0) {
      merged = _merge(merged, id);
    }
    final inherited = merged == null ? null : queue.claimInheritance(
      item, merged, generation, lateConfirmation: false,
    );
    if (merged != null && inherited != null) {
      merged = _merge(merged, merged.series.bangumiId ?? inherited.bangumiSubjectId,
          source: inherited);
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
    if (_manualId != null && _manualId != id) return;
    final changed = id != null && id > 0 ? _commit(id) : null;
    final subject = _identity?.series.bangumiId;
    display.publishBackfill(id == null && subject != null
        ? info.copyWith(bangumiSubjectId: subject)
        : info);
    _refreshBinding(changed);
    if (_accepts(token) && (info.source == DisplayTitleSource.bangumiMatched ||
        info.source == DisplayTitleSource.manualOverride)) {
      unawaited(danmaku.retryWithDisplayInfo(info: info, rawPath: path));
    }
  }

  /// The history store already updated the whole series. Reflect only the
  /// active member and never feed a correction back into the series write.
  void correct(int token, int? id) {
    if (!_accepts(token)) return;
    _manualId = id;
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
    if (inherited != null) merged = _merge(merged, id, source: inherited);
    _identity = merged;
    if (!_resolved) return null;

    if (!corrected && queue.historyStore.findByLocator(item.locator) != null) {
      unawaited(queue.historyStore.updateRecentMetadata(
        item.locator,
        bangumiSubjectId: id,
        seriesKey: merged.series.seriesKey,
        episodeNumber: merged.episodeNumber,
      ));
    }
    if (inheritPlayback && inherited != null) {
      unawaited(enqueue(() async {
        if (!isCurrent(generation) || !identical(_identity, merged)) return;
        await queue.applyInheritance(inherited, generation);
        if (isCurrent(generation)) {
          await queue.persistCurrentWatchProgress(force: true);
        }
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
        externalIds: series.externalIds,
      ),
      episodeIndex: source == null ? identity.episodeIndex : number ?? identity.episodeIndex,
      episodeNumber: number,
      episodeTitle: identity.episodeTitle,
      dandanEpisodeId: identity.dandanEpisodeId,
      partialFileHash16Mb: identity.partialFileHash16Mb,
    );
  }
}
