import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_service.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_terms.dart';

import 'v113_danmu_partial_trust_test.dart' show probe;

void main() {
  const name = '莉兹与青鸟';
  const raw = '$name(2018) from dandan';
  Future<DanmuMatchFetchResult?> movie(List<String> rows, {
    int seconds = 5406, int? count = 1, bool verified = true,
    bool special = false, String type = '剧场版', int episode = 1,
  }) => probe([raw], title: name, film: rows, type: type, seconds: seconds,
    episode: episode, context: DanmuSearchContext([name], year: 2018,
      isMovie: verified, online: true, singleFeature: true, nonMain: true,
      mainEpisodeCount: count, complete: true, isSpecial: special,
    ).withBudget(const Duration(seconds: 5)));
  for (final tag in ['番外', '原声音轨', '音轨', '纯音频']) {
    test('B06 raw exclusion $tag wins over positive markers', () async {
      expect(await movie(['PV', 'CM', '特典', '正片 · $tag']), isNull);
      expect((await movie(['正片', tag]))?.episodeId, 101);
    });
  }
  for (final type in ['TV动画', 'OVA', 'SP', '真人', '电影']) {
    test('B07 catalogue type $type survives matching and supplement cache', () async {
      final hit = await probe([raw, '$name(2018) from animeko'], title: name,
          type: type == '电影' ? '' : '剧场版', details: {1: type, 2: 'TV动画'},
          seconds: 5406, episode: 1, film: ['第1话'],
          context: DanmuSearchContext([name], year: 2018, isMovie: true));
      if (type == '电影') {
        expect(hit?.episodeId, 101);
        expect(await hit?.fetchSupplement?.call(), isNull);
      } else {
        expect(hit, isNull);
      }
    });
  }

  for (var i = 0; i < 4; i++) {
    test('structured movie feature at row $i', () async {
      final rows = ['PV', 'CM', '特典']..insert(i, name);
      final result = await movie(rows);
      expect(result?.episodeId, 101 + i);
      expect(result?.trusted, isTrue);
    });
  }
  test('TV and special veto, duration requires confirmed single', () async {
    for (final result in [
      await movie([name], count: 11), await movie([name], count: 12),
      await movie([name], special: true), await movie([name], episode: 2),
      await movie([name], verified: false, count: null),
      await movie([name], verified: false, seconds: 2699),
      for (final type in ['TV动画', 'OVA', 'SP', '真人电影', 'TV电影'])
        await movie([name], type: type),
    ]) {
      expect(result, isNull);
    }
    expect((await movie([name], verified: false, seconds: 2700))?.episodeId, 101);
  });
  test('rebind uses structured catalogue type and ignores PV in first row', () async {
    final result = await probe([raw], title: name, type: '映画',
        film: ['【PV】', name, 'CM'], rebind: 1);
    expect(result?.episodeId, 102);
    expect(result?.verifiedFeature, isTrue);
  });
  test('structured type alone cannot grant trust through generic aliases', () async {
    final result = await probe([raw], title: name, year: 2018, episode: null,
        film: [name], type: '电影', seconds: 5406);
    expect(result?.trusted, isNot(true));
  });
  test('structured film supplement uses the same unique row', () async {
    final result = await probe([raw, '$name(2018) from animeko'], title: name,
        type: '电影', seconds: 5406, episode: 1, film: ['PV', name, 'CM'],
        context: DanmuSearchContext([name], year: 2018, isMovie: true));
    expect(result?.episodeId, 102);
    final other = await result?.fetchSupplement?.call();
    expect(other?.episodeId, 202);
    expect(other?.verifiedFeature, isTrue);
  });
  test('long TV premiere stays episodic', () async {
    const title = '我推的孩子';
    final result = await probe(['$title(2023)【TV动画】from dandan'],
        title: title, seconds: 5400, episode: 1,
        context: DanmuSearchContext([title], year: 2023, mainEpisodeCount: 11,
            online: true, isMovie: true, singleFeature: true));
    expect(result?.episodeId, 101);
    expect(result?.verifiedFeature, isFalse);
  });
  test('feature type and full name are exact', () {
    for (final type in ['剧场版','劇場版','电影','電影','电影版','電影版','映画',' ＭＯＶＩＥ ']) {
      expect(DanmuSearchTerms.matchesFilm(raw, [name], year: 2018, typeDescription: type), isTrue);
      expect(DanmuSearchTerms.matchesFilm(raw, [name], year: 2019, typeDescription: type), isFalse);
      expect(DanmuSearchTerms.matchesFilm(raw, ['$name 后篇'], year: 2018, typeDescription: type), isFalse);
    }
  });
  test('reject extras, short cuts and ambiguous competitors', () {
    DanmuEpisodeInfo? select(List<String> rows, {int? ms}) =>
        DanmuSearchService.selectFeatureEpisode([
          for (final (i, row) in rows.indexed)
            DanmuEpisodeInfo(episodeId: i + 1, episodeTitle: row, episodeNumber: '1',
              parsedEpisodeNumber: 1, durationMs: ms),
        ], catalogueTitle: raw, matchTitles: [name], verifiedFilmType: true,
          videoDurationSeconds: 5406);
    for (final extra in '预告 預告 予告 特报 特報 番宣 宣传片 PV CM Trailer Teaser 特典 花絮 幕后 访谈 音频解说 副音轨 评论音轨 Commentary OP ED NCOP NCED Opening Ending MV SP OVA OAD Recap 总集篇 特别篇 番外篇'.split(' ')) {
      expect(select(['【$extra】正片', name])?.episodeId, 2, reason: extra);
    }
    for (final row in ['正片 · 音频解说', '【SP】正片', '第1话 PV', '第2话 正片']) {
      expect(select([row]), isNull);
    }
    expect(select(['第1话', 'PV']), isNull);
    expect(select(['第1话', 'PV'], ms: 5406000)?.episodeId, 1);
    expect(select(['正片', '【ＰＶ２】'])?.episodeId, 1);
    expect(DanmuSearchTerms.featureExtra('RED OPEN ROAD'), isFalse);
    expect(select([name, name]), isNull);
    expect(select([name, '未知正文']), isNull);
    expect(select([name], ms: 2600000), isNull);
    expect(select([name], ms: 3800000), isNull);
  });
}
