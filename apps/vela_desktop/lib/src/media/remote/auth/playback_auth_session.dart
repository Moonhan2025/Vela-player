import 'dart:async';

import 'package:http/http.dart' as http;
import 'package:media_kit/media_kit.dart' as mk;
import 'package:vela_core/vela_core.dart';

import '../../../quality/vela_http_client_factory.dart';
import 'safe_redirect_guard.dart';

/// A safe, typed reason for rejecting one candidate during resolution.
final class PlaybackConnectionFailure extends StateError {
  PlaybackConnectionFailure(this.report) : super(report.safeMessage);
  final ConnectionReport report;
}

/// One owner per player. A stale finally must never clear the next open's
/// properties. Invalidating a generation and aborting IO are synchronous.
final class PlaybackAuthSession {
  Future<void> _tail = Future.value();
  http.Client? _probe;
  Future<void> Function()? _inject;
  Future<void>? _writing;
  final _keys = <String>{};
  final _restore = <String, String>{};
  bool _protectedLogs = false;
  bool get hasProtectedMedia => _restore.isNotEmpty;

  Future<void> ordered(Future<void> Function() operation) {
    final result = _tail.then((_) => operation());
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  void cancel() {
    _probe?.close();
    _inject = null;
    _evict();
  }

  void _evict() {
    for (final key in _keys) {
      mk.Media.cache.remove(key);
    }
    _keys.clear();
  }

  // A caller can cancel synchronously, before the ordered operation starts.
  static void evictIncoming(String uri) {
    mk.Media.cache.remove(uri);
    if (RegExp(r'^https?://', caseSensitive: false).hasMatch(uri)) {
      try {
        mk.Media.cache.remove(mk.Media.normalizeURI(uri));
      } catch (_) {
        // The ordered open rejects malformed addresses without echoing them.
      }
    }
  }

  static mk.Media isolatedMedia(String uri, Duration start) {
    mk.Media.cache.remove(mk.Media.normalizeURI(uri));
    return mk.Media(uri, httpHeaders: const {}, extras: const {},
        start: start > Duration.zero ? start : null);
  }

  static String safeUri(MediaOpenRequest request) {
    final raw = request.uri;
    if (RegExp(r'[\r\n\x00]').hasMatch(raw)) throw StateError('Invalid path');
    final uri = Uri.tryParse(raw);
    if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
      if (SafeRedirectGuard.accepts(uri, request.headers)) return raw;
      // Legacy anonymous locators may have a private query. Never hand that
      // query to media_kit (it writes a temporary loadlist) or to state.
      if (request.headers.isEmpty && uri.hasQuery) {
        final clean = Uri.parse(raw.split('?').first);
        if (SafeRedirectGuard.accepts(clean, const {})) return clean.toString();
      }
      throw StateError('Unsafe media address');
    }
    if (request.headers.isNotEmpty || (uri?.userInfo.isNotEmpty ?? false) ||
        (uri?.scheme == 'file' && (uri!.hasQuery || uri.hasFragment)) ||
        (raw.contains('://') && uri?.scheme != 'file')) {
      throw StateError('Unsupported media address');
    }
    return raw;
  }

  // Registered once. Never let media_kit print an exception or stack trace.
  Future<void> onLoad() => _writing = _onLoad();

  Future<void> _onLoad() async {
    try {
      await _inject?.call();
    } catch (_) {
      // The open transaction requires positive confirmation below.
    }
  }

  static const _fields = 'http-header-fields';

  Future<void> clear(mk.NativePlayer native) async {
    _inject = null;
    await _writing;
    _writing = null;
    _evict();
    await native.setProperty(_fields, '');
    if ((await native.getProperty(_fields)).isNotEmpty) {
      throw StateError('Could not clear playback headers');
    }
  }

  Future<void> reset(mk.NativePlayer native) async {
    await clear(native);
    for (final option in _restore.entries) {
      await native.setProperty(option.key, option.value);
    }
    _restore.clear();
  }

  Future<void> _protect(mk.NativePlayer native) async {
    _protectedLogs = true;
    // media_kit ignores the return code of mpv_set_property_string. Require
    // readback, especially on runtimes without curl redirect control.
    for (final option in const {
      'log-file': '',
      'curl-enabled': 'yes',
      'curl-max-redirects': '0',
      'tls-verify': 'yes',
      'ytdl': 'no',
    }.entries) {
      final before = await native.getProperty(option.key);
      if (before == option.value) continue;
      if (before.isEmpty) throw StateError('Unsafe playback runtime');
      _restore[option.key] = before;
      await native.setProperty(option.key, option.value);
      if (await native.getProperty(option.key) != option.value) {
        throw StateError('Unsafe playback runtime');
      }
    }
  }

