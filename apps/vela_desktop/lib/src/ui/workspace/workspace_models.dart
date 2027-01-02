import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart' show immutable;
import 'package:vela_core/vela_core.dart';

import '../../media/bangumi/index.dart';

/// Top-level workspace navigation tabs matching [WorkspaceStartTab].
enum WorkspaceTab {
  home('首页'),
  discovery('发现'),
  library('番剧库'),
  sources('片源');

  const WorkspaceTab(this.label);
  final String label;

  static WorkspaceTab fromStartTab(WorkspaceStartTab startTab) => switch (startTab) {
    WorkspaceStartTab.home => WorkspaceTab.home,
    WorkspaceStartTab.discovery => WorkspaceTab.discovery,
    WorkspaceStartTab.library => WorkspaceTab.library,
    WorkspaceStartTab.sources => WorkspaceTab.sources,
  };

  WorkspaceStartTab toStartTab() => switch (this) {
    WorkspaceTab.home => WorkspaceStartTab.home,
    WorkspaceTab.discovery => WorkspaceStartTab.discovery,
    WorkspaceTab.library => WorkspaceStartTab.library,
    WorkspaceTab.sources => WorkspaceStartTab.sources,
  };
}

enum WorkspacePage { search, history }

/// Segmented sub-views inside the unified [WorkspaceTab.sources] tab.
enum WorkspaceSourcesSegment {
  online('在线片源'),
  local('本地与媒体库');

  const WorkspaceSourcesSegment(this.label);
  final String label;
}

/// Source protocol filter tabs in the anime library poster wall.
enum WorkspaceSourceFilter {
  all('全部', null),
  local('本地', MediaSourceProtocol.localDirectory),
  webdav('WebDAV', MediaSourceProtocol.webdav),
  emby('Emby', MediaSourceProtocol.emby),
  jellyfin('Jellyfin', MediaSourceProtocol.jellyfin);

  const WorkspaceSourceFilter(this.label, this.protocol);
  final String label;
  final MediaSourceProtocol? protocol;

  bool get isNetwork => protocol != null && protocol != MediaSourceProtocol.localDirectory;
}

/// Describes the shelf only. Playback identity and automatic-next rules stay
/// attached to the original feature, even for multi-film collections.
enum WorkspaceMediaType {
  anime('番剧'), animation('动画电影'), theatrical('剧场版'),
  ova('OVA / OAD'), special('特典'), shorts('小剧场'), tv('电视剧'),
  movie('电影'), other('其他');
  const WorkspaceMediaType(this.label);
  final String label;

  static String seriesName(String title, int seasons) {
    if (seasons < 2) return title;
    final stem = title.replaceFirst(RegExp(
      r'\s*(?:第[一二三四五六七八九十百〇零0-9]+[季期]|(?:season\s*|s)\d{1,2}|\d+(?:st|nd|rd|th)\s+season)$',
      caseSensitive: false), '').trim();
    return stem.length < 2 ? title : stem;
  }

  static WorkspaceMediaType classify(String title, Iterable<String> paths, {
    required bool film, required bool onlyExtras, required bool filmSet,
    required bool related, required bool animationMatch,
  }) {
    final path = paths.firstOrNull?.replaceAll('\\', '/') ?? '';
    final text = '$title/$path';
    if (RegExp(r'小剧场|小劇場|mini[ _-]?theater', caseSensitive: false).hasMatch(text)) return shorts;
    if (RegExp(r'\b(?:OVA|OAD)\b', caseSensitive: false).hasMatch(text)) return ova;
    if (onlyExtras) return special;
    if (RegExp(r'剧场版|劇場版|gekijouban|gekijōban',caseSensitive: false).hasMatch(text)) return theatrical;
    if (RegExp(r'/(?:电视剧|美剧|英剧|韩剧|日剧|TV Shows)/',caseSensitive: false).hasMatch(path)) return tv;
    final animated = animationMatch || RegExp(r'/(?:动漫|动画|动画电影|动画片|番剧|anime)/',
      caseSensitive: false).hasMatch(path);
    if (!animated && RegExp(r'/(?:电影|movies|真人电影)/',caseSensitive: false).hasMatch(path)) return movie;
    if (filmSet || (film && related && animated)) return theatrical;
    if (film) return animated ? animation : movie;
    if (!animated && RegExp(r'/(?:其他|纪录片|综艺)/').hasMatch(path)) return other;
    return anime;
  }
}

