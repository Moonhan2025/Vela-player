import 'package:vela_core/vela_core.dart';

import '../../media/bangumi/index.dart' show LocalWatchHistoryStore;
import '../../storage/index.dart' show SqliteLibraryRepository, StreamLibraryRepository, StreamFavorite;
import '../stream_play/index.dart' as stream;
import '../vela_player_controller.dart';
import '../workspace_library_coordinator.dart';

typedef StreamPlayChapter = stream.StreamPlayChapter;
typedef StreamPlayPhase = stream.StreamPlayPhase;
typedef StreamPlayPhaseState = stream.StreamPlayPhaseState;

typedef WorkspaceCatalogData = ({
  Map<String, List<String>> shared,
  List<MediaSourceEndpoint> endpoints,
  List<IdentityOverride> overrides,
  List<LibrarySeriesRecord> allSeries,
  List<SourceItemRef> allSourceItems,
  Map<SourceItemKey, SourceItemFacts> facts,
  Map<String, ManualBangumiSeriesBinding> manualBindings,
  List<DanmakuSeriesBinding> seriesBindings,
  List<DanmakuEpisodeBinding> episodeBindings,
  Map<String, List<LibraryEpisodeRecord>> episodesByResolvedSeries,
  Map<String, SeriesPreference?> preferencesByResolvedSeries,
});

/// Read related rows in one snapshot. Favorites are best-effort and are
/// fetched after the transaction so older catalog adapters still work.
Future<({WorkspaceCatalogData data, List<StreamFavorite> favorites, int snapshots})>
    readWorkspaceCatalog(LibraryCatalogRepository repo) async {
  var snapshots = 0;
  Future<WorkspaceCatalogData> project(LibraryCatalogSnapshot view) async {
    snapshots++;
    final overrides = await view.overrides();
    final engine = IdentityResolutionEngine(overrides);
    final sources = await view.sourceItems();
    final rows = <String, List<LibraryEpisodeRecord>>{};
    final series = await view.series();
    // Legacy, non-SQLite catalog adapters only expose single-series reads.
    final episodes = view is LibraryM4Snapshot
        ? await view.allEpisodes()
        : (await Future.wait(series.map((row) => view.episodes(row.canonicalId)))).expand((v) => v);
    for (final ep in episodes) {
      final root = engine.resolveSeries(ep.seriesCanonicalId);
      (rows[root] ??= []).add(ep);
    }
    final prefs = view is LibraryM3Snapshot ? await view.allPreferences() : {
      for (final row in series)
        row.canonicalId: ?await view.preference(row.canonicalId),
    };
    final inherited = <String, List<SeriesPreference>>{};
    final seen = <String>{};
    for (final o in overrides.toList()..sort((a, b) => b.sequence.compareTo(a.sequence))) {
      if (o.revertedAt != null || o.kind != IdentityOverrideKind.merge ||
          !seen.add(o.fromSeriesId)) {
        continue;
      }
      final source = prefs[o.fromSeriesId];
      if (source != null) {
        (inherited[engine.resolveSeries(o.fromSeriesId)] ??= []).add(source);
      }
    }
    return (
      endpoints: await view.endpoints(),
      overrides: overrides,
      allSeries: series,
      allSourceItems: sources,
      facts: await view.factsForKeys(sources.map((s) => s.key)),
      manualBindings: await view.manualBangumiBindings(),
      seriesBindings: await view.seriesBindings(),
      episodeBindings: await view.episodeBindings(),
      episodesByResolvedSeries: rows.map((root, raw) => MapEntry(
        root, WorkspaceLibraryCoordinator.projectMergedEpisodes(root, raw),
      )),
      preferencesByResolvedSeries: {
        ...prefs,
        for (final entry in inherited.entries)
          entry.key: resolveMergedSeriesPreference(
            target: prefs[entry.key], sources: entry.value,
          ),
      },
      shared: view is LibraryM4Snapshot
          ? await view.findSharedAutoBangumiIds(minSeriesCount: 3) : const <String, List<String>>{},
    );
  }
  final data = repo is LibraryM4Repository
      ? await repo.readM4Snapshot(project)
      : await repo.readCatalogSnapshot(project);
  var streamFavorites = const <StreamFavorite>[];
  if (repo is SqliteLibraryRepository) {
    try {
      streamFavorites = await repo.listStreamFavorites(limit: 500);
    } catch (_) {
      streamFavorites = const <StreamFavorite>[];
    }
  }
  return (data: data, favorites: streamFavorites, snapshots: snapshots);
}

Future<void> saveWorkspaceEndpoint(
  WorkspaceLibraryCoordinator library, {
  required String endpointId,
  required MediaSourceEndpoint? existing,
  required MediaSourceProtocol protocol,
  required String displayName,
  required String location,
  required String? username,
  required String? secret,
  required bool enabled,
}) async {
  final isLocal = protocol == MediaSourceProtocol.localDirectory;
  final baseUri = isLocal
      ? Uri.directory(location)
      : Uri.parse(location);
  final hasCredInput =
      (username?.trim().isNotEmpty ?? false) ||
      (secret?.isNotEmpty ?? false);
  final credentialRef = existing != null && !isLocal && !hasCredInput &&
      stream.matchesCredentialScope(existing, protocol, baseUri)
      ? existing.credentialRef : null;

  final endpoint = MediaSourceEndpoint(
    endpointId: endpointId,
    kind: isLocal ? MediaSourceKind.localFile : MediaSourceKind.privateCloud,
    protocol: protocol,
    displayName: displayName.trim(),
    baseUri: baseUri,
    credentialRef: credentialRef,
    enabled: enabled,
    lastScannedAt: existing?.lastScannedAt,
  );

  stream.RemoteCredentialPayload? credential;
  if (!isLocal && hasCredInput) {
    final user = username?.trim();
    if ((protocol == MediaSourceProtocol.emby ||
            protocol == MediaSourceProtocol.jellyfin) &&
        (user == null || user.isEmpty) &&
        secret != null &&
        secret.isNotEmpty) {
      credential = stream.RemoteCredentialPayload(accessToken: secret);
    } else {
      credential = stream.RemoteCredentialPayload(
        username: user,
        password: secret,
      );
    }
  }

  await library.saveEndpoint(
    endpoint,
    credential: credential,
  );
}

