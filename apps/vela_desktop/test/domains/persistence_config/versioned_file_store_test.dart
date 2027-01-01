import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/config/versioned_file_store.dart';
import 'package:vela_desktop/src/storage/credentials/credential_store.dart';
import 'package:vela_desktop/src/storage/credentials/win32_dpapi_credential_store.dart';

// Real temp bytes and atomic replacement. Only the nominated rename fails.
class _BusyTemp implements File {
  _BusyTemp(this.file, this.failures);

  final File file;
  final int failures;
  int calls = 0;

  @override
  Future<File> writeAsString(String contents, {
    FileMode mode = FileMode.write, Encoding encoding = utf8, bool flush = false,
  }) async {
    await file.writeAsString(contents, mode: mode, encoding: encoding, flush: flush);
    return this;
  }

  @override
  Future<File> create({bool recursive = false, bool exclusive = false}) =>
      file.create(recursive: recursive, exclusive: exclusive);

  @override
  Future<File> writeAsBytes(List<int> bytes, {FileMode mode = FileMode.write, bool flush = false}) =>
      file.writeAsBytes(bytes, mode: mode, flush: flush);

  @override
  Future<File> rename(String newPath) async {
    if (++calls <= failures) {
      throw FileSystemException('in use', newPath, const OSError('sharing violation', 32));
    }
    return file.rename(newPath);
  }

  @override
  Future<bool> exists() => file.exists();

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) => file.delete(recursive: recursive);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  for (final failures in [1, 2]) {
    if (Platform.isWindows) {
      test('isolated vault atomic overwrite with $failures sharing violations', () async {
        final dir = await Directory.systemTemp.createTemp('vela-vault-busy-');
        addTearDown(() => dir.delete(recursive: true));
        final data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
        Win32DpapiCredentialStore open() => Win32DpapiCredentialStore(dataDir: data);
        const key = 'fixture-one';
        Future<void> write(int n) async {
          final data = Uint8List.fromList([n]);
          try {
            await open().write(key, data);
          } finally {
            data.fillRange(0, data.length, 0);
          }
        }
        await write(1);
        late _BusyTemp busy;
        await IOOverrides.runZoned(() async {
          final save = write(2);
          if (failures == 1) {
            await save;
          } else {
            await expectLater(save, throwsA(isA<CredentialStoreException>().having(
              (e) => e.reason, 'failure', CredentialFailure.storage,
            )));
          }
        }, createFile: (path) {
          final local = Zone.root.run(() => File(path));
          if (!path.endsWith('.tmp')) return local;
          return busy = _BusyTemp(local, failures);
        });
        expect(busy.calls, 2);
        expect(await busy.file.exists(), isFalse);
        expect(await open().withSecret(key, (bytes) => bytes.single == (failures == 1 ? 2 : 1)), isTrue);
        await write(3);
        expect(await open().withSecret(key, (bytes) => bytes.single == 3), isTrue);
      });
    }

    test('atomic replacement preserves queue order with $failures sharing violations', () async {
      final dir = await Directory.systemTemp.createTemp('vela-atomic-busy-');
      addTearDown(() => dir.delete(recursive: true));
      final file = File.fromUri(dir.uri.resolve('settings.json'));
      final tmp = File('${file.path}.tmp');
      final busy = _BusyTemp(tmp, failures);
      VersionedFileStore open() => VersionedFileStore(fileName: 'settings.json', file: file, schemaVersion: 1);
      await open().write({'v': 1});
      final recover = Platform.isWindows && failures == 1;
      await IOOverrides.runZoned(() async {
        final second = open().write({'v': 2});
        final during = open().read();
        if (recover) {
          await second;
        } else {
          await expectLater(second, throwsA(isA<FileSystemException>()));
        }
        expect(await during, {'v': recover ? 2 : 1});
        expect(busy.calls, Platform.isWindows ? 2 : 1);
      }, createFile: (path) => path == tmp.path ? busy : Zone.root.run(() => File(path)));
      expect(await tmp.exists(), isFalse);
      expect(await open().read(), {'v': recover ? 2 : 1});
      await open().write({'v': 3});
      expect(await open().read(), {'v': 3});
    });
  }
}
