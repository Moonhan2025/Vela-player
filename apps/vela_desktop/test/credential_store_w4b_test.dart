import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/config/vela_profile_backup_service.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';
import 'package:vela_desktop/src/storage/credentials/credential_store.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/credentials/win32_dpapi_credential_store.dart';

const credentialSentinel = 'VELA_CRED_SENTINEL_9f3a7c2e_1c6478b3d358e54b';
const _key = 'endpoint-a';

/// W6 can pass raw vela.db and WAL bytes without decoding arbitrary binary.
bool containsCredentialSentinel(List<int> bytes) {
  final marker = credentialSentinel.codeUnits;
  for (var i = 0; i <= bytes.length - marker.length; i++) {
    if (bytes[i] != marker.first) continue;
    var j = 1;
    while (j < marker.length && bytes[i + j] == marker[j]) {
      j++;
    }
    if (j == marker.length) return true;
  }
  return false;
}

void expectNoCredentialLeak(List<int> bytes) {
  expect(containsCredentialSentinel(bytes), isFalse);
}

Future<void> _reject(Future<Object?> operation, CredentialFailure reason) async {
  try {
    await operation;
    fail('Unexpected success');
  } on CredentialStoreException catch (error) {
    expect(error.reason, reason);
    expectNoCredentialLeak(utf8.encode(error.toString()));
    expect(error.toString(), isNot(matches(RegExp(r'[a-zA-Z]:[\\/]'))));
    if (reason == CredentialFailure.unavailable) {
      expect(error, isA<CredentialStoreUnavailableException>());
    }
  }
}

