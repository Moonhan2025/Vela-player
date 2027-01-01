import 'dart:io' show File;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../media/bangumi/index.dart' show StreamCoverCache;
import '../appearance_tokens_ext.dart';
import 'workspace_models.dart';
import 'work_detail/models.dart';

/// Only the hero artwork sees this projection. Selection and resume always
/// read the original model, even while the metadata host is refreshing.
extension HeroArtwork on WorkDetailViewModel {
  WorkDetailViewModel posterModel(BuildContext context) {
    final scope = OfflineMetadataScope.of(context);
    if (scope == null) return this;
    final detail = subjectDetail?.coverUrl?.trim();
    final art = scope.cover(
      workId,
      posterFile ?? fallbackThumbnailFile,
      detail != null && detail.isNotEmpty ? detail : posterUrl,
    );
    return WorkDetailViewModel(
      workId: workId,
      title: title,
      posterFile: art.file,
      posterUrl: art.url,
      gradientPlaceholder: gradientPlaceholder,
    );
  }
}

/// The owner rebuilds this scope on snapshot, phase and catalogue changes.
/// Only the active work can inherit the session's metadata.
class OfflineMetadataScope extends InheritedWidget {
  const OfflineMetadataScope({
    super.key,
    required this.workId,
    required this.session,
    required this.onOpenItem,
    this.onSearchStart,
    this.onSearchSources,
    this.takeQuery,
    this.onDetail,
    required super.child,
  });

  final String workId;
  final OfflineSession session;
  final ValueChanged<MediaItem> onOpenItem;
  final ValueChanged<BuildContext>? onSearchStart;
  final ValueChanged<String>? onSearchSources;
  final String? Function()? takeQuery;
  final void Function(WorkDetailViewModel, bool)? onDetail;

  static OfflineMetadataScope? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<OfflineMetadataScope>();

  @override
  bool updateShouldNotify(OfflineMetadataScope oldWidget) => true;

  String title(String id, String fallback) {
    if (id != workId) return fallback;
    final value = session.detailTitle.trim();
    return value.isEmpty || value == '暂无元数据' ? fallback : value;
  }

  String synopsis(String id, String subtitle) {
    if (subtitle.isNotEmpty || id != workId) return subtitle;
    return session.home?.synopsis?.trim() ?? '';
  }

  // A file supplied by the model or the shared cover cache is decoded by
  // the existing image widgets. Their error builders own CDN/decode failure.
  ({File? file, String? url}) cover(String id, File? file, String? url) {
    final snapshot = id == workId ? session.home?.cover?.trim() : null;
    final hasCover = snapshot != null && snapshot.isNotEmpty;
    final remote = hasCover ? snapshot : url;
    final cached =
        file ??
        StreamCoverCache.instance.peek(remote) ??
        (hasCover && remote != url
            ? StreamCoverCache.instance.peek(url)
            : null);
    final allowRemote = hasCover
        ? session.poster(fileExists: cached != null, cdnFailed: false) ==
              PosterMode.remote
        : cached == null && session.phase == ConnectionPhase.online;
    return (file: cached, url: allowRemote ? remote : null);
  }

  WorkspaceContinueCardModel continuing(WorkspaceContinueCardModel item) {
    final id = item.seriesCanonicalId;
    final art = cover(id, item.posterFile, item.remoteCoverUrl);
    return WorkspaceContinueCardModel(
      seriesCanonicalId: id,
      title: title(id, item.title),
      action: item.action,
      thumbnailFile: item.thumbnailFile,
      posterFile: art.file ?? item.thumbnailFile,
      remoteCoverUrl: art.url,
      discoverySubject: item.discoverySubject,
      isOnlineOnly: item.isOnlineOnly,
      gradientPlaceholder: item.gradientPlaceholder,
      originalResolutionLabel: item.originalResolutionLabel,
      enhancementStatusLabel: item.enhancementStatusLabel,
      sourceLabel: item.sourceLabel,
    );
  }

