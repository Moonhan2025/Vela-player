import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/remote/auth/playback_auth_session.dart';
import 'package:vela_desktop/src/media/remote/common/remote_credentials.dart';
import 'package:vela_desktop/src/media/remote/emby/emby_media_source_adapter.dart';
import 'package:vela_desktop/src/media/remote/jellyfin/jellyfin_media_source_adapter.dart';
import 'package:vela_desktop/src/media/remote/webdav/webdav_media_source_adapter.dart';
import 'package:vela_desktop/src/media/remote/webdav/webdav_path.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';

import '../../m2_media_server_w3b_test.dart' show ScanPages, verifyRemoteRescan;

http.Response _page(List<String> ids, [int? total, int? start]) =>
    http.Response(
      jsonEncode({
        'Items': [
          for (final id in ids) {'Id': id, 'Name': id, 'Type': 'Movie'},
        ],
        'TotalRecordCount': ?total,
        'StartIndex': ?start,
      }),
      200,
    );

String _entry(String path) =>
    '<response><href>$path</href><propstat><prop><resourcetype>'
    '${path.endsWith('/') ? '<collection/>' : ''}</resourcetype></prop>'
    '<status>HTTP/1.1 200 OK</status></propstat></response>';

(String, http.Response) _directory(String path, List<String> children) => (
  path,
  http.Response(
    '<multistatus xmlns="DAV:">${_entry(path)}'
    '${children.map(_entry).join()}</multistatus>',
    207,
  ),
);