Future<String?> lastWorkspaceMerge(LibraryCatalogRepository repo, String seriesId) =>
    repo.readCatalogSnapshot((view) async {
      final overrides = await view.overrides();
      for (final o in overrides.reversed) {
        if (o.revertedAt == null &&
            o.kind == IdentityOverrideKind.merge &&
            (o.toSeriesId == seriesId ||
                o.fromSeriesId == seriesId)) {
          return o.overrideId;
        }
      }
      return null;
    });

/// Persist the binding and remove automatic metadata in the same transaction.
Future<String?> bindWorkspaceSubject(
  LibraryCatalogRepository repo,
  String seriesCanonicalId,
  BangumiSubjectCandidate candidate,
) async {
  final cn = candidate.nameCn.trim();
  final orig = candidate.name.trim();
  final displayTitle = cn.isNotEmpty ? cn : orig;
  if (displayTitle.isEmpty) return null;

  // A single folder (especially the scan root) may hold unrelated shows.
  // A manual correction belongs to the chosen card only.
  final scopeKey = 'series:$seriesCanonicalId';
  final coverUrl = MediaDisplayInfo.normalizeCoverUrl(candidate.coverUrl);
  final binding = ManualBangumiSeriesBinding(
    seriesScopeKey: scopeKey,
    bangumiSubjectId: candidate.id,
    bangumiChineseTitle: cn,
    bangumiOriginalTitle: orig,
    bangumiCoverUrl: coverUrl,
    updatedAtUtcIso: DateTime.now().toUtc().toIso8601String(),
  );

  final now = DateTime.now().toUtc();
  await repo.catalogTransaction((tx) async {
    await tx.setManualBangumiBinding(scopeKey, binding);
    final all = await tx.series();
    final current = all
        .where((s) => s.canonicalId == seriesCanonicalId)
        .firstOrNull;
    if (current != null) {
      final nextExternal = Map<String, String>.of(current.externalIds)
        ..remove('_vela_auto_bangumi_v1')
        ..removeWhere((key, _) => key.startsWith('alias_auto_'))
        ..['bangumi'] = '${candidate.id}';
      await tx.putSeries(
        LibrarySeriesRecord(
          canonicalId: current.canonicalId,
          displayTitle: displayTitle,
          originalTitle: orig.isEmpty ? null : orig,
          coverUri: coverUrl,
          externalIds: nextExternal,
          createdAt: current.createdAt,
          updatedAt: now,
        ),
      );
    }
  });
  return displayTitle;
}

Future<void> invalidateWorkspaceDanmaku(VelaPlayerController controller, List<String> seriesKeys) =>
    controller.danmakuSessionCoordinator.invalidateAutoBindingsForSeries(seriesKeys: seriesKeys);

void retryWorkspaceSources(VelaPlayerController controller) =>
    controller.multiSourcePlayback.clearFailedSources();

ManualBangumiSeriesBinding? findWorkspaceManualBinding(
  Map<String, ManualBangumiSeriesBinding> bindings, {
  required LibrarySeriesRecord series,
  required List<SourceItemRef> sources,
}) {
  final direct =
      bindings['series:${series.canonicalId}'] ?? bindings[series.canonicalId];
  if (direct != null || bindings.isEmpty) return direct;
  final keys = <String>{
    for (final s in sources)
      if (s.kind == MediaSourceKind.localFile && s.locator != null)
        ...ManualBangumiSeriesBinding.candidateScopeKeys(
          seriesFolderKey: LocalWatchHistoryStore.seriesFolderKeyFor(s.locator!),
          fallbackLocatorKey: s.locator,
        ),
    ManualBangumiSeriesBinding.buildScopeKey(normalizedSeriesTitle: series.displayTitle),
  };
  for (final key in keys) {
    final hit = bindings[key];
    if (hit != null) return hit;
  }
  return null;
}

SourceItemRef? pickRepresentativeLocalSource({
  required List<SourceItemRef> sources,
  LibraryEpisodeRecord? representativeEpisode,
  SourceItemRef? preferredCandidate,
}) {
  if (representativeEpisode != null) {
    for (final s in sources) {
      if (s.episodeKey == representativeEpisode.episodeKey &&
          s.kind == MediaSourceKind.localFile &&
          s.locator != null) {
        return s;
      }
    }
  }
  if (preferredCandidate != null &&
      preferredCandidate.kind == MediaSourceKind.localFile &&
      preferredCandidate.locator != null) {
    return preferredCandidate;
  }
  for (final s in sources) {
    if (s.kind == MediaSourceKind.localFile && s.locator != null) {
      return s;
    }
  }
  return null;
}
