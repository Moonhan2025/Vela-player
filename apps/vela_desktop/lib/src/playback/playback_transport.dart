import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import 'playback_wire.dart';

abstract interface class PlaybackRpc {
  Stream<List<Object?>> get events;
  Future<void> start(int wid);
  Future<Object?> call(String method, [List<Object?> args = const []]);
  Future<void> close();
}

/// Transport loss is neither a media error nor an end-of-file notification.
final class PlaybackWorkerLost implements Exception {
  const PlaybackWorkerLost();
  @override
  String toString() => '播放进程已停止';
}

typedef _Setting = ({String name, List<Object?> args});

final class _Request {
  _Request(this.name, this.args, this.media, this.deadline, {this.temporary = false});
  final bool temporary;
  final int deadline;
  final String name;
  final List<Object?> args;
  final int media;
  final result = Completer<Object?>();
}

/// Sole owner of a player's helper. Capabilities are scoped to the OS mapping.
/// A replacement always starts from a fresh wire, never an old asynchronous
/// reply. The UI explicitly chooses a mode and verifies it before recovery.
final class PlaybackTransport implements PlaybackRpc {
  PlaybackTransport({WorkerPort? port, bool requireProbe = false, this.connectionFailure})
      : _port = port ?? NativeWorkerPort() {
    if (!requireProbe) admit(true);
  }

  final _admission = Completer<void>();
  void admit(bool compatibility) {
    if (_admission.isCompleted || _closing) return;
    _compatible = compatibility;
    _admission.complete();
  }

  final Object Function(ConnectionReport)? connectionFailure;
  final WorkerPort _port;
  Future<void> Function(bool)? _surface;
  Future<void> _hidden = Future.value();
  Completer<bool>? _decision;
  void bindSurface(Future<void> Function(bool) update) => _surface = update;

  bool _parked = false;
  bool get unavailable => lost.value || _parked;

  // A newly accepted selection supersedes the suspended item. A cancelled
  // operation must not reopen it as a side effect of an initialization ACK.
  Future<bool> selectAfterLoss() {
    if (_closing) return Future.value(false);
    if (!unavailable) return Future.value(true);
    _forgetItem();
    _parked = false;
    lost.value = true;
    return waitForRecovery();
  }

  Future<bool> waitForRecovery() {
    if (_closing) return Future.value(false);
    if (!lost.value) return Future.value(true);
    return (_decision ??= Completer<bool>()).future;
  }

  // The application calls this only for an admitted video sample in the
  // active, matching session. A ticking decoder clock alone is not evidence.
  void confirm(Duration position, bool playing) {
    if (_closing || _recovering || lost.value || _item == null) return;
    _position = position.inMicroseconds;
    _playing = playing;
  }

  bool _ended = false, _reopenOnSeek = false;
  void ended(bool value) {
    if (!value && _ended) {
      _position = 0;
      _playing = true;
    }
    _ended = value;
  }

  void _publishLoss() {
    if (_closing) return;
    _hidden = Future.sync(() => _surface?.call(false)).catchError((Object error) {
      debugPrint('Could not hide playback surface: ${error.runtimeType}');
    });
    lost.value = true;
  }
  final _events = StreamController<List<Object?>>.broadcast(sync: true);
  @override
  Stream<List<Object?>> get events => _events.stream;
  final lost = ValueNotifier<bool>(false);
  final _pending = <int, _Request>{};
  final _preferences = <String, _Setting>{};
  final _presentation = <String, _Setting>{};
  final _preparing = <_Request>[];
  final _subtitles = <String, bool Function()>{};

  Future<void> mountSubtitle(String path) async {
    if (_closing || unavailable || _item == null) throw const PlaybackWorkerLost();
    await _send('sendEngineCommand', ['sub-add', path, 'auto'], temporary: true);
  }

  void retainSubtitle(String path, bool Function() current) {
    if (_closing || _item == null || _subtitles.length >= 64) return;
    _subtitles[path] = current;
    _remember('sendEngineCommand', ['sub-add', path, 'auto']);
  }
  int _selection = 0;
  final _clock = Stopwatch()..start();

