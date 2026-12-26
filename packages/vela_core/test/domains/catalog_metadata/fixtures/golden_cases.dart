import 'package:vela_core/vela_core.dart';

final subjects = <OfflineSubject>[
  for (final s in [1, 2])
    OfflineSubject(
      id: s,
      series: 'f',
      title: '葬送的芙莉莲',
      aliases: const [
        '葬送のフリーレン',
        '葬送的芙莉蓮',
        'Frieren',
        'Sousou no Frieren',
        "Frieren: Beyond Journey's End",
      ],
      year: s == 1 ? 2023 : 2026,
      season: s,
      count: s == 1 ? 28 : 10,
    ),
  for (var s = 1; s <= 10; s++)
    OfflineSubject(
      id: 10 + s,
      series: 'orbit',
      title: 'Orbit',
      season: s,
      year: 2000 + s,
      count: 12,
    ),
  for (var p = 1; p <= 2; p++)
    OfflineSubject(
      id: 30 + p,
      series: 'tide',
      title: '潮汐',
      part: p,
      year: 2024,
      count: 12,
    ),
  OfflineSubject(
    id: 40,
    series: 'sky',
    title: '星空',
    aliases: ['Sky', 'ほしぞら'],
    year: 2020,
    count: 13,
  ),
  for (final feature in [
    Feature.movie,
    Feature.ova,
    Feature.oad,
    Feature.sp,
    Feature.recap,
  ])
    OfflineSubject(
      id: 40 + feature.index,
      series: 'sky',
      title: '星空',
      aliases: ['Sky'],
      year: 2020,
      feature: feature,
      count: feature == Feature.movie ? 1 : 3,
      specials: feature == Feature.sp ? [1, 2, 3, 12.5] : [],
    ),
  for (final y in [1998, 2011, 2024])
    OfflineSubject(
      id: y,
      series: 'echo-$y',
      title: '回声',
      aliases: ['Echo', '回聲'],
      year: y,
      count: 12,
    ),
];

typedef Golden = ({
  String group,
  String input,
  ResolutionStatus status,
  int? id,
  num? episode,
});

List<Golden> corpus() {
  final rows = <Golden>[];
  void hit(String group, String text, int id, [num? episode]) => rows.add((
    group: group,
    input: text,
    status: ResolutionStatus.matched,
    id: id,
    episode: episode,
  ));
  void miss(String group, String text, ResolutionStatus status) => rows.add((
    group: group,
    input: text,
    status: status,
    id: null,
    episode: null,
  ));
  for (final name in [
    '葬送的芙莉莲',
    '葬送的芙莉蓮',
    '葬送のフリーレン',
    'Ｆｒｉｅｒｅｎ',
    'frieren',
    'Sousou no Frieren',
    "Frieren: Beyond Journey's End",
  ]) {
    for (final suffix in ['第二季', '第2期', 'S2', 'Season 2', '2nd Season']) {
      hit('多语季名', '$name $suffix', 2);
    }
  }
  const roman = ['I', 'II', 'III', 'IV', 'V', 'VI', 'VII', 'VIII', 'IX', 'X'];
  for (var i = 0; i < 10; i++) {
    hit('罗马季序', 'Orbit ${roman[i]} - 02', 11 + i, 2);
    hit('罗马季序', 'Orbit ${String.fromCharCode(0x2160 + i)} E03', 11 + i, 3);
  }
  for (final p in [1, 2]) {
    for (final label in ['Part $p', 'Cour $p', p == 1 ? '前篇' : '后篇']) {
      for (final n in [1, 6, 12]) {
        hit('分割放送', '潮汐 $label E$n', 30 + p, n);
      }
    }
  }
  miss('分割放送', '潮汐 E02', ResolutionStatus.ambiguous);
  miss('分割放送', '潮汐 S2E01', ResolutionStatus.wrongSeason);
  for (var i = 1; i <= 10; i++) {
    hit('绝对集号', '葬送的芙莉莲 第${28 + i}集', 2, i);
    hit('绝对集号', 'Frieren S2 第${28 + i}集', 2, i);
  }
  for (final n in [13, 25, 47, 60, 61, 115, 120]) {
    hit('绝对集号', 'Orbit 第$n集', 11 + (n - 1) ~/ 12, (n - 1) % 12 + 1);
  }
  for (final entry in {
    '剧场版': 41,
    '劇場版': 41,
    'Movie': 41,
    'OVA': 42,
    'OAD': 43,
    'SP': 44,
    '特别篇': 44,
    '总集篇': 45,
    '総集編': 45,
    'Recap': 45,
  }.entries) {
    hit('特典', '星空 ${entry.key}', entry.value);
    hit('特典', 'Sky ${entry.key} 01', entry.value, 1);
  }
  hit('特典', 'Sky - 12.5.mkv', 44, 12.5);
  hit('特典', '星空 SP12.5', 44, 12.5);
  for (final n in [1, 2, 7, 10, 13]) {
    final ep = n.toString().padLeft(2, '0');
    for (final name in [
      '[Group] 星空 [$ep] [1080p][CHS].mkv',
      '[字幕组] Sky - ${ep}v2 (HEVC 10bit) [CHT].mp4',
      'ほしぞら - $ep END [720p].mkv',
      '【字幕组】星空 第$ep话 (x265 AAC).mkv',
      'Sky_S01E${ep}_[BDRip][1080p].mkv',
      '(Group) Sky [${ep}v2] [简繁].mkv',
    ]) {
      hit('字幕组', name, 40, n);
    }
  }
  for (final title in ['回声', '回聲', 'Echo', 'ＥＣＨＯ']) {
    for (final year in [1998, 2011, 2024]) {
      hit('跨年同名', '$title ($year) E01', year, 1);
    }
    miss('跨年同名', '$title E01', ResolutionStatus.ambiguous);
    miss('跨年同名', '$title (2008) E01', ResolutionStatus.unmatched);
  }
  for (final n in [3, 4, 5, 8, 10, 12]) {
    miss('拒绝', 'Frieren S${n}E01', ResolutionStatus.wrongSeason);
    miss('拒绝', '潮汐 Cour $n E02', ResolutionStatus.wrongSeason);
    miss('拒绝', 'Sky Season $n', ResolutionStatus.wrongSeason);
  }
  for (final n in [0, 29, 30, 39, 99, 108]) {
    miss('拒绝', 'Frieren S1E$n', ResolutionStatus.wrongEpisode);
    miss('拒绝', 'Frieren S2E$n', ResolutionStatus.wrongEpisode);
    miss('拒绝', 'Sky E$n', ResolutionStatus.wrongEpisode);
  }
  for (final n in [39, 40, 99]) {
    miss('拒绝', 'Frieren 第$n集', ResolutionStatus.wrongEpisode);
  }
  miss('拒绝', 'Frieren S1 第29集', ResolutionStatus.wrongEpisode);
  miss('拒绝', 'Frieren S2 E11', ResolutionStatus.wrongEpisode);
  miss('拒绝', 'Sky SP 1.5', ResolutionStatus.wrongEpisode);
  miss('拒绝', 'Sky OVA 04', ResolutionStatus.wrongEpisode);
  miss('拒绝', 'Orbit II S1 E02', ResolutionStatus.ambiguous);
  miss('拒绝', 'Sky SP OVA 01', ResolutionStatus.ambiguous);
  miss('拒绝', 'Frieren E01', ResolutionStatus.ambiguous);
  miss('拒绝', 'Unknown S1E1', ResolutionStatus.unmatched);
  return rows;
}
