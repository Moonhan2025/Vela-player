import 'dart:collection';

import 'package:vela_core/vela_core.dart';

enum NetworkStage {
  search,
  subject,
  episodes,
  alternate,
  poster,
  alternatePoster,
}

enum GpuIncident { illegalAddress, outOfMemory, synchronousFallback }

/// In-memory flight history for the local diagnostics copy only. Public
/// methods never accept log lines, URLs, titles, paths or exception text.
abstract final class SessionEvents {
  static final _clock = Stopwatch()..start();
  static final _events = Queue<({int ms, String text})>();
  static const capacity = 32;

  static void _record(String text) {
    if (_events.isNotEmpty && _events.last.text == text) return;
    if (_events.length == capacity) _events.removeFirst();
    _events.add((ms: _clock.elapsedMilliseconds, text: text));
  }

  static void network(NetworkStage stage, int status) {
    final result = status >= 100 && status <= 599
        ? 'http-$status'
        : 'unavailable';
    _record('network ${stage.name} $result');
  }

  static void request(int slot) => _record('request S$slot');

  static void switched(
    int slot, {
    required bool ok,
    required bool rebuilt,
    required int elapsedMs,
  }) => _record('switch S$slot ok=$ok rebuilt=$rebuilt engineMs=$elapsedMs');

  static void active(int slot, QualitySlotSpec spec) {
    final name = spec.name.toLowerCase();
    final profile = !spec.usesUpscale
        ? 'none'
        : spec.customSlotId != null
        ? 'custom'
        : name.contains('performance')
        ? 'P'
        : name.contains('balanced')
        ? 'B'
        : 'other';
    // The display name is only a hint. BYOR can rename a chain arbitrarily.
    _record('active S$slot profileLabel=$profile configuredRife=${spec.usesRife}');
  }

  static void filter(bool failed) =>
      _record(failed ? 'filter failed' : 'filter failure cleared');

  static void gpu(GpuIncident issue) => _record('gpu ${issue.name}');

  static void download(EnhancementDownloadTaskState state) {
    final routes = state.components
        .map((item) => item.source?.name)
        .nonNulls
        .toSet()
        .join(',');
    _record(
      'download ${state.phase.name} ${state.errorCode.name}'
      '${routes.isEmpty ? '' : ' via=$routes'}',
    );
  }

  static void sample(PlaybackTelemetry t) {
    final fps = t.estimatedVfFps;
    final rate = fps != null && fps.isFinite ? fps.toStringAsFixed(1) : '-';
    _record(
      'video ${t.outputWidth}x${t.outputHeight} fps=$rate '
      'drops=${t.frameDropCount}/${t.decoderFrameDropCount}',
    );
  }

  static String get summary =>
      _events.map((e) => '+${e.ms}ms ${e.text}').join('\n');

  static void clear() {
    _events.clear();
    _clock.reset();
  }
}
