import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/remote/common/remote_credentials.dart';
import 'package:vela_desktop/src/media/remote/emby/emby_media_source_adapter.dart';
import 'package:vela_desktop/src/media/remote/jellyfin/jellyfin_media_source_adapter.dart';
import 'package:vela_desktop/src/media/remote/sessions/playback_report_flush_service.dart';
import 'package:vela_desktop/src/media/remote/sessions/sessions_playback_reporter.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

String _resolveNodeExecutable() {
  final envExe = Platform.environment['NODE_EXE'];
  if (envExe != null && envExe.isNotEmpty && File(envExe).existsSync()) {
    return envExe;
  }
  final rawPath = Platform.environment['PATH'] ?? Platform.environment['Path'] ?? '';
  final sep = Platform.isWindows ? ';' : ':';
  final binName = Platform.isWindows ? 'node.exe' : 'node';
  for (final rawDir in rawPath.split(sep)) {
    final cleaned = rawDir.trim().replaceAll('"', '');
    if (cleaned.isEmpty) continue;
    final candidate = File(p.join(cleaned, binName));
    if (candidate.existsSync()) return candidate.path;
  }
  return 'node';
}

String _resolveMockNasScript() {
  var dir = Directory.current.absolute;
  for (var i = 0; i < 6; i++) {
    final candidate = File(p.join(dir.path, 'tool', 'vela_qa_mcp', 'mock_nas.mjs'));
    if (candidate.existsSync()) return candidate.path;
    dir = dir.parent;
  }
  throw StateError('Cannot locate tool/vela_qa_mcp/mock_nas.mjs');
}

final class _MockNasHarness {
  _MockNasHarness._(this._process, this._lines);

  final Process _process;
  final StreamIterator<String> _lines;

  static Future<_MockNasHarness> spawn() async {
    final nodeExe = _resolveNodeExecutable();
    final scriptPath = _resolveMockNasScript();
    const driver = '''
import { pathToFileURL } from 'node:url';
import { createInterface } from 'node:readline';
const { mockNas } = await import(pathToFileURL(process.argv[2]).href);
const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on('line', async (line) => {
  if (!line.trim()) return;
  try {
    const res = await mockNas(JSON.parse(line));
    process.stdout.write(JSON.stringify({ ok: true, result: res }) + '\\n');
  } catch (e) {
    process.stdout.write(JSON.stringify({ ok: false, error: String(e) }) + '\\n');
  }
});
const shutdown = async () => { await mockNas({ action: 'stop' }); process.exit(0); };
rl.on('close', () => { void shutdown(); });
process.once('SIGTERM', () => { void shutdown(); });
''';
    final proc = await Process.start(
      nodeExe,
      ['--input-type=module', '-e', driver, 'vela-driver', scriptPath],
    );
    final lines = StreamIterator(
      proc.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );
    return _MockNasHarness._(proc, lines);
  }

  Future<Map<String, Object?>> call(Map<String, Object?> payload) async {
    _process.stdin.writeln(jsonEncode(payload));
    await _process.stdin.flush();
    if (!await _lines.moveNext()) {
      throw StateError('mock_nas harness exited unexpectedly');
    }
    final decoded = jsonDecode(_lines.current) as Map<String, Object?>;
    if (decoded['ok'] != true) {
      throw StateError('mock_nas error: ${decoded['error']}');
    }
    return decoded['result'] as Map<String, Object?>;
  }

