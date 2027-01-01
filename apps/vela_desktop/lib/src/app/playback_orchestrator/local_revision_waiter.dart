import 'dart:async';

import 'package:collection/collection.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../../config/index.dart';
import '../../media/bangumi/index.dart';
import '../danmaku_session/index.dart' show DanmakuSessionCoordinator;

const _budget = Duration(seconds: 5);

enum _Outcome { ready, degraded, cancelled }

// Carry revisions and the queue's publication fence through the filename API.
class PreparedLocalPlaylist extends UnmodifiableListView<String> {
  PreparedLocalPlaylist(this.owner, this.entries) : super(entries.map((e) => e.item.locator));
  final (int, int) owner;
  final List<PlaybackQueueEntry> entries;
}

/// One deadline covers enumeration, the selected file and every batch.
class _Wait {
  _Wait({this.queueTarget = false}) {
    _timer = Timer(_budget, () => finish(_Outcome.degraded));
  }

  final bool queueTarget;
  final _result = Completer<_Outcome>();
  late final Timer _timer;
  bool closed = false;

  Future<_Outcome> run(Future<_Outcome> Function() probe) {
    probe().then(finish, onError: (Object _) => finish(_Outcome.degraded));
    return _result.future;
  }

  void finish(_Outcome outcome) {
    if (closed) return;
    closed = true;
    _timer.cancel();
    _result.complete(outcome);
  }

  void dispose() {
    if (closed) return;
    closed = true;
    _timer.cancel();
    // Revoke synchronously, but let already dispatched IO resume before
    // the ordinary completer delivers cancellation to the consumer.
    scheduleMicrotask(() => _result.complete(_Outcome.cancelled));
  }
}

/// Owns only local IO waits. The queue supplies all publication fences.
class LocalRevisionWaiter {
  LocalRevisionWaiter(this._provider, this._history, this._elapsedMs);

  final MediaSourceProvider _provider;
  final LocalWatchHistoryStore _history;
  final int Function()? _elapsedMs;
  final _clock = Stopwatch()..start();
  _Wait? _selection;
  _Wait? _playlist;
  ({_Wait wait, Future<void> done, bool forced})? _pending;
  bool _cancelledForcedProbe = false;

  bool get preparingPlaylist => _playlist != null;
  void cancelSelection() => _selection?.finish(_Outcome.cancelled);
  void cancelPlaylist() {
    _playlist?.finish(_Outcome.cancelled);
    if (_selection?.queueTarget == true) cancelSelection();
  }

  void cancelSession() {
    cancelSelection();
    cancelPlaylist();
    // A blocked forced probe must not restart on the outgoing snapshot.
    // Cancelling a periodic sample still permits the final forced save.
    final pending = _pending;
    if (pending != null && pending.forced && !pending.wait.closed) {
      _cancelledForcedProbe = true;
    }
    _cancelProgress();
  }

  void _cancelProgress() {
    _pending?.wait.finish(_Outcome.cancelled);
    _pending = null;
  }

  void retireItem() {
    _cancelProgress();
    _cancelledForcedProbe = false;
    _instance = null;
    _lastAttempt = null;
  }

  void dispose() {
    _selection?.dispose();
    _playlist?.dispose();
    _pending?.wait.dispose();
    _selection = null;
    _playlist = null;
    _pending = null;
    _cancelledForcedProbe = false;
    _instance = null;
    _lastAttempt = null;
  }

  static const _deferredKey = 'localRevisionDeferred';

  bool needsProbe(MediaItem item) => _provider is LocalFileMediaSourceProvider &&
      item.kind == MediaSourceKind.localFile && item.metadata['localFileRevision'] == null &&
      item.metadata[_deferredKey] == '1' && !DanmakuSessionCoordinator.isOnline(item);

  MediaItem _fallback(String path, RecentWatchEntry? recent, {bool deferred = false}) => MediaItem(
    id: recent?.episodeKey ?? path,
    providerId: _provider.providerId,
    kind: MediaSourceKind.localFile,
    displayTitle: recent?.displayTitle ?? p.basename(path),
    locator: path,
    metadata: _provider is LocalFileMediaSourceProvider
        ? {
            LocalFileMediaSourceProvider.revisionUnavailableKey: '1',
            if (deferred) _deferredKey: '1',
          }
        : const {},
  );

  PlaybackQueueEntry _entry(MediaItem item, {bool discovered = false}) {
    final claims = discovered ? MediaTitleSanitizer.parseFilename(p.basename(item.locator)) : null;
    return PlaybackQueueEntry(
      item: item,
      localPath: item.locator,
      duration: _history.findByLocator(item.locator)?.duration,
      seasonNumber: claims?.seasonNumber,
      episodeNumber: claims?.isSpecialOrExtra == false ? claims?.episodeNumber : null,
    );
  }

  List<PlaybackQueueEntry> placeholders(List<String> paths) =>
      paths.map((path) => _entry(_fallback(path, null, deferred: true))).toList();

  Future<MediaItem?> probeTarget(String path, bool Function() current) async {
    final rows = await prepare([path], path, current, queueTarget: true);
    return rows.isEmpty ? null : rows.single.item;
  }

