import '../media_source.dart';
import '../playback_queue.dart';

import 'metadata_chain.dart';

enum ConnectionPhase { online, offline, recovering }

enum PosterMode { cached, remote, placeholder }

/// The application owns all durable state. Read the current snapshot even
/// during recovery, so edits and progress made while fetching survive.
typedef WatchSnapshot = ({
  Duration progress,
  String? manualTitle,
  MetadataPatch? cached,
});
typedef ChapterAction = ({MediaItem item, Duration position});

final class OfflineSession {
  OfflineSession({
    required this._key,
    required this._chain,
    required this._snapshot,
    required this._commit,
    required this._queue,
    required this._calendar,
    required this._searchSource,
    required this._searchIndex,
    required this._open,
    required this._startDanmaku,
  });
  final String _key;
  final MetadataChain _chain;
  final WatchSnapshot Function() _snapshot;
  final void Function(MetadataPatch) _commit;
  final PlaybackQueue Function() _queue;
  final List<String> Function() _calendar;
  final Iterable<MediaItem> Function(String) _searchSource;
  final Iterable<MediaItem> Function(String) _searchIndex;
  final void Function(ChapterAction) _open;
  final void Function(MediaItem) _startDanmaku;
  ConnectionPhase _phase = ConnectionPhase.online;
  ConnectionPhase get phase => _phase;
  int _generation = 0;

  void lostNetwork() {
    _generation++;
    _phase = ConnectionPhase.offline;
    _chain.disconnect();
  }

  Future<MetadataResult> recover() {
    final generation = _generation;
    _phase = ConnectionPhase.recovering;
    return _chain
        .refresh(_key, (patch) {
          final previous = _snapshot().cached;
          if (generation != _generation) return;
          if (previous == null) {
            _commit(patch);
            return;
          }
          if (previous.key != _key) throw ArgumentError('Wrong snapshot key');
          String? missing(String? old, String? value) =>
              (old == null || old.trim().isEmpty) &&
                  value != null &&
                  value.trim().isNotEmpty
              ? value
              : old;
          final title = previous.title.trim().isEmpty
              ? patch.title
              : previous.title;
          final cover = missing(previous.cover, patch.cover);
          final synopsis = missing(previous.synopsis, patch.synopsis);
          if (title != previous.title ||
              cover != previous.cover ||
              synopsis != previous.synopsis) {
            _commit(
              MetadataPatch(_key, title, cover: cover, synopsis: synopsis),
            );
          }
        })
        .whenComplete(() {
          if (generation == _generation) _phase = ConnectionPhase.online;
        });
  }

  MetadataPatch? get home => _snapshot().cached;
  String get detailTitle {
    final view = _snapshot();
    for (final title in [view.manualTitle, view.cached?.title]) {
      if (title != null && title.trim().isNotEmpty) return title;
    }
    return _queue().current?.item.displayTitle ?? '暂无元数据';
  }

  bool get missingMetadata => home?.title.trim().isNotEmpty != true;
  List<String> get calendarSnapshot => List.unmodifiable(_calendar());
  PosterMode poster({required bool fileExists, required bool cdnFailed}) {
    if (fileExists) return PosterMode.cached;
    return !cdnFailed &&
            _phase == ConnectionPhase.online &&
            home?.cover?.trim().isNotEmpty == true
        ? PosterMode.remote
        : PosterMode.placeholder;
  }

  /// Both callbacks are synchronous reads of available catalogues. A live
  /// source search can update its own catalogue without awaiting metadata.
  List<MediaItem> search(String query) {
    final seen = <(String, String)>{};
    return List.unmodifiable([
      for (final item in [..._searchSource(query), ..._searchIndex(query)])
        if (seen.add((item.providerId, item.id))) item,
    ]);
  }

  void resume() {
    final item = _queue().current?.item;
    if (item != null) _open((item: item, position: _snapshot().progress));
  }

  void select(int index) {
    final entries = _queue().entries;
    if (index < 0 || index >= entries.length) return;
    _open((item: entries[index].item, position: Duration.zero));
  }

  void autoNext() {
    final current = _queue();
    final next = current.nextPlayable(skipNonMainFeature: true)?.item;
    if (next != null && next.providerId == current.current?.item.providerId) {
      _open((item: next, position: Duration.zero));
    }
  }

  void loadDanmaku() {
    final item = _queue().current?.item;
    if (item != null) _startDanmaku(item);
  }
}
