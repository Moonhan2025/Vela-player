import 'package:flutter_test/flutter_test.dart';
import 'v113_danmu_partial_trust_test.dart' show probe;

void main() {
  const name = '别当欧尼酱了！';
  const old = '$name(2022)【TV动画】from dandan';
  const exact = '$name(2023)【TV动画】from renren';
  for (final style in ['EP ', 'Episode ', '第#回', '第#话', '第#集', '0']) {
    test('B03 generic $style cannot prove release', () async {
      String label(int n) => style.contains('#') ? style.replaceFirst('#', '$n') : '$style$n';
      final hit = await probe([exact, old], title: name, year: 2023,
          headings: {1: label, 2: label});
      expect(hit?.bangumiTitle, exact);
    });
  }
  test('B03 punctuation distinguishes named seasons', () async {
    const current = '轻音少女!!(2023)【TV动画】from renren';
    final hit = await probe([current, '轻音少女!(2022)【TV动画】from dandan'],
        title: '轻音少女!!', year: 2023);
    expect(hit?.bangumiTitle, current);
  });
  test('B202 independent winter proof tolerates only missing information', () async {
    final shows = [exact, old, exact.replaceFirst('renren', 'animeko')];
    for (final mode in ['generic', 'conflict', 'length', 'secondary']) {
      final hit = await probe(shows, title: name, year: 2023,
          secondaryOnly: mode == 'secondary',
          lengths: {if (mode == 'length') 1: 4},
          headings: {1: (n) => mode == 'conflict' && n == 1 ? '第1集 异篇' : '第$n集'});
      expect(hit?.bangumiTitle, mode == 'generic' ? old : isNot(old), reason: mode);
    }
  });
  test('complete winter release keeps original year and first probe', () async {
    final calls = <int>[];
    final result = await probe([exact, old], title: name, year: 2023, calls: calls);
    expect(calls, [203]);
    expect(result?.bangumiTitle, old);
    expect(result?.trusted, isTrue);
  });
  test('missing exact catalogue or late conflicting year cannot prove a release', () async {
    expect(await probe([old, exact], title: name, year: 2023, failedCatalogue: 2), isNull);
    final result = await probe([old, exact,
      for (var i = 0; i < 10; i++) '$name(2023)【TV动画】from feed$i',
      '$name(2010)【TV动画】from dandan',
    ], title: name, year: 2023);
    expect(result?.bangumiTitle, exact);
  });
  test('no adjacent privilege with incomplete or conflicting evidence', () async {
    const shows = [exact, old];
    for (final result in [
      await probe(shows, title: name, year: 2023, custom: true),
      await probe(shows, title: name, year: 2023, external: true),
      await probe(shows, title: name, year: 2023, generic: true),
      await probe(shows, title: name, year: 2023, lengths: {1: 4}),
      await probe(shows, title: name, year: 2023, labels: {2: '第3集 另一篇'}),
      await probe(shows, title: name, year: 2023, timeouts: ['youku']),
      for (final other in ['2024', '2020'])
        await probe([exact, old.replaceFirst('2022', other)], title: name, year: 2023),
      for (final marker in ['第二季', 'Part 2', 'OVA', 'SP', '剧场版', '总集篇'])
        await probe([exact, old.replaceFirst(name, '$name $marker')], title: name, year: 2023),
    ]) {
      expect(result?.bangumiTitle, exact);
    }
    expect(await probe([old, exact.replaceFirst('2023', '2024')], title: name, year: 2023), isNull);
  });
  for (final (title, a, b) in [('水果篮子', 2001, 2019), ('钢之炼金术师', 2003, 2009),
    ('狼与香辛料', 2008, 2024)]) {
    test('remake $title', () async {
      final hits = ['$title($a)【TV动画】from dandan', '$title($b)【TV动画】from renren'];
      expect((await probe(hits, title: title, year: b))?.episodeId, 203);
      expect(await probe(hits, title: title, year: null), isNull);
    });
  }
}
