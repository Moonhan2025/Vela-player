import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

DanmakuComment _comment(
  String id,
  int ms,
  String text, {
  String sourceId = 'src_a',
  DanmakuMode mode = DanmakuMode.scrollRtl,
  bool isSelf = false,
}) {
  return DanmakuComment(
    id: id,
    sourceId: sourceId,
    timestamp: Duration(milliseconds: ms),
    text: text,
    mode: mode,
    colorArgb: 0xFFFFFFFF,
    isSelf: isSelf,
  );
}

void main() {
  group('BangumiTitleMatcher reverse-audit boundaries', () {
    test('handles empty, whitespace, and punctuation-only queries safely', () {
      const candidate = BangumiSubjectCandidate(
        id: 400602,
        name: '葬送のフリーレン',
        nameCn: '葬送的芙莉莲',
        aliases: ['Sousou no Frieren'],
      );
      for (final query in ['', '   ', '　　', '！！！？？？', '---...']) {
        expect(
          BangumiTitleMatcher.scoreCandidate(
            cleanQuery: query,
            candidate: candidate,
          ),
          0.0,
          reason: 'query="$query"',
        );
      }
      expect(BangumiTitleMatcher.isMergedTitle('A ／／ B'), isTrue);
      expect(BangumiTitleMatcher.isMergedTitle('A /／ B'), isTrue);
      expect(BangumiTitleMatcher.isMergedTitle('A / B'), isFalse);
    });

    test('preserves exact scoring for fullwidth, bangs, and season suffixes', () {
      const mygo = BangumiSubjectCandidate(
        id: 428735,
        name: "BanG Dream! It's MyGO!!!!!",
        nameCn: '',
        aliases: ['迷途之子!!!!!'],
      );
      final score = BangumiTitleMatcher.scoreCandidate(
        cleanQuery: 'ＢａｎＧ　Ｄｒｅａｍ！ It’s MyGO！！！',
        candidate: mygo,
      );
      expect(score, greaterThanOrEqualTo(0.95));

      const s2 = BangumiSubjectCandidate(
        id: 484761,
        name: '薬屋のひとりごと 第2期',
        nameCn: '药屋少女的呢喃 第二季',
      );
      expect(
        BangumiTitleMatcher.scoreCandidate(
          cleanQuery: '药屋少女的呢喃',
          candidate: s2,
          querySeasonNumber: 2,
        ),
        greaterThanOrEqualTo(0.78),
      );
      expect(
        BangumiTitleMatcher.scoreCandidate(
          cleanQuery: '药屋少女的呢喃',
          candidate: s2,
          querySeasonNumber: 1,
        ),
        lessThan(0.78),
      );
    });
  });

  group('CommandPaletteMatcher reverse-audit boundaries', () {
    test('handles blank, Unicode supplementary pairs, and tie-break order', () {
      const entries = <CommandPaletteEntry>[
        CommandPaletteEntry(
          id: 'sub',
          kind: CommandPaletteEntryKind.controlCenterSection,
          title: '画面 🎥 质量 🎮',
          keywords: ['HDR'],
        ),
        CommandPaletteEntry(
          id: 'exact',
          kind: CommandPaletteEntryKind.qualitySlot,
          title: '🎥🎮',
        ),
        CommandPaletteEntry(
          id: 'contains',
          kind: CommandPaletteEntryKind.recentWatch,
          title: '最近 · 🎥🎮 测试',
        ),
      ];

      expect(CommandPaletteMatcher.filter(entries, ''), hasLength(3));
      expect(CommandPaletteMatcher.filter(entries, '  　 '), hasLength(3));
      expect(
        CommandPaletteMatcher.filter(entries, '🎥🎮').map((e) => e.id).toList(),
        ['exact', 'contains', 'sub'],
      );
      expect(CommandPaletteMatcher.filter(entries, '🎮🎥'), isEmpty);
      expect(
        CommandPaletteMatcher.filter(entries, 'hdr').map((e) => e.id).toList(),
        ['sub'],
      );
    });
  });

  group('DanmakuDeduplicator reverse-audit boundaries', () {
    test('handles punctuation-only, slang, emoji, and out-of-order inputs', () {
      final input = <DanmakuComment>[
        _comment('late', 3000, '哈哈哈', sourceId: 's2'),
        _comment('punct-1', 1000, '！！！', sourceId: 's1'),
        _comment('punct-2', 1100, '！！！', sourceId: 's1'),
        _comment('slang-1', 1500, '233333', sourceId: 's1'),
        _comment('slang-2', 2000, '２３３３', sourceId: 's2'),
        _comment('slang-6a', 2200, '666666', sourceId: 's1'),
        _comment('slang-6b', 2500, '6666', sourceId: 's2'),
        _comment('early', 1200, '哈哈哈哈哈！！！', sourceId: 's1'),
        _comment('emoji-1', 4000, '🔥🔥🔥好顶', sourceId: 's1'),
        _comment('emoji-2', 4500, '🔥🔥好顶！', sourceId: 's2'),
        _comment('self-1', 1200, '哈哈哈哈哈', sourceId: 'user_local', isSelf: true),
      ];

      final res = DanmakuDeduplicator.deduplicate(
        input,
        strength: DanmakuDedupStrength.standard,
      );

      // Punctuation-only exact duplicate merges via Layer 1, never via empty nearKey.
      expect(res.comments.where((c) => c.id == 'punct-1'), hasLength(1));
      expect(res.comments.where((c) => c.id == 'punct-2'), isEmpty);
      // Out-of-order 'early' becomes representative and absorbs 'late'.
      expect(res.mergeCountsById['early'], 2);
      expect(res.mergeCountsById['slang-1'], 2);
      expect(res.mergeCountsById['slang-6a'], 2);
      expect(res.mergeCountsById['emoji-1'], 2);
      // Self comment is never merged away and never absorbs external comments.
      expect(res.comments.where((c) => c.isSelf).single.id, 'self-1');
      expect(res.mergeCountsById.containsKey('self-1'), isFalse);
    });
  });
}