  PlaybackWire? _wire;
  Timer? _timer;
  Future<void>? _shutdown;
  Future<bool>? _release;
  int _wid = 0, _media = 0, _id = 0, _lastActivity = 0;
  bool _compatible = false, _recovering = false, _owned = false;
  bool _ready = false;
  bool _cancelled = false;
  List<Object?>? _config, _item;
  _Request? _held;
  int _position = 0;
  bool _playing = true;
  bool get compatible => _compatible;
  bool get _closing => _shutdown != null || _cancelled;

  @override
  Future<void> start(int wid) async {
    if (wid <= 0 || _closing) throw const PlaybackWorkerLost();
    await _admission.future;
    if (_closing) throw const PlaybackWorkerLost();
    _wid = wid;
  }

  bool _spawn() {
    if (_closing || _owned || _wid <= 0) return false;
    if (!_port.start(_wid, _compatible)) return false;
    _owned = true;
    _ready = false;
    _release = null;
    _id = _media = 0;
    _lastActivity = _clock.elapsedMilliseconds;
    final channel = _wire = PlaybackWire(_port);
    _timer = Timer.periodic(const Duration(milliseconds: 4), (_) => _drain(channel));
    return true;
  }

  void _forgetItem() {
    _selection++;
    _item = null;
    _ended = _reopenOnSeek = false;
    _position = 0;
    for (final key in const ['property/vf', 'slot']) {
      final setting = _presentation[key];
      if (setting != null) _preferences[key] = setting;
    }
    _presentation.clear();
    _subtitles.clear();
    _dropOpen();
    for (final request in _preparing) {
      request.result.completeError(const PlaybackWorkerLost());
    }
    _preparing.clear();
  }

  bool _setup(String method) => const {
    'setVideoAspectPreset', 'setPreferredTrackLanguages', 'setEngineProperty',
    'setHwdec', 'applyQuality', 'writeSubtitleMarginY', 'writeSubtitleMarginYOffset',
    'setRate', 'setVolume', 'setMuted',
  }.contains(method);

  @override
  Future<Object?> call(String method, [List<Object?> args = const []]) {
    if (method == 'cancelPendingOpen' || method == 'stop' || method == 'open') {
      _forgetItem();
      if (!unavailable && !_closing) _media++;
    }
    if (!_closing && lost.value && method == 'open') {
      final selection = _selection;
      return waitForRecovery().then((ok) {
        if (ok && selection == _selection) return call(method, args);
        throw const PlaybackWorkerLost();
      });
    }
    if (method == 'cancelInitialization' && lost.value) cancelRecovery();
    if (_closing || _recovering || unavailable) {
      if (!_closing && lost.value && _item == null && _setup(method) && _preparing.length < 64) {
        final request = _Request(method, args, _media, 0);
        _preparing.add(request);
        return request.result.future;
      }
      if (method == 'stop' || method.startsWith('cancel')) return Future.value();
      return Future.error(const PlaybackWorkerLost());
    }
    if (method == 'initialize') {
      _config = List.of(args);
      if (_wire == null && !_spawn()) {
        final request = _Request(method, args, 0, 0);
        _held = request;
        _publishLoss();
        return request.result.future;
      }
    }
    if (_wire == null) return Future.error(const PlaybackWorkerLost());
    if (method == 'open') {
      _item = List.of(args);
      _playing = args[3] as bool;
      _position = args[2] as int;
    }
    if (method == 'seek' && _reopenOnSeek && !_ended && _item != null) {
      final replay = List<Object?>.of(_item!);
      replay[2] = args.first;
      replay[3] = true;
      _reopenOnSeek = false;
      return _reopen(replay);
    }
    return _send(method, args);
  }