  WorkspaceHeroItem hero(WorkspaceHeroItem item) {
    final id = item.seriesCanonicalId;
    final art = cover(id, item.highResPosterFile, item.remoteCoverUrl);
    return WorkspaceHeroItem(
      seriesCanonicalId: id,
      title: title(id, item.title),
      statusText: item.statusText,
      primaryButtonLabel: item.primaryButtonLabel,
      action: item.action,
      officialLandscapeBackdropFile: item.officialLandscapeBackdropFile,
      highResPosterFile: art.file,
      qualifiedVideoFrameFile: item.qualifiedVideoFrameFile,
      landscapeBackdropFile: item.landscapeBackdropFile,
      posterOrThumbFile: item.posterOrThumbFile,
      switcherThumbFile: item.switcherThumbFile,
      gradientPlaceholder: item.gradientPlaceholder,
      remoteCoverUrl: art.url,
      discoverySubject: item.discoverySubject,
      isOnlineOnly: item.isOnlineOnly,
    );
  }
}

class OfflineMetadataNotice extends StatelessWidget {
  const OfflineMetadataNotice({
    super.key,
    this.home = false,
    this.onSearch,
    this.workId,
    this.unmatched = false,
  });

  final bool home;
  final VoidCallback? onSearch;
  final String? workId;
  final bool unmatched;

  @override
  Widget build(BuildContext context) {
    final scope = OfflineMetadataScope.of(context);
    final session = scope?.session;
    final current = home || scope?.workId == workId;
    final missing = current && session != null
        ? session.missingMetadata
        : unmatched;
    final status = switch (session?.phase) {
      ConnectionPhase.offline => 'Bangumi 离线',
      ConnectionPhase.recovering => '正在刷新资料',
      _ => null,
    };
    if (status == null && !missing) return const SizedBox.shrink();
    final calendar = home
        ? session?.calendarSnapshot ?? const <String>[]
        : const <String>[];
    final text = [
      ?status,
      if (missing)
        session == null ? '尚未匹配作品资料' : '暂无作品资料缓存'
      else if (current && session?.home != null)
        '显示已保存的资料',
      if (calendar.isNotEmpty) '日历快照 · ${calendar.join('、')}',
    ].join('　');
    return Row(
      children: [
        Expanded(
          child: Tooltip(
            message: text,
            child: Text(
              text,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: VelaAppearanceScope.of(context).textSecondaryColor,
                fontSize: 13,
              ),
            ),
          ),
        ),
        if (home && scope != null)
          SearchAnchor(
            viewHintText: '搜索已装片源',
            builder: (_, controller) => TextButton(
              style: VelaAppearanceScope.of(context).workspaceActionStyle,
              onPressed: () {
                scope.onSearchStart?.call(context);
                controller.openView();
              },
              child: const Text('搜索片源'),
            ),
            suggestionsBuilder: (_, controller) {
              final query = controller.text.trim();
              if (query.isEmpty) return const <Widget>[];
              final items = scope.session.search(query);
              if (items.isEmpty && scope.onSearchSources == null) {
                return const [ListTile(title: Text('没有匹配的片源'))];
              }
              return [
                if (scope.onSearchSources case final search?)
                  ListTile(
                    title: const Text('在已装片源中搜索'),
                    onTap: () {
                      if (!context.mounted) return;
                      controller.closeView(null);
                      search(query);
                    },
                  ),
                for (final item in items)
                  ListTile(
                    title: Text(item.displayTitle),
                    subtitle: Text(item.providerId),
                    onTap: () {
                      if (!context.mounted) return;
                      final latest = context
                          .getInheritedWidgetOfExactType<
                            OfflineMetadataScope
                          >();
                      controller.closeView(null);
                      if (latest == null ||
                          latest.session != scope.session ||
                          latest.workId != scope.workId) {
                        return;
                      }
                      final selected = latest.session
                          .search(query)
                          .where(
                            (value) =>
                                value.providerId == item.providerId &&
                                value.id == item.id,
                          )
                          .firstOrNull;
                      if (selected != null) latest.onOpenItem(selected);
                    },
                  ),
              ];
            },
          )
        else if (onSearch != null)
          TextButton(
            style: VelaAppearanceScope.of(context).workspaceActionStyle,
            onPressed: onSearch,
            child: Text(home ? '查看来源' : '搜索片源'),
          ),
      ],
    );
  }
}
