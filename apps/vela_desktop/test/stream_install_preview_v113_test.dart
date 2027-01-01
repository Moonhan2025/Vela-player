import 'dart:convert';
import 'dart:typed_data';

import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'stream_k1_v112_test.dart' show rule, origin;
import 'package:flutter_test/flutter_test.dart';

import 'package:vela_desktop/src/media/stream_repository_index.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository/models.dart';

final class _FixtureRepository implements StreamRepositoryFetcher {
  _FixtureRepository(this.payload);
  final Object payload;

  @override
  Future<StreamRepositoryFetchResponse> fetch(
    Uri uri, {required int maxBytes, StreamRequestCancellation? cancellation}
  ) async {
    final data = uri.path.endsWith('/index.json') ? [
      {'name': 'fixture', 'version': '1', 'path': 'fixture.json'},
    ] : payload;
    return StreamRepositoryFetchResponse.success(
      statusCode: 200, headers: const {}, uri: uri,
      bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(data))),
    );
  }
}

void main() {
  preview(StreamRepositoryRuleStatus status, String code, [int? http]) =>
      StreamRepositoryPreviewEntry.rejected(name: 'rule', status: status,
        diagnosticCode: code, httpStatusCode: http);
  test('local rejection never masquerades as a lost body', () {
    for (final code in ['secret_field', 'dangerous_field', 'auth_required',
      'unsupported_selector', 'digestMismatch', 'invalidEncoding', 'responseTooLarge']) {
      final item = preview(StreamRepositoryRuleStatus.rejected, code);
      expect(item.kind, StreamRepositoryPreviewKind.excluded);
      expect(item.isRetryable, isFalse);
      expect(item.message, isNot(contains('失联')));
      expect(item.message, contains(code == 'auth_required' ? '需规则登录（暂不支持）' : '已拒绝'));
    }
    for (final status in [StreamRepositoryRuleStatus.disabledUnknownCapability,
      StreamRepositoryRuleStatus.disabledUnsupportedCapability, StreamRepositoryRuleStatus.versionMismatch,
      StreamRepositoryRuleStatus.notFetched]) {
      expect(preview(status, '').isRetryable, isFalse);
    }
  });
  test('retry is restricted to transport outages and transient HTTP', () {
    const failed = StreamRepositoryRuleStatus.failed;
    expect(preview(failed, 'timeout').message, contains('规则正文失联'));
    expect(preview(failed, 'timeout').isRetryable, isTrue);
    expect(preview(failed, 'invalidJson').isRetryable, isFalse);
    expect(preview(failed, 'httpError', 403).isRetryable, isFalse);
    expect(preview(failed, 'httpError', 503).isRetryable, isTrue);
    expect(preview(failed, 'httpError', 503).message, contains('503'));
  });

  test('confirmed batches keep structured local refusal and safe field', () async {
    for (final (extra, code) in [
      ({'auth': {'enabled': true}}, 'auth_required'),
      ({'script': ''}, 'dangerous_field'),
      ({'password': 'fixture'}, 'secret_field'),
      (rule({'url': '/api', 'urlPath': 'privateSelector()'}), 'unsupported_selector'),
    ]) {
      final client = StreamRepositoryClient(fetcher: _FixtureRepository({...rule(), ...extra}));
      final index = await client.loadIndex('$origin/index.json');
      final batch = await client.downloadRules(index);
      final result = client.confirmBatch(index, batch, expectedDigests: const {}).results.single;
      expect(result.code, code);
      expect(result.rule, isNull);
      expect(result.pending, isNull);
      expect(result.message, isNot(contains('privateSelector')));
      if (code == 'unsupported_selector') expect(result.message, contains('play.urlPath'));
      expect(preview(result.status, result.code).isRetryable, isFalse);
    }
  });
}