enum WorkspaceLibraryFilter {
  all('全部类型'),
  anime('番剧'), animation('动画电影'), theatrical('剧场版'),
  ova('OVA / OAD'), special('特典'), shorts('小剧场'),
  tv('电视剧'), movie('电影'), other('其他'),
  hideSpecialOnly('隐藏纯特典'),
  unmatchedOnly('仅未匹配'),
  noCoverOnly('仅无封面');

  const WorkspaceLibraryFilter(this.label);
  final String label;

  bool accepts(WorkspaceSeriesCardModel item) => switch (this) {
    all => true,
    anime || animation || theatrical || ova || special || shorts || tv || movie || other =>
        item.type.name == name,
    hideSpecialOnly => !item.isPureSpecialOnly,
    unmatchedOnly => item.matchStatus == WorkspaceMatchStatus.unmatched,
    noCoverOnly => !item.hasCover,
  };
}

/// Read-only projection shared with the home shelf. Only the library wall
/// needs the viewport and maintenance callbacks.
final class WorkspaceLibraryItems extends UnmodifiableListView<WorkspaceSeriesCardModel> {
  WorkspaceLibraryItems(super.source, {
    required this.markVisible, required this.reset, required this.dismiss,
    required this.showWarning, required this.filter, required this.onFilter,
  });

  final void Function(Iterable<String>) markVisible;
  final Future<void> Function() reset;
  final void Function() dismiss;
  final bool showWarning;
  final WorkspaceLibraryFilter filter;
  final void Function(WorkspaceLibraryFilter) onFilter;
}

enum WorkspaceLibrarySort {
  lastWatched('最近观看'),
  recentlyAdded('最近添加'),
  title('按标题');

  const WorkspaceLibrarySort(this.label);
  final String label;
}

enum WorkspaceLibraryViewMode { grid, list }

enum WorkspaceMatchStatus {
  matched('已匹配 Bangumi'),
  manual('已人工修正'),
  unmatched('未匹配');

  const WorkspaceMatchStatus(this.label);
  final String label;
}

extension MediaSourceProtocolWorkspaceX on MediaSourceProtocol {
  String get displayLabel => switch (this) {
    MediaSourceProtocol.localDirectory => '本地目录',
    MediaSourceProtocol.webdav => 'WebDAV',
    MediaSourceProtocol.emby => 'Emby',
    MediaSourceProtocol.jellyfin => 'Jellyfin',
  };

  String get shortLabel => switch (this) {
    MediaSourceProtocol.localDirectory => '本地',
    MediaSourceProtocol.webdav => 'WebDAV',
    MediaSourceProtocol.emby => 'Emby',
    MediaSourceProtocol.jellyfin => 'Jellyfin',
  };

  bool get isNetwork => this != MediaSourceProtocol.localDirectory;
}

extension SourceItemAvailabilityWorkspaceX on SourceItemAvailability {
  String get displayLabel => switch (this) {
    SourceItemAvailability.available => '在线',
    SourceItemAvailability.offline => '离线',
    SourceItemAvailability.missing => '缺失',
    SourceItemAvailability.authenticationRequired => '需要认证',
    SourceItemAvailability.disabled => '已禁用',
    SourceItemAvailability.unknown => '待检测',
  };
}

