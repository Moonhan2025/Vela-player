part of 'sqlite_library_repository.dart';

const _autoKey = '_vela_auto_bangumi_v1';

bool _serverSeries(LibrarySeriesRecord row) =>
    row.canonicalId.startsWith('emby:') || row.canonicalId.startsWith('jellyfin:');

bool _legacyBangumiCover(LibrarySeriesRecord row) {
  final uri = Uri.tryParse(row.coverUri ?? '');
  if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http')) return false;
  return uri.host == 'bgm.tv' || uri.host.endsWith('.bgm.tv') ||
      uri.host == 'bangumi.tv' || uri.host.endsWith('.bangumi.tv');
}

// Match IdentityResolutionEngine: latest live decision wins, split before
// merge. Walk backwards from sinks so each ancestor appears exactly once.
// The source row itself keeps its original association for undo.
const _projection = '''
WITH RECURSIVE
merges AS (
  SELECT from_id, to_id, sequence FROM identity_overrides AS m
  WHERE kind='merge' AND reverted_at IS NULL AND sequence=(
    SELECT max(sequence) FROM identity_overrides
    WHERE kind='merge' AND reverted_at IS NULL AND from_id=m.from_id
  )
),
redirects(from_id,root,sequence) AS (
  SELECT from_id,to_id,sequence FROM merges
  WHERE to_id NOT IN (SELECT from_id FROM merges)
  UNION ALL
  SELECT m.from_id,r.root,m.sequence FROM merges m JOIN redirects r ON m.to_id=r.from_id
),
associations AS (
  SELECT i.*, coalesce((
    SELECT to_id FROM identity_overrides
    WHERE kind='split' AND reverted_at IS NULL AND endpoint_id=i.endpoint_id
      AND provider_item_id=i.provider_item_id ORDER BY sequence DESC LIMIT 1
  ),i.series_id) AS base_id FROM source_items i
),
projected_sources AS (
  SELECT a.*, coalesce(r.root,a.base_id) AS resolved_id
  FROM associations a LEFT JOIN redirects r ON r.from_id=a.base_id
)
''';

const _requestedRoot = 'coalesce((SELECT root FROM redirects WHERE from_id=?),?)';

(String, List<Object?>) _pageQuery(LibrarySeriesQuery q) {
  final args = <Object?>[];
  final where = ['s.canonical_id NOT IN (SELECT from_id FROM redirects)'];
  final search = q.search.trim();
  if (search.isNotEmpty) {
    // Literal substring search, including % and _. A former title still
    // locates the surviving series, even when its source is now retired.
    where.add('''s.canonical_id IN (
      SELECT coalesce(r.root,b.canonical_id) FROM library_series b
      LEFT JOIN redirects r ON r.from_id=b.canonical_id
      LEFT JOIN display_overrides d ON d.scope=b.canonical_id
      WHERE instr(lower(b.display_title),lower(?)) OR instr(lower(b.original_title),lower(?))
         OR instr(lower(d.title),lower(?))
      UNION ALL
      SELECT coalesce(r.root,ep.series_id) FROM display_overrides d
      JOIN library_episodes ep ON ep.episode_key=d.scope
      LEFT JOIN redirects r ON r.from_id=ep.series_id
      WHERE instr(lower(d.title),lower(?))
    )''');
    args.addAll([search, search, search, search]);
  }
  final filters = [
    if (q.endpointId != null) 'i.endpoint_id=?',
    if (q.protocol != null) 'e.protocol=?',
  ];
  if (filters.isNotEmpty) {
    where.add('''s.canonical_id IN (
      SELECT i.resolved_id FROM projected_sources i
      JOIN media_source_endpoints e ON e.endpoint_id=i.endpoint_id
      WHERE ${filters.join(' AND ')}
    )''');
    args.addAll([?q.endpointId, ?q.protocol?.name]);
  }
  final recency = q.order != LibrarySeriesOrder.lastWatched ? '' : '''
    LEFT JOIN (
      SELECT coalesce(r.root,ep.series_id) AS id, max(ep.last_watched_at) AS recent
      FROM library_episodes ep LEFT JOIN redirects r ON r.from_id=ep.series_id
      WHERE ep.last_watched_at IS NOT NULL GROUP BY id
    ) w ON w.id=s.canonical_id
  ''';
  final order = switch (q.order) {
    LibrarySeriesOrder.title => 's.display_title COLLATE NOCASE',
    LibrarySeriesOrder.lastWatched => 'w.recent DESC',
    LibrarySeriesOrder.recentlyAdded => 's.created_at DESC',
  };
  return ('''
    $_projection
    SELECT s.* FROM library_series s $recency
    WHERE ${where.join(' AND ')}
    ORDER BY $order, s.canonical_id LIMIT ? OFFSET ?
  ''', [...args, q.limit + 1, q.offset]);
}

