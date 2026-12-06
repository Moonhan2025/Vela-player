import 'dart:io';

import 'package:vela_core/vela_core.dart';

/// Reproducible pure-Dart microbenchmarks for `vela_core` hot paths.
///
/// Usage (from `packages/vela_core`):
///   dart run ../../tool/v0103_bench_core.dart
void main() {
  stdout.writeln('=== Vela v0.10.3 Core Benchmarks ===');
  _benchBangumiTitleMatcher();
  _benchCommandPaletteMatcher();
  _benchDanmakuDeduplicator();
}

void _benchBangumiTitleMatcher() {
  final queries = <({String query, int? season})>[
    (query: '葬送的芙莉莲', season: 1),
    (query: 'BanG Dream! It\'s MyGO!!!!!', season: 1),
    (query: 'BanG Dream! Ave Mujica', season: 1),
    (query: '药屋少女的呢喃 第2季', season: 2),
    (query: '鬼灭之刃 柱训练篇', season: null),
    (query: 'Re:从零开始的异世界生活 3rd Season', season: 3),
    (query: '迷宫饭', season: 1),
    (query: '胆大党', season: 1),
    (query: 'GIRLS BAND CRY', season: 1),
    (query: '轻音少女！！', season: 2),
  ];

  final candidates = <BangumiSubjectCandidate>[
    const BangumiSubjectCandidate(
      id: 400602,
      name: '葬送のフリーレン',
      nameCn: '葬送的芙莉莲',
      aliases: ['Sousou no Frieren', 'Frieren: Beyond Journey\'s End'],
    ),
    const BangumiSubjectCandidate(
      id: 428735,
      name: 'BanG Dream! It\'s MyGO!!!!!',
      nameCn: '',
      aliases: ['MyGO!!!!!', '迷途之子!!!!!'],
    ),
    const BangumiSubjectCandidate(
      id: 454684,
      name: 'BanG Dream! Ave Mujica',
      nameCn: '',
      aliases: ['Ave Mujica'],
    ),
    const BangumiSubjectCandidate(
      id: 484761,
      name: '薬屋のひとりごと 第2期',
      nameCn: '药屋少女的呢喃 第二季',
      aliases: ['Kusuriya no Hitorigoto Season 2'],
    ),
    const BangumiSubjectCandidate(
      id: 441628,
      name: '鬼滅の刃 柱稽古編',
      nameCn: '鬼灭之刃 柱训练篇',
      aliases: ['Kimetsu no Yaiba: Hashira Geiko-hen'],
    ),
    const BangumiSubjectCandidate(
      id: 425998,
      name: 'Re:ゼロから始める異世界生活 3rd season',
      nameCn: 'Re：从零开始的异世界生活 第三季',
      aliases: ['Re:Zero kara Hajimeru Isekai Seikatsu 3rd Season'],
    ),
    const BangumiSubjectCandidate(
      id: 395378,
      name: 'ダンジョン飯',
      nameCn: '迷宫饭',
      aliases: ['Dungeon Meshi', 'Delicious in Dungeon'],
    ),
    const BangumiSubjectCandidate(
      id: 467461,
      name: 'ダンダダン',
      nameCn: '胆大党',
      aliases: ['DAN DA DAN', '超自然武装当哒当'],
    ),
    const BangumiSubjectCandidate(
      id: 431767,
      name: 'ガールズバンドクライ',
      nameCn: 'GIRLS BAND CRY',
      aliases: ['哭泣少女乐队', 'GBC'],
    ),
    const BangumiSubjectCandidate(
      id: 3774,
      name: 'けいおん！！',
      nameCn: '轻音少女 第二季',
      aliases: ['K-ON!!', 'K-ON! Season 2'],
    ),
    const BangumiSubjectCandidate(
      id: 999999,
      name: 'BanG Dream! It\'s MyGO!!!!! // BanG Dream! Ave Mujica',
      nameCn: 'MyGO // Mujica',
    ),
    const BangumiSubjectCandidate(
      id: 888888,
      name: 'Random Unrelated Anime OVA',
      nameCn: '无关番剧特别篇',
      aliases: ['Some Alias 1', 'Some Alias 2'],
    ),
  ];

  // Warmup
  var sink = 0.0;
  for (var w = 0; w < 200; w++) {
    for (final q in queries) {
      for (final c in candidates) {
        sink += BangumiTitleMatcher.scoreCandidate(
          cleanQuery: q.query,
          candidate: c,
          querySeasonNumber: q.season,
        );
      }
    }
  }

  const iterations = 1500;
  final totalOps = iterations * queries.length * candidates.length;
  final sw = Stopwatch()..start();
  for (var i = 0; i < iterations; i++) {
    for (final q in queries) {
      for (final c in candidates) {
        sink += BangumiTitleMatcher.scoreCandidate(
          cleanQuery: q.query,
          candidate: c,
          querySeasonNumber: q.season,
        );
      }
    }
  }
  sw.stop();

  final totalUs = sw.elapsedMicroseconds;
  final usPerOp = totalUs / totalOps;
  stdout.writeln(
    'BangumiTitleMatcher.scoreCandidate: '
    'ops=$totalOps total=${(totalUs / 1000).toStringAsFixed(2)} ms '
    'avg=${usPerOp.toStringAsFixed(3)} us/op (sink=${sink.toStringAsFixed(1)})',
  );
}