/// Continue watching keeps the exact online row shown on the shelf.
@immutable
final class WorkspaceContinueCardModel {
  const WorkspaceContinueCardModel({
    required this.seriesCanonicalId,
    required this.title,
    required this.action,
    this.thumbnailFile,
    this.posterFile,
    this.remoteCoverUrl,
    this.discoverySubject,
    this.isOnlineOnly = false,
    this.gradientPlaceholder,
    this.originalResolutionLabel,
    this.enhancementStatusLabel,
    this.sourceLabel, this.onlineRecent,
  });

  final String seriesCanonicalId;
  final String title;
  final SeriesPlaybackAction action;
  final File? thumbnailFile;
  final File? posterFile;
  final String? remoteCoverUrl;
  final BangumiSubjectCandidate? discoverySubject;
  final bool isOnlineOnly;
  final CoverGradientSpec? gradientPlaceholder;

  final RecentWatchEntry? onlineRecent;
  /// Original resolution, separate from [enhancementStatusLabel].
  final String? originalResolutionLabel;

  /// Upscale/interpolation state badge (e.g. `超分`, `超分 4K`), kept strictly
  /// separate from [originalResolutionLabel].
  final String? enhancementStatusLabel;
  final String? sourceLabel;
}

/// Immutable view model for an anime/movie card in the library poster wall
/// and home library shelf.
@immutable
final class WorkspaceSeriesCardModel {
  WorkspaceSeriesCardModel({
    required this.canonicalId,
    required this.title,
    required this.episodeCount,
    required this.action,
    this.originalTitle,
    Iterable<String> alternateTitles = const [],
    this.isPureSpecialOnly = false,
    this.matchStatus = WorkspaceMatchStatus.unmatched,
    bool hasCover = false,
    this.isMovie = false,
    this.seasonCount = 0,
    this.mediaType,
    this.movieYearOrDuration,
    Set<MediaSourceProtocol> protocols = const <MediaSourceProtocol>{},
    this.posterFile,
    this.remoteCoverUrl,
    this.discoverySubject,
    this.isOnlineOnly = false,
    this.fallbackThumbnailFile,
    this.gradientPlaceholder,
    this.originalResolutionLabel,
    this.enhancementStatusLabel,
    this.lastWatchedAt,
    this.addedAt,
  }) : protocols = Set.unmodifiable(protocols),
       alternateTitles = List.unmodifiable(alternateTitles),
       hasCover = hasCover ||
           posterFile != null ||
           (remoteCoverUrl?.trim().isNotEmpty ?? false);

  final String? originalTitle;
  final List<String> alternateTitles;
  final bool isPureSpecialOnly;
  final WorkspaceMatchStatus matchStatus;
  final bool hasCover;

  List<String> get searchTitles => [title, ?originalTitle, ...alternateTitles];

  bool matchesQuery(String query) {
    final needle = query.trim().toLowerCase();
    return needle.isEmpty || searchTitles.any((s) => s.toLowerCase().contains(needle));
  }

  static int? _extractBangumiSubjectId(String id, BangumiSubjectCandidate? subject) {
    if (subject != null && subject.id > 0) return subject.id;
    final parsed = id.startsWith('bangumi:') ? int.tryParse(id.substring('bangumi:'.length)) : null;
    return parsed != null && parsed > 0 ? parsed : null;
  }

  int compareLibrary(WorkspaceSeriesCardModel other, WorkspaceLibrarySort sort, String lower, String otherLower) {
    final order = switch (sort) {
      WorkspaceLibrarySort.lastWatched => compareActivity(this, other),
      WorkspaceLibrarySort.recentlyAdded =>
          (other.addedAt?.microsecondsSinceEpoch ?? 0).compareTo(addedAt?.microsecondsSinceEpoch ?? 0),
      WorkspaceLibrarySort.title => lower.compareTo(otherLower),
    };
    if (order != 0) return order;
    final byTitle = title.compareTo(other.title);
    return byTitle != 0 ? byTitle : canonicalId.compareTo(other.canonicalId);
  }

