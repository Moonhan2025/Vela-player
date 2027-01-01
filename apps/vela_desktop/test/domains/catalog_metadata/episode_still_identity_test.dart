import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/bangumi_data_fallback_client.dart';
import 'package:vela_desktop/src/media/stream_cover_cache.dart';

http.Response reply(Object data) => http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
const image = 'https://image.tmdb.org/t/p/original/a.jpg';
Map<String, Object> item(int id, String mal) => {
  'type': 'movie', 'title': 'Old', 'sites': [
    {'site':'bangumi','id':id}, {'site':'mal','id':mal}, {'site':'anidb','id':'1'},
  ],
};

void main() {
  late Directory dir;
  late BangumiDataFallbackClient data;
  setUp(() {
    dir = Directory.systemTemp.createTempSync();
    final file = File.fromUri(dir.uri.resolve('data.json'))
      ..writeAsStringSync(jsonEncode({'items':[item(1,'01'),item(2,'290'),item(3,'4'),item(3,'5')]}));
    data = BangumiDataFallbackClient(cache: file);
  });
  tearDown(() => dir.deleteSync(recursive:true));
  for (final mode in ['reverse', 'mixed', 'wrongEpisode', 'reuse']) {
    test('B10 B205 still projection $mode', () async {
      var calls = 0;
      final client = HttpBangumiSearchClient(fallback: data, client: MockClient((r) async {
        calls++;
        return reply({'mappings': {'mal_id':290}, 'episodes': {
          for (var n = 1; n <= 3; n++)
            (mode == 'reverse' ? 12 + n : n).toString(): {
              'image': 'https://images.example/$n',
              'seasonNumber': mode == 'mixed' && n == 2 ? 3 : 2,
              'episodeNumber': mode == 'reverse' ? 4 - n :
                  mode == 'wrongEpisode' && n == 2 ? 9 : n,
              if (mode != 'reverse') 'airDate': '2026-01-0$n',
            },
        }});
      }));
      if (mode == 'reuse') await client.fetchEpisodeStills(2, episodeCount: 3);
      for (final dates in [true, false]) {
        final rows = await client.fetchEpisodeStills(2, seasonNumber: 2,
            episodeCount: 3, catalogComplete: true, airDates: {
              for (var n = 1; n <= 3; n++) n: dates ? DateTime.utc(2026, 1, n) : null,
            });
        if (mode == 'reverse') {
          expect(rows, isEmpty);
        } else {
          expect(rows[1], isNotNull);
          expect(rows[2], mode == 'reuse' ? isNotNull : isNull);
        }
      }
      if (mode == 'reuse') expect(calls, 1);
    });
  }

  test('strict resize only, query and fragment survive', () {
    final uri = Uri.parse('$image?v=1#x');
    final small = StreamCoverCache.normalizeEpisodeStillUri(uri);
    expect('$small', 'https://image.tmdb.org/t/p/w500/a.jpg?v=1#x');
    expect(StreamCoverCache.normalizeEpisodeStillUri(small), small);
    for (final value in ['http://image.tmdb.org/t/p/original/a.jpg',
      for (final host in ['image.tmdb.org.evil','x@image.tmdb.org','image.tmdb.org:81'])
        image.replaceFirst('image.tmdb.org',host),
      for (final file in ['a/b.jpg','a%2fb.jpg','..%2fa.jpg','.a.jpg','a.exe'])
        image.replaceFirst('a.jpg',file),
      image.replaceFirst('original','originality')]) {
      expect(StreamCoverCache.normalizeEpisodeStillUri(Uri.parse(value)), Uri.parse(value));
    }
  });

  test('one movie index, conflicting IDs, direct AniDB and MAL, disk repair and clear', () async {
    expect((await data.offlineSubjects())[1]!.episodeCount, 1);
    expect(await data.offlineExternalIds(3), (malId:null,aniDbId:1));
    final queries = <String>[];
    final disk = Directory.fromUri(dir.uri.resolve('stills/'));
    HttpBangumiSearchClient create() => HttpBangumiSearchClient(
      fallback: data, stillDirectory: disk, client: MockClient((r) async {
        queries.add(r.url.query);
        // api.ani.zip/mappings?anidb_id=1, projected live fixture.
        return reply({
          'mappings': {'anidb_id':1,'mal_id':290,'anilist_id':290},
          'episodes': {'1': {'seasonNumber':1,'episodeNumber':1,'airDate':'1999-01-02',
            'image':'https://artworks.thetvdb.com/banners/episodes/72025/70930.jpg'}},
        });
      }));
    expect(await create().fetchEpisodeStills(1), isNotEmpty);
    expect(await create().fetchEpisodeStills(1), isNotEmpty);
    expect(queries, ['anidb_id=1']);
    (disk.listSync().single as File).writeAsStringSync('{');
    final c = create();
    expect(await c.fetchEpisodeStills(1), isNotEmpty);
    c.clearEpisodeStillsCache(1);
    expect(disk.listSync(), isEmpty);
    expect(await c.fetchEpisodeStills(2), isNotEmpty);
    expect(queries, ['anidb_id=1','anidb_id=1','mal_id=290']);
  });

  test('missing or conflicting external mapping is never cached', () async {
    var calls = 0;
    final c = HttpBangumiSearchClient(fallback:data,client:MockClient((r) async {
      calls++;
      return reply({'mappings':{'mal_id':4},'episodes':{'1':{'image':image}}});
    }));
    for (final id in [1,2,2]) {
      expect(await c.fetchEpisodeStills(id), isEmpty);
    }
    expect(calls,3);
  });

  test('season equivalents stop after full round, ties and Part stay isolated', () async {
    for (final title in ['S02','2nd Season','Ⅱ','II','Season 2','第2季','Part 2','Final Season','tie']) {
      var searches = 0;
      final c = HttpBangumiSearchClient(fallback:data,client:MockClient((r) async {
        if (r.method == 'GET') return reply({'episodes':{'1':{'image':image}}});
        searches++;
        return reply({'data':{'Page':{'media':[
          for (final id in [1,if(title=='tie') 2])
            {'id':id,'title':{'english':title=='tie'?'Alpha S02':'Alpha $title'},
             'seasonYear':2026,'format':'TV','episodes':12},
        ]}}});
      }));
      final rows = await c.fetchEpisodeStills(40,name:'Alpha 第二季',aliases:['other'],year:2026,format:'TV',episodeCount:12);
      final ok = !['Part 2','Final Season','tie'].contains(title);
      expect(rows.isNotEmpty,ok,reason:title);
      expect(searches,ok?1:2,reason:title);
    }
  });

  test('primary matching an alias alone cannot end search before a near tie', () async {
    var searches = 0;
    final client = HttpBangumiSearchClient(client: MockClient((request) async {
      if (request.method == 'GET') return reply({'episodes': {'1': {'image':image}}});
      searches++;
      return reply({'data':{'Page':{'media':[
        {'id': searches, 'title': {'english': searches == 1 ? 'Alias' : 'Primary'},
          'format':'TV','seasonYear':2026,'episodes':12},
      ]}}});
    }));
    final rows = await client.fetchEpisodeStills(71, name:'Primary', aliases:['Alias'],
        year:2026, episodeCount:12, format:'TV');
    expect(searches, 2);
    expect(rows, isEmpty);
  });

  test('clear invalidates pending disk writes and raw rows reproject in either direction', () async {
    final gate = Completer<void>();
    final started = Completer<void>();
    var requests = 0;
    final disk = Directory.fromUri(dir.uri.resolve('stills/'));
    HttpBangumiSearchClient create() => HttpBangumiSearchClient(
      fallback: data, stillDirectory: disk, client: MockClient((r) async {
        requests++;
        if (!started.isCompleted) started.complete();
        await gate.future;
        return reply({
          'mappings': {'mal_id':290},
          'episodes': {
            for (var n = 1; n <= 12; n++)
              '$n': {'image':'https://images.example/$n', 'seasonNumber':2},
          },
        });
      }));
    final client = create();
    final pending = client.fetchEpisodeStills(2, name:'Alpha S2', episodeCount:12);
    await started.future;
    client.clearEpisodeStillsCache(2);
    gate.complete();
    expect(await pending, isEmpty);
    expect(disk.existsSync(), isFalse);
    Future<Map<int, String>> read(int start, int count) => create().fetchEpisodeStills(
      2, name:'Alpha S2', episodeCount:12, catalogComplete:true, seasonNumber:2,
      airDates:{for (var n=start; n<start+count; n++) n:null},
    );
    expect((await read(13,12))[24], 'https://images.example/12');
    expect((await read(1,12))[1], 'https://images.example/1');
    expect(await read(13,13), isEmpty);
    expect(requests, 2);
  });

  test('continuous shift requires full matching season or two unique dates', () async {
    for (final mode in ['season','dates','missing','mixed','zero','short','special','one','bulk','conflict','partial','wrongSeason','duplicate','fraction']) {
      final episodes = {
        for (var n=13;n<=24;n++)
          if (mode!='missing'||n!=17) '$n':{
            'image':'https://images.example/$n',
            if (mode=='duplicate') 'episodeNumber':1,
            if (mode=='fraction') 'episodeNumber':n+0.5,
            if (!['dates','one','bulk'].contains(mode))
              'seasonNumber': n==17 && mode=='mixed'?3:n==17 && mode=='zero'?0:2,
            if(n==13) 'airDate':'2026-01-01',
            if(n==14 && mode!='one') 'airDate':mode=='bulk'?'2026-01-01':'2026-01-08',
          },
        if(mode=='special') 'S52':{'image':image},
      };
      final c = HttpBangumiSearchClient(fallback:data,client:MockClient((r) async =>
          reply({'mappings':{'mal_id':290},'episodes':episodes})));
      final rows = await c.fetchEpisodeStills(2,name:'Alpha S2',episodeCount:12,
          catalogComplete:mode!='partial',seasonNumber:mode=='wrongSeason'?3:2,airDates:{
        for(var n=1;n<=(mode=='short'?11:12);n++) n:null,
        1:DateTime.utc(2026), (mode=='conflict'?3:2):DateTime.utc(2026,1,mode=='bulk'?1:8),
      });
      expect(rows[12], ['season','dates'].contains(mode)?'https://images.example/24':null,reason:mode);
    }
  });
}