  Future<Object?> _reopen(List<Object?> args) async {
    final selected = _selection;
    _media++;
    final opened = await _send('open', args);
    final unsafe = <int>{};
    for (final setting in _presentation.values.toList()) {
      if (_selection != selected) throw const PlaybackWorkerLost();
      final command = setting.name;
      final values = setting.args;
      if (command == 'sendEngineCommand' && const {'audio-add','sub-add'}.contains(values.first)) {
        final type = values.first == 'sub-add' ? TrackType.subtitle : TrackType.audio;
        final path = values[1]! as String;
        final current = _subtitles[path];
        bool valid() => selected == _selection && (current == null || current());
        try {
          if (!valid() || !File(path).existsSync()) throw StateError('Missing track');
          final before = await _send('getEngineProperty', ['track-list/count']);
          if (!valid()) throw StateError('Replaced track');
          await _send(command, values, temporary: current != null);
          final after = await _send('getEngineProperty', ['track-list/count']);
          if (before == null || after == null || before == after || !valid()) {
            throw StateError('Mount unconfirmed');
          }
        } on StateError {
          // A missing optional track must not turn a healthy video into a
          // failed source. Numeric IDs may now refer to a different track.
          unsafe.add(type.index);
          debugPrint('External track not restored');
        }
        continue;
      }
      if (command == 'selectTrack' && unsafe.contains(values.first) ||
          command == 'setEngineProperty' && values.first == 'secondary-sid' &&
              unsafe.contains(TrackType.subtitle.index)) {
        continue;
      }
      await _send(command, values);
    }
    return opened;
  }

  Future<Object?> _send(String method, List<Object?> args, {bool temporary = false}) {
    final channel = _wire;
    if (channel == null || _closing) return Future.error(const PlaybackWorkerLost());
    if (!channel.idle && method == 'pollTelemetry') return Future.value();
    final timeout = switch (method) {
      'open' => 120000,
      'stop' || 'cancelPendingOpen' || 'cancelInitialization' => 8000,
      _ => 45000,
    };
    final request = _Request(method, args, _media, _clock.elapsedMilliseconds + timeout, temporary: temporary);
    _pending[++_id] = request;
    try {
      if (_pending.length > 512) throw const WorkerDisconnected();
      channel.queue(_media, _id, method, args);
    } catch (_) {
      _disconnect(channel);
    }
    return request.result.future;
  }

  void _drain(PlaybackWire channel) {
    if (_wire != channel) return;
    try {
      channel.flush();
      for (var i = 0; i < 96 && _wire == channel; i++) {
        final message = channel.read();
        if (message == null) break;
        _lastActivity = _clock.elapsedMilliseconds;
        if (message.name == 'ready' && message.request == 0 && !_ready) {
          _ready = true;
          continue;
        }
        if (!_ready || message.media > _media) throw const WorkerDisconnected();
        if (message.request != 0) {
          _reply(message);
        } else if (message.media == _media && message.name != 'heartbeat' && !_closing) {
          _event(message);
        }
      }
      if (_pending.values.any((r) => _clock.elapsedMilliseconds >= r.deadline) ||
          _clock.elapsedMilliseconds - _lastActivity > (_ready ? 12000 : 20000)) {
        _disconnect(channel);
      }
    } catch (_) {
      _disconnect(channel);
    }
  }

  final _restoring = <String, Object?>{};
  void _event(WorkerPacket message) {
    if (_recovering && message.name != 'log') {
      // Initial idle belongs to the new engine, not to a suspended media
      // transaction. The initialized baseline must precede any new sample.
      if (message.media == 0 && (message.name == 'state' || message.name == 'telemetry')) return;
      if (_ended && message.name == 'initialized') return;
      _restoring.remove(message.name);
      if (_restoring.length >= 8) throw const WorkerDisconnected();
      _restoring[message.name] = message.value;
      return;
    }
    if (_reopenOnSeek && message.media == 0 && message.name == 'state') return;
    _events.add([message.name, message.value]);
  }

