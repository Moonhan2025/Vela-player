import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import 'danmaku_session/search_index.dart' show VelaToastKind;

class ChapterCoordinator {
  ChapterCoordinator({
    required this.playerBackend,
    required this.readGeneration,
    required this.hasCurrentMedia,
    required this.serialize,
    required this.preferences,
    required this.pushToast,
    required this.readPlayback,
    required this.readOpeningUri,
    required this.seekTo,
  });

  final PlayerBackend playerBackend;
  final int Function() readGeneration;
  final bool Function(int) hasCurrentMedia;
  final Future<void> Function(Future<void> Function()) serialize;
  final ValueListenable<PlaybackPreferences> preferences;
  final void Function(String, {String? subtitle, VelaToastKind kind}) pushToast;
  final PlaybackState Function() readPlayback;
  final String? Function() readOpeningUri;
  final Future<void> Function(Duration, {bool exact}) seekTo;

  final _chapters = ValueNotifier<List<MediaChapter>>(const []);
  final _activeChapter = ValueNotifier<MediaChapter?>(null);
  final _skipSuggestion = ValueNotifier<ChapterSkipSuggestion?>(null);
  final _dismissedChapterIndices = <int>{};
  final _autoSkippedChapterIndices = <int>{};
  Timer? _chapterRetry;
  String? _chapterJson;
  Duration? _chapterDuration;
  ValueListenable<List<MediaChapter>> get chaptersListenable => _chapters;
  ValueListenable<MediaChapter?> get activeChapterListenable => _activeChapter;
  ValueListenable<ChapterSkipSuggestion?> get skipSuggestionListenable =>
      _skipSuggestion;

  void onClockChanged(PlaybackState state) {
    if (_chapterJson != null && state.duration != _chapterDuration) {
      _publishChapters(_chapterJson, state.duration);
    }
    updateSelection(state);
  }

  Future<void> load(int generation, {required bool retryIfEmpty}) async {
    String? raw;
    try {
      raw = await playerBackend.getEngineProperty('chapter-list');
    } catch (_) {
      // Some sources or alternate backends do not expose chapters.
    }
    if (!hasCurrentMedia(generation)) return;
    final state = playerBackend.currentState;
    if (state.status == PlaybackStatus.idle ||
        state.status == PlaybackStatus.error) {
      return;
    }
    _publishChapters(raw, state.duration);
    updateSelection(state);
    if (_chapters.value.isEmpty && retryIfEmpty) {
      cancelRetry();
      _chapterRetry = Timer(const Duration(milliseconds: 150), () {
        _chapterRetry = null;
        if (hasCurrentMedia(generation)) {
          unawaited(load(generation, retryIfEmpty: false));
        }
      });
    }
  }

  void _publishChapters(String? raw, Duration duration) {
    _chapterJson = raw;
    _chapterDuration = duration;
    final chapters = parseMpvChapterList(raw, mediaDuration: duration);
    if (!listEquals(_chapters.value, chapters)) _chapters.value = chapters;
  }

  void updateSelection(PlaybackState state) {
    final chapters = _chapters.value;
    if (chapters.isEmpty || state.currentUri != readOpeningUri()) return;
    final chapter = findActiveChapter(chapters, state.position);
    _activeChapter.value = chapter;
    final target = chapter?.end;
    if (chapter == null ||
        chapter.kind == ChapterSegmentKind.regular ||
        target == null ||
        _dismissedChapterIndices.contains(chapter.index)) {
      _skipSuggestion.value = null;
      return;
    }
    final previous = _skipSuggestion.value;
    final suggestion = previous?.chapter == chapter &&
            previous?.targetPosition == target
        ? previous!
        : ChapterSkipSuggestion(chapter: chapter, targetPosition: target);
    _skipSuggestion.value = suggestion;
    if (state.isPlaying &&
        preferences.value.autoSkipOpEd &&
        _autoSkippedChapterIndices.add(chapter.index)) {
      final generation = readGeneration();
      unawaited(_autoSkipChapter(generation, suggestion));
    }
  }

  // The next synchronous seek binds its own command lifetime to this notice.
  ValueSetter<ValueGetter<bool>>? _bindAutoSkip;

  ValueSetter<ValueGetter<bool>>? takeAutoSkipBinding() {
    final bind = _bindAutoSkip;
    _bindAutoSkip = null;
    return bind;
  }

  Future<void> _dispatchAutoSkip(Duration target, ValueSetter<ValueGetter<bool>> bind) {
    _bindAutoSkip = bind;
    try {
      return seekTo(target, exact: true);
    } finally {
      _bindAutoSkip = null;
    }
  }

  Future<void> _autoSkipChapter(
    int generation,
    ChapterSkipSuggestion suggestion,
  ) async {
    ValueGetter<bool>? ownsSeek;
    bool current() => hasCurrentMedia(generation) && (ownsSeek?.call() ?? true);
    try {
      await serialize(() async {
        if (!hasCurrentMedia(generation)) return;
        if (_skipSuggestion.value != suggestion ||
            !preferences.value.autoSkipOpEd ||
            !readPlayback().isPlaying) {
          _autoSkippedChapterIndices.remove(suggestion.chapter.index);
          return;
        }
        await _dispatchAutoSkip(suggestion.targetPosition, (check) => ownsSeek = check);
        if (current()) {
          pushToast('已自动${suggestion.label}', kind: VelaToastKind.success);
        }
      });
    } catch (_) {
      if (current()) {
        pushToast('无法${suggestion.label}', kind: VelaToastKind.error);
      }
    }
  }

  void reset() {
    cancelRetry();
    _chapterJson = null;
    _chapterDuration = null;
    _dismissedChapterIndices.clear();
    _autoSkippedChapterIndices.clear();
    if (_chapters.value.isNotEmpty) _chapters.value = const [];
    _activeChapter.value = null;
    _skipSuggestion.value = null;
  }

  void cancelRetry() {
    _chapterRetry?.cancel();
    _chapterRetry = null;
  }

  Future<void> jumpToChapter(int chapterIndex) async {
    for (final chapter in _chapters.value) {
      if (chapter.index == chapterIndex) {
        await _seekInCurrentMedia(chapter.start);
        return;
      }
    }
  }

  Future<void> previousChapter() async {
    final from = _activeChapter.value?.start ?? readPlayback().position;
    for (final chapter in _chapters.value.reversed) {
      if (chapter.start < from) {
        await _seekInCurrentMedia(chapter.start);
        return;
      }
    }
  }

  Future<void> nextChapter() async {
    final from = readPlayback().position;
    for (final chapter in _chapters.value) {
      if (chapter.start > from) {
        await _seekInCurrentMedia(chapter.start);
        return;
      }
    }
  }

  Future<void> skipCurrentChapterSegment() async {
    final suggestion = _skipSuggestion.value;
    if (suggestion != null) {
      await _seekInCurrentMedia(suggestion.targetPosition);
    }
  }

  void dismissCurrentSkipSuggestion() {
    final suggestion = _skipSuggestion.value;
    if (suggestion == null) return;
    _dismissedChapterIndices.add(suggestion.chapter.index);
    _skipSuggestion.value = null;
  }

  Future<void> _seekInCurrentMedia(Duration position) {
    final generation = readGeneration();
    return serialize(() async {
      if (hasCurrentMedia(generation)) await seekTo(position, exact: true);
    });
  }

  void dispose() {
    cancelRetry();
    _chapters.dispose();
    _activeChapter.dispose();
    _skipSuggestion.dispose();
  }
}