  Future<void> dispose() async {
    try {
      await call({'action': 'stop'}).timeout(const Duration(seconds: 2));
    } catch (_) {}
    try {
      await _process.stdin.close();
    } catch (_) {}
    _process.kill(ProcessSignal.sigterm);
    await _process.exitCode.timeout(
      const Duration(seconds: 2),
      onTimeout: () {
        _process.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
    await _lines.cancel();
  }
}

final class _RacingPlaybackReporter implements PlaybackReporter {
  _RacingPlaybackReporter({
    required this.inner,
    required this.onBeforeSuccess,
  });

  final PlaybackReporter inner;
  final Future<void> Function(PlaybackReportPayload payload) onBeforeSuccess;

  @override
  Future<ConnectionReport> testConnectionReport() => inner.testConnectionReport();

  @override
  Future<ConnectionReport> reportPlayback(PlaybackReportPayload payload) async {
    final res = await inner.reportPlayback(payload);
    if (res.ok) {
      await onBeforeSuccess(payload);
    }
    return res;
  }
}

void main() {
  group('Emby & Jellyfin Sessions reporting + outbox flush against mock_nas.mjs (G5)', () {
    late _MockNasHarness nas;
    late String embyUrl;
    late String jellyfinUrl;
    late String username;
    late String password;

    setUpAll(() async {
      nas = await _MockNasHarness.spawn();
      final info = await nas.call({'action': 'start'});
      embyUrl = info['embyUrl'] as String;
      jellyfinUrl = info['jellyfinUrl'] as String;
      final creds = info['credentials'] as Map<String, Object?>;
      username = creds['username'] as String;
      password = creds['password'] as String;
    });

    tearDownAll(() async {
      await nas.dispose();
    });

    setUp(() async {
      await nas.call({'action': 'set_fault', 'fault': 'none', 'scope': 'all', 'delayMs': 0});
      await nas.call({'action': 'reset_state'});
    });

    test('Playing / Progress / Stopped payloads and ticks conversion on Emby & Jellyfin', () async {
      final credStore = MemoryCredentialStore();
      final embyEp = MediaSourceEndpoint(
        endpointId: 'emby-rep',
        kind: MediaSourceKind.privateCloud,
        displayName: 'Emby Rep',
        baseUri: Uri.parse(embyUrl),
        credentialRef: 'vault:emby-rep',
        protocol: MediaSourceProtocol.emby,
      );
      final jfEp = MediaSourceEndpoint(
        endpointId: 'jf-rep',
        kind: MediaSourceKind.privateCloud,
        displayName: 'JF Rep',
        baseUri: Uri.parse(jellyfinUrl),
        credentialRef: 'vault:jf-rep',
        protocol: MediaSourceProtocol.jellyfin,
      );
      await writeEndpointCredential(
        credStore,
        'vault:emby-rep',
        RemoteCredentialPayload(username: username, password: password),
        endpoint: embyEp,
      );
      await writeEndpointCredential(
        credStore,
        'vault:jf-rep',
        RemoteCredentialPayload(username: username, password: password),
        endpoint: jfEp,
      );

      final embyAdapter = EmbyMediaSourceAdapter(endpoint: embyEp, credentialStore: credStore);
      final jfAdapter = JellyfinMediaSourceAdapter(endpoint: jfEp, credentialStore: credStore);
      expect((await embyAdapter.authenticate()).ok, isTrue);
      expect((await jfAdapter.authenticate()).ok, isTrue);

      final now = DateTime.utc(2026, 12, 14);
      final embyPlaying = PendingPlaybackReport(
        reportKey: 'rk-emby-1',
        endpointId: embyEp.endpointId,
        providerItemId: 'emby-ep-ice-1',
        seriesCanonicalId: 'emby:emby-rep:emby-series-ice',
        episodeKey: 's01e01',
        event: PlaybackReportEvent.playing,
        positionMs: 31000,
        durationMs: 1440000,
        played: false,
        revision: 1,
        updatedAt: now,
      );
      final embyProgress = PendingPlaybackReport(
        reportKey: 'rk-emby-1',
        endpointId: embyEp.endpointId,
        providerItemId: 'emby-ep-ice-1',
        seriesCanonicalId: 'emby:emby-rep:emby-series-ice',
        episodeKey: 's01e01',
        event: PlaybackReportEvent.progress,
        positionMs: 45000,
        durationMs: 1440000,
        played: false,
        paused: true,
        revision: 2,
        updatedAt: now,
      );
      final jfStopped = PendingPlaybackReport(
        reportKey: 'rk-jf-1',
        endpointId: jfEp.endpointId,
        providerItemId: 'jellyfin-ep-ice-1',
        seriesCanonicalId: 'jellyfin:jf-rep:jellyfin-series-ice',
        episodeKey: 's01e01',
        event: PlaybackReportEvent.stopped,
        positionMs: 1320000,
        durationMs: 1440000,
        played: true,
        revision: 1,
        updatedAt: now,
      );

      expect((await embyAdapter.reportPlayback(embyPlaying)).ok, isTrue);
      expect((await embyAdapter.reportPlayback(embyProgress)).ok, isTrue);
      expect((await jfAdapter.reportPlayback(jfStopped)).ok, isTrue);

      final status = await nas.call({'action': 'status'});
      expect(status['scrobbleCount'], 3);
      final scrobbles = (status['recentScrobbles'] as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(scrobbles[0]['brand'], 'emby');
      expect(scrobbles[0]['event'], 'start');
      expect(scrobbles[0]['positionTicks'], 31000 * 10000);
      expect(scrobbles[1]['event'], 'progress');
      expect(scrobbles[1]['isPaused'], isTrue);
      expect(scrobbles[1]['positionTicks'], 45000 * 10000);
      expect(scrobbles[2]['brand'], 'jellyfin');
      expect(scrobbles[2]['event'], 'stopped');
      expect(scrobbles[2]['positionTicks'], 1320000 * 10000);
    });

    test('offline queue durability, flush recovery, and stale ACK never deletes newer revision', () async {
      final tmpDir = await Directory.systemTemp.createTemp('vela-w3b-sess-');
      addTearDown(() => tmpDir.delete(recursive: true));
      final repo = await SqliteLibraryRepository.open(
        VelaDataDir.resolve({'LOCALAPPDATA': tmpDir.path}),
      );
      addTearDown(repo.close);

      final credStore = MemoryCredentialStore();
      final embyEp = MediaSourceEndpoint(
        endpointId: 'emby-outbox',
        kind: MediaSourceKind.privateCloud,
        displayName: 'Emby Outbox',
        baseUri: Uri.parse(embyUrl),
        credentialRef: 'vault:emby-outbox',
        protocol: MediaSourceProtocol.emby,
      );
      await writeEndpointCredential(
        credStore,
        'vault:emby-outbox',
        RemoteCredentialPayload(username: username, password: password),
        endpoint: embyEp,
      );
      final reporter = SessionsPlaybackReporter(
        endpoint: embyEp,
        credentialStore: credStore,
        timeout: const Duration(milliseconds: 200),
      );

      final now = DateTime.utc(2026, 12, 14);
      final report1 = PendingPlaybackReport(
        reportKey: 'rk-outbox-1',
        endpointId: embyEp.endpointId,
        providerItemId: 'emby-ep-ice-1',
        seriesCanonicalId: 'emby:emby-outbox:emby-series-ice',
        episodeKey: 's01e01',
        event: PlaybackReportEvent.playing,
        positionMs: 32000,
        durationMs: 1440000,
        played: false,
        revision: 1,
        updatedAt: now,
      );

      await repo.catalogTransaction((tx) async {
        await tx.putPendingPlaybackReport(report1);
      });

      // Inject http_500 -> flush must NOT throw and MUST retain outbox item.
      await nas.call({'action': 'set_fault', 'fault': 'http_500', 'scope': 'emby'});
      final flusher = PlaybackReportFlushService(
        repository: repo,
        reporterForEndpoint: (id) => id == embyEp.endpointId ? reporter : null,
      );
      final failedSummary = await flusher.flushPending();
      expect(failedSummary.attempted, 1);
      expect(failedSummary.acknowledged, 0);
      expect(failedSummary.failed, 1);
      expect(failedSummary.failures['rk-outbox-1']?.status, ConnectionStatus.protocolError);
      expect(await repo.readCatalogSnapshot((v) => v.pendingPlaybackReports()), hasLength(1));

      // Clear fault and simulate concurrent revision=2 arriving while revision=1 ACK is in-flight!
      await nas.call({'action': 'set_fault', 'fault': 'none', 'scope': 'all'});
      var injectedNewerRev = false;
      final racingReporter = _RacingPlaybackReporter(
        inner: reporter,
        onBeforeSuccess: (payload) async {
          if (payload.revision == 1 && !injectedNewerRev) {
            injectedNewerRev = true;
            await repo.catalogTransaction((tx) => tx.putPendingPlaybackReport(
              PendingPlaybackReport(
                reportKey: 'rk-outbox-1',
                endpointId: embyEp.endpointId,
                providerItemId: 'emby-ep-ice-1',
                seriesCanonicalId: 'emby:emby-outbox:emby-series-ice',
                episodeKey: 's01e01',
                event: PlaybackReportEvent.stopped,
                positionMs: 1400000,
                durationMs: 1440000,
                played: true,
                revision: 2,
                updatedAt: now.add(const Duration(seconds: 5)),
              ),
            ));
          }
        },
      );

      final racingFlusher = PlaybackReportFlushService(
        repository: repo,
        reporterForEndpoint: (id) => id == embyEp.endpointId ? racingReporter : null,
      );

      // Flush 1 delivers rev=1 and calls ackPendingPlaybackReport('rk-outbox-1', 1).
      // Because rev=2 is already persisted, rev=2 MUST NOT be deleted!
      final firstFlush = await racingFlusher.flushPending();
      expect(firstFlush.acknowledged, 1);
      final remaining = await repo.readCatalogSnapshot((v) => v.pendingPlaybackReports());
      expect(remaining, hasLength(1));
      expect(remaining.single.revision, 2);
      expect(remaining.single.event, PlaybackReportEvent.stopped);

      // Flush 2 delivers rev=2 and clears the outbox.
      final secondFlush = await racingFlusher.flushPending();
      expect(secondFlush.acknowledged, 1);
      expect(await repo.readCatalogSnapshot((v) => v.pendingPlaybackReports()), isEmpty);

      final status = await nas.call({'action': 'status'});
      expect(status['scrobbleCount'], 2);
      final scrobbles = (status['recentScrobbles'] as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(scrobbles.last['event'], 'stopped');
      expect(scrobbles.last['positionTicks'], 1400000 * 10000);
    });

    test('credential sentinel zero-hit in Sessions reports & failures', () async {
      final secretToken = 'tok:/?&=${base64Url.encode(List.generate(24, (_) => Random.secure().nextInt(256)))}';
      final credStore = MemoryCredentialStore();
      final ep = MediaSourceEndpoint(
        endpointId: 'emby-sentinel',
        kind: MediaSourceKind.privateCloud,
        displayName: 'Sentinel Emby',
        baseUri: Uri.parse(embyUrl),
        credentialRef: 'vault:emby-sentinel',
        protocol: MediaSourceProtocol.emby,
      );
      await writeEndpointCredential(
        credStore,
        'vault:emby-sentinel',
        RemoteCredentialPayload(accessToken: secretToken, userId: 'user-vela'),
        endpoint: ep,
      );
      final reporter = SessionsPlaybackReporter(endpoint: ep, credentialStore: credStore);
      await nas.call({'action': 'set_fault', 'fault': 'auth_401', 'scope': 'emby'});

      final report = PendingPlaybackReport(
        reportKey: 'rk-sentinel',
        endpointId: ep.endpointId,
        providerItemId: 'emby-ep-ice-1',
        seriesCanonicalId: 'emby:emby-sentinel:emby-series-ice',
        episodeKey: 's01e01',
        event: PlaybackReportEvent.playing,
        positionMs: 30000,
        durationMs: 1440000,
        played: false,
        revision: 1,
        updatedAt: DateTime.utc(2026, 12, 14),
      );
      final res = await reporter.reportPlayback(report);
      expect(res.status, ConnectionStatus.authFailed);

      final dump = [
        jsonEncode(ep.toJson()),
        res.safeMessage,
        res.serverName ?? '',
        report.reportKey,
        report.providerItemId,
      ].join('\n');
      expect(dump.contains(secretToken), isFalse);
      expect(dump.contains(Uri.encodeComponent(secretToken)), isFalse);
    });
  });
}
