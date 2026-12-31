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