  Future<List<PlaybackQueueEntry>> prepare(
    List<String> paths,
    String selected,
    bool Function() current, {
    bool playlist = false,
    bool directory = false,
    bool queueTarget = false,
    LocalFileMediaSourceProvider? siblings,
    MediaItem? known,
    RecentWatchEntry? recent,
  }) async {
    if (!current()) return const [];
    final provider = siblings ?? _provider;
    if (provider is! LocalFileMediaSourceProvider) {
      return [for (final path in paths) _entry(_fallback(path, recent))];
    }
    final wait = _Wait(queueTarget: queueTarget);
    if (playlist) {
      cancelPlaylist();
      _playlist = wait;
    } else {
      cancelSelection();
      _selection = wait;
    }

    final completed = <String, MediaItem?>{};
    var degraded = false;
    final key = localQueuePathKey(selected);
    bool active() => !wait.closed && current();
    Future<void> read(String path) async {
      if (!active()) return;
      completed[path] = null; // A pending read has spent its selection budget.
      try {
        final item = await provider.createLocalPlaybackItemAsync(path);
        if (!active()) return;
        if (item.metadata['localFileRevision'] == null) {
          degraded = true;
          if (recent != null) return; // Keep the shelf title for an unreadable file.
        }
        completed[path] = item;
      } catch (_) {
        // An unreadable path keeps its own position in the result.
        if (active()) degraded = true;
      }
    }

    final outcome = await wait.run(() async {
      if (siblings != null) {
        final files = await siblings.listSiblingVideoPaths(selected);
        if (!active()) return _Outcome.cancelled;
        if (!files.contains(selected)) return _Outcome.degraded;
        paths = files;
      }
      if (known != null) {
        completed[selected] = known;
      } else {
        await read(selected);
      }
      for (final batch in paths.slices(8)) {
        if (!active()) return _Outcome.cancelled;
        await Future.wait(batch.where((path) => localQueuePathKey(path) != key).map(read));
      }
      return degraded ? _Outcome.degraded : _Outcome.ready;
    });
    if (identical(_selection, wait)) _selection = null;
    if (identical(_playlist, wait)) _playlist = null;
    if (outcome == _Outcome.cancelled || !current()) return const [];

    MediaItem resolve(String path) {
      final source = localQueuePathKey(path) == key ? selected : path;
      return completed[source] ?? _fallback(path, recent, deferred: !completed.containsKey(source));
    }

    return paths.map((path) => _entry(resolve(path), discovered: siblings != null || directory)).toList();
  }

  // Keep evidence only for the current open, including its final snapshot.
  (int, MediaItem, String?)? _instance;
  int? _lastAttempt;

  String? recoveredRevision(int generation, MediaItem item) {
    final instance = _instance;
    if (instance == null || instance.$1 != generation || !identical(instance.$2, item)) return null;
    return instance.$3;
  }

  String? revisionFor(int generation, MediaItem item) =>
      item.metadata['localFileRevision'] ?? recoveredRevision(generation, item);

  RecentWatchEntry? previousForProgress(String locator, String? revision) {
    final latest = _history.findByLocator(locator);
    if (latest == null || revision == null || latest.localFileRevision == revision) return latest;
    // A locator-only bookmark must still pass the queue's unbound locator check.
    if (latest.episodeKey == locator && latest.partialHash16Mb == null) return latest;
    return _history.findByLocator(locator, fileRevision: revision);
  }

  Future<void> withRevision(
    MediaItem item,
    int itemGeneration, {
    required bool retired,
    required bool force,
    required Future<void> Function(String?) submit,
  }) async {
    if (_instance?.$1 != itemGeneration || !identical(_instance?.$2, item)) {
      retireItem();
      _instance = (itemGeneration, item, item.metadata['localFileRevision']);
    }
    final pending = _pending;
    if (pending != null) return pending.done;
    final now = _elapsedMs?.call() ?? _clock.elapsedMilliseconds;
    final last = _lastAttempt;
    if (!force && last != null && now - last < _budget.inMilliseconds) return;
    _lastAttempt = now;
    final revision = _instance!.$3;
    if (revision != null || item.kind != MediaSourceKind.localFile ||
        _provider is! LocalFileMediaSourceProvider) {
      return submit(revision);
    }
    // Library items may reach close without ever carrying a file revision.
    final unavailable = item.metadata[LocalFileMediaSourceProvider.revisionUnavailableKey] != null;
    if (retired && (!force || unavailable || _cancelledForcedProbe)) return;

    final wait = _Wait();
    final done = Completer<void>();
    _pending = (wait: wait, done: done.future, forced: force);
    done.complete(_recover(wait, item, itemGeneration, submit));
    return done.future;
  }

  Future<void> _recover(
    _Wait wait,
    MediaItem item,
    int itemGeneration,
    Future<void> Function(String?) submit,
  ) async {
    try {
      String? recovered;
      final outcome = await wait.run(() async {
        recovered = await LocalFileMediaSourceProvider.localFileRevisionForAsync(item.locator);
        return recovered == null ? _Outcome.degraded : _Outcome.ready;
      });
      if (outcome != _Outcome.ready || !identical(_pending?.wait, wait)) return;
      _instance = (itemGeneration, item, recovered);
      await submit(recovered);
    } finally {
      if (identical(_pending?.wait, wait)) _pending = null;
    }
  }
}