void main() {
  for (final protocol in [
    MediaSourceProtocol.emby,
    MediaSourceProtocol.jellyfin,
  ]) {
    for (final action in ['browse', 'search', 'listChanges']) {
      group('catalog paging ${protocol.name} $action', () {
        final first = List.generate(50, (i) => 'first-$i');
        final second = List.generate(50, (i) => 'second-$i');
        final all = [...first, ...second, 'last'];
        final since = DateTime.utc(2026, 12, 31);

        void check(
          String label,
          List<http.Response> replies,
          List<List<String>> expected,
          List<int> offsets, {
          String? initial,
          bool numeric = false,
        }) {
          test(label, () async {
            final endpoint = MediaSourceEndpoint(
              endpointId: 'nas',
              kind: MediaSourceKind.privateCloud,
              displayName: 'NAS',
              baseUri: Uri.parse('https://nas.example.invalid'),
              protocol: protocol,
              credentialRef: 'vault:nas',
            );
            final store = MemoryCredentialStore();
            await writeEndpointCredential(
              store,
              'vault:nas',
              const RemoteCredentialPayload(userId: 'viewer', accessToken: 'stub'),
              endpoint: endpoint,
            );
            final calls = <Map<String, String>>[];
            http.Client client() => MockClient((request) async {
              calls.add(request.url.queryParameters);
              return replies[calls.length - 1];
            });
            final adapter = protocol == MediaSourceProtocol.emby
                ? EmbyMediaSourceAdapter(endpoint: endpoint, credentialStore: store, createClient: client)
                : JellyfinMediaSourceAdapter(endpoint: endpoint, credentialStore: store, createClient: client);
            var cursor = initial;
            for (var i = 0; i < replies.length; i++) {
              final pending = switch (action) {
                'browse' => adapter.browse(folderId: 'root', cursor: cursor),
                'search' => adapter.search('sample', cursor: cursor),
                _ => adapter.listChanges(since: since, cursor: cursor),
              };
              if (i == expected.length) {
                await expectLater(
                  pending,
                  throwsA(isA<PlaybackConnectionFailure>().having(
                    (e) => e.report.status, 'status', ConnectionStatus.protocolError,
                  )),
                );
                break;
              }
              final page = await pending;
              expect(page.items.map((item) => item.id), expected[i]);
              cursor = page.nextCursor;
              final more = i + 1 < replies.length;
              expect(page.hasMore, more, reason: 'offset=${offsets[i]}');
              expect(cursor != null, more);
              if (more && numeric) expect(cursor, '${offsets[i + 1]}');
              if (more) {
                expect(cursor, isNot(contains('first-')));
                expect(cursor!.length, lessThan(256));
              }
            }
            expect(calls.map((q) => q['StartIndex']), offsets.map((n) => '$n'));
            expect(calls.map((q) => q['Limit']), everyElement('50'));
            for (final q in calls) {
              if (action == 'browse') expect(q['ParentId'], 'root');
              if (action == 'search') expect(q['SearchTerm'], 'sample');
              if (action == 'listChanges') expect(q['MinDateLastSaved'], since.toIso8601String());
            }
          });
        }

        check('unknown total keeps a full page and the thin tail', [
          _page(first),
          _page(['last']),
        ], [first, ['last']], [0, 50]);
        check('unknown total ends on an empty page', [
          _page(first), _page(second), _page([]),
        ], [first, second, []], [0, 50, 100]);
        check('unknown total short first page', [_page(['only'])], [['only']], [0]);
        check('unknown total repeated page stops', [_page(first), _page(first)], [first], [0, 50]);
        check('unknown total repeated page after another full page stops', [
          _page(first), _page(second), _page(first),
        ], [first, second], [0, 50, 100]);
        check('wrong offset stops', [_page(first), _page(second, null, 0)], [first], [0, 50]);
        check('manual numeric cursor keeps a thin page', [
          _page(['last'], null, 50),
        ], [['last']], [50], initial: '50');
        check('promised total keeps numeric offsets through thin pages', [
          _page(['one'], 2), _page(['two'], 2),
        ], [['one'], ['two']], [0, 1], numeric: true);
        for (final total in [null, all.length]) {
          check('server returns its whole table total=$total', [
            for (var i = 0; i < 3; i++) _page(all, total, 0),
          ], [first, second, ['last']], [0, 50, 100], numeric: true);
        }
      });
    }

    group('rescan ${protocol.name}', () {
      final initial = [
        ('0', _page(['A', 'B'], 2)),
      ];
      final full = ['A', for (var i = 1; i < 200; i++) 'c$i'];
      void partial(
        String label,
        ScanPages pages,
        int count, {
        ConnectionStatus status = ConnectionStatus.protocolError,
        String? added,
      }) => test(
        label,
        () => verifyRemoteRescan(
          protocol,
          'B',
          initial,
          pages,
          status: status,
          partial: true,
          itemCount: count,
          addedId: added,
        ),
      );

      partial(
        'no total short page',
        [
          ('0', _page(['A', 'C'])),
        ],
        2,
        added: 'C',
      );
      partial('200 then empty', [('0', _page(full)), ('200', _page([]))], 200);
      partial('200 then repeat', [
        ('0', _page(full)),
        ('200', _page(full)),
      ], 200);
      partial(
        'promised total then permission loss',
        [
          ('0', _page(['A', 'C'], 3)),
          ('2', http.Response('', 403)),
        ],
        2,
        status: ConnectionStatus.forbidden,
        added: 'C',
      );
      partial(
        'later page times out',
        [
          ('0', _page(['A', 'C'], 3)),
          ('2', http.Response('', 504)),
        ],
        2,
        status: ConnectionStatus.timeout,
        added: 'C',
      );
      test('do not mix principals across pages', () async {
        final ep = MediaSourceEndpoint(
          endpointId: 'nas',
          kind: MediaSourceKind.privateCloud,
          displayName: 'NAS',
          baseUri: Uri.parse('https://nas.example.invalid'),
          protocol: protocol,
          credentialRef: 'vault:nas',
        );
        final store = MemoryCredentialStore();
        Future<void> switchTo(String id) => writeEndpointCredential(
          store,
          'vault:nas',
          RemoteCredentialPayload(userId: id, accessToken: 'stub'),
          endpoint: ep,
        );
        await switchTo('viewer');
        final calls = <String>[];
        http.Client client() => MockClient((req) async {
          calls.add(req.url.path);
          await switchTo('other');
          return _page([calls.length == 1 ? 'A' : 'C'], 2);
        });
        final adapter = protocol == MediaSourceProtocol.emby
            ? EmbyMediaSourceAdapter(
                endpoint: ep,
                credentialStore: store,
                createClient: client,
              )
            : JellyfinMediaSourceAdapter(
                endpoint: ep,
                credentialStore: store,
                createClient: client,
              );
        await expectLater(
          adapter.scanToBatches(scanSessionId: 'switched'),
          throwsA(
            isA<PlaybackConnectionFailure>().having(
              (e) => e.report.status,
              'status',
              ConnectionStatus.forbidden,
            ),
          ),
        );
        expect(calls, ['/Users/viewer/Items']);
      });
      partial('total changes on a valid later page', [
        ('0', _page(['A'], 2)),
        ('1', _page(['C', 'D'], 3)),
      ], 3);
      partial('total vanishes before last row', [
        ('0', _page(['A'], 2)),
        ('1', _page(['C'])),
      ], 2);
      partial('duplicate despite unique count matching', [
        ('0', _page(['A'], 2)),
        ('1', _page(['A', 'C'], 2)),
      ], 2);
      partial('server returns the wrong offset', [
        ('0', _page(['A'], 1, 3)),
      ], 1);
      partial('total lower than delivered count', [
        ('0', _page(['A', 'C'], 1)),
      ], 2);
      partial('missing title cannot prove completeness', [
        (
          '0',
          http.Response(
            '{"Items":[{"Id":"A","Type":"Movie"}],"TotalRecordCount":1}',
            200,
          ),
        ),
      ], 0);
      test(
        'exactly 200 unique with a total really removes B',
        () => verifyRemoteRescan(
          protocol,
          'B',
          initial,
          [('0', _page(full, 200))],
          itemCount: 200,
          missing: true,
        ),
      );
      final playable = http.Response(
        jsonEncode({
          'TotalRecordCount': 2,
          'Items': [
            for (final id in ['A', 'B'])
              {
                'Id': id,
                'Name': id,
                'Type': 'Movie',
                'MediaSources': [
                  {'Id': id, 'SupportsDirectPlay': true},
                ],
              },
          ],
        }),
        200,
      );
      http.Response listing(Map<String, Object?> source, {bool partial = false}) =>
          http.Response(jsonEncode({
            if (!partial) 'TotalRecordCount': 2,
            'Items': [
              for (final id in ['A', 'B'])
                {'Id': id, 'Name': id, 'Type': 'Movie', 'MediaSources': [{'Id': id, ...source}]},
            ],
          }), 200);
      const denied = {'SupportsDirectPlay': false};
      for (final (label, response, allowed, partial) in [
        ('no sources', _page(['A', 'B'], 2), true, false),
        ('no flag', listing({}), true, false),
        ('refused', listing(denied), false, false),
        ('refused partial', listing(denied, partial: true), false, true),
        ('unsafe', listing({'SupportsDirectPlay': true, 'DirectStreamUrl': '/master.m3u8'}), false, false),
        ('unsafe without flag', listing({'DirectStreamUrl': '/master.m3u8'}), false, false),
        ('unsafe partial', listing({'SupportsDirectPlay': true, 'DirectStreamUrl': '/master.m3u8'},
            partial: true), false, true),
      ]) {
        test('row evidence $label after reopen', () => verifyRemoteRescan(
          protocol, 'B', [('0', playable)], [('0', response)],
          nextDirectPlay: allowed, partial: partial,
          status: partial ? ConnectionStatus.protocolError : ConnectionStatus.ok,
          preflight: [
            ('B', playable),
            ('bytes=0-0 /Videos/B/stream', http.Response('x', 206)),
          ],
        ));
      }
      for (final (label, response) in [
        ('absent', _page(['A'])),
        ('thin row', _page(['B'])),
        (
          'stale duration',
          http.Response(
            '{"Items":[{"Id":"B","Type":"Movie",'
            '"Name":"B","RunTimeTicks":100000,"MediaSources":[{"Id":"B",'
            '"SupportsDirectPlay":true}]}]}',
            200,
          ),
        ),
      ]) {
        test(
          'playable after partial $label and after recovery',
          () => verifyRemoteRescan(
            protocol,
            'B',
            [('0', playable)],
            [('0', response)],
            partial: true,
            status: ConnectionStatus.protocolError,
            itemCount: 1,
            preflight: [
              ('B', playable),
              ('bytes=0-0 /Videos/B/stream', http.Response('x', 206)),
            ],
          ),
        );
      }
    });
  }

  test(
    'WebDAV rescan playable after partial and recovery',
    () => verifyRemoteRescan(
      MediaSourceProtocol.webdav,
      WebdavPath.encodeProviderItemId('/dir/B.mkv'),
      [
        _directory('/', ['/A.mkv', '/dir/']),
        _directory('/dir/', ['/dir/B.mkv']),
      ],
      [
        _directory('/', ['/A.mkv']),
        ('HEAD /dir/B.mkv', http.Response('', 200)),
      ],
      partial: true,
      status: ConnectionStatus.protocolError,
      itemCount: 1,
      preflight: [('bytes=0-0 /dir/B.mkv', http.Response('x', 206))],
    ),
  );

  test(
    'WebDAV rescan truncated at 16 cannot retire the old depth-17 file',
    () async {
      final dirs = List.generate(18, (i) => '/${'d/' * i}');
      final old = '${dirs.last}B.mkv';
      final initial = [
        for (var depth = 0; depth <= 17; depth++)
          _directory(dirs[depth], [
            if (depth == 0) '/A.mkv',
            depth == 17 ? old : dirs[depth + 1],
          ]),
      ];
      await verifyRemoteRescan(
        MediaSourceProtocol.webdav,
        WebdavPath.encodeProviderItemId(old),
        initial,
        initial.take(17).toList(),
        partial: true,
        status: ConnectionStatus.protocolError,
        itemCount: 1,
        priorDepth: 17,
      );
    },
  );

  for (final protocol in [
    MediaSourceProtocol.emby,
    MediaSourceProtocol.jellyfin,
    MediaSourceProtocol.webdav,
  ]) {
    test('rescan ${protocol.name} subfolder is incremental only', () async {
      final ep = MediaSourceEndpoint(
        endpointId: 'nas',
        kind: MediaSourceKind.privateCloud,
        displayName: 'NAS',
        baseUri: Uri.parse('https://nas.example.invalid'),
        protocol: protocol,
        credentialRef: 'vault:nas',
      );
      final store = MemoryCredentialStore();
      await writeEndpointCredential(
        store,
        'vault:nas',
        const RemoteCredentialPayload(userId: 'viewer', accessToken: 'stub'),
        endpoint: ep,
      );
      http.Client client() => MockClient(
        (_) async => protocol == MediaSourceProtocol.webdav
            ? _directory('/dir/', ['/dir/A.mkv']).$2
            : _page(['A'], 1),
      );
      final completion = switch (protocol) {
        MediaSourceProtocol.emby => (await EmbyMediaSourceAdapter(
          endpoint: ep,
          credentialStore: store,
          createClient: client,
        ).scanToBatches(scanSessionId: 'sub', rootFolderId: 'dir')).completion,
        MediaSourceProtocol.jellyfin => (await JellyfinMediaSourceAdapter(
          endpoint: ep,
          credentialStore: store,
          createClient: client,
        ).scanToBatches(scanSessionId: 'sub', rootFolderId: 'dir')).completion,
        _ => (await WebdavMediaSourceAdapter(
          endpoint: ep,
          credentialStore: store,
          createClient: client,
        ).scanToBatches(scanSessionId: 'sub', rootFolderId: '/dir')).completion,
      };
      expect(completion.complete, isFalse);
      expect(completion.mayMarkMissing, isFalse);
    });
  }
}
