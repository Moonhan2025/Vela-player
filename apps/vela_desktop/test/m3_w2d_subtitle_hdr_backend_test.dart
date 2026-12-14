import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/audio_coordinator.dart';
import 'package:vela_desktop/src/app/track_presentation_coordinator.dart';
import 'package:vela_desktop/src/playback/libmpv_plan_b_player_backend.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

import 'control_center_ui_test.dart' show ControlCenterFakeSurfaceHost;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('M3 W2D DisplayHdrStateProvider on LibmpvPlanBPlayerBackend', () {
    test(
      'starts unknown, publishes SDR -> HDR -> SDR -> unknown from DXGI with single query per refresh, and keeps target-peak=auto',
      () async {
        final host = _FakeDisplayColorHost();
        final backend = _TestPlanBBackend(surfaceHost: host);
        final emissions = <DisplayHdrState>[];
        final sub = backend.displayHdrStateStream.listen(emissions.add);
        addTearDown(() async {
          await sub.cancel();
          await backend.dispose();
        });

        expect(backend.displayHdrState, DisplayHdrState.unknown);

        host.nextHdrReply = () => false;
        await backend.bindTargetPeak(
          PlayerBackendConfig.windowsPlanB(),
          (_, _) async {},
        );
        expect(backend.displayHdrState, DisplayHdrState.sdr);
        expect(host.queryCount, 1);
        expect(backend.writes.last, ('target-peak', 'auto'));

        // Repeated SDR refresh (e.g., VO reconfiguration) emits nothing extra.
        await backend.refreshTargetPeak();
        expect(host.queryCount, 2);
        expect(emissions, [DisplayHdrState.sdr]);

        // Transition SDR -> HDR via displayChanges event.
        host.nextHdrReply = () => true;
        host.emitDisplayChange();
        await pumpEventQueue();
        expect(backend.displayHdrState, DisplayHdrState.hdr);
        expect(host.queryCount, 3);
        expect(backend.writes.last, ('target-peak', 'auto'));

        // Transition HDR -> SDR.
        host.nextHdrReply = () => false;
        await backend.refreshTargetPeak();
        expect(backend.displayHdrState, DisplayHdrState.sdr);
        expect(host.queryCount, 4);

        // Query failure / unknown color space -> unknown.
        host.nextHdrReply = () => throw StateError('dxgi unavailable');
        await backend.refreshTargetPeak();
        expect(backend.displayHdrState, DisplayHdrState.unknown);
        expect(host.queryCount, 5);
        expect(backend.writes.every((w) => w.$1 == 'target-peak' && w.$2 == 'auto'), isTrue);

        expect(emissions, const [
          DisplayHdrState.sdr,
          DisplayHdrState.hdr,
          DisplayHdrState.sdr,
          DisplayHdrState.unknown,
        ]);
      },
    );

    test(
      'out-of-order _peakRevision reply never overwrites newer DisplayHdrState',
      () async {
        final host = _FakeDisplayColorHost();
        final backend = _TestPlanBBackend(surfaceHost: host);
        final emissions = <DisplayHdrState>[];
        final sub = backend.displayHdrStateStream.listen(emissions.add);
        addTearDown(() async {
          await sub.cancel();
          await backend.dispose();
        });

        host.nextHdrReply = () => false;
        await backend.bindTargetPeak(
          PlayerBackendConfig.windowsPlanB(),
          (_, _) async {},
        );
        expect(backend.displayHdrState, DisplayHdrState.sdr);

        final slowSdrCompleter = Completer<bool?>();
        host.nextHdrReply = () => slowSdrCompleter.future;
        final staleRefresh = backend.refreshTargetPeak();
        await pumpEventQueue();

        host.nextHdrReply = () => true;
        await backend.refreshTargetPeak();
        expect(backend.displayHdrState, DisplayHdrState.hdr);

        slowSdrCompleter.complete(false);
        await staleRefresh;

        expect(backend.displayHdrState, DisplayHdrState.hdr);
        expect(emissions, const [DisplayHdrState.sdr, DisplayHdrState.hdr]);
      },
    );

    test('dispose closes displayHdrStateStream cleanly', () async {
      final host = _FakeDisplayColorHost();
      final backend = _TestPlanBBackend(surfaceHost: host);
      var closed = false;
      final sub = backend.displayHdrStateStream.listen(
        (_) {},
        onDone: () => closed = true,
      );
      addTearDown(sub.cancel);

      await backend.dispose();
      await pumpEventQueue();
      expect(closed, isTrue);
    });
  });

  group('M3 W2D SubtitleAvoidanceControl on LibmpvPlanBPlayerBackend', () {
    test(
      'caches option-info/sub-margin-y-offset/type probe, verifies readback on margin props, handles unsupported secondary cleanly, and never writes sub-ass-override',
      () async {
        final backend = _TestPlanBBackend(
          surfaceHost: ControlCenterFakeSurfaceHost(),
          initialProperties: {
            'sub-margin-y': '22',
            'sub-margin-y-offset': '0',
            'option-info/sub-margin-y-offset/type': 'int',
            'sub-text': 'Plain line',
            'secondary-sub-text': r'{\pos(10,20)}Top',
          },
        );
        addTearDown(backend.dispose);

        expect(await backend.supportsSubtitleMarginOffset(), isTrue);
        expect(await backend.supportsSubtitleMarginOffset(), isTrue);
        expect(
          backend.reads.where((k) => k == 'option-info/sub-margin-y-offset/type'),
          hasLength(1),
        );

        expect(await backend.readSubtitleMarginY(secondary: false), 22);
        await backend.writeSubtitleMarginY(secondary: false, value: 48);
        expect(backend.properties['sub-margin-y'], '48');
        expect(backend.reads, contains('sub-margin-y'));

        await backend.writeSubtitleMarginYOffset(secondary: false, value: 64);
        expect(backend.properties['sub-margin-y-offset'], '64');
        expect(await backend.readSubtitleMarginYOffset(secondary: false), 64);

        // Secondary margin properties are unsupported -> null / silent no-op.
        expect(await backend.readSubtitleMarginY(secondary: true), isNull);
        expect(await backend.readSubtitleMarginYOffset(secondary: true), isNull);
        final writesBeforeSecondary = backend.writes.length;
        await backend.writeSubtitleMarginY(secondary: true, value: 88);
        await backend.writeSubtitleMarginYOffset(secondary: true, value: 88);
        expect(backend.writes.length, writesBeforeSecondary);
        expect(backend.properties.containsKey('sub-pos'), isFalse);
        expect(backend.properties.containsKey('sub-ass-override'), isFalse);

        expect(await backend.readActiveSubtitleText(secondary: false), 'Plain line');
        expect(
          await backend.readActiveSubtitleText(secondary: true),
          r'{\pos(10,20)}Top',
        );
      },
    );

    test(
      'readback failure throws StateError on supported margin property and readActiveSubtitleText swallows exceptions',
      () async {
        final backend = _TestPlanBBackend(
          surfaceHost: ControlCenterFakeSurfaceHost(),
          rejectWritesFor: const {'sub-margin-y'},
          throwOnReadsFor: const {'sub-text', 'secondary-sub-text'},
          initialProperties: const {'sub-margin-y': '22'},
        );
        addTearDown(backend.dispose);

        expect(await backend.supportsSubtitleMarginOffset(), isFalse);
        await expectLater(
          () => backend.writeSubtitleMarginY(secondary: false, value: 90),
          throwsStateError,
        );
        expect(await backend.readActiveSubtitleText(secondary: false), isNull);
        expect(await backend.readActiveSubtitleText(secondary: true), isNull);
      },
    );
  });

  group('M3 W2D TrackPresentationCoordinator Ruling 2A Subtitle Avoidance', () {
    late _TestPlanBBackend backend;
    late _Harness harness;

    setUp(() {
      backend = _TestPlanBBackend(
        surfaceHost: ControlCenterFakeSurfaceHost(),
        initialProperties: <String, String>{
          'sid': '1',
          'sub-margin-y': '22',
          'sub-margin-y-offset': '0',
          'option-info/sub-margin-y-offset/type': 'int',
          'sub-pos': '100',
        },
      );
      harness = _Harness(backend: backend);
    });

    tearDown(() async {
      harness.dispose();
      await backend.dispose();
    });

    test(
      'preferred offset mode: safe srt/subrip/webvtt shifts only remaining gap without mutating user sub-margin-y baseline, handles height updates, and restores to 0',
      () async {
        for (final codec in ['srt', 'subrip', 'webvtt', 'vtt', 's_text/utf8']) {
          backend.properties['sub-margin-y'] = '30';
          backend.properties['sub-margin-y-offset'] = '0';
          backend.setTracks([
            TrackInfo(
              id: '1',
              type: TrackType.subtitle,
              codec: codec,
              isSelected: true,
            ),
          ]);
          backend.properties['sub-text'] = 'Normal dialogue';

          // occluded 80 + safeGap 12 - baseline 30 = 62.
          await harness.coordinator.setOsdSubtitleOcclusion(
            visible: true,
            occludedHeightPx: 80,
            generation: harness.generation,
          );
          expect(backend.properties['sub-margin-y-offset'], '62', reason: codec);
          expect(backend.properties['sub-margin-y'], '30', reason: codec);

          // Repeated identical call is idempotent without redundant writes.
          final writeCountAfterApply = backend.writes.length;
          await harness.coordinator.setOsdSubtitleOcclusion(
            visible: true,
            occludedHeightPx: 80,
            generation: harness.generation,
          );
          expect(backend.writes.length, writeCountAfterApply, reason: codec);

          // Height grows 80 -> 110 => 110 + 12 - 30 = 92 (no double-stacking).
          await harness.coordinator.setOsdSubtitleOcclusion(
            visible: true,
            occludedHeightPx: 110,
            generation: harness.generation,
          );
          expect(backend.properties['sub-margin-y-offset'], '92', reason: codec);
          expect(backend.properties['sub-margin-y'], '30', reason: codec);

          // Height shrinks below baseline clearances (10 + 12 = 22 <= 30) => 0.
          await harness.coordinator.setOsdSubtitleOcclusion(
            visible: true,
            occludedHeightPx: 10,
            generation: harness.generation,
          );
          expect(backend.properties['sub-margin-y-offset'], '0', reason: codec);

          // Re-open then hide restores offset cleanly to 0.
          await harness.coordinator.setOsdSubtitleOcclusion(
            visible: true,
            occludedHeightPx: 90,
            generation: harness.generation,
          );
          expect(backend.properties['sub-margin-y-offset'], '72', reason: codec);
          await harness.coordinator.setOsdSubtitleOcclusion(
            visible: false,
            occludedHeightPx: 0,
            generation: harness.generation,
          );
          expect(backend.properties['sub-margin-y-offset'], '0', reason: codec);
          expect(backend.properties['sub-margin-y'], '30', reason: codec);
          expect(backend.writes.any((w) => w.$1 == 'sub-ass-override'), isFalse);
        }
      },
    );

    test(
      'fallback sub-margin-y mode (no sub-margin-y-offset): captures baseline once, prevents double-stacking across updates, and restores exact baseline',
      () async {
        backend.properties.remove('option-info/sub-margin-y-offset/type');
        backend.properties.remove('sub-margin-y-offset');
        backend.properties['sub-margin-y'] = '20';
        backend.setTracks(const [
          TrackInfo(
            id: '1',
            type: TrackType.subtitle,
            codec: 'subrip',
            isSelected: true,
          ),
        ]);
        backend.properties['sub-text'] = 'Bottom line';

        // 80 + 12 - 20 = 72 => target 20 + 72 = 92.
        await harness.coordinator.setOsdSubtitleOcclusion(
          visible: true,
          occludedHeightPx: 80,
          generation: harness.generation,
        );
        expect(backend.properties['sub-margin-y'], '92');

        // Height grows 80 -> 120 => still uses baseline 20 (120 + 12 - 20 = 112 => 132).
        await harness.coordinator.setOsdSubtitleOcclusion(
          visible: true,
          occludedHeightPx: 120,
          generation: harness.generation,
        );
        expect(backend.properties['sub-margin-y'], '132');

        // Hide restores exact baseline 20.
        await harness.coordinator.setOsdSubtitleOcclusion(
          visible: false,
          occludedHeightPx: 0,
          generation: harness.generation,
        );
        expect(backend.properties['sub-margin-y'], '20');
        expect(backend.writes.any((w) => w.$1 == 'sub-ass-override'), isFalse);
      },
    );

    test(
      'strict 2A skips ASS/SSA, PGS/VobSub, unknown codecs, and positioned tags with zero margin/sub-ass-override writes',
      () async {
        backend.properties.remove('option-info/sub-margin-y-offset/type');
        backend.properties['sub-margin-y'] = '22';
        backend.properties['sub-text'] = 'Plain dialogue line without override tags';

        for (final codec in <String?>[
          'ass',
          'ssa',
          'substation',
          's_text/ass',
          'hdmv_pgs_subtitle',
          'pgs',
          'vobsub',
          'dvd_subtitle',
          'unknown',
          'custom_bitmap',
          null,
        ]) {
          backend.writes.clear();
          backend.setTracks([
            TrackInfo(
              id: '1',
              type: TrackType.subtitle,
              codec: codec,
              isSelected: true,
            ),
          ]);
          await harness.coordinator.setOsdSubtitleOcclusion(
            visible: true,
            occludedHeightPx: 90,
            generation: harness.generation,
          );
          expect(backend.writes, isEmpty, reason: 'codec=$codec');
          expect(backend.properties['sub-margin-y'], '22', reason: 'codec=$codec');
        }

        // Plaintext subrip with inline \pos / \move / \an tags must also skip.
        for (final text in const [
          r'{\pos(320,100)}Top title',
          r'{\move(0,0,50,50)}Moving caption',
          r'{\an8}Top aligned',
        ]) {
          backend.writes.clear();
          backend.setTracks(const [
            TrackInfo(
              id: '1',
              type: TrackType.subtitle,
              codec: 'subrip',
              isSelected: true,
            ),
          ]);
          backend.properties['sub-text'] = text;
          await harness.coordinator.setOsdSubtitleOcclusion(
            visible: true,
            occludedHeightPx: 90,
            generation: harness.generation,
          );
          expect(backend.writes, isEmpty, reason: 'text=$text');
          expect(backend.properties['sub-margin-y'], '22', reason: 'text=$text');
        }
      },
    );

    test(
      'primary and secondary tracks evaluate independently (mixed SRT + ASS and ASS + SRT)',
      () async {
        backend.properties['option-info/secondary-sub-margin-y-offset/type'] = 'int';
        backend.properties['secondary-sub-margin-y-offset'] = '0';
        backend.properties['secondary-sub-margin-y'] = '16';
        backend.properties['option-info/secondary-sub-margin-y/type'] = 'int';
        backend.properties['sub-text'] = 'Primary plain';
        backend.properties['secondary-sub-text'] = 'Secondary plain';

        // Case A: primary subrip + secondary ass -> only primary shifts.
        backend.setTracks(const [
          TrackInfo(id: '1', type: TrackType.subtitle, codec: 'subrip', isSelected: true),
          TrackInfo(id: '2', type: TrackType.subtitle, codec: 'ass'),
        ]);
        await harness.coordinator.setSecondarySubtitleTrack('2');
        backend.writes.clear();
        await harness.coordinator.setOsdSubtitleOcclusion(
          visible: true,
          occludedHeightPx: 80,
          generation: harness.generation,
        );
        expect(backend.properties['sub-margin-y-offset'], '70'); // 80+12-22
        expect(backend.properties['secondary-sub-margin-y-offset'], '0');
        expect(
          backend.writes.where((w) => w.$1.startsWith('secondary-sub-margin')),
          isEmpty,
        );

        // Case B: switch primary to ASS (2) and secondary to SRT (3) -> primary restores, only secondary shifts.
        backend.setTracks(const [
          TrackInfo(id: '2', type: TrackType.subtitle, codec: 'ass', isSelected: true),
          TrackInfo(id: '3', type: TrackType.subtitle, codec: 'webvtt'),
        ]);
        await harness.coordinator.selectTrack(TrackType.subtitle, '2');
        await harness.coordinator.setSecondarySubtitleTrack('3');
        await harness.coordinator.setOsdSubtitleOcclusion(
          visible: true,
          occludedHeightPx: 80,
          generation: harness.generation,
        );
        expect(backend.properties['sub-margin-y-offset'], '0');
        expect(backend.properties['secondary-sub-margin-y-offset'], '76'); // 80+12-16

        // Switch secondary to PGS -> secondary cleanly restores to 0.
        backend.setTracks(const [
          TrackInfo(id: '2', type: TrackType.subtitle, codec: 'ass', isSelected: true),
          TrackInfo(id: '4', type: TrackType.subtitle, codec: 'hdmv_pgs_subtitle'),
        ]);
        await harness.coordinator.setSecondarySubtitleTrack('4');
        expect(backend.properties['secondary-sub-margin-y-offset'], '0');
      },
    );

    test(
      'preserves manual user adjustments during expanded OSD (setSubtitleVerticalPos and external margin updates never snap back to stale baseline)',
      () async {
        backend.properties.remove('option-info/sub-margin-y-offset/type');
        backend.properties['sub-margin-y'] = '20';
        backend.setTracks(const [
          TrackInfo(id: '1', type: TrackType.subtitle, codec: 'subrip', isSelected: true),
        ]);
        backend.properties['sub-text'] = 'Dialogue';

        // 1. Expand OSD: shifts 20 -> 92 (80 + 12).
        await harness.coordinator.setOsdSubtitleOcclusion(
          visible: true,
          occludedHeightPx: 80,
          generation: harness.generation,
        );
        expect(backend.properties['sub-margin-y'], '92');

        // 2. User adjusts sub-pos via setSubtitleVerticalPos(85) AND adjusts margin externally to 55.
        backend.properties['sub-margin-y'] = '55';
        await harness.coordinator.setSubtitleVerticalPos(85);
        expect(backend.properties['sub-pos'], '85');
        // Recomputes from latest baseline 55: 55 + (80 + 12 - 55) = 92.
        expect(backend.properties['sub-margin-y'], '92');

        // 3. Hide OSD: restores 55 (latest baseline), NOT stale 20, and keeps sub-pos = 85!
        await harness.coordinator.setOsdSubtitleOcclusion(
          visible: false,
          occludedHeightPx: 0,
          generation: harness.generation,
        );
        expect(backend.properties['sub-margin-y'], '55');
        expect(backend.properties['sub-pos'], '85');

        // 4. Re-open OSD, then externally raise margin to 140 (already above OSD) and hide directly:
        // must NOT overwrite 140 back to 55!
        await harness.coordinator.setOsdSubtitleOcclusion(
          visible: true,
          occludedHeightPx: 80,
          generation: harness.generation,
        );
        expect(backend.properties['sub-margin-y'], '92');
        backend.properties['sub-margin-y'] = '140';
        await harness.coordinator.setOsdSubtitleOcclusion(
          visible: false,
          occludedHeightPx: 0,
          generation: harness.generation,
        );
        expect(backend.properties['sub-margin-y'], '140');
      },
    );

    test(
      'cleanly restores baseline on track switch, episode switch (prepareSubtitlePresentation), clearPresentation, toggle OFF, and dispose',
      () async {
        backend.setTracks(const [
          TrackInfo(id: '1', type: TrackType.subtitle, codec: 'subrip', isSelected: true),
          TrackInfo(id: '2', type: TrackType.subtitle, codec: 'ass'),
        ]);
        backend.properties['sub-text'] = 'Line';

        // Track switch safe -> ASS -> safe -> no.
        await harness.coordinator.setOsdSubtitleOcclusion(
          visible: true,
          occludedHeightPx: 90,
          generation: harness.generation,
        );
        expect(backend.properties['sub-margin-y-offset'], '80'); // 90+12-22

        await harness.coordinator.selectTrack(TrackType.subtitle, '2');
        expect(backend.properties['sub-margin-y-offset'], '0');

        backend.setTracks(const [
          TrackInfo(id: '1', type: TrackType.subtitle, codec: 'subrip'),
          TrackInfo(id: '2', type: TrackType.subtitle, codec: 'ass', isSelected: true),
        ]);
        await harness.coordinator.selectTrack(TrackType.subtitle, '1');
        expect(backend.properties['sub-margin-y-offset'], '80');

        await harness.coordinator.selectTrack(TrackType.subtitle, 'no');
        expect(backend.properties['sub-margin-y-offset'], '0');

        // Toggle OFF restores immediately; toggle ON re-applies while OSD open.
        await harness.coordinator.selectTrack(TrackType.subtitle, '1');
        expect(backend.properties['sub-margin-y-offset'], '80');
        await harness.coordinator.setOsdSubtitleAvoidanceEnabled(false);
        expect(backend.properties['sub-margin-y-offset'], '0');
        await harness.coordinator.setOsdSubtitleAvoidanceEnabled(true);
        expect(backend.properties['sub-margin-y-offset'], '80');

        // Episode switch via prepareSubtitlePresentation restores and clears prior episode occlusion.
        harness.generation++;
        await harness.coordinator.prepareSubtitlePresentation(
          _episodeItem('ep2.mkv'),
          harness.generation,
        );
        expect(backend.properties['sub-margin-y-offset'], '0');

        // Apply on ep2, then clearPresentation restores cleanly.
        await harness.coordinator.setOsdSubtitleOcclusion(
          visible: true,
          occludedHeightPx: 90,
          generation: harness.generation,
        );
        expect(backend.properties['sub-margin-y-offset'], '80');
        await harness.coordinator.clearPresentation();
        expect(backend.properties['sub-margin-y-offset'], '0');

        // Apply again, then dispose restores cleanly.
        await harness.coordinator.setOsdSubtitleOcclusion(
          visible: true,
          occludedHeightPx: 90,
          generation: harness.generation,
        );
        expect(backend.properties['sub-margin-y-offset'], '80');
        harness.coordinator.dispose();
        await pumpEventQueue();
        expect(backend.properties['sub-margin-y-offset'], '0');
      },
    );

    test(
      'rapid concurrent OSD open/close and out-of-order async read replies are fenced by epoch, generation, and trackId',
      () async {
        backend.setTracks(const [
          TrackInfo(id: '1', type: TrackType.subtitle, codec: 'subrip', isSelected: true),
          TrackInfo(id: '2', type: TrackType.subtitle, codec: 'ass'),
        ]);

        // 1. Slow open intercepted by immediate close.
        final gate1 = Completer<String?>();
        backend.nextSubTextCompleter = gate1;
        final openFuture = harness.coordinator.setOsdSubtitleOcclusion(
          visible: true,
          occludedHeightPx: 90,
          generation: harness.generation,
        );
        await pumpEventQueue();

        await harness.coordinator.setOsdSubtitleOcclusion(
          visible: false,
          occludedHeightPx: 0,
          generation: harness.generation,
        );
        gate1.complete('Delayed plain dialogue');
        await openFuture;
        expect(backend.properties['sub-margin-y-offset'], '0');

        // 2. Slow open intercepted by track switch to ASS.
        final gate2 = Completer<String?>();
        backend.nextSubTextCompleter = gate2;
        final openBeforeSwitch = harness.coordinator.setOsdSubtitleOcclusion(
          visible: true,
          occludedHeightPx: 90,
          generation: harness.generation,
        );
        await pumpEventQueue();

        await harness.coordinator.selectTrack(TrackType.subtitle, '2');
        gate2.complete('Stale track 1 text');
        await openBeforeSwitch;
        expect(backend.properties['sub-margin-y-offset'], '0');

        // 3. Slow open on generation 1 intercepted by generation 2 switch;
        // stale restore(generation: 1) must NOT clobber generation 2!
        backend.setTracks(const [
          TrackInfo(id: '1', type: TrackType.subtitle, codec: 'subrip', isSelected: true),
        ]);
        final gate3 = Completer<String?>();
        backend.nextSubTextCompleter = gate3;
        final gen1Open = harness.coordinator.setOsdSubtitleOcclusion(
          visible: true,
          occludedHeightPx: 90,
          generation: 1,
        );
        await pumpEventQueue();

        harness.generation = 2;
        await harness.coordinator.setOsdSubtitleOcclusion(
          visible: true,
          occludedHeightPx: 110,
          generation: 2,
        );
        expect(backend.properties['sub-margin-y-offset'], '100'); // 110+12-22

        // Stale gen1 reply + stale restore(generation: 1) both ignored!
        gate3.complete('Gen 1 stale text');
        await gen1Open;
        await harness.coordinator.restoreSubtitleAvoidanceBaseline(generation: 1);
        expect(backend.properties['sub-margin-y-offset'], '100');

        // Explicit restore for current generation 2 restores cleanly.
        await harness.coordinator.restoreSubtitleAvoidanceBaseline(generation: 2);
        expect(backend.properties['sub-margin-y-offset'], '0');
      },
    );

    test(
      'secondary fallback when only primary supports offset, dynamic positioned cue restoration, and restoreSeriesTracks track switch cleanly restore/reconcile',
      () async {
        // Primary supports sub-margin-y-offset; secondary supports ONLY secondary-sub-margin-y.
        backend.properties['option-info/secondary-sub-margin-y/type'] = 'int';
        backend.properties['secondary-sub-margin-y'] = '15';
        backend.properties['sub-text'] = 'Primary normal';
        backend.properties['secondary-sub-text'] = 'Secondary normal';
        backend.setTracks(const [
          TrackInfo(id: '1', type: TrackType.subtitle, language: 'chi', codec: 'subrip', isSelected: true),
          TrackInfo(id: '2', type: TrackType.subtitle, language: 'eng', codec: 'webvtt'),
          TrackInfo(id: '3', type: TrackType.subtitle, language: 'jpn', codec: 'ass'),
        ]);
        await harness.coordinator.setSecondarySubtitleTrack('2');

        await harness.coordinator.setOsdSubtitleOcclusion(
          visible: true,
          occludedHeightPx: 80,
          generation: harness.generation,
        );
        expect(backend.properties['sub-margin-y-offset'], '70'); // 80+12-22
        expect(backend.properties['secondary-sub-margin-y'], '92'); // 15 + (80+12-15)

        // Active cue on primary turns into positioned \pos(...) -> re-evaluating restores primary only.
        backend.properties['sub-text'] = r'{\pos(100,100)}Positioned';
        await harness.coordinator.setOsdSubtitleOcclusion(
          visible: true,
          occludedHeightPx: 90,
          generation: harness.generation,
        );
        expect(backend.properties['sub-margin-y-offset'], '0');
        expect(backend.properties['secondary-sub-margin-y'], '102'); // 15 + (90+12-15)

        // Restore plain dialogue, then trigger series track switch to ASS (jpn) via restoreSeriesTracks.
        backend.properties['sub-text'] = 'Plain again';
        await harness.coordinator.setOsdSubtitleOcclusion(
          visible: true,
          occludedHeightPx: 80,
          generation: harness.generation,
        );
        expect(backend.properties['sub-margin-y-offset'], '70');

        harness.coordinator.setSeriesPreferences(
          const SeriesPreference(
            subtitleLanguage: 'jpn',
          ),
        );
        await harness.coordinator.restoreSeriesTracks(harness.generation);
        expect(backend.properties['sid'], '3');
        expect(backend.properties['sub-margin-y-offset'], '0');
        expect(backend.properties['secondary-sub-margin-y'], '92');

        await harness.coordinator.restoreSubtitleAvoidanceBaseline();
        expect(backend.properties['secondary-sub-margin-y'], '15');
      },
    );
  });
}

