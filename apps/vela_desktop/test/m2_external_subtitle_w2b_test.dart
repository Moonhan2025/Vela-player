import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/remote/subtitles/secure_external_subtitle_loader.dart';

const _srt = '1\n00:00:00,000 --> 00:00:01,500\n字幕\n';
const _one = (endpointId: 'nas', providerItemId: 'one');
const _two = (endpointId: 'nas', providerItemId: 'two');
const _initial = (generation: 1, sourceKey: _one, version: 'a');

class _Client extends http.BaseClient {
  _Client(this.stream, this.headers, this.status, this.sent);
  final Stream<List<int>> stream;
  final Map<String, String> headers;
  final int status;
  final Completer<http.BaseRequest> sent;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    sent.complete(request);
    return http.StreamedResponse(stream, status, headers: headers,
        contentLength: int.tryParse(headers['content-length'] ?? ''));
  }
}

void main() {
  final secret = 'a:+/=&${base64Url.encode(List.generate(24, (_) => Random.secure().nextInt(256)))}';
  final basic = base64Encode(utf8.encode('user:$secret'));
  final forms = [secret, basic, Uri.encodeComponent(secret)];
  late Directory temp;
  late Directory root;
  late SecureExternalSubtitleLoader loader;
  late VelaDataDir data;
  late SubtitleIdentity current;
  late StreamController<List<int>> body;
  late Completer<http.BaseRequest> sent;
  late Map<String, String> headers;
  late int status;
  late List<String> mounted;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('vela-w2b-');
    data = VelaDataDir.resolve({'LOCALAPPDATA': temp.path});
    root = Directory(p.join(data.child('temp'), 'subtitles'));
    await root.create(recursive: true);
    current = _initial;
    sent = Completer();
    body = StreamController();
    headers = {'content-type': 'text/plain'};
    status = 200;
    mounted = [];
    loader = SecureExternalSubtitleLoader(dataDir: data,
        createClient: () => _Client(body.stream, headers, status, sent));
  });
  tearDown(() async {
    await loader.dispose();
    await temp.delete(recursive: true);
  });

  Future<bool> load({String format = 'srt', bool failMount = false}) =>
      loader.load(generation: 1, current: () => current,
        descriptor: SubtitleFetchDescriptor(sourceKey: _one,
            track: RemoteSubtitleTrack(trackId: '11', format: format),
            requiresAuthentication: true, version: 'a'),
        uri: Uri.parse('https://nas.invalid/sub'),
        headers: {'Authorization': 'Basic $basic', 'X-Emby-Token': secret},
        mount: (path) async {
          if (failMount) throw StateError(forms.join());
          mounted.add(path);
        },
      );

  void noSecrets() {
    final paths = root.listSync(recursive: true).map((e) => e.path).join();
    expect(forms.where(paths.contains).length, 0);
  }

  test('authenticated stream writes part only, renames, mounts and cancels', () async {
    final result = load();
    final request = await sent.future;
    expect(request.followRedirects, isFalse);
    expect(request.headers['Authorization'] == 'Basic $basic', isTrue);
    expect(forms.where(request.url.toString().contains).length, 0);
    body.add(utf8.encode(_srt));
    for (var i = 0; i < 100 && root.listSync(recursive: true).whereType<File>().isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(root.listSync(recursive: true).whereType<File>().single.path, endsWith('.part'));
    noSecrets();
    expect(mounted, isEmpty);
    await body.close();
    expect(await result, isTrue);
    expect(mounted.single, endsWith('.srt'));
    expect(File(mounted.single).readAsStringSync(), _srt);
    expect(root.listSync(recursive: true).whereType<File>(), hasLength(1));
    noSecrets();
    await loader.cancel();
    expect(root.listSync(), isEmpty);
  });

  for (final next in [
    (generation: 2, sourceKey: _one, version: 'a'),
    (generation: 1, sourceKey: _two, version: 'a'),
    (generation: 1, sourceKey: _one, version: 'b'),
  ]) {
    test('late external subtitle cannot mount after $next', () async {
      final loading = load();
      await sent.future;
      current = next;
      body.add(utf8.encode(_srt));
      await body.close();
      expect(await loading, isFalse);
      expect(mounted, isEmpty);
      expect(root.listSync(), isEmpty);
    });
  }

  for (final mode in ['html', 'mime', 'format', 'oversize', 'declared', 'drop',
      'redirect', 'mount', 'cancel', 'dispose']) {
    test('$mode is fail-open and removes the entire session', () async {
      if (mode == 'mime') headers['content-type'] = 'text/html';
      if (mode == 'declared') headers['content-length'] = '16777217';
      if (mode == 'redirect') {
        status = 302;
        headers['location'] = 'https://other.invalid/sub';
      }
      final result = load(failMount: mode == 'mount');
      await sent.future;
      final closing = switch (mode) {
        'dispose' => loader.dispose(),
        'cancel' => loader.cancel(),
        _ => null,
      };
      if (mode == 'drop') {
        body.addError(SocketException(secret));
      } else if (mode == 'oversize') {
        final chunk = List.filled(65536, 32);
        body.add(utf8.encode(_srt));
        for (var i = 0; i < 256; i++) {
          body.add(chunk);
        }
      } else {
        body.add(utf8.encode(switch (mode) {
          'html' => '<html>$_srt</html>',
          'format' => 'error page',
          _ => _srt,
        }));
      }
      unawaited(body.close());
      await closing;
      expect(await result, isFalse);
      expect(mounted, isEmpty);
      expect(root.listSync(), isEmpty);
    });
  }

  test('cold cleanup removes owned orphans only and protects another live session', () async {
    final result = load();
    await sent.future;
    body.add(utf8.encode(_srt));
    await body.close();
    expect(await result, isTrue);
    final abandoned = Directory(p.join(root.path, 'vela-${'f' * 32}'));
    await abandoned.create();
    await File(p.join(abandoned.path, 'track.srt.part')).create();
    final unrelated = await Directory(p.join(root.path, 'unrelated')).create();
    await SecureExternalSubtitleLoader(dataDir: data).dispose();
    expect(abandoned.existsSync(), isFalse);
    expect(unrelated.existsSync(), isTrue);
    expect(File(mounted.single).existsSync(), isTrue);
    await loader.dispose();
    expect(File(mounted.single).existsSync(), isFalse);
  });

  test('cancel closes a real stalled HTTP body and deletes the partial file', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response
        ..bufferOutput = false
        ..write(_srt);
      await request.response.flush();
    });
    final real = SecureExternalSubtitleLoader(dataDir: data);
    addTearDown(real.dispose);
    final loading = real.load(generation: 1, current: () => current,
        descriptor: SubtitleFetchDescriptor(sourceKey: _one,
            track: RemoteSubtitleTrack(trackId: '11', format: 'srt'),
            requiresAuthentication: true, version: 'a'),
        uri: Uri.parse('http://127.0.0.1:${server.port}/sub'),
        headers: {'Authorization': 'Basic $basic'},
        mount: (path) async => mounted.add(path));
    for (var i = 0; i < 200 && root.listSync(recursive: true).whereType<File>().isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(root.listSync(recursive: true).whereType<File>().single.path, endsWith('.part'));
    await real.cancel().timeout(const Duration(seconds: 2));
    expect(await loading, isFalse);
    expect(mounted, isEmpty);
    expect(root.listSync(), isEmpty);
  });
}
