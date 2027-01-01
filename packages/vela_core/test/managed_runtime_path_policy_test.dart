import 'dart:convert';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  group('EnhancementPreferences.managedRuntimeRoot & ManagedRuntimeSnapshot', () {
    test('defaults to empty managedRuntimeRoot and round-trips custom root', () {
      expect(EnhancementPreferences.defaults.managedRuntimeRoot, '');
      expect(
        EnhancementPreferences.defaults.hasCustomManagedRuntimeRoot,
        isFalse,
      );

      final custom = EnhancementPreferences.defaults.copyWith(
        runtimeSource: EnhancementRuntimeSource.managed,
        managedRuntimeRoot: r'D:\VelaTest\vela_enhancement_runtime',
      );
      expect(custom.hasCustomManagedRuntimeRoot, isTrue);
      final encoded = custom.toJson();
      expect(
        encoded['managedRuntimeRoot'],
        r'D:\VelaTest\vela_enhancement_runtime',
      );

      final restored = EnhancementPreferences.fromJson(
        jsonDecode(jsonEncode(encoded)),
      )!;
      expect(restored.managedRuntimeRoot, r'D:\VelaTest\vela_enhancement_runtime');
      expect(restored.hasCustomManagedRuntimeRoot, isTrue);

      final tolerant = EnhancementPreferences.fromJson(<String, Object?>{
        'managedRuntimeRoot': 42,
      })!;
      expect(tolerant.managedRuntimeRoot, '');
      expect(tolerant.hasCustomManagedRuntimeRoot, isFalse);
    });

    test('ManagedRuntimeSnapshot defaults new custom location flags to false', () {
      expect(ManagedRuntimeSnapshot.initial.isCustomLocation, isFalse);
      expect(
        ManagedRuntimeSnapshot.initial.previousLocationHasInstalled,
        isFalse,
      );

      const customSnap = ManagedRuntimeSnapshot(
        isCustomLocation: true,
        previousLocationHasInstalled: true,
      );
      expect(customSnap.isCustomLocation, isTrue);
      expect(customSnap.previousLocationHasInstalled, isTrue);
    });
  });

  group('ManagedRuntimePathPolicy', () {
    test('isSameDirectory normalizes Windows slashes, case, and trailing slashes', () {
      expect(ManagedRuntimePathPolicy.isSameDirectory(r'D:\', 'd:/'), isTrue);
      expect(
        ManagedRuntimePathPolicy.isSameDirectory(
          r'D:\VelaTest\Cache\',
          'd:/velatest/cache',
        ),
        isTrue,
      );
      expect(
        ManagedRuntimePathPolicy.isSameDirectory(
          r'C:\Program Files\Vela2',
          r'C:\Program Files\Vela',
        ),
        isFalse,
      );
      expect(
        ManagedRuntimePathPolicy.isSameDirectory(
          '/var/cache/vela',
          '/var/cache/Vela',
        ),
        isFalse,
      );
      expect(ManagedRuntimePathPolicy.isSameDirectory('', r'D:\'), isFalse);
      expect(
        ManagedRuntimePathPolicy.isSameDirectory('relative/dir', 'relative/dir'),
        isFalse,
      );
    });

    test('isolates custom root cleanly including drive root without double slash', () {
      final driveRoot = ManagedRuntimePathPolicy.resolveCustomRoot(
        rawSelectedDir: r'D:\',
        executableDir: r'C:\Program Files\Vela',
        selectedDirAlreadyHasIndex: false,
      );
      expect(driveRoot.isValid, isTrue);
      expect(driveRoot.rejection, ManagedRuntimePathRejection.none);
      expect(driveRoot.reusedExistingRoot, isFalse);
      expect(driveRoot.resolvedRootPath, r'D:\vela_enhancement_runtime');
      expect(driveRoot.resolvedRootPath, isNot(contains(r'\\')));

      final subDir = ManagedRuntimePathPolicy.resolveCustomRoot(
        rawSelectedDir: 'E:/MediaCache/Vela/',
        executableDir: r'C:\Program Files\Vela',
        selectedDirAlreadyHasIndex: false,
      );
      expect(subDir.isValid, isTrue);
      expect(
        subDir.resolvedRootPath,
        r'E:\MediaCache\Vela\vela_enhancement_runtime',
      );
    });

    test('prevents double-nesting when folder already has index or isolated name', () {
      final sameName = ManagedRuntimePathPolicy.resolveCustomRoot(
        rawSelectedDir: r'D:\VelaTest\VELA_ENHANCEMENT_RUNTIME\',
        executableDir: r'C:\Program Files\Vela',
        selectedDirAlreadyHasIndex: false,
      );
      expect(sameName.isValid, isTrue);
      expect(sameName.reusedExistingRoot, isTrue);
      expect(sameName.resolvedRootPath, r'D:\VelaTest\VELA_ENHANCEMENT_RUNTIME');

      final hasIndex = ManagedRuntimePathPolicy.resolveCustomRoot(
        rawSelectedDir: r'D:\VelaTest\ExistingCustom',
        executableDir: r'C:\Program Files\Vela',
        selectedDirAlreadyHasIndex: true,
      );
      expect(hasIndex.isValid, isTrue);
      expect(hasIndex.reusedExistingRoot, isTrue);
      expect(hasIndex.resolvedRootPath, r'D:\VelaTest\ExistingCustom');
    });

    test('blocks install dir and traversal without false-blocking sibling prefixes', () {
      for (final inside in <String>[
        r'C:\Program Files\Vela',
        r'c:/program files/vela/',
        r'C:\Program Files\Vela\data',
        r'C:\Program Files\Vela\..\Vela\sub',
      ]) {
        final res = ManagedRuntimePathPolicy.resolveCustomRoot(
          rawSelectedDir: inside,
          executableDir: r'C:\Program Files\Vela',
          selectedDirAlreadyHasIndex: false,
        );
        expect(res.isValid, isFalse, reason: inside);
        expect(
          res.rejection,
          ManagedRuntimePathRejection.insideInstallDir,
          reason: inside,
        );
      }

      // Sibling directories sharing prefix must NEVER be false-blocked.
      final sibling1 = ManagedRuntimePathPolicy.resolveCustomRoot(
        rawSelectedDir: r'C:\Program Files\Vela2',
        executableDir: r'C:\Program Files\Vela',
        selectedDirAlreadyHasIndex: false,
      );
      expect(sibling1.isValid, isTrue);
      expect(
        sibling1.resolvedRootPath,
        r'C:\Program Files\Vela2\vela_enhancement_runtime',
      );

      final sibling2 = ManagedRuntimePathPolicy.resolveCustomRoot(
        rawSelectedDir: r'C:\Vela_Runtime',
        executableDir: r'C:\Vela',
        selectedDirAlreadyHasIndex: false,
      );
      expect(sibling2.isValid, isTrue);
      expect(
        sibling2.resolvedRootPath,
        r'C:\Vela_Runtime\vela_enhancement_runtime',
      );
    });

    test('rejects invalid paths and non-writable directories', () {
      for (final invalid in <String>[
        '',
        '   ',
        'relative/path',
        'D:',
        'D:relative',
        'D:\\bad\x00path',
        r'D:\..',
        'https://example.com/path',
      ]) {
        final res = ManagedRuntimePathPolicy.resolveCustomRoot(
          rawSelectedDir: invalid,
          executableDir: r'C:\Program Files\Vela',
          selectedDirAlreadyHasIndex: false,
        );
        expect(res.isValid, isFalse, reason: invalid);
        expect(
          res.rejection,
          ManagedRuntimePathRejection.emptyOrInvalid,
          reason: invalid,
        );
      }

      final notWritable = ManagedRuntimePathPolicy.resolveCustomRoot(
        rawSelectedDir: r'D:\ProtectedDir',
        executableDir: r'C:\Program Files\Vela',
        selectedDirAlreadyHasIndex: false,
        isWritable: false,
      );
      expect(notWritable.isValid, isFalse);
      expect(notWritable.rejection, ManagedRuntimePathRejection.notWritable);
    });
  });

  group('VelaProfileBackup managedRuntimeRoot guard', () {
    test('forbids managedRuntimeRoot in scanForbiddenSecretsOrPaths and decodeAndValidate', () {
      const payload = <String, Object?>{
        'format': VelaProfileBackup.formatMagic,
        'schemaVersion': 1,
        'exportedAtUtcIso': '2026-12-07T00:00:00.000Z',
        'appVersion': '0.10.4',
        'danmakuPreferences': <String, Object?>{
          'managedRuntimeRoot': 'custom-runtime-dir',
        },
      };
      final rawJson = jsonEncode(payload);
      expect(
        VelaProfileBackup.scanForbiddenSecretsOrPaths(payload),
        isNotEmpty,
      );
      expect(
        VelaProfileBackup.scanForbiddenSecretsOrPaths(rawJson),
        isNotEmpty,
      );
      final validation = VelaProfileBackup.decodeAndValidate(rawJson);
      expect(validation.isValid, isFalse);
      expect(validation.errorCode, 'forbidden_content');

      final snakeCase = jsonEncode(<String, Object?>{
        'format': VelaProfileBackup.formatMagic,
        'schemaVersion': 1,
        'exportedAtUtcIso': '2026-12-07T00:00:00.000Z',
        'appVersion': '0.10.4',
        'danmakuPreferences': <String, Object?>{
          'managed_runtime_root': 'custom-runtime-dir',
        },
      });
      expect(
        VelaProfileBackup.decodeAndValidate(snakeCase).errorCode,
        'forbidden_content',
      );

      final exported = VelaProfileBackup.sanitized(
        exportedAtUtcIso: '2026-12-07T00:00:00.000Z',
        appVersion: '0.10.4',
        enhancementEnabled: true,
        enhancementPreset: 's1UpscaleRife',
        danmakuPreferences: const <String, Object?>{
          'opacity': 0.8,
          'managedRuntimeRoot': 'should-be-stripped',
        },
      );
      expect(exported.encodePrettyJson(), isNot(contains('managedRuntimeRoot')));
    });
  });
}
