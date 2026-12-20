import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;
import '../../../quality/vela_http_client_factory.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../../../config/vela_data_dir.dart';
import '../auth/safe_redirect_guard.dart';

typedef SubtitleIdentity = ({int generation, SourceItemKey sourceKey, String? version});

/// One instance per backend. Only the mount callback ever sees a local path.
/// Each track owns one directory so a failed sibling cannot remove a live file.
final class SecureExternalSubtitleLoader {
  SecureExternalSubtitleLoader({
    VelaDataDir? dataDir,
    http.Client Function()? createClient,
  }) : _root = Directory(p.join((dataDir ?? VelaDataDir.current()).child('temp'), 'subtitles')),
       _createClient = createClient ?? VelaHttpClientFactory.privateMedia {
    _startup = _sweep();
  }

  static const maxBytes = 16 * 1024 * 1024;
  static final _owned = RegExp(r'^vela-[a-f0-9]{32}$');
  static final _active = <String>{};
  final Directory _root;
  final http.Client Function() _createClient;
  late final Future<void> _startup;
  final _jobs = <http.Client, Future<bool>>{};
  final _mounted = <Directory>{};
  int _epoch = 0;
  bool _disposed = false;

  Future<bool> _safeRoot() async {
    if (!p.isAbsolute(_root.path)) return false;
    for (final dir in [_root.parent, _root]) {
      if (await FileSystemEntity.isLink(dir.path)) return false;
    }
    return true;
  }

  Future<void> _sweep() async {
    try {
      if (!await _safeRoot() || !await _root.exists()) return;
      await for (final entity in _root.list(followLinks: false)) {
        if (entity is Directory && _owned.hasMatch(p.basename(entity.path)) &&
            !_active.contains(entity.path)) {
          await _remove(entity);
        }
      }
    } catch (_) {
      // Optional subtitles must never prevent backend initialization.
    }
  }

  Future<void> _remove(Directory dir) async {
    try {
      for (var attempt = 0; attempt < 3; attempt++) {
        if (p.dirname(dir.path) != _root.path || !_owned.hasMatch(p.basename(dir.path)) ||
            !await _safeRoot() || await FileSystemEntity.isLink(dir.path)) {
          return;
        }
        try {
          await dir.delete(recursive: true);
          return;
        } on FileSystemException {
          if (!await dir.exists()) return;
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
      }
    } on FileSystemException {
      // A native reader can briefly hold the file. Retry on the next sweep.
    } finally {
      _active.remove(dir.path);
    }
  }

  Future<bool> load({
    required int generation,
    required SubtitleFetchDescriptor descriptor,
    required SubtitleIdentity? Function() current,
    required Uri uri,
    required Map<String, String> headers,
    required Future<void> Function(String path) mount,
  }) async {
    final epoch = _epoch;
    final expected = (generation: generation, sourceKey: descriptor.sourceKey,
        version: descriptor.version);
    bool valid() => !_disposed && epoch == _epoch && current() == expected;
    final format = descriptor.track.format.toLowerCase();
    try {
      if (!valid() || (descriptor.requiresAuthentication && headers.isEmpty) ||
          !{'srt', 'ass', 'ssa', 'vtt'}.contains(format)) {
        return false;
      }
      final client = _createClient();
      try {
        final job = _download(client, uri, headers, format, valid, mount)
            .catchError((Object _) => false);
        _jobs[client] = job;
        return await job;
      } finally {
        _jobs.remove(client);
        client.close();
      }
    } catch (_) {
      return false;
    }
  }

  Future<bool> _download(http.Client client, Uri uri, Map<String, String> headers,
      String format, bool Function() valid, Future<void> Function(String) mount) async {
    await _startup;
    if (!valid() || !await _safeRoot()) return false;
    final random = Random.secure();
    final id = List.generate(16, (_) =>
        random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    final dir = Directory(p.join(_root.path, 'vela-$id'));
    final file = File(p.join(dir.path, 'track.$format'));
    final part = File('${file.path}.part');
    _active.add(dir.path);
    try {
      await dir.create(recursive: true);
      if (!valid()) return false;
      final result = await SafeRedirectGuard(client).download(uri, headers: headers,
          consume: (response) async {
        final type = (response.headers['content-type'] ?? '').split(';').first.trim().toLowerCase();
        if ((response.contentLength ?? 0) > maxBytes ||
            !{'', 'text/plain', 'text/vtt', 'text/srt', 'text/ass', 'text/ssa',
              'application/octet-stream', 'application/x-subrip',
              'application/x-ass', 'application/x-ssa'}.contains(type)) {
          await response.stream.listen(null).cancel();
          throw const FormatException();
        }
        await part.create(exclusive: true);
        final output = await part.open(mode: FileMode.write);
        var count = 0;
        final prefix = <int>[];
        try {
          await for (final chunk in response.stream.timeout(const Duration(seconds: 8))) {
            count += chunk.length;
            if (!valid() || count > maxBytes) throw const FormatException();
            if (prefix.length < 65536) prefix.addAll(chunk.take(65536 - prefix.length));
            await output.writeFrom(chunk);
          }
          if (!_matches(prefix, format) ||
              (response.contentLength != null && response.contentLength != count)) {
            throw const FormatException();
          }
          await output.flush();
        } finally {
          await output.close();
        }
      });
      if (!result.ok || !valid()) return false;
      await part.rename(file.path);
      if (!valid()) return false;
      await mount(file.path);
      if (!valid()) return false;
      _mounted.add(dir);
      return true;
    } catch (_) {
      return false;
    } finally {
      if (!_mounted.contains(dir)) await _remove(dir);
    }
  }

  static bool _matches(List<int> bytes, String format) {
    final text = utf8.decode(bytes, allowMalformed: true).trimLeft();
    if (text.contains('\x00') || RegExp(r'<(?:!doctype|html|body|head|script)\b',
        caseSensitive: false).hasMatch(text)) {
      return false;
    }
    return switch (format) {
      'srt' => RegExp(r'^(?:\d+\s+)?\d{1,3}:\d\d:\d\d[,.]\d{3}\s+-->\s+\d{1,3}:\d\d:\d\d[,.]\d{3}').hasMatch(text),
      'vtt' => text.startsWith('WEBVTT') && text.contains('-->'),
      _ => RegExp(r'^\[Script Info\]', caseSensitive: false).hasMatch(text) &&
          RegExp(r'^\[Events\]', multiLine: true, caseSensitive: false).hasMatch(text),
    };
  }

  Future<void> cancel() async {
    ++_epoch;
    final pending = _jobs.entries.toList();
    final old = _mounted.toList();
    _mounted.clear();
    for (final entry in pending) {
      entry.key.close();
    }
    await _startup;
    await Future.wait(pending.map((entry) => entry.value));
    await Future.wait(old.map(_remove));
  }

  Future<void> dispose() {
    _disposed = true;
    return cancel();
  }
}