  void _reply(WorkerPacket message) {
    final entry = _pending[message.request];
    if (entry == null || entry.media != message.media) throw const WorkerDisconnected();
    if (entry.result.isCompleted && _closing) {
      _pending.remove(message.request);
      return;
    }
    Object? failure;
    if (entry.media != _media && entry.name != 'initialize') {
      failure = StateError('播放请求已过期');
    } else if (message.name == 'connection') {
      if (message.value case [int status, String? name, String? version, int? latency]) {
        final report = ConnectionReport(
            status: ConnectionStatus.values[status], serverName: name,
            serverVersion: version, latencyMs: latency);
        failure = connectionFailure?.call(report) ?? StateError(report.safeMessage);
      } else {
        throw const WorkerDisconnected();
      }
    } else if (message.name == 'failed') {
      failure = StateError('播放引擎未能完成请求');
    } else if (message.name != 'ok') {
      throw const WorkerDisconnected();
    }
    if (failure != null && entry.name == 'initialize') {
      throw const WorkerDisconnected();
    }
    _pending.remove(message.request);
    if (failure != null) {
      if (!_recovering && entry.name == 'open' && entry.media == _media) _item = null;
      entry.result.completeError(failure);
      return;
    }
    if (!_recovering && !entry.temporary) _remember(entry.name, entry.args);
    entry.result.complete(message.value);
  }

  // Only acknowledged, idempotent choices survive. Never replay seek, frame
  // step, screenshots, or the previous item's mounts on the next episode.
  void _remember(String name, List<Object?> args) {
    var target = _preferences;
    var key = name;
    void forget(String k) {
      _preferences.remove(k);
      _presentation.remove(k);
    }
    if (name == 'refreshTargetPeak') {
      _config![4] = args.single;
      return;
    }
    if (name == 'setEngineProperty' || name == 'applyQuality') {
      final property = name == 'applyQuality' ? 'vf' : args.first;
      key = 'property/$property';
      if (property == 'vf') forget('slot');
      if (property == 'glsl-shaders') {
        _preferences.removeWhere((k, _) => k.startsWith('shader/'));
      }
      if (property == 'secondary-sid' || property == 'vf' && _item != null) target = _presentation;
    } else if (name == 'writeSubtitleMarginY' || name == 'writeSubtitleMarginYOffset') {
      key = '$name/${args.first}';
    } else if (name == 'selectTrack') {
      target = _presentation;
      key = 'track/${args.first}';
    } else if (name == 'sendEngineCommand') {
      switch (args) {
        case ['vf-command', 'aji', 'slot', _]:
          key = 'slot';
          if (_item != null) target = _presentation;
        case ['change-list', 'glsl-shaders', final action, String path]:
          key = 'shader/$path';
          if (action == 'remove') {
            forget(key);
            return;
          }
        case ['audio-add' || 'sub-add', String path, _]:
          target = _presentation;
          key = '${args.first}/$path';
        default:
          return;
      }
    } else if (!_setup(name) && name != 'setTelemetryObserved') {
      return;
    }
    if (target == _presentation && _item == null) return;
    forget(key);
    if (target.length < 128) target[key] = (name: name, args: List.of(args));
  }

  void _dropOpen() {
    final held = _held;
    if (held?.name == 'open') {
      _held = null;
      held!.result.completeError(const PlaybackWorkerLost());
    }
  }

  void _disconnect(PlaybackWire channel) {
    if (_wire != channel) return;
    _wire = null;
    _timer?.cancel();
    _timer = null;
    for (final r in _pending.values) {
      if (!_closing && !_recovering && _held == null &&
          (r.name == 'initialize' || (r.name == 'open' && r.media == _media))) {
        // Keep the original user's continuation; never submit a second open
        // to the business layer or let its source-selection code fail over.
        _held = r;
      } else if (!_closing && !_recovering && _item == null &&
          _setup(r.name) && r.media == _media && _preparing.length < 64) {
        _preparing.add(r);
      } else if (!r.result.isCompleted) {
        r.result.completeError(const PlaybackWorkerLost());
      }
    }
    _pending.clear();
    _release ??= _reap();
    _publishLoss();
  }

