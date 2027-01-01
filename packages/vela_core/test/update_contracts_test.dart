import 'dart:convert';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  final hashA = 'a' * 64;
  final hashB = 'b' * 64;

  test('live routes and selectors cannot survive persistence or exit', () {
    final notice = DownloadRouteNotice(
      index: 1,
      count: 3,
      offset: 1024,
      reason: DownloadRouteReason.manual,
      select: (index) => index == 2,
    );
    final progress = UpdateProgressSnapshot(
      phase: UpdatePhase.downloading,
      downloadStep: UpdateDownloadStep.transfer,
      route: notice,
      receivedBytes: 2048,
    );
    expect(progress.copyWith(receivedBytes: 4096).route, same(notice));
    expect(progress.copyWith(route: null).route, isNull);
    for (final phase in UpdatePhase.values) {
      if (phase == UpdatePhase.downloading) continue;
      expect(progress.copyWith(phase: phase).route, isNull);
    }
    expect(
      progress.copyWith(downloadStep: UpdateDownloadStep.manifest).route,
      isNull,
    );
    final json = progress.toJson();
    expect(json, isNot(contains('route')));
    expect(jsonEncode(json), isNot(contains('manual')));
    final restored = UpdateProgressSnapshot.fromJson({...json, 'route': notice});
    expect(restored.receivedBytes, 2048);
    expect(restored.route, isNull);
  });

  test('paused persists without an active transfer step', () {
    final state = UpdateProgressSnapshot.fromJson({
      'phase': 'paused',
      'receivedBytes': 2048,
      'downloadStep': 'transfer',
    });
    expect(state.phase.name, 'paused');
    expect(state.toJson()['phase'], 'paused');
    expect(state.receivedBytes, 2048);
    expect(state.toJson(), isNot(contains('downloadStep')));
  });

  for (final step in ['manifest', 'sampling', 'transfer']) {
    test('download step $step round trips only while downloading', () {
      final state = UpdateProgressSnapshot.fromJson({
        'phase': 'downloading',
        'downloadStep': step,
      });
      expect(state.toJson()['downloadStep'], step);
      expect(state.copyWith(downloadStep: null).downloadStep, isNull);
      expect(state.copyWith(receivedBytes: 2).toJson()['downloadStep'], step);
      expect(state.copyWith(phase: UpdatePhase.verifying).toJson(),
          isNot(contains('downloadStep')));
    });
  }

  test('legacy and unknown steps remain unclassified', () {
    for (final raw in [null, 'other', 10]) {
      final state = UpdateProgressSnapshot.fromJson({
        'phase': 'downloading',
        'downloadStep': raw,
      });
      expect(state.phase, UpdatePhase.downloading);
      expect(state.toJson(), isNot(contains('downloadStep')));
    }
    expect(UpdateProgressSnapshot.fromJson({'phase': 'future'}).phase,
        UpdatePhase.idle);
  });

  group('Sha256SumsParser', () {
    test('parses text and binary records, CRLF, BOM, and both path separators', () {
      final sums = Sha256SumsParser.parse(
        '\uFEFF${hashA.toUpperCase()}  ./releases/Vela Setup.EXE\r\n'
        '# this is a comment\r\n\r\n'
        '$hashB *folder\\portable.zip\r\n'
        '$hashA  \\share\\中文.zip',
      );
      expect(sums, {'vela setup.exe': hashA, 'portable.zip': hashB, '中文.zip': hashA});
      expect(Sha256SumsParser.lookup(sums, r'folder\Vela Setup.exe'), hashA);
      expect(Sha256SumsParser.lookup(sums, '../../PORTABLE.ZIP'), hashB);
      expect(Sha256SumsParser.lookup(sums, 'missing.zip'), isNull);
    });

    test('ignores empty, commented, malformed, and directory-only records', () {
      final malformed = [
        '', ' # hash list', 'g' * 64 + '  invalid.zip', 'abcd  short.zip',
        '${hashA}a  long.zip', '$hashA invalid.zip', '$hashA\t*bad.zip',
        '$hashA  ', '$hashA  path/', '$hashA  ..', '$hashA *folder\\.',
        '$hashA  bad\u0000file.zip', '$hashA  trailing.zip\t',
        '# $hashA  commented.zip',
      ].join('\n');
      expect(Sha256SumsParser.parse(malformed), isEmpty);
      expect(Sha256SumsParser.parse(''), isEmpty);
      expect(Sha256SumsParser.lookup({'file.zip': hashA}, 'folder/'), isNull);
      expect(Sha256SumsParser.lookup({'file.zip': 'bad'}, 'file.zip'), isNull);
    });

    test('deduplicates matching records and omits conflicting basenames', () {
      final sums = Sha256SumsParser.parse(
        '$hashA  A/Conflict.zip\n$hashB *B/CONFLICT.zip\n$hashA  conflict.zip\n'
        '$hashA  shared.zip\n${hashA.toUpperCase()} *A/SHARED.ZIP',
      );
      expect(sums, {'shared.zip': hashA});
      expect(Sha256SumsParser.lookup(sums, 'conflict.zip'), isNull);
      expect(Sha256SumsParser.lookup({'Dir/SHARED.ZIP': hashA.toUpperCase()}, 'shared.zip'),
          hashA);
      expect(Sha256SumsParser.lookup({'A/SHARED.ZIP': hashA, 'B/shared.zip': hashB},
          'shared.zip'), isNull);
    });
  });

  group('UpdateProgressSnapshot', () {
    const failure = UpdateProgressSnapshot(
      phase: UpdatePhase.failed,
      receivedBytes: 17,
      totalBytes: 20,
      targetVersion: '0.9.2',
      installMode: UpdateInstallMode.portable,
      origin: UpdatePackageOrigin.localImport,
      errorCode: 'hashMismatch',
      errorMessage: 'Hash mismatch',
      canRetry: true,
    );

    test('exports frozen enum names and round-trips valid snapshots', () {
      expect(UpdateChannel.values.map((channel) => channel.name), ['stable', 'prerelease']);
      final snapshot = failure.copyWith(expectedSha256: hashA, actualSha256: hashB);
      final json = jsonDecode(jsonEncode(snapshot)) as Map<String, Object?>;
      expect(UpdateProgressSnapshot.fromJson(json).toJson(), snapshot.toJson());
      for (final phase in UpdatePhase.values) {
        expect(UpdateProgressSnapshot.fromJson({'phase': phase.name}).phase, phase);
      }
    });

    test('copies omitted values and can explicitly clear nullable fields', () {
      final retry = failure.copyWith(
        phase: UpdatePhase.checking, totalBytes: null, targetVersion: null,
        installMode: null, origin: null, errorCode: null, errorMessage: null,
        canRetry: false,
      );
      expect(retry.phase, UpdatePhase.checking);
      expect(retry.receivedBytes, 17);
      expect(retry.totalBytes, isNull);
      expect(retry.targetVersion, isNull);
      expect(retry.installMode, isNull);
      expect(retry.origin, isNull);
      expect(retry.errorCode, isNull);
      expect(retry.errorMessage, isNull);
      expect(retry.canRetry, isFalse);
    });

    test('falls back on unknown phases and invalid fields', () {
      final empty = UpdateProgressSnapshot.fromJson({});
      expect(empty.toJson(), const UpdateProgressSnapshot(phase: UpdatePhase.idle).toJson());
      final malformed = UpdateProgressSnapshot.fromJson({
        'phase': 'unrecognized', 'receivedBytes': -15, 'totalBytes': 4.5,
        'installMode': 1, 'origin': false, 'expectedSha256': 7, 'canRetry': 'true',
      });
      expect(malformed.toJson(), empty.toJson());
    });
  });
}
