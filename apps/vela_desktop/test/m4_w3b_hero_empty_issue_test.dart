import 'dart:io';
import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/startup/issue_feedback_helper.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';

void main() {
  final action = SeriesPlaybackActionResolver.resolve(
    resolvedSeriesId: 'a',
    episodes: const [],
    sources: const [],
    selection: SourceSelectionPolicy(
      identity: IdentityResolutionEngine(const <IdentityOverride>[]),
    ),
  );

  Widget host(Widget child) => MaterialApp(
    home: VelaAppearanceScope(
      tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
      child: Scaffold(body: child),
    ),
  );

  Widget home(List<WorkspaceSeriesCardModel> items) => host(WorkspaceHomeView(
    layoutMode: HomeLayoutMode.cinemaFocus,
    continueItems: const [],
    libraryItems: items,
    onPlayContinue: (_) {},
    onOpenContinueDrawer: (_) {},
    onPlaySeries: (_) {},
    onOpenSeriesDrawer: (_) {},
  ));

  testWidgets('official, frame, portrait and gradient take strict precedence', (tester) async {
    // Precache real pixels so the async artwork gate can complete in fake time.
    for (final path in ['wide.png', 'portrait.png', 'frame.png']) {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawColor(Colors.blue, ui.BlendMode.src);
      final picture = recorder.endRecording();
      final image = picture.toImageSync(16, 9);
      picture.dispose();
      final provider = FileImage(File(path));
      PaintingBinding.instance.imageCache.putIfAbsent(provider,
          () => OneFrameImageStreamCompleter(Future.value(ImageInfo(image: image))));
      addTearDown(() => PaintingBinding.instance.imageCache.evict(provider));
    }
    await tester.pump();
    for (final tier in ['official', 'poster', 'frame', 'gradient']) {
      await tester.pumpWidget(host(WorkspaceCinemaHero(
        items: [
          WorkspaceHeroItem(
            seriesCanonicalId: 'a',
            title: '作品',
            statusText: '',
            primaryButtonLabel: '播放',
            action: action,
            officialLandscapeBackdropFile: tier == 'official' ? File('wide.png') : null,
            highResPosterFile: tier != 'gradient' ? File('portrait.png') : null,
            qualifiedVideoFrameFile: ['gradient', 'poster'].contains(tier) ? null : File('frame.png'),
          ),
        ],
        selectedIndex: 0,
        onSelectIndex: (_) {},
        onPlay: (_) {},
        onOpenDrawer: (_) {},
      )));
      await tester.pumpAndSettle();
      expect(find.text('焦点推荐'), findsNothing);
      final layer = find.byKey(ValueKey('workspace-hero-$tier'));
      expect(layer, findsOneWidget);
      if (tier == 'poster') {
        expect(tester.widget<Image>(layer).fit, BoxFit.cover);
        expect(tester.widget<Image>(layer).alignment, Alignment.topCenter);
        final rect = tester.getRect(layer);
        expect(rect.width / rect.height, closeTo(2 / 3, 0.02));
        expect(rect.left, lessThan(tester.getTopLeft(find.byKey(const ValueKey('workspace-hero-title'))).dx));
      }
    }
  });

  testWidgets('first launch settles without animation wakeups', (tester) async {
    await tester.pumpWidget(home([]));
    await tester.pumpAndSettle();
    expect(find.text('拖入本地视频，即刻开始播放'), findsOneWidget);
    expect(find.text('拖放视频、字幕或弹幕均可开始 · 支持本地目录 / WebDAV / Emby / Jellyfin'), findsOneWidget);
    expect(tester.binding.transientCallbackCount, 0);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('duplicate preview IDs keep only the first card', (tester) async {
    final item = WorkspaceSeriesCardModel(
      canonicalId: 'a', title: '作品', episodeCount: 1, action: action,
    );
    await tester.pumpWidget(home([item, item]));
    expect(find.byKey(const ValueKey('workspace-home-poster-a')), findsOneWidget);
  });

  testWidgets('narrow orbit keeps brand anchor and routes all entries', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 480));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final key = GlobalKey();
    final calls = <String>[];
    await tester.pumpWidget(host(WorkspaceStarOrbitEmptyState(
      brandMarkKey: key,
      hideBrandMark: true,
      onImportTap: () => calls.add('fallback'),
      onOpenLocalVideo: () => calls.add('video'),
      onOpenSourcesTap: () => calls.add('sources'),
      onConnectMediaLibrary: () => calls.add('nas'),
      onOpenCommandPalette: () => calls.add('palette'),
    )));
    expect(key.currentContext, isNotNull);
    for (final label in ['打开本地视频', '添加本地番剧目录', '连接 NAS / 媒体库', 'Ctrl+K']) {
      final entry = find.text(label);
      await tester.ensureVisible(entry);
      await tester.pumpAndSettle();
      await tester.tap(entry);
    }
    expect(calls, ['video', 'sources', 'nas', 'palette']);
    await tester.binding.setSurfaceSize(const Size(1200, 720));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  test('public URI drops free text and truncates at complete field boundaries', () {
    final drive = String.fromCharCode(83);
    final private = '$drive:/Users/alice https://alice:pw@example.invalid token=abcdefgh';
    final uri = IssueFeedbackHelper.buildGitHubIssueUri(
      appVersion: private,
      title: private,
      environmentSummary: [
        '系统版本: 10.0.26100',
        '检测结果: $private',
        'username=alice localhost:5321',
        for (var i = 0; i < 300; i++) '显示适配器数量: $i',
      ].join('\n'),
    );
    expect(uri.origin, 'https://github.com');
    expect(uri.queryParameters['template'], 'bug_report.yml');
    expect(uri.queryParameters['environment'], startsWith('系统版本: 10.0.26100'));
    expect(uri.toString().length, lessThanOrEqualTo(2000));
    for (final value in ['alice', 'example.invalid', '5321', 'abcdefgh', '$drive:/']) {
      expect(Uri.decodeFull(uri.toString()), isNot(contains(value)));
    }
  });
}
