import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart'
    show StreamStorageRejected;
import 'package:vela_desktop/src/app/stream_play/management_index.dart'
    show StreamSourceCollectionException;

import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart'
    show SqliteLibraryRepository;
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/store.dart'
    as store;

import '../../stream_k1_v112_test.dart' show rule;

void main() {
  for (final header in ['X-Webview-Version', 'X-WebView-Version', 'X-Client-Webview']) {
    test('editor saves and reloads $header without a dangerous field error', () async {
      final root = await Directory.systemTemp.createTemp();
      final repo = await SqliteLibraryRepository.open(
        VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
      );
      final binding = StreamSourceSnapshotBinding(repositoryResolver: () async => repo);
      final controller = StreamRuleBindingController(
        readSnapshot: binding.readRuleSnapshot,
        writeSnapshot: binding.writeRuleSnapshot,
      );
      addTearDown(() async {
        controller.dispose();
        binding.cache.dispose();
        await repo.close();
        await root.delete(recursive: true);
      });
      await controller.initialize();
      controller.previewImport([
        jsonEncode({...rule(), 'enabled': true, 'headers': {header: 'v2'}}),
      ]);
      expect(await controller.confirmImport(), isTrue, reason: controller.errorMessage);
      expect(controller.errorMessage, isNull);
      expect((await binding.read())!.top!.rules.single.document.payload['headers'], {header: 'v2'});
    });
  }
  test(
    'editor failures are local, CAS is distinct and success clears errors',
    () async {
      final root = await Directory.systemTemp.createTemp();
      final repo = await SqliteLibraryRepository.open(
        VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
      );
      final binding = StreamSourceSnapshotBinding(
        repositoryResolver: () async => repo,
      );
      addTearDown(() async {
        binding.cache.dispose();
        await repo.close();
        await root.delete(recursive: true);
      });
      Future<StreamRuleBindingController> editor(
        StreamRuleSnapshotWriter write,
      ) async {
        final c = StreamRuleBindingController(
          readSnapshot: binding.readRuleSnapshot,
          writeSnapshot: write,
        );
        addTearDown(c.dispose);
        await c.initialize();
        return c;
      }

      var fail = true;
      final a = await editor(
        (raw) async => fail ? false : binding.writeRuleSnapshot(raw),
      );
      final b = await editor(
        (_) async =>
            store.normalizeLegacyRuleSnapshotForStorage(
              '{"headers":{"Keep-Alive":"fixture"}}',
            ) !=
            null,
      );
      final stale = await editor(binding.writeRuleSnapshot);
      await Future.wait([
        a.setAutoSelectSource(false),
        b.setAutoSelectSource(false),
      ]);
      expect(a.errorMessage, '保存播放来源配置失败，已保留原配置。');
      expect(b.errorMessage, '规则包含不允许保存的请求头，请检查请求配置。');
      expect(b.snapshot.autoSelectSource, isTrue);
      fail = false;
      expect(await a.setAutoSelectSource(false), isTrue);
      expect(a.errorMessage, isNull);
      expect(await stale.setAutoSelectSource(false), isFalse);
      expect(stale.errorMessage, '播放来源配置已被其他操作更新，已保留原配置，请刷新后重试。');
    },
  );
  test('late save does not replace disposed snapshot', () async {
    final gate = Completer<bool>();
    final c = StreamRuleBindingController(
      readSnapshot: () async => null,
      writeSnapshot: (_) => gate.future,
    );
    await c.initialize();
    final saving = c.setAutoSelectSource(false);
    c.dispose();
    gate.complete(true);
    expect(await saving, isFalse);
    expect(c.snapshot.autoSelectSource, isTrue);
  });
  test(
    'typed failures never leak details or consume pending imports',
    () async {
      var calls = 0;
      Object? failure;
      final controller = StreamRuleBindingController(
        readSnapshot: () async => null,
        writeSnapshot: (_) async {
          final error = failure;
          if (error != null) throw error;
          return true;
        },
        onEnabledSourcesChanged: (_) => calls++,
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.previewImport([
        jsonEncode({...rule(), 'enabled': true}),
      ]);
      for (final (error, message) in [
        (
          const StreamStorageRejected('payload_too_large', 'PRIVATE'),
          '规则内容过大或嵌套过深，无法保存。',
        ),
        (
          const StreamSourceCollectionException('secret_field', 'PRIVATE'),
          '规则包含凭据或敏感参数，已拒绝保存。',
        ),
        (const FormatException('PRIVATE'), '规则格式无效或缺少必要字段，已保留原配置。'),
        (StateError('PRIVATE'), '保存播放来源配置失败，已保留原配置。'),
      ]) {
        failure = error;
        expect(await controller.confirmImport(), isFalse);
        expect(controller.errorMessage, message);
        expect(controller.isSaving, isFalse);
        expect(controller.snapshot.rules, isEmpty);
        expect(calls, 0);
      }
      failure = null;
      expect(await controller.confirmImport(), isTrue);
      expect(controller.errorMessage, isNull);
      expect(calls, 1);
    },
  );
  test('write binding reports original failures before parsing can drop invalid rows', () async {
    final binding = StreamSourceSnapshotBinding(
      repositoryResolver: () async => null,
    );
    addTearDown(binding.cache.dispose);
    for (final (raw, code) in [
      ('{', 'invalid_payload'),
      ('{"rules":false}', 'invalid_payload'),
      ('{"rules":[{}]}', 'invalid_rule'),
      (
        '{"rules":[],"requestHeaders":{"Accept":"a","accept":"b"}}',
        'invalid_header',
      ),
      ('{"rules":[],"headers":{"Cookie":"a"}}', 'secret_field'),
      (
        '{"rules":[],"baseUrl":"https://a.invalid","referer":"https://b.invalid/"}',
        'unsafe_referer',
      ),
      (
        jsonEncode({
          'rules': [
            {
              'document': {
                'rule': {...rule(), 'baseURL': 'https://localhost/'},
              },
            },
          ],
        }),
        'unsafe_url',
      ),
      ('{"rules":[]}', 'repository_unavailable'),
    ]) {
      String? reason;
      final RuleEditorOperation op = (
        base: (repository: Object(), snapshotId: null, digest: ''),
        capture: (_) => fail('failed write advanced base'),
        reject: (c) => reason = store.firstRuleSaveFailure(reason, c),
      );
      expect(
        await runZoned(
          () => binding.writeRuleSnapshot(raw),
          zoneValues: {#velaRuleEditor: op},
        ),
        isFalse,
      );
      expect(reason, code);
    }
  });
}
