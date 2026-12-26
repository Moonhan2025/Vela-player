import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/storage/stream_repository/validation.dart';

void main() {
  const base = 'https://fixture.invalid';
  for (final key in [
    'headers',
    'request_headers',
    'httpHeaders',
    'x-headers',
    'header',
    'requestHeader',
    'httpheader',
  ]) {
    test('storage shares $key policy', () {
      final doc = {
        'base_url': base,
        'request': {
          key: {'X-Video': 'v+2', 'Referer': '$base/watch'},
        },
      };
      expect(streamValidatedTemplate(doc), doc);
      expect(
        () => streamValidatedPayload(doc),
        throwsA(isA<StreamStorageRejected>()),
      );
    });
  }
  test('history cannot borrow current origin', () {
    expect(
      () => streamValidatedTemplate({
        'baseUrl': base,
        'history': [
          {
            'document': {
              'rule': {
                'headers': {'Referer': base},
              },
            },
          },
        ],
      }),
      throwsA(isA<StreamStorageRejected>()),
    );
  });
  test('capacity and unsafe fields survive the policy change', () {
    Object deep = 'v';
    for (var i = 0; i < 32; i++) {
      deep = [deep];
    }
    for (final (doc, code) in [
      ({'a': deep}, 'payload_too_deep'),
      ({'a': List.filled(10000, true)}, 'payload_too_large'),
      (
        {for (var i = 0; i < 4; i++) 'item$i': 'a' * 65536},
        'payload_too_large',
      ),
      ({'a': 'a' * 65537}, 'invalid_field'),
      (
        {
          'baseURL': base,
          'headers': {'X-Client': 'v'},
          'secret_field': 'x',
        },
        'secret_field',
      ),
    ]) {
      expect(
        () => streamValidatedTemplate(doc),
        throwsA(
          isA<StreamStorageRejected>().having((e) => e.code, 'code', code),
        ),
      );
    }
  });
}
