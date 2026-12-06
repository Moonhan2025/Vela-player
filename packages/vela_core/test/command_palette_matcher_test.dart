import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  const prefix1 = CommandPaletteEntry(
    id: 'one',
    kind: CommandPaletteEntryKind.recentWatch,
    title: 'Vela 开始观看',
  );
  const prefix2 = CommandPaletteEntry(
    id: 'two',
    kind: CommandPaletteEntryKind.qualitySlot,
    title: '画质',
    keywords: ['VELA enhanced'],
    badge: 'S1',
    isActive: true,
  );
  const substring = CommandPaletteEntry(
    id: 'three',
    kind: CommandPaletteEntryKind.controlCenterSection,
    title: '设置',
    subtitle: 'Open Vela control center',
  );
  const fuzzy = CommandPaletteEntry(
    id: 'four',
    kind: CommandPaletteEntryKind.qualitySlot,
    title: 'Video enhancement level A',
  );
  const entries = [substring, fuzzy, prefix2, prefix1];

  test('blank query preserves group and insertion order', () {
    expect(CommandPaletteMatcher.filter(entries, ' \t　'), entries);
    expect(CommandPaletteMatcher.filter([], 'Vela'), isEmpty);
  });

  test('ranks the strongest field and breaks ties by input order', () {
    expect(
      CommandPaletteMatcher.filter(entries, ' VeLa '),
      [prefix2, prefix1, substring, fuzzy],
    );
    expect(CommandPaletteMatcher.filter(entries, 'missing'), isEmpty);
  });

  test('matches CJK and supplementary code points in order', () {
    const exact = CommandPaletteEntry(
      id: 'exact',
      title: '画质',
      kind: CommandPaletteEntryKind.controlCenterSection,
    );
    const subsequence = CommandPaletteEntry(
      id: 'subsequence',
      title: '画面增强质量 🎥 音轨 🎮',
      kind: CommandPaletteEntryKind.controlCenterSection,
    );
    expect(CommandPaletteMatcher.filter([subsequence, exact], '画质'),
        [exact, subsequence]);
    expect(CommandPaletteMatcher.filter([subsequence], '🎥🎮'), [subsequence]);
    expect(CommandPaletteMatcher.filter([subsequence], '🎮🎥'), isEmpty);
  });
}