MediaItem _episodeItem(String path) => MediaItem(
  id: path,
  providerId: 'local',
  kind: MediaSourceKind.localFile,
  displayTitle: path,
  locator: path,
);

class _FakeDisplayColorHost extends ControlCenterFakeSurfaceHost
    implements DisplayColorHost {
  final StreamController<void> _displayChanges =
      StreamController<void>.broadcast();
  int queryCount = 0;
  FutureOr<bool?> Function()? nextHdrReply;

  @override
  Stream<void> get displayChanges => _displayChanges.stream;

  void emitDisplayChange() {
    if (!_displayChanges.isClosed) _displayChanges.add(null);
  }

  @override
  Future<bool?> queryHdrEnabled() async {
    queryCount++;
    final fn = nextHdrReply;
    return fn == null ? null : await fn();
  }

  @override
  Future<void> dispose() async {
    await _displayChanges.close();
    await super.dispose();
  }
}

class _TestPlanBBackend extends LibmpvPlanBPlayerBackend {
  _TestPlanBBackend({
    required super.surfaceHost,
    Map<String, String> initialProperties = const <String, String>{},
    this.rejectWritesFor = const <String>{},
    this.throwOnReadsFor = const <String>{},
  }) : properties = Map<String, String>.from(initialProperties);

  final Map<String, String> properties;
  final Set<String> rejectWritesFor;
  final Set<String> throwOnReadsFor;
  final List<(String, String)> writes = <(String, String)>[];
  final List<String> reads = <String>[];
  Completer<String?>? nextSubTextCompleter;

