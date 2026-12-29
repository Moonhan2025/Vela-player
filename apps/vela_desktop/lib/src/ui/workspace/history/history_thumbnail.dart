import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../../../media/bangumi/index.dart';
import '../../appearance_tokens_ext.dart';
import '../../shell/workspace_shell/workspace_history_and_labels.dart'
    show WorkspaceHistoryRow;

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

// A projected recent locator can disambiguate multiple routes. Never use
// sources.first or fall back to a different episode under the same root.
SourceItemKey? _source(WorkspaceHistoryRow row) {
  final path = row.locator;
  if (row.online ||
      row.disabledReason != null ||
      row.workId == null ||
      row.workId!.trim().isEmpty ||
      (row.season ?? 0) <= 0 ||
      row.episodeKey.trim().isEmpty ||
      (row.episodeNumber ?? 0) <= 0 ||
      row.revision == null ||
      (row.sourceRevision?.trim().isEmpty ?? true) ||
      path == null ||
      !p.isAbsolute(path) ||
      path.replaceAll(r'\', '/').startsWith('//')) {
    return null;
  }
  final source = row.sources.where((s) => s.locator == path).singleOrNull;
  if (source == null ||
      source.kind != MediaSourceKind.localFile ||
      source.seriesCanonicalId != row.workId ||
      source.episodeKey != row.episodeKey) {
    return null;
  }
  return source.key;
}

/// Read only the already captured recent frame. The original locator and
/// revision come from the same A10 observation. The recent store can inherit
/// metadata across files, so a thumbnail key alone is insufficient evidence.
Future<File?> lookupHistoryFrame(
  WorkspaceHistoryRow row, {
  required RecentThumbCache cache,
  required RecentWatchEntry? Function(String) recentEntryForLocator,
}) async {
  if (_source(row) == null) return null;
  final path = row.locator!;
  final entry = recentEntryForLocator(path);
  if (entry == null ||
      entry.locator != path ||
      entry.seriesKey != row.workId ||
      entry.episodeKey != row.episodeKey ||
      entry.episodeNumber != row.episodeNumber ||
      entry.localFileRevision != row.sourceRevision ||
      entry.thumbnailKey == null ||
      entry.thumbnailKey != entry.thumbnailSourceKey) {
    return null;
  }
  final revision = await LocalFileMediaSourceProvider.localFileRevisionForAsync(path);
  if (revision != row.sourceRevision) return null;
  final file = await cache.lookupUsableCover(entry.thumbnailKey!);
  if (file == null || !await LibraryCoverResolver.isUsableHistoryFrame(file)) {
    return null;
  }
  return file;
}

/// The page supplies a new [generation] on projection/profile changes and
/// binds [lookup] to [lookupHistoryFrame] with the current controller.
class HistoryThumbnail extends StatelessWidget {
  const HistoryThumbnail({
    super.key,
    required this.row,
    required this.generation,
    required this.lookup,
  });

  static const width = 112.0;
  static const height = 63.0;

  final WorkspaceHistoryRow row;
  final int generation;
  final Future<File?> Function(WorkspaceHistoryRow) lookup;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final progress = historyProgress(row);
    final source = _source(row);
    final fallback = Center(
      child: Icon(Icons.movie_outlined, color: tokens.iconMutedColor, size: 24,
          semanticLabel: '暂无单集图'),
    );
    return SizedBox(
      width: width,
      height: height,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: ColoredBox(
          color: tokens.insetSurfaceColor,
          child: Stack(fit: StackFit.expand, children: [
            if (source == null)
              fallback
            else
              _Frame(
                key: ValueKey((
                  generation, row.rowKey, row.workId, row.season,
                  row.episodeKey, row.episodeNumber, source, row.locator,
                  row.revision, row.sourceRevision,
                )),
                read: () => lookup(row),
                fallback: fallback,
              ),
            if (progress.fraction case final value?)
              Align(
                alignment: Alignment.bottomCenter,
                child: LinearProgressIndicator(
                  value: value,
                  semanticsValue: progress.label,
                  minHeight: 3,
                  color: tokens.accentColor,
                  backgroundColor: tokens.scrimColor,
                ),
              ),
          ]),
        ),
      ),
    );
  }
}

class _Frame extends StatefulWidget {
  const _Frame({required super.key, required this.read, required this.fallback});

  final Future<File?> Function() read;
  final Widget fallback;

  @override
  State<_Frame> createState() => _FrameState();
}

class _FrameState extends State<_Frame> {
  File? _image;
  final _stop = Completer<File?>();
  late final Timer _deadline;

  @override
  void initState() {
    super.initState();
    // A lookup can be waiting for a writer. Stop observing it on churn.
    _deadline = Timer(const Duration(seconds: 5), _cancel);
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final file = await Future.any([Future<File?>.sync(widget.read), _stop.future]);
      if (mounted && _deadline.isActive && file != null) {
        setState(() => _image = file);
      }
    } on Object {
      // Disk/cache failure is local to this image. Keep the placeholder.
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
    final file = _image;
    if (file == null) return widget.fallback;
    return Image.file(
      file,
      fit: BoxFit.cover,
      cacheWidth: math.min(336,
          (HistoryThumbnail.width * MediaQuery.devicePixelRatioOf(context)).ceil()),
      semanticLabel: '单集图',
      frameBuilder: (_, child, frame, _) => frame == null ? widget.fallback : child,
      errorBuilder: (_, _, _) => widget.fallback,
    );
  }
}