  /// Use the same ordering for the rendered shelf and its cover requests.
  static List<WorkspaceSeriesCardModel> recentAdditions(
    Iterable<WorkspaceSeriesCardModel> items,
  ) {
    final ids = <String>{};
    return items.where((item) => ids.add(item.canonicalId)).toList()
      ..sort(
        (a, b) => (b.addedAt?.millisecondsSinceEpoch ?? 0).compareTo(
          a.addedAt?.millisecondsSinceEpoch ?? 0,
        ),
      );
  }

  /// Filters out series already displayed in Continue Watching by both
  /// `canonicalId` and Bangumi `subjectId` so adjacent Home shelves never
  /// duplicate the same title.
  static List<WorkspaceSeriesCardModel> recentAdditionsExcluding(
    Iterable<WorkspaceSeriesCardModel> items,
    Iterable<WorkspaceContinueCardModel> continueItems,
  ) {
    final excludedCanonicalIds = <String>{};
    final excludedSubjectIds = <int>{};
    for (final c in continueItems) {
      if (!c.action.showInContinueWatching) continue;
      excludedCanonicalIds.add(c.seriesCanonicalId);
      final sid = _extractBangumiSubjectId(c.seriesCanonicalId, c.discoverySubject);
      if (sid != null) excludedSubjectIds.add(sid);
    }
    return recentAdditions(
      items.where((item) {
        if (excludedCanonicalIds.contains(item.canonicalId)) return false;
        final sid = _extractBangumiSubjectId(item.canonicalId, item.discoverySubject);
        return sid == null || !excludedSubjectIds.contains(sid);
      }),
    );
  }

  static int compareActivity(WorkspaceSeriesCardModel a, WorkspaceSeriesCardModel b) {
    int descending(DateTime? x, DateTime? y) =>
        x == null ? (y == null ? 0 : 1) : (y == null ? -1 : y.compareTo(x));
    final watched = descending(a.lastWatchedAt, b.lastWatchedAt);
    if (watched != 0) return watched;
    final added = descending(a.addedAt, b.addedAt);
    if (added != 0) return added;
    final title = a.title.compareTo(b.title);
    return title != 0 ? title : a.canonicalId.compareTo(b.canonicalId);
  }

  final String canonicalId;
  final String title;
  final int episodeCount;
  final bool isMovie;
  final int seasonCount;
  final WorkspaceMediaType? mediaType;
  WorkspaceMediaType get type => mediaType ?? (isMovie ? WorkspaceMediaType.movie : WorkspaceMediaType.anime);
  final String? movieYearOrDuration;
  final SeriesPlaybackAction action;
  final Set<MediaSourceProtocol> protocols;
  final File? posterFile;
  final String? remoteCoverUrl;
  final BangumiSubjectCandidate? discoverySubject;
  final bool isOnlineOnly;
  final File? fallbackThumbnailFile;
  final CoverGradientSpec? gradientPlaceholder;
  final String? originalResolutionLabel;
  final String? enhancementStatusLabel;
  final DateTime? lastWatchedAt;
  final DateTime? addedAt;

  /// Library posters never display progress bars or current episode numbers.
  String get librarySubtitle {
    if (isOnlineOnly && episodeCount <= 0) return '在线追番';
    if (isMovie) {
      final detail = movieYearOrDuration?.trim();
      return detail == null || detail.isEmpty ? type.label : '${type.label} · $detail';
    }
    if (type == WorkspaceMediaType.theatrical) return '剧场版 · $episodeCount 部';
    if (type != WorkspaceMediaType.anime && type != WorkspaceMediaType.tv) {
      return '${type.label} · $episodeCount 集';
    }
    if (seasonCount > 1) return '共 $seasonCount 季 · $episodeCount 集';
    return type == WorkspaceMediaType.tv ? '电视剧 · $episodeCount 集' : '共 $episodeCount 集';
  }
}