  PlaybackState _liveState = const PlaybackState(
    status: PlaybackStatus.playing,
    currentUri: 'file:///ep1.mkv',
  );

  void setTracks(List<TrackInfo> tracks) {
    _liveState = _liveState.copyWith(tracks: tracks);
  }

  @override
  PlaybackState get currentState => _liveState;

  @override
  Future<void> selectTrack(TrackType type, String trackId) async {
    if (type == TrackType.subtitle) {
      properties['sid'] = trackId;
      _liveState = _liveState.copyWith(
        tracks: [
          for (final t in _liveState.tracks)
            if (t.type == TrackType.subtitle)
              TrackInfo(
                id: t.id,
                type: t.type,
                title: t.title,
                language: t.language,
                codec: t.codec,
                isDefault: t.isDefault,
                isSelected: t.id == trackId,
                isExternal: t.isExternal,
              )
            else
              t,
        ],
      );
    }
  }

  @override
  Future<void> writeMpvProperty(String name, String value) async {
    writes.add((name, value));
    if (!rejectWritesFor.contains(name)) {
      properties[name] = value;
    }
  }

  @override
  Future<String?> getEngineProperty(String name) async {
    reads.add(name);
    if (throwOnReadsFor.contains(name)) {
      throw StateError('Simulated read failure for $name');
    }
    if (name == 'sub-text' && nextSubTextCompleter != null) {
      final completer = nextSubTextCompleter!;
      nextSubTextCompleter = null;
      return completer.future;
    }
    return properties[name];
  }
}

