import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/app_version.dart';
import 'package:vela_desktop/src/app/release_update_check.dart';

/// `kAppVersion` must stay the SemVer prefix of `pubspec.yaml`'s `version:`,
/// otherwise the update check compares against a stale number.
void main() {
  test('kAppVersion matches the pubspec SemVer prefix', () {
    final pubspec = File('pubspec.yaml');
    expect(pubspec.existsSync(), isTrue, reason: 'run from apps/vela_desktop');

    final versionLine = pubspec.readAsLinesSync().firstWhere(
      (String line) => line.trimLeft().startsWith('version:'),
      orElse: () => '',
    );
    expect(
      versionLine,
      isNotEmpty,
      reason: 'pubspec.yaml has no version: line',
    );

    final raw = versionLine.split(':')[1].trim();
    final buildSeparator = raw.indexOf('+');
    final semver = buildSeparator >= 0 ? raw.substring(0, buildSeparator) : raw;

    expect(
      RegExp(r'^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$').hasMatch(semver),
      isTrue,
      reason: 'pubspec version "$semver" is not SemVer',
    );
    expect(semver, kAppVersion);
    expect(SemanticVersion.tryParse(kAppVersion), isNotNull);
    expect(kAppVersion, '0.9.1');
    // M5.1 (v0.9.1) bumps the Flutter build number to 0.9.1+11.
    expect(raw, '0.9.1+11');
  });

  test('release channel label is the packaging output tag', () {
    expect(kAppReleaseChannel, 'm5');
  });
}