/// Immutable view model for an item in Cinema Focus Hero and its 4-card switcher.
@immutable
final class WorkspaceHeroItem {
  const WorkspaceHeroItem({
    required this.seriesCanonicalId,
    required this.title,
    required this.statusText,
    required this.primaryButtonLabel,
    this.action,
    this.officialLandscapeBackdropFile,
    this.highResPosterFile,
    this.qualifiedVideoFrameFile,
    File? landscapeBackdropFile,
    File? posterOrThumbFile,
    this.switcherThumbFile,
    this.gradientPlaceholder,
    this.remoteCoverUrl,
    this.discoverySubject,
    this.isOnlineOnly = false,
  }) : landscapeBackdropFile = officialLandscapeBackdropFile ??
           qualifiedVideoFrameFile ?? landscapeBackdropFile,
       posterOrThumbFile = highResPosterFile ?? posterOrThumbFile;

  final File? officialLandscapeBackdropFile;
  final File? highResPosterFile;
  final File? qualifiedVideoFrameFile;

  final String seriesCanonicalId, title, statusText, primaryButtonLabel;
  final SeriesPlaybackAction? action;
  final File? landscapeBackdropFile;
  final File? posterOrThumbFile;
  final File? switcherThumbFile;
  final CoverGradientSpec? gradientPlaceholder;
  final String? remoteCoverUrl;
  final BangumiSubjectCandidate? discoverySubject;
  final bool isOnlineOnly;

  bool get isOnlineDiscovery => isOnlineOnly && discoverySubject != null;
}

@immutable
final class WorkspaceDrawerSourceOption {
  const WorkspaceDrawerSourceOption({
    required this.sourceKey,
    required this.endpointName,
    required this.protocol,
    required this.availability,
    required this.summaryLabel,
    this.isSelected = false,
  });

  final SourceItemKey sourceKey;
  final String endpointName;
  final MediaSourceProtocol protocol;
  final SourceItemAvailability availability;
  final String summaryLabel;
  final bool isSelected;
  bool get playable => availability == SourceItemAvailability.available || availability == SourceItemAvailability.unknown;
}

@immutable
final class WorkspaceDrawerEpisodeModel {
  WorkspaceDrawerEpisodeModel({
    required this.episodeKey,
    required this.title,
    this.episodeNumber,
    this.seasonNumber,
    this.originalFileName,
    this.durationLabel,
    this.progress,
    this.completed = false,
    this.isCurrent = false,
    List<WorkspaceDrawerSourceOption>? sources,
  }) : hasPlayableSource = sources == null || sources.any((s) => s.playable),
       sources = List.unmodifiable(sources ?? const <WorkspaceDrawerSourceOption>[]);

  final String episodeKey;
  final int? episodeNumber, seasonNumber;
  final String title;
  final String? originalFileName;
  final String? durationLabel;
  final double? progress;
  final bool completed;
  final bool isCurrent;
  final bool hasPlayableSource;
  final List<WorkspaceDrawerSourceOption> sources;
}

@immutable
final class WorkspaceQualitySlotOption {
  const WorkspaceQualitySlotOption({
    required this.slotRef,
    required this.label,
  });

  final String slotRef;
  final String label;
}

/// Immutable view model for the right-side series details & preference drawer.
@immutable
final class WorkspaceDrawerModel {
  WorkspaceDrawerModel({
    required this.seriesCanonicalId,
    required this.title,
    required this.subtitle,
    required this.primaryActionLabel,
    required this.primaryAction,
    this.posterFile,
    this.fallbackThumbnailFile,
    this.gradientPlaceholder,
    this.matchStatus = WorkspaceMatchStatus.unmatched,
    this.bangumiLabel = '未匹配 Bangumi',
    this.danmakuSummary = '暂未命中弹幕源',
    this.preference = const SeriesPreference(),
    List<WorkspaceQualitySlotOption> availableQualitySlots =
        const <WorkspaceQualitySlotOption>[],
    List<String> availableAudioLanguages = const <String>[],
    List<String> availableSubtitleLanguages = const <String>[],
    List<WorkspaceDrawerEpisodeModel> episodes =
        const <WorkspaceDrawerEpisodeModel>[],
    List<WorkspaceDrawerSourceOption> availableSources =
        const <WorkspaceDrawerSourceOption>[],
    this.selectedSourceKey,
    this.canRevertMerge = false,
  }) : availableQualitySlots = List.unmodifiable(availableQualitySlots),
       availableAudioLanguages = List.unmodifiable(availableAudioLanguages),
       availableSubtitleLanguages =
           List.unmodifiable(availableSubtitleLanguages),
       episodes = List.unmodifiable(episodes),
       availableSources = List.unmodifiable(availableSources);