  Future<bool> _reap() async {
    if (!_owned) return true;
    final limit = _clock.elapsedMilliseconds + 1650;
    do {
      final result = _port.close();
      if (result == 1) {
        _owned = false;
        return true;
      }
      if (result < 0) break;
      await Future<void>.delayed(const Duration(milliseconds: 12));
    } while (_clock.elapsedMilliseconds < limit);
    return false;
  }

  // A retry may tighten the process policy, never lift it until next launch.
  Future<bool> retry({required bool compatibility}) async {
    if (!lost.value || _recovering || _closing || _config == null ||
        (_compatible && !compatibility)) {
      return false;
    }
    _compatible = compatibility;
    _recovering = true;
    try {
      if (!await (_release ??= _reap())) {
        _release = null;
        return false;
      }
      if (_closing) return false;
      await _hidden;
      if (_closing) return false;
      if (!_spawn()) return false;
      final channel = _wire!;
      final initialized = await _send('initialize', _config!);
      for (final setting in _preferences.values.toList()) {
        await _send(setting.name, setting.args);
      }
      await _surface?.call(true);
      final old = _item;
      if (old == null && _held?.name == 'open') throw const PlaybackWorkerLost();
      Object? opened;
      if (old != null && !_ended) {
        final args = List<Object?>.of(old);
        args[2] = _position;
        args[3] = _playing;
        opened = await _reopen(args);
      }
      _reopenOnSeek = old != null && _ended;
      final results = <_Request, Object?>{};
      final selected = _selection;
      for (int i = 0; i < _preparing.length; ++i) {
        final request = _preparing[i];
        results[request] = await _send(request.name, request.args);
        if (_selection != selected) throw const PlaybackWorkerLost();
      }
      if (_closing || channel != _wire || old != _item) throw const PlaybackWorkerLost();
      final held = _held;
      for (final sample in _restoring.entries) {
        _events.add([sample.key, sample.value]);
      }
      if (_closing || channel != _wire || old != _item) throw const PlaybackWorkerLost();
      _held = null;
      _preparing.clear();
      for (final entry in results.entries) {
        _remember(entry.key.name, entry.key.args);
        entry.key.result.complete(entry.value);
      }
      lost.value = false;
      _decision?.complete(true);
      _decision = null;
      held?.result.complete(held.name == 'initialize' ? initialized : opened);
      return true;
    } catch (_) {
      final channel = _wire;
      if (channel != null) _disconnect(channel);
      return false;
    } finally {
      _restoring.clear();
      _recovering = false;
    }
  }

  void abandon() {
    if (_closing || _recovering || !lost.value) return;
    _parked = true;
    _forgetItem();
    _decision?.complete(false);
    _decision = null;
    final held = _held;
    _held = null;
    held?.result.completeError(const PlaybackWorkerLost());
    lost.value = false;
  }

  /// Called before the normal progress and shutdown drains so a wait for
  /// a user choice can never hold the close operation.
  void cancelRecovery() {
    if (_cancelled) return;
    _cancelled = true;
    _forgetItem();
    for (final request in _pending.values) {
      if (request.name == 'open' || request.name == 'initialize') {
        request.result.completeError(const PlaybackWorkerLost());
      }
    }
    _decision?.complete(false);
    _decision = null;
    if (!_admission.isCompleted) _admission.complete();
    final held = _held;
    _held = null;
    held?.result.completeError(const PlaybackWorkerLost());
  }

  @override
  Future<void> close() => _shutdown ??= _close();

  Future<void> _close() async {
    cancelRecovery();
    final channel = _wire;
    if (channel != null) {
      try {
        channel.queue(_media, 0, 'dispose');
        final limit = _clock.elapsedMilliseconds + 2000;
        while (_wire == channel && _clock.elapsedMilliseconds < limit) {
          await Future<void>.delayed(const Duration(milliseconds: 12));
        }
      } on WorkerDisconnected {
        // The worker can exit between the last poll and the dispose write.
      } finally {
        _disconnect(channel);
      }
    }
    _item = _config = null;
    _preferences.clear();
    final cleared = await (_release ??= _reap());
    await _events.close();
    if (!cleared) throw const PlaybackWorkerLost();
  }
}
