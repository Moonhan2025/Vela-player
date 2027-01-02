import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/cover_tint_sampler.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/home_matrix_background.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';

Widget _home(HomeLayoutMode mode, {
  bool oled = false,
  bool reduce = false,
  bool enabled = true,
  bool precision = false,
  int selected = 0,
  String? recentId,
  Future<int?> Function(File)? sample,
}) {
  final action = SeriesPlaybackActionResolver.resolve(
    resolvedSeriesId: 'series',
    episodes: [
      LibraryEpisodeRecord(
        seriesCanonicalId: 'series',
        episodeKey: 'ep-1',
        episodeNumber: 1,
        title: 'Episode one',
        updatedAt: DateTime.utc(2026),
      ),
    ],
    sources: [
      SourceItemRef(
        endpointId: 'local',
        providerItemId: 'item',
        kind: MediaSourceKind.localFile,
        seriesCanonicalId: 'series',
        episodeKey: 'ep-1',
      ),
    ],
    selection: SourceSelectionPolicy(
      identity: IdentityResolutionEngine(const <IdentityOverride>[]),
    ),
  );
  return MaterialApp(
    home: Scaffold(
      body: VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(
          AppearancePreferences(oledPureBlack: oled, reduceMotion: reduce),
        ),
        child: WorkspaceHomeView(
          layoutMode: mode,
          ambientTintEnabled: enabled,
          backgroundTexture: precision || sample == null
              ? HomeBackgroundTexture.precisionGrid
              : HomeBackgroundTexture.pure,
          sampleAmbientTint: sample,
          selectedHeroIndex: selected,
          heroItems: [
            if (sample != null)
              for (final name in ['a', 'b', 'c'])
                WorkspaceHeroItem(
                  seriesCanonicalId: name,
                  title: name,
                  primaryButtonLabel: 'Play',
                  statusText: '',
                  action: action,
                  highResPosterFile: File(name),
                  officialLandscapeBackdropFile: File('$name-wide'),
                ),
          ],
          continueItems: const [],
          libraryItems: [
            WorkspaceSeriesCardModel(
              canonicalId: recentId ?? 'series',
              lastWatchedAt: recentId == null ? null : DateTime.utc(2026),
              title: 'Sample',
              episodeCount: 1,
              action: action,
            ),
          ],
          onHistory: () {},
          onViewAllLibrary: () {},
          onPlayContinue: (_) {},
          onOpenContinueDrawer: (_) {},
          onPlaySeries: (_) {},
          onOpenSeriesDrawer: (_) {},
        ),
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('single cover revision caches both image halves with its global tint', () async {
    final dir = await Directory.systemTemp.createTemp('vela-cinema-tint');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/split.png');
    final recorder = ui.PictureRecorder();
    Canvas(recorder)
      ..drawColor(const Color(0xff008899), BlendMode.src)
      ..drawRect(const Rect.fromLTWH(24, 0, 24, 24), Paint()..color = const Color(0xffee8822));
    final picture = recorder.endRecording();
    final image = await picture.toImage(48, 24);
    picture.dispose();
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    await file.writeAsBytes(png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes));
    final revision = DateTime.utc(2026);
    await file.setLastModified(revision);
    final sampler = CoverTintSampler();
    final whole = await sampler.sample(file);
    expect(whole, isNotNull);
    await file.writeAsBytes([1, 2, 3]);
    await file.setLastModified(revision);
    final palette = await sampler.samplePalette(file);
    expect(palette?.whole, whole);
    expect(palette?.left, AmbientTintColor.clampAmbientTintArgb(0xff008899));
    expect(palette?.right, AmbientTintColor.clampAmbientTintArgb(0xffee8822));
  });

  final matrix = find.byType(HomeMatrixBackground);
  final grid = find.byKey(const ValueKey('empty-stage-precision-grid'));
  final glow = find.byKey(const ValueKey('home-matrix-ambient-glow'));
  final grain = find.byKey(const ValueKey('cinema-film-grain'));
  for (final mode in HomeLayoutMode.values) {
    testWidgets('$mode limits ripples to blank taps and settles', (tester) async {
      await tester.pumpWidget(_home(mode));
      final cinema = mode == HomeLayoutMode.cinemaFocus;
      expect(grid, cinema ? findsNothing : findsOneWidget);
      expect(glow, cinema ? findsNothing : findsOneWidget);
      expect(grain, cinema ? findsOneWidget : findsNothing);
      final state = tester.state<HomeMatrixBackgroundState>(matrix);
      final dots = find.byKey(const ValueKey('cinema-ripple'));
      if (cinema) {
        expect(state.staticRowPainterCount, 0);
        expect(tester.renderObject(dots), paintsNothing);
      }
      expect(find.byIcon(Icons.history_rounded), findsNothing);
      await tester.tap(find.text('查看全部 ›'));
      expect(state.activeRippleCount, 0);
      await tester.tap(
        find.byKey(const ValueKey('workspace-home-poster-series')),
      );
      expect(state.activeRippleCount, 0);
      await tester.tapAt(const Offset(10, 10));
      expect(state.activeRippleCount, 1);
      if (cinema) {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 230));
        expect(tester.renderObject(dots), paints..circle(radius: 1));
      }
      await tester.pumpAndSettle();
      expect(state.isAnimating, isFalse);
      expect(state.activeRippleCount, 0);
      if (cinema) {
        expect(state.staticRowPainterCount, 0);
        expect(tester.renderObject(dots), paintsNothing);
      }
      await tester.pumpWidget(_home(mode, reduce: true));
      await tester.tapAt(const Offset(10, 10));
      expect(
        tester.state<HomeMatrixBackgroundState>(matrix).isAnimating,
        isFalse,
      );
      await tester.pumpWidget(_home(mode, oled: true));
      expect(grid, findsNothing);
      expect(glow, findsNothing);
      expect(grain, findsNothing);
    });
  }

  testWidgets('cinema separates hero light from recent poster and drops stale samples',
      (tester) async {
    final calls = <String>[];
    final lateResult = Completer<int?>();
    Future<int?> sample(File file) async {
      calls.add(file.path);
      if (file.path == 'a-wide') return lateResult.future;
      return file.path == 'b' ? 0xffdd5533 : 0xff3355dd;
    }

    Future<void> select(int index, {String? recent, bool enabled = true}) async {
      await tester.pumpWidget(_home(HomeLayoutMode.cinemaFocus,
        precision: true, selected: index, recentId: recent, sample: sample,
        enabled: enabled, reduce: true));
      await tester.pump();
    }

    final top = find.byKey(const ValueKey('cinema-hero-light'));
    final bottom = find.byKey(const ValueKey('cinema-recent-light'));
    Color color(Finder layer) {
      final box = tester.widget<DecoratedBox>(layer);
      return (box.decoration as BoxDecoration).gradient!.colors.first;
    }

    await select(0, recent: 'b');
    final tile = find.descendant(of: grain, matching: find.byType(RawImage));
    final original = tester.widget<RawImage>(tile).image;
    await select(2, recent: 'b');
    expect(calls, unorderedEquals(['a-wide', 'b', 'c-wide']));
    expect(color(top).b, greaterThan(color(top).r));
    expect(color(bottom).r, greaterThan(color(bottom).b));
    lateResult.complete(0xff00ff00);
    await tester.pumpAndSettle();
    expect(color(top).b, greaterThan(color(top).g));
    await select(2);
    expect(bottom, findsNothing);
    expect(top, findsOneWidget);
    await select(1, enabled: false);
    expect(top, findsNothing);
    expect(grain, findsOneWidget);
    expect(tester.widget<RawImage>(tile).image, same(original));
    expect(calls, hasLength(3));
  });

  testWidgets('recent poster anchors the tint while browsing other heroes', (tester) async {
    final calls = <String>[];
    for (final index in [2, 0]) {
      await tester.pumpWidget(_home(HomeLayoutMode.efficiencyGrid,
        selected: index, recentId: 'b', sample: (file) async {
          calls.add(file.path);
          return 0xffdd5533;
        }));
      await tester.pumpAndSettle();
    }
    expect(calls, ['b']);
  });

  testWidgets('pure keeps hero tint, ignores stale samples and fades for 600 ms',
      (tester) async {
    final lateResult = Completer<int?>();
    final calls = <String>[];
    Future<int?> sample(File file) async {
      calls.add(file.path);
      if (file.path == 'b') return lateResult.future;
      return file.path == 'a' ? 0xffdd5533 : 0xff3355dd;
    }

    Future<void> select(
      int i, {
      bool reduce = false,
      bool enabled = true,
      bool oled = false,
    }) async {
      await tester.pumpWidget(
        _home(
          HomeLayoutMode.efficiencyGrid,
          selected: i,
          sample: sample,
          reduce: reduce,
          enabled: enabled,
          oled: oled,
        ),
      );
      await tester.pump();
    }

    Color color() {
      final box = tester.widget<DecoratedBox>(
        find.descendant(of: glow, matching: find.byType(DecoratedBox)),
      );
      return (box.decoration as BoxDecoration).gradient!.colors.first;
    }

    await select(0);
    expect(grid, findsNothing);
    final neutral = color();
    await tester.pumpAndSettle();
    final red = color();
    expect(red.r, greaterThan(red.b));
    await select(0);
    await select(1);
    await select(2);
    expect(calls, ['a', 'b', 'c']);
    expect(color(), red);
    lateResult.complete(0xff00ff00);
    await tester.pump(const Duration(milliseconds: 300));
    final middle = color();
    expect(middle, isNot(red));
    await tester.pump(const Duration(milliseconds: 300));
    final blue = color();
    expect(blue, isNot(middle));
    expect(blue.b, greaterThan(blue.r));
    // Flutter may retire the ticker on the first frame after the endpoint.
    await tester.pump(const Duration(milliseconds: 16));
    expect(color(), blue);
    expect(tester.binding.hasScheduledFrame, isFalse);
    await select(0, reduce: true);
    expect(color(), red);
    await select(1, reduce: true, enabled: false);
    expect(color(), neutral);
    await select(2, oled: true);
    expect(glow, findsNothing);
    expect(calls, ['a', 'b', 'c', 'a']);
  });
}