class _Harness {
  _Harness({required _TestPlanBBackend backend})
    : settings = AppSettingsStore(persistToDisk: false),
      preferences = ValueNotifier<PlaybackPreferences>(
        PlaybackPreferences.defaults,
      ),
      audio = AudioCoordinator(
        playerBackend: backend,
        persistToDisk: false,
        onToast: (_) {},
      ) {
    coordinator = TrackPresentationCoordinator(
      playerBackend: backend,
      readGeneration: () => generation,
      hasCurrentMedia: (gen) => !disposed && gen == generation && isOpen,
      serialize: _enqueue,
      preferences: preferences,
      pushToast: (_, {subtitle, kind = VelaToastKind.info}) {},
      enableLocalFontProbe: false,
      settings: settings,
      audioCoordinator: audio,
      isDisposed: () => disposed,
      isInitialized: () => initialized,
      isCurrent: (gen) => !disposed && gen == generation,
      isOpen: () => isOpen,
      readItem: () => item,
      readPlayback: () => backend.currentState,
      readOpeningGeneration: () => generation,
      openingFailed: () => false,
      updatePreference: (apply) async {
        preferences.value = apply(preferences.value);
      },
      readEngineProperty: (name) async =>
          await backend.getEngineProperty(name) ?? '',
    );
  }

  final AppSettingsStore settings;
  final ValueNotifier<PlaybackPreferences> preferences;
  final AudioCoordinator audio;
  late final TrackPresentationCoordinator coordinator;
  Future<void> _serialTail = Future<void>.value();
  int generation = 1;
  bool disposed = false;
  bool initialized = true;
  bool isOpen = true;
  MediaItem? item = _episodeItem('ep1.mkv');

  Future<void> _enqueue(Future<void> Function() task) {
    final next = _serialTail.then((_) => task());
    _serialTail = next.catchError((Object _, StackTrace _) {});
    return next;
  }

  void dispose() {
    if (disposed) return;
    disposed = true;
    coordinator.dispose();
    unawaited(audio.dispose());
    settings.dispose();
    preferences.dispose();
  }
}
