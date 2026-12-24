import 'package:vela_core/vela_core.dart';

import '../local_file_media_source_provider.dart' show LocalWatchHistoryStore;

String normalizeLocator(String rawPath) => rawPath.trim().replaceAll('\\', '/').toLowerCase();

String seriesKeyFor(MediaItem item, MediaEpisodeIdentity? identity, {String? fallbackTitle}) {
  final canonical = identity?.series.canonicalId.trim() ?? '';
  if (canonical.isNotEmpty) return canonical.toLowerCase();
  final title = (fallbackTitle ?? '').trim().toLowerCase();
  if (title.isNotEmpty) return title;
  final folder = LocalWatchHistoryStore.seriesFolderKeyFor(item.locator);
  if (folder != null && folder.isNotEmpty) return folder;
  return item.id.trim().toLowerCase();
}
