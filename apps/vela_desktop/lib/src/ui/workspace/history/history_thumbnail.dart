import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../../../app/playback_orchestrator/index.dart';
import '../../appearance_tokens_ext.dart';
import '../../shell/workspace_shell/workspace_history_and_labels.dart'
    show WorkspaceHistoryRow;
import '../stream_cover_image.dart';
import '../workspace_models.dart';

/// Completion is an explicit bookmark fact. A rounded percentage never sets it.
({double? fraction, String label}) historyProgress(WorkspaceHistoryRow row) {
  if (row.completed == true) return (fraction: null, label: '已看完');
  final position = row.positionMs;
  final duration = row.durationMs;
  if (duration == null ||
      duration <= 0 ||
      position == null ||
      position < 0 ||
      position > duration) {
    return (fraction: null, label: '进度未知');
  }
  final fraction = position / duration;
  return (fraction: fraction, label: '${position * 100 ~/ duration}%');
}

typedef HistoryCoverLookup = Future<WorkspaceSeriesCardModel?> Function(WorkspaceHistoryRow);

/// Same canonical association as the detail action. Titles and similar
/// locators never establish identity, including for remakes.
WorkspaceSeriesCardModel? historyLibraryCard(
  WorkspaceHistoryRow row,
  Iterable<WorkspaceSeriesCardModel> library,
) => library.where((card) => card.canonicalId == row.workId).singleOrNull;

Object? _identity(WorkspaceHistoryRow row) {
  final work = row.workId;
  final path = row.locator;
  if (work == null || !LogicalEpisodeKey.isValid(work, row.episodeKey) ||
      row.disabledReason != null || path == null) {
    return null;
  }
  if (row.online) {
    final route = parseStreamRecentLocator(path);
    final id = streamWorkSubjectId(work);
    if (id == null || route == null || route.seriesId != work ||
        route.episodeKey != row.episodeKey) {
      return null;
    }
    // Official chapter IDs belong to one season-specific subject. These
    // projected rows normally have no numeric season.
    final prefix = '$work:ep:';
    if (row.episodeKey.startsWith(prefix) &&
        (int.tryParse(row.episodeKey.substring(prefix.length)) ?? 0) > 0) {
      return id;
    }
    final episode = provisionalEpisode(work, row.episodeKey);
    if (episode == null || episode.movie || episode.season == null ||
        episode.season != row.season || episode.number != row.episodeNumber) {
      return null;
    }
    return id;
  }
  if ((row.season ?? 0) <= 0 || (row.episodeNumber ?? 0) <= 0 ||
      row.revision == null || (row.sourceRevision?.trim().isEmpty ?? true) ||
      !p.isAbsolute(path) || path.replaceAll(r'\', '/').startsWith('//')) {
    return null;
  }
  final source = row.sources.where((s) => s.locator == path).singleOrNull;
  if (source == null || source.kind != MediaSourceKind.localFile ||
      source.seriesCanonicalId != work || source.episodeKey != row.episodeKey) {
    return null;
  }
  return source.key;
}

bool _sameSeason(WorkspaceHistoryRow row, WorkspaceSeriesCardModel card) {
  if (card.canonicalId != row.workId || card.isPureSpecialOnly || card.seasonCount > 1) {
    return false;
  }
  final subject = card.discoverySubject;
  final declared = subject == null ? null : streamSubjectSeason(subject);
  if (row.online) {
    if (subject == null || subject.id != streamWorkSubjectId(card.canonicalId)) return false;
    return row.season == null || declared == row.season;
  }
  final episode = card.action.episode;
  return !card.isOnlineOnly && card.seasonCount == 1 &&
      episode?.seriesCanonicalId == row.workId && episode?.seasonNumber == row.season &&
      (declared == null || declared == row.season);
}

class HistoryThumbnail extends StatelessWidget {
  const HistoryThumbnail({
    super.key,
    required this.row,
    required this.generation,
    required this.lookup,
  });

  static const width = 48.0;
  static const height = 72.0;

  final WorkspaceHistoryRow row;
  final Object generation;
  final HistoryCoverLookup lookup;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final source = _identity(row);
    final fallback = ExcludeSemantics(
      key: const ValueKey('history-cover-title'),
      child: Center(child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: RichText(
          text: TextSpan(
            text: row.title.trim().isEmpty ? '暂无封面' : row.title,
            style: TextStyle(color: tokens.textSecondaryColor, fontSize: 11, height: 1.35),
          ),
          textAlign: TextAlign.center,
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
        ),
      )),
    );
    return SizedBox(
      width: width,
      height: height,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(6),
        child: ColoredBox(
          color: tokens.insetSurfaceColor,
          child: source == null ? fallback : _Poster(
            key: ValueKey((
              generation, row.rowKey, row.workId, row.season,
              row.episodeKey, row.episodeNumber, source, row.locator,
              row.revision, row.sourceRevision,
            )),
            read: () async {
              final card = await lookup(row);
              return card != null && _sameSeason(row, card) ? card : null;
            },
            fallback: fallback,
          ),
        ),
      ),
    );
  }
}

class _Poster extends StatefulWidget {
  const _Poster({required super.key, required this.read, required this.fallback});

  final Future<WorkspaceSeriesCardModel?> Function() read;
  final Widget fallback;

  @override
  State<_Poster> createState() => _PosterState();
}

class _PosterState extends State<_Poster> {
  WorkspaceSeriesCardModel? _card;
  final _stop = Completer<WorkspaceSeriesCardModel?>();
  late final Timer _deadline;

  @override
  void initState() {
    super.initState();
    // Stop observing a delayed projection on timeout or when the row is recycled.
    _deadline = Timer(const Duration(seconds: 5), _cancel);
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final card = await Future.any([Future<WorkspaceSeriesCardModel?>.sync(widget.read), _stop.future]);
      if (mounted && _deadline.isActive && card != null) {
        setState(() => _card = card);
      }
    } on Object {
      // Projection failure is local to this image. Keep the placeholder.
      return;
    } finally {
      _deadline.cancel();
    }
  }

  void _cancel() {
    if (!_stop.isCompleted) _stop.complete(null);
  }

  @override
  void dispose() {
    _deadline.cancel();
    _cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final card = _card;
    if (card == null) return widget.fallback;
    final width = canonicalPosterCacheWidth(MediaQuery.devicePixelRatioOf(context));
    final poster = card.posterFile;
    if (poster != null) {
      return Image(
        image: canonicalPosterFileProvider(FileImage(poster), width),
        fit: BoxFit.cover,
        alignment: Alignment.topCenter,
        excludeFromSemantics: true,
        frameBuilder: (_, child, frame, _) => frame == null ? widget.fallback : child,
        errorBuilder: (_, _, _) => widget.fallback,
      );
    }
    final url = card.remoteCoverUrl?.trim();
    if (url == null || url.isEmpty) return widget.fallback;
    // Only reuse exact URLs. A work-only cache alias could resurrect a
    // different season or a prior profile's manually selected artwork.
    return StreamCoverImage(
      url: url,
      cacheWidth: width,
      gaplessPlayback: false,
      showRim: false,
      placeholder: widget.fallback,
    );
  }
}