void _benchCommandPaletteMatcher() {
  final entries = <CommandPaletteEntry>[
    for (var i = 0; i < 32; i++)
      CommandPaletteEntry(
        id: 'recent:file_$i',
        kind: CommandPaletteEntryKind.recentWatch,
        title: '继续观看 · 葬送的芙莉莲 第${(i % 28) + 1}话 [1080P HEVC]',
        subtitle: 'Sousou.no.Frieren.E${(i % 28) + 1}.mkv',
        keywords: const ['续播', '最近观看', 'Frieren'],
      ),
    for (var i = 0; i < 10; i++)
      CommandPaletteEntry(
        id: 'slot:$i',
        kind: CommandPaletteEntryKind.qualitySlot,
        title: '画质槽 S$i',
        subtitle: i == 0 ? '直通原画' : 'AnimeJaNai V3 Preset $i',
        keywords: const ['画质', '槽位', '切换', '超分', 'RIFE'],
        isActive: i == 2,
      ),
    for (var i = 0; i < 10; i++)
      CommandPaletteEntry(
        id: 'section:sec_$i',
        kind: CommandPaletteEntryKind.controlCenterSection,
        title: '设置 · 控制中心板块 $i',
        keywords: const ['播放', '画质', '弹幕', '外观', '快捷键', '更新', '关于'],
      ),
  ];

  const queries = <String>[
    '',
    's2',
    'frieren',
    '画质',
    '设置',
    'sfe2',
    'rife',
    'nomatchxyz',
  ];

  var sink = 0;
  for (var w = 0; w < 300; w++) {
    for (final q in queries) {
      sink += CommandPaletteMatcher.filter(entries, q).length;
    }
  }

  const iterations = 4000;
  final totalOps = iterations * queries.length;
  final sw = Stopwatch()..start();
  for (var i = 0; i < iterations; i++) {
    for (final q in queries) {
      sink += CommandPaletteMatcher.filter(entries, q).length;
    }
  }
  sw.stop();

  final totalUs = sw.elapsedMicroseconds;
  final usPerOp = totalUs / totalOps;
  stdout.writeln(
    'CommandPaletteMatcher.filter (${entries.length} entries): '
    'ops=$totalOps total=${(totalUs / 1000).toStringAsFixed(2)} ms '
    'avg=${usPerOp.toStringAsFixed(3)} us/op (sink=$sink)',
  );
}

void _benchDanmakuDeduplicator() {
  final pool = <DanmakuComment>[];
  const baseTexts = <String>[
    '前方高能！！！',
    '233333333',
    'awsl',
    '泪目了家人们',
    '这段作画也太顶了吧！！',
    '经典名场面打卡',
    '空降成功 01:23',
    '哈哈哈笑死我了',
    'BGM起鸡皮疙瘩了',
    '这波细节拉满',
  ];
  const nearVariants = <String>[
    '前方高能！！',
    '233333',
    'AWSL！',
    '泪目了，家人们',
    '这段作画也太顶了吧',
    '经典名场面打卡！',
    '空降成功01:24',
    '哈哈哈笑死我了~',
    'BGM 起鸡皮疙瘩了！',
    '这波细节拉满。',
  ];

  for (var i = 0; i < 3000; i++) {
    final sourceId = 'src_${i % 3}';
    final baseIdx = i % baseTexts.length;
    final useNear = i % 5 == 1;
    final text = useNear ? nearVariants[baseIdx] : baseTexts[baseIdx];
    pool.add(
      DanmakuComment(
        id: 'c_$i',
        sourceId: sourceId,
        timestamp: Duration(milliseconds: (i ~/ 3) * 120 + (i % 3) * 240),
        text: i % 17 == 0 ? '$text #$i' : text,
        mode: switch (i % 10) {
          0 => DanmakuMode.topFixed,
          9 => DanmakuMode.bottomFixed,
          _ => DanmakuMode.scrollRtl,
        },
        colorArgb: 0xFFFFFFFF,
        isSelf: i % 250 == 0,
      ),
    );
  }

  var sink = 0;
  for (var w = 0; w < 5; w++) {
    sink += DanmakuDeduplicator.deduplicate(pool).comments.length;
  }

  const iterations = 25;
  final swStandard = Stopwatch()..start();
  for (var i = 0; i < iterations; i++) {
    sink += DanmakuDeduplicator.deduplicate(
      pool,
      strength: DanmakuDedupStrength.standard,
    ).comments.length;
  }
  swStandard.stop();

  final swAggressive = Stopwatch()..start();
  for (var i = 0; i < iterations; i++) {
    sink += DanmakuDeduplicator.deduplicate(
      pool,
      strength: DanmakuDedupStrength.aggressive,
    ).comments.length;
  }
  swAggressive.stop();

  stdout.writeln(
    'DanmakuDeduplicator.deduplicate (${pool.length} comments, standard): '
    'ops=$iterations total=${(swStandard.elapsedMicroseconds / 1000).toStringAsFixed(2)} ms '
    'avg=${(swStandard.elapsedMicroseconds / iterations).toStringAsFixed(1)} us/op',
  );
  stdout.writeln(
    'DanmakuDeduplicator.deduplicate (${pool.length} comments, aggressive): '
    'ops=$iterations total=${(swAggressive.elapsedMicroseconds / 1000).toStringAsFixed(2)} ms '
    'avg=${(swAggressive.elapsedMicroseconds / iterations).toStringAsFixed(1)} us/op (sink=$sink)',
  );
}