// Fixed-width UTC fractions preserve lexical order at microsecond boundaries.
String? _stamp(DateTime? value) {
  if (value == null) return null;
  final iso = value.toUtc().toIso8601String();
  return value.microsecond == 0 ? iso.replaceFirst('Z', '000Z') : iso;
}

DateTime? _optionalTime(Object? value) => value == null ? null : _time(value);

LibraryEpisodeRecord _episode(SqlRow r) => LibraryEpisodeRecord(
  seriesCanonicalId: r['series_id'] as String,
  episodeKey: r['episode_key'] as String,
  title: r['title'] as String,
  episodeNumber: r['episode_number'] as int?,
  lastPositionMs: r['position_ms'] as int,
  durationMs: r['duration_ms'] as int,
  seasonNumber: r['season_number'] as int?,
  watchedMs: r['watched_ms'] as int?,
  lastWatchedAt: _optionalTime(r['last_watched_at']),
  revision: r['revision'] as int,
  completed: r['completed'] == 1,
  updatedAt: _time(r['updated_at']),
);

SeriesPreference _preference(SqlRow r) => SeriesPreference.fromJson({
  ..._json(r['payload']), 'slotRef': r['slot_ref'],
});

OfflineDanmakuIndexEntry _offlineIndexEntry(
  SqlRow r, {
  DanmakuBindingKey? key,
}) => OfflineDanmakuIndexEntry(
  episode: key ??
      DanmakuBindingKey(
        mediaCanonicalId: r['media_id'] as String,
        episodeKey: r['episode_key'] as String,
      ),
  sourceId: r['source_id'] as String,
  sha256: r['sha256'] as String,
  byteCount: r['byte_count'] as int,
  archivedAt: _time(r['archived_at']),
  bodyVersion: r['body_version'] as int,
  encoding: OfflineDanmakuBodyEncoding.values.byName(r['encoding'] as String),
  lastAccessedAt: _optionalTime(r['last_accessed_at']),
  validatedAt: _optionalTime(r['validated_at']),
  commentCount: r['comment_count'] as int,
  providerKey: r['provider_key'] as String,
  bindingFingerprint: r['binding_fingerprint'] as String,
);

SourceItemFacts _facts(SqlRow r) => SourceItemFacts(
  sourceKey: _key(r)!,
  availability: SourceItemAvailability.values.byName(r['availability'] as String),
  container: r['container'] as String?,
  videoWidth: r['video_width'] as int?,
  videoHeight: r['video_height'] as int?,
  bitrateBps: r['bitrate_bps'] as int?,
  resolutionHint: r['resolution_hint'] as String?,
  fileSizeBytes: r['file_size_bytes'] as int?,
  modifiedAt: _optionalTime(r['modified_at']),
  etag: r['etag'] as String?,
  directPlay: r['direct_play'] == null ? null : r['direct_play'] == 1,
  seasonNumber: r['season_number'] as int?,
  episodeNumber: r['episode_number'] as int?,
  subtitles: [
    for (final t in (jsonDecode(r['subtitles'] as String) as List).cast<SqlRow>())
      RemoteSubtitleTrack(
        trackId: t['id'] as String, format: t['format'] as String,
        language: t['language'] as String?, label: t['label'] as String?,
        isForced: t['forced'] as bool,
      ),
  ],
);

PendingPlaybackReport _report(SqlRow r) => PendingPlaybackReport(
  reportKey: r['report_key'] as String,
  endpointId: r['endpoint_id'] as String,
  providerItemId: r['provider_item_id'] as String,
  seriesCanonicalId: r['series_id'] as String,
  episodeKey: r['episode_key'] as String,
  event: PlaybackReportEvent.values.byName(r['event'] as String),
  positionMs: r['position_ms'] as int,
  durationMs: r['duration_ms'] as int,
  played: r['played'] == 1,
  paused: r['paused'] == 1,
  revision: r['revision'] as int,
  createdAt: _time(r['created_at']),
  updatedAt: _time(r['updated_at']),
);

// A local filesystem path can contain # or %. Only apply URI rules to
// explicit URLs, even if an adapter mislabels a remote item as local.
String? _publicLocator(SourceItemRef item) {
  final value = item.locator;
  if (value == null || !value.contains('://')) return value;
  final uri = Uri.tryParse(value);
  if (uri == null || uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment ||
      (item.kind == MediaSourceKind.localFile && uri.scheme != 'file')) {
    throw const FormatException('Invalid source locator');
  }
  return value;
}
