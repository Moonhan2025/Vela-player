import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  group('chapter metadata', () {
    test('recognizes short English, Chinese and Japanese OP/ED titles', () {
      const start = Duration(seconds: 30);
      const end = Duration(seconds: 270);
      for (final title in [
        'OP', 'op2', '[Opening]', 'Intro', '片头曲', '片頭曲', 'オープニング',
      ]) {
        expect(
          classifyChapterSegment(title: title, start: start, end: end),
          ChapterSegmentKind.opening,
          reason: title,
        );
      }
      for (final title in [
        'ED', 'Ed1', 'Ending', 'Outro', 'End Credits', '片尾曲', 'エンディング',
      ]) {
        expect(
          classifyChapterSegment(title: title, start: start, end: end),
          ChapterSegmentKind.ending,
          reason: title,
        );
      }
      expect(ChapterSegmentKind.regular.skipButtonLabel, isEmpty);
      expect(ChapterSegmentKind.opening.skipButtonLabel, '跳过片头');
      expect(ChapterSegmentKind.ending.skipButtonLabel, '跳过片尾');
    });

    test('requires a positive duration at or below four minutes', () {
      const start = Duration(seconds: 60);
      for (final end in <Duration?>[
        start,
        Duration.zero,
        const Duration(seconds: 300, microseconds: 1),
        null,
      ]) {
        expect(
          classifyChapterSegment(title: 'Opening', start: start, end: end),
          ChapterSegmentKind.regular,
        );
      }
      expect(
        classifyChapterSegment(
          title: 'ED2',
          start: start,
          mediaDuration: const Duration(seconds: 300),
        ),
        ChapterSegmentKind.ending,
      );
      expect(
        classifyChapterSegment(
          title: 'Opening',
          start: start,
          mediaDuration: const Duration(seconds: 300),
        ),
        ChapterSegmentKind.regular,
      );
    });

    test('filters misleading chapter titles', () {
      for (final title in [
        'Open',
        'Episode 1',
        'Opening Episode',
        'Preview: ED',
        'Next: OP2',
        'Part A / Opening',
        'Intro (Part B)',
        'reopening',
        'credited',
      ]) {
        expect(
          classifyChapterSegment(
            title: title,
            start: Duration.zero,
            end: const Duration(seconds: 90),
          ),
          ChapterSegmentKind.regular,
          reason: title,
        );
      }
    });

    test('sorts valid starts, preserves mpv indices and infers adjacent ends',
        () {
      final chapters = parseMpvChapterList('''
        [
          {"time": 90.5, "title": "Main"},
          {"time": -1, "title": "Discard"},
          {"time": 0, "title": " OP1 "},
          {"time": "NaN"},
          {"time": 1e309},
          null,
          {"time": 1300, "title": "ED"}
        ]
        ''', mediaDuration: const Duration(seconds: 1390));
      expect(chapters, const [
        MediaChapter(
          index: 2,
          title: 'OP1',
          start: Duration.zero,
          end: Duration(seconds: 90, milliseconds: 500),
          kind: ChapterSegmentKind.opening,
        ),
        MediaChapter(
          index: 0,
          title: 'Main',
          start: Duration(seconds: 90, milliseconds: 500),
          end: Duration(seconds: 1300),
        ),
        MediaChapter(
          index: 6,
          title: 'ED',
          start: Duration(seconds: 1300),
          end: Duration(seconds: 1390),
          kind: ChapterSegmentKind.ending,
        ),
      ]);
      expect(
        findActiveChapter(chapters, const Duration(seconds: 90, milliseconds: 500)),
        chapters[1],
      );
      expect(
        findActiveChapter(chapters, const Duration(microseconds: -1)),
        isNull,
      );
      for (final raw in [null, '', '[', '{}', '[]', '[{"time":null}]']) {
        expect(parseMpvChapterList(raw), isEmpty);
      }
    });

    test('suggests only current, skippable, undismissed chapters', () {
      const duration = Duration(seconds: 280);
      final chapters = parseMpvChapterList(
        '[{"time":10,"title":"OP"},{"time":100},{"time":200,"title":"ED"}]',
        mediaDuration: duration,
      );
      ChapterSkipSuggestion? suggest(
        int position, {
        Set<int> dismissed = const {},
        Duration? mediaDuration = duration,
      }) => findActiveSkipSuggestion(
        chapters: chapters,
        position: Duration(seconds: position),
        mediaDuration: mediaDuration,
        dismissedChapterIndices: dismissed,
      );
      expect(suggest(9), isNull);
      expect(suggest(10)?.label, '跳过片头');
      expect(suggest(10)?.targetPosition, const Duration(seconds: 100));
      expect(suggest(10, dismissed: {0}), isNull);
      expect(suggest(100), isNull);
      expect(suggest(200)?.label, '跳过片尾');
      expect(suggest(200)?.targetPosition, duration);
      expect(suggest(200, mediaDuration: null)?.targetPosition, duration);
      expect(suggest(280), isNull);
    });

    test('P1 audit: a skip cannot seek past the next chapter start', () {
      final chapters = parseMpvChapterList(
        '[{"time":0,"title":"OP","end":120},{"time":90,"title":"Main"}]',
      );
      final suggestion = findActiveSkipSuggestion(
        chapters: chapters,
        position: const Duration(seconds: 40),
      );
      expect(suggestion?.targetPosition, const Duration(seconds: 90));
    });

    test('P1 audit: the known media end closes the final chapter interval', () {
      const duration = Duration(seconds: 160);
      final chapters = parseMpvChapterList(
        '[{"time":0},{"time":100,"title":"ED"}]',
        mediaDuration: duration,
      );
      expect(findActiveChapter(chapters, duration), isNull);
      final suggestion = findActiveSkipSuggestion(
        chapters: chapters,
        position: const Duration(seconds: 125),
      );
      expect(suggestion?.targetPosition, duration);
    });

    test('P1 audit: a finite timestamp outside Duration range is discarded', () {
      final chapters = parseMpvChapterList(
        '[{"time":0,"title":"Main"},{"time":1e20,"title":"Invalid"}]',
      );
      expect(chapters.map((chapter) => chapter.title), ['Main']);
      expect(chapters.single.end, isNull);
    });

    test('P1 audit: localized preview labels override ED tokens', () {
      for (final title in ['预告 / ED2', '預告：ED2', '予告 (ED2)']) {
        expect(
          classifyChapterSegment(
            title: title,
            start: Duration.zero,
            end: const Duration(seconds: 30),
          ),
          ChapterSegmentKind.regular,
          reason: title,
        );
      }
    });
  });

  group('HoldCompareStateMachine', () {
    const machine = HoldCompareStateMachine();
    const initial = HoldCompareState.initial;
    final epoch = DateTime.utc(2026);
    DateTime at(int milliseconds) =>
        epoch.add(Duration(milliseconds: milliseconds));

    test('S0 and short taps leave the player silent', () {
      final original = machine.onKeyDown(initial, activeSlotIndex: 0, now: epoch);
      expect(original.state, same(initial));
      expect(original.scheduleTimerDelay, isNull);
      expect(original.command, HoldCompareCommand.none);

      final press = machine.onKeyDown(initial, activeSlotIndex: 2, now: epoch);
      expect(press.state.phase, HoldComparePhase.pendingPress);
      expect(press.state.savedSlotIndex, 2);
      expect(press.scheduleTimerDelay, kHoldCompareDebounce);
      expect(press.command, HoldCompareCommand.none);
      final early = machine.onTimerFired(press.state, now: at(149));
      expect(early.state, same(press.state));
      expect(early.command, HoldCompareCommand.none);
      final released = machine.onKeyUp(press.state, now: at(149));
      expect(released.state, same(initial));
      expect(released.command, HoldCompareCommand.none);
      final stale = machine.onTimerFired(released.state, now: at(150));
      expect(stale.command, HoldCompareCommand.none);
    });

    test('debounces both edges and ignores repeated keydowns and keyups', () {
      final press = machine.onKeyDown(initial, activeSlotIndex: 3, now: epoch);
      final repeat = machine.onKeyDown(press.state, activeSlotIndex: 3, now: at(80));
      expect(repeat.state, same(press.state));
      expect(repeat.scheduleTimerDelay, isNull);

      final compare = machine.onTimerFired(repeat.state, now: at(150));
      expect(compare.state.phase, HoldComparePhase.comparingOriginal);
      expect(compare.state.isComparing, isTrue);
      expect(compare.command, HoldCompareCommand.switchToOriginal);
      expect(compare.targetSlotIndex, 0);
      final repeatInS0 =
          machine.onKeyDown(compare.state, activeSlotIndex: 0, now: at(151));
      expect(repeatInS0.state, same(compare.state));
      expect(repeatInS0.command, HoldCompareCommand.none);

      final released = machine.onKeyUp(compare.state, now: at(500));
      expect(released.state.phase, HoldComparePhase.pendingRelease);
      expect(released.state.isComparing, isTrue);
      expect(released.scheduleTimerDelay, kHoldCompareDebounce);
      expect(machine.onKeyUp(released.state, now: at(520)).state,
          same(released.state));
      expect(machine.onTimerFired(released.state, now: at(649)).command,
          HoldCompareCommand.none);
      final restored = machine.onTimerFired(released.state, now: at(650));
      expect(restored.command, HoldCompareCommand.restoreSlot);
      expect(restored.targetSlotIndex, 3);
      expect(restored.state, same(initial));
    });

    test('press during release in S0 cancels restoration until next release',
        () {
      final press = machine.onKeyDown(initial, activeSlotIndex: 2, now: epoch);
      final compare = machine.onTimerFired(press.state, now: at(150));
      final release = machine.onKeyUp(compare.state, now: at(500));
      final resumed =
          machine.onKeyDown(release.state, activeSlotIndex: 0, now: at(540));
      expect(resumed.state.phase, HoldComparePhase.comparingOriginal);
      expect(resumed.state.savedSlotIndex, 2);
      expect(resumed.command, HoldCompareCommand.none);
      expect(resumed.scheduleTimerDelay, isNull);
      expect(machine.onTimerFired(resumed.state, now: at(650)).command,
          HoldCompareCommand.none);
      final secondRelease = machine.onKeyUp(resumed.state, now: at(700));
      final restored = machine.onTimerFired(secondRelease.state, now: at(850));
      expect(restored.command, HoldCompareCommand.restoreSlot);
      expect(restored.targetSlotIndex, 2);
    });

    test('force cancel drops a pending press and restores active comparisons',
        () {
      final press = machine.onKeyDown(initial, activeSlotIndex: 7, now: epoch);
      final discarded = machine.onForceCancel(press.state);
      expect(discarded.state, same(initial));
      expect(discarded.command, HoldCompareCommand.none);
      final compare = machine.onTimerFired(press.state, now: at(150));
      final release = machine.onKeyUp(compare.state, now: at(500));
      for (final state in [compare.state, release.state]) {
        final canceled = machine.onForceCancel(state);
        expect(canceled.state, same(initial));
        expect(canceled.command, HoldCompareCommand.restoreSlot);
        expect(canceled.targetSlotIndex, 7);
        expect(canceled.scheduleTimerDelay, isNull);
        expect(machine.onForceCancel(canceled.state).command,
            HoldCompareCommand.none);
      }
    });

    test('P1 audit: an early release timer requests the remaining delay', () {
      final press = machine.onKeyDown(initial, activeSlotIndex: 2, now: epoch);
      final compare = machine.onTimerFired(press.state, now: at(150));
      final release = machine.onKeyUp(compare.state, now: at(500));
      final early = machine.onTimerFired(release.state, now: at(645));
      expect(early.state, same(release.state));
      expect(early.command, HoldCompareCommand.none);
      expect(early.scheduleTimerDelay, const Duration(milliseconds: 5));
      final restored = machine.onTimerFired(early.state, now: at(650));
      expect(restored.command, HoldCompareCommand.restoreSlot);
      expect(restored.targetSlotIndex, 2);
    });
  });
}