void main() {
  late VelaDataDir data;
  late Win32DpapiCredentialStore vault;
  Directory folder() => Directory(data.child('credentials'));
  File onlyRecord() => folder().listSync().whereType<File>().single;

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('vela-w4b-');
    addTearDown(() => root.delete(recursive: true));
    data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    vault = Win32DpapiCredentialStore(dataDir: data);
  });

  test('scanner detects a marker at the last possible binary offset', () {
    expect(containsCredentialSentinel([255, 0, ...credentialSentinel.codeUnits]), isTrue);
  });

  test('disabled platform rejects every operation before disk access', () async {
    final store = Win32DpapiCredentialStore(dataDir: data, isWindows: false);
    const reason = CredentialFailure.unavailable;
    await _reject(store.write(_key, utf8.encode(credentialSentinel)), reason);
    await _reject(store.withSecret(_key, (_) => true), reason);
    await _reject(store.contains(_key), reason);
    await _reject(store.delete(_key), reason);
    expect(Directory(data.rootPath).existsSync(), isFalse);
  });

  for (final native in [false, if (Platform.isWindows) true]) {
    final name = native ? 'DPAPI' : 'memory';
    CredentialStore make() => native ? vault : MemoryCredentialStore();

    test('$name wipes after asynchronous failure', () async {
      final store = make();
      await store.write('vault:1', Uint8List.fromList([7, 11]));
      late Uint8List captured;
      await _reject(store.withSecret<int>('vault:1', (bytes) async {
        captured = bytes;
        await Future<void>.delayed(Duration.zero);
        throw StateError('callback');
      }), CredentialFailure.actionFailed);
      expect(captured, everyElement(0));
    });

    test('$name round trips, overwrites and wipes borrowed bytes', () async {
      final store = make();
      expect(await store.contains(_key), isFalse);
      for (final input in [
        utf8.encode('regular'),
        Uint8List(0),
        utf8.encode('密钥🔐\x00ß'),
        Uint8List(131072)..fillRange(0, 131072, 201),
      ]) {
        final expected = Uint8List.fromList(input);
        await store.write(_key, input);
        expect(input, orderedEquals(expected));
        input.fillRange(0, input.length, 0);
        expect(await store.contains(_key), isTrue);
        late Uint8List captured;
        final result = await store.withSecret(_key, (bytes) async {
          captured = bytes;
          await Future<void>.delayed(Duration.zero);
          expect(bytes, orderedEquals(expected));
          return bytes.length;
        });
        expect(result, expected.length);
        expect(captured, everyElement(0));
      }
      await store.delete(_key);
      await store.delete(_key);
      expect(await store.contains(_key), isFalse);
      await _reject(store.withSecret(_key, (_) => 1), CredentialFailure.missing);
    });

    test('$name rejects traversal and control characters', () async {
      final store = make();
      for (final ref in ['', ' ', '..', '../a', r'a\b', 'a\n', 'a\x00b',
          'a..b', '../$credentialSentinel']) {
        const reason = CredentialFailure.invalidReference;
        await _reject(store.write(ref, Uint8List(1)), reason);
        await _reject(store.withSecret(ref, (_) => true), reason);
        await _reject(store.delete(ref), reason);
        await _reject(store.contains(ref), reason);
      }
      expect(folder().existsSync(), isFalse);
    });
  }

  if (!Platform.isWindows) return;

  test('DPAPI rejects replay, bit flips, truncation and unknown versions', () async {
    await vault.write(_key, utf8.encode(credentialSentinel));
    final a = onlyRecord();
    const other = 'endpoint-b';
    await vault.write(other, Uint8List(1));
    final b = folder().listSync().whereType<File>().singleWhere((f) => f.path != a.path);
    await a.copy(b.path);
    var called = false;
    Future<void> reject(String ref, [CredentialFailure reason = CredentialFailure.invalidCiphertext]) =>
        _reject(vault.withSecret(ref, (_) => called = true), reason);
    await reject(other);
    final raw = await a.readAsBytes();
    raw[raw.length - 1] ^= 1;
    await a.writeAsBytes(raw);
    await reject(_key);
    // Repair the public checksum to exercise DPAPI's own integrity check.
    raw.setAll(1, sha256.convert(raw.sublist(33)).bytes);
    await a.writeAsBytes(raw);
    await reject(_key);
    await a.writeAsBytes(raw..[0] = 2);
    await reject(_key, CredentialFailure.unsupportedVersion);
    await a.writeAsBytes([1]);
    await reject(_key);
    expect(called, isFalse);
  });

  test('DPAPI serializes across instances and permits callback reentry', () async {
    final second = Win32DpapiCredentialStore(dataDir: data);
    await Future.wait([
      vault.write(_key, Uint8List(1)),
      second.delete(_key),
      vault.write(_key, Uint8List(3)),
      second.write(_key, Uint8List(4)),
    ]);
    expect(onlyRecord().path, endsWith('.dpapi'));
    expect(await vault.withSecret(_key, (bytes) async {
      await second.delete(_key);
      return bytes.length;
    }), 4);
    expect(folder().listSync(), isEmpty);
  });

  test('DPAPI sanitizes filesystem errors and recovers the queue', () async {
    final obstruction = File(folder().path);
    await obstruction.create(recursive: true);
    await _reject(vault.write(_key, utf8.encode(credentialSentinel)), CredentialFailure.storage);
    await obstruction.delete();
    await vault.write(_key, Uint8List(1));
    expect(await vault.contains(_key), isTrue);
  });

  test('sentinel stays out of disk, errors, history, profile and diagnostics', () async {
    await vault.write(_key, utf8.encode(credentialSentinel));
    expectNoCredentialLeak(await onlyRecord().readAsBytes());
    late Uint8List captured;
    await _reject(vault.withSecret<int>(_key, (bytes) {
      captured = bytes;
      throw StateError('${data.rootPath} ${utf8.decode(bytes)}');
    }), CredentialFailure.actionFailed);
    expect(captured, everyElement(0));

    final state = File(data.child('vela_state.json'));
    final history = LocalWatchHistoryStore(stateFilePath: state.path);
    await history.upsert(RecentWatchEntry(
      locator: data.child('episode.mkv'),
      displayTitle: 'Episode 1',
      episodeKey: _key,
      lastPosition: const Duration(seconds: 12),
      duration: const Duration(minutes: 24),
      lastOpenedAt: DateTime.utc(2026),
      partialHash16Mb: '0123456789abcdef0123456789abcdef',
    ));
    expectNoCredentialLeak(await state.readAsBytes());
    final service = VelaProfileBackupService(directory: Directory(data.rootPath));
    final profile = File(data.child('export.vela-profile'));
    expect((await service.exportToFile(profile)).success, isTrue);
    final raw = await profile.readAsString();
    expectNoCredentialLeak(utf8.encode(raw));
    expect(VelaProfileBackup.scanForbiddenSecretsOrPaths(raw), isEmpty);
    expect(VelaProfileBackup.decodeAndValidate(raw).profile!.recentWatch, hasLength(1));

    const snapshot = StartupEnvironmentSnapshot(status: StartupStatus.probeFailed);
    expectNoCredentialLeak(utf8.encode(await StartupDiagnosticsSummary.buildFor(snapshot)));
    final log = await vault.withSecret(_key, (bytes) => 'Bearer ${utf8.decode(bytes)}');
    final redacted = StartupDiagnosticsSummary.redact(log);
    expect(redacted, 'Bearer <redacted>');
    expectNoCredentialLeak(utf8.encode(redacted));
    final report = StartupDiagnosticsSummary.redact(StartupDiagnosticsSummary.compose(
      snapshot: snapshot,
      planBLogTail: log,
      danmuApiLogTail: 'token=$credentialSentinel',
    ));
    expect(report, contains('token=<redacted>'));
    expectNoCredentialLeak(utf8.encode(report));
  });
}
