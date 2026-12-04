import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

import '../media/local_file_media_source_provider.dart';

const maxLocalDropVideos = 500;
const _maxFolderDepth = 2;

String localQueuePathKey(String path) {
  final normalized = p.normalize(p.absolute(path));
  return Platform.isWindows ? normalized.toLowerCase() : normalized;
}

int compareLocalDropPaths(String left, String right) {
  final byName = LocalFileMediaSourceProvider.naturalCompare(
    p.basename(left),
    p.basename(right),
  );
  return byName != 0
      ? byName
      : localQueuePathKey(left).compareTo(localQueuePathKey(right));
}

/// Expands directories in a worker isolate. Explicit sidecars still go to the
/// controller's existing attachment path.
Future<({List<String> paths, bool expandedDirectory})> expandDroppedPaths(
  List<String> paths,
) => Isolate.run(() => _scan(paths));

Future<({List<String> paths, bool expandedDirectory})> _scan(
  List<String> rawPaths,
) async {
  final paths = <String>[];
  final folders = <Directory>[];
  final seenVideos = <String>{};
  final shallowestVisit = <String, int>{};

  bool addVideo(String path) {
    if (seenVideos.length >= maxLocalDropVideos) return false;
    if (seenVideos.add(localQueuePathKey(path))) paths.add(path);
    return seenVideos.length < maxLocalDropVideos;
  }

  // Keep explicit files even when a folder in the same drop fills the quota.
  for (final raw in rawPaths) {
    final path = raw.trim();
    if (path.isEmpty) continue;
    try {
      if (FileSystemEntity.typeSync(path, followLinks: false) ==
          FileSystemEntityType.directory) {
        folders.add(Directory(path));
        continue;
      }
    } on FileSystemException {
      continue;
    }
    if (LocalFileMediaSourceProvider.isSupportedVideoPath(path)) {
      addVideo(path);
    } else {
      paths.add(path);
    }
  }

  Future<bool> scanFolder(Directory folder, int depth) async {
    if (seenVideos.length >= maxLocalDropVideos) return false;
    final key = localQueuePathKey(folder.path);
    final previousDepth = shallowestVisit[key];
    if (previousDepth != null && previousDepth <= depth) return true;
    shallowestVisit[key] = depth;
    try {
      await for (final entry in folder.list(followLinks: false)) {
        if (entry is File &&
            LocalFileMediaSourceProvider.isSupportedVideoPath(entry.path) &&
            !addVideo(entry.path)) {
          return false;
        }
        if (entry is Directory &&
            depth < _maxFolderDepth &&
            !await scanFolder(entry, depth + 1)) {
          return false;
        }
      }
    } on FileSystemException {
      return true;
    }
    return true;
  }

  folders.sort((a, b) => compareLocalDropPaths(a.path, b.path));
  for (final folder in folders) {
    if (!await scanFolder(folder, 0)) break;
  }
  return (paths: paths, expandedDirectory: folders.isNotEmpty);
}