  Future<void> load({
    required mk.NativePlayer native,
    required MediaOpenRequest request,
    required String uri,
    required bool Function() current,
    required Future<void> Function(mk.Media) open,
  }) async {
    final key = mk.Media.normalizeURI(uri);
    _keys.add(key);
    mk.Media.cache.remove(key);
    var target = uri;
    var injected = false;
    try {
      if (request.headers.isNotEmpty) {
        // Rule playback always enters through a loopback lease. Its transport
        // selects the upstream route. Remote authenticated media stays global.
        final client = _probe = VelaHttpClientFactory.create(bypassLoopback: true);
        late final RedirectDecision decision;
        try {
          decision = await SafeRedirectGuard(client).preflight(
              Uri.parse(uri), headers: request.headers);
        } finally {
          _probe = null;
          client.close();
        }
        if (!current()) return;
        if (!decision.report.ok) throw PlaybackConnectionFailure(decision.report);
        target = decision.target!.toString();
        await _protect(native);
      }
      if (!current()) return;
      final media = isolatedMedia(target, request.startPosition);
      _keys.add(media.uri);
      if (request.headers.isNotEmpty) {
        // real.dart runs onLoadHooks before looking up Media(path). Remove
        // the empty cache entry so its implicit lookup cannot overwrite the
        // explicit native value. No secret ever enters Media or its cache.
        _inject = () async {
          final path = await native.getProperty('path');
          await native.setProperty(_fields, '');
          if (!current() || path != media.uri || injected) return;
          // Disable nested references only after media_kit's own loadlist.
          const refs = 'access-references';
          _restore[refs] = await native.getProperty(refs);
          await native.setProperty(refs, 'no');
          if (await native.getProperty(refs) != 'no' || !current()) return;
          mk.Media.cache.remove(media.uri);
          final fields = request.headers.entries.map((entry) =>
              '${entry.key}: ${entry.value.replaceAll(',', r'\,')}').join(',');
          await native.setProperty(_fields, fields);
          final readback = await native.getProperty(_fields);
          injected = readback == fields || readback == fields.replaceAll(r'\,', ',');
        };
      }
      await open(media);
      if (current() && request.headers.isNotEmpty && !injected) {
        throw StateError('Playback authorization failed');
      }
    } finally {
      await clear(native);
    }
  }

  // Keep the fatal signal intact across protected playback without forwarding
  // the driver text. The backend also requires an error/fatal log level.
  static const _cudaMarker = 'CUDA_ERROR_ILLEGAL_ADDRESS';
  static const _driverSources = {'ffmpeg', 'ffmpeg/video', 'vo/gpu-next/cuda'};
  static const _runtimeSources = {'animejanai', 'aji', 'vd', 'vo/gpu-next'};
  static final _cudaRuntimeFailure = RegExp(
    '^(?:cudaError 700|CUDA error 700|$_cudaMarker)'
    r': an illegal memory access was encountered\.?$',
    caseSensitive: false,
  );
  // Anchor the entire native call. A title, URL or file name can itself
  // contain "failed -> CUDA_ERROR_ILLEGAL_ADDRESS".
  static final _cudaDriverFailure = RegExp(
    r'^(?:(?:CUDA: )?cu->cu|[a-z0-9_]+: decoder->cvdl->cuvid)'
    r'[A-Z][A-Za-z0-9_]*\([a-zA-Z0-9._&|>()*, -]{0,384}\)'
    ' failed -> $_cudaMarker'
    r'(?:: [^\r\n]*)?$',
  );

  static bool isCudaContextLoss(String prefix, String message) {
    final driver = _driverSources.contains(prefix);
    if (!driver && !_runtimeSources.contains(prefix)) return false;
    var text = message.trim();
    if ((prefix == 'animejanai' || prefix == 'aji') && text.startsWith('[aji] ')) {
      text = text.substring(6);
    }
    return text == _cudaMarker ||
        _cudaRuntimeFailure.hasMatch(text) ||
        (driver && _cudaDriverFailure.hasMatch(text));
  }

  /// mpv debug messages include property values. Queued messages can outlive
  /// the open, so never re-enable arbitrary text after a protected request.
  ({String prefix, String message})? log(String prefix, String message) {
    if (isCudaContextLoss(prefix, message)) {
      return (prefix: prefix, message: _cudaMarker);
    }
    if (!_protectedLogs) {
      if (_sensitiveLog.hasMatch(prefix) || _sensitiveLog.hasMatch(message)) return null;
      return (prefix: prefix, message: message);
    }
    const failure = 'Disabling filter aji because it has failed';
    if (prefix == 'vf' && message.startsWith(failure)) {
      return (prefix: 'vf', message: failure);
    }
    if (message.toLowerCase().contains('no chains activated')) {
      return (prefix: 'vf', message: 'No chains activated');
    }
    if (prefix.startsWith('vo/gpu') &&
        RegExp('shader|glsl|hook', caseSensitive: false).hasMatch(message) &&
        RegExp('fail|error|invalid|disabling', caseSensitive: false).hasMatch(message)) {
      return (prefix: 'vo/gpu', message: 'Shader error');
    }
    if (prefix == 'ao' || prefix == 'ao/wasapi') {
      if (RegExp('invalidated|unplugged|disconnected|removed|lost|unavailable',
          caseSensitive: false).hasMatch(message)) {
        return (prefix: prefix, message: 'Audio device lost');
      }
      if (AudioPipelinePolicy.isExclusiveOrAudioInitError(prefix: prefix,
          message: message, levelIndex: BackendLogLevel.warn.index)) {
        return (prefix: prefix, message: 'Failed to initialize audio');
      }
    }
    return null;
  }

  static final _sensitiveLog = RegExp(
    r'http-header-fields|authorization|cookie|token|password|api[-_]?key|'
    r'\b(?:basic|bearer)\s+|https?://[^/\s]*@',
    caseSensitive: false,
  );
}