  final String seriesCanonicalId;
  final String title;
  final String subtitle;
  final String primaryActionLabel;
  final SeriesPlaybackAction primaryAction;
  final File? posterFile;
  final File? fallbackThumbnailFile;
  final CoverGradientSpec? gradientPlaceholder;
  final WorkspaceMatchStatus matchStatus;
  final String bangumiLabel;
  final String danmakuSummary;
  final SeriesPreference preference;
  final List<WorkspaceQualitySlotOption> availableQualitySlots;
  final List<String> availableAudioLanguages;
  final List<String> availableSubtitleLanguages;
  final List<WorkspaceDrawerEpisodeModel> episodes;
  final List<WorkspaceDrawerSourceOption> availableSources;
  final SourceItemKey? selectedSourceKey;
  final bool canRevertMerge;
}

@immutable
final class WorkspaceSourceLibraryViewOption {
  const WorkspaceSourceLibraryViewOption({
    required this.viewId,
    required this.title,
    required this.enabled,
    this.itemCount,
  });

  final String viewId;
  final String title;
  final bool enabled;
  final int? itemCount;
}

@immutable
final class WorkspaceSourceScanProgress {
  const WorkspaceSourceScanProgress({
    required this.statusLabel,
    this.cancelling = false,
    this.processedCount = 0,
    this.totalCount,
    this.fraction,
  });

  final String statusLabel;
  final bool cancelling;
  final int processedCount;
  final int? totalCount;
  final double? fraction;
}

@immutable
final class WorkspaceSourceEndpointModel {
  WorkspaceSourceEndpointModel({
    required this.endpoint,
    this.availability = SourceItemAvailability.unknown,
    this.seriesCount = 0,
    this.episodeCount = 0,
    this.connectionReport,
    this.scanProgress,
    List<WorkspaceSourceLibraryViewOption> views = const [],
    List<WorkspaceSeriesCardModel> previewSeries = const [],
    this.directPlaySupported = true,
    this.credentialProtected = true, this.pendingMissingCount = 0,
  }) : views = List.unmodifiable(views),
       previewSeries = List.unmodifiable(previewSeries);

  final MediaSourceEndpoint endpoint;
  final SourceItemAvailability availability;
  final int seriesCount;
  final int episodeCount;
  final ConnectionReport? connectionReport;
  final WorkspaceSourceScanProgress? scanProgress;
  final List<WorkspaceSourceLibraryViewOption> views;
  final List<WorkspaceSeriesCardModel> previewSeries;
  final bool directPlaySupported;
  final bool credentialProtected;
  final int pendingMissingCount;

  MediaSourceProtocol get effectiveProtocol =>
      endpoint.protocol ??
      (endpoint.kind == MediaSourceKind.localFile
          ? MediaSourceProtocol.localDirectory
          : MediaSourceProtocol.webdav);
}

/// Transient form draft emitted when adding or editing a source endpoint.
/// Never persisted directly; secret bytes are kept transient only.
@immutable
final class WorkspaceSourceDraft {
  const WorkspaceSourceDraft({
    this.endpointId,
    required this.protocol,
    required this.displayName,
    required this.location,
    this.username,
    this.secret,
    this.enabled = true,
  });

  final String? endpointId;
  final MediaSourceProtocol protocol;
  final String displayName;
  final String location;
  final String? username;
  final String? secret;
  final bool enabled;
}
