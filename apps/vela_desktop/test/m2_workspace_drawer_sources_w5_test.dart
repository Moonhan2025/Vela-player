// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/local_library/library_cover_resolver.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/episode_groups.dart';
import 'package:vela_desktop/src/ui/vela_poster_card.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

const _forbiddenJargon = <String>[
  'VelaDataDir',
  'BYOR',
  'conf overlay',
  'Plan B',
  '侧车',
  'rehost',
  'M5b',
  'Auto-Tuner',
  'backend=TensorRT',
];

WorkspaceDrawerModel _sampleDrawerModel({
  SeriesPreference preference = const SeriesPreference(),
  bool canRevertMerge = true,
}) {
  final now = DateTime.utc(2026, 12, 14);
  final action = SeriesPlaybackActionResolver.resolve(
    resolvedSeriesId: 's-1',
    episodes: [
      LibraryEpisodeRecord(
        seriesCanonicalId: 's-1',
        episodeKey: 'ep-4',
        episodeNumber: 4,
        title: '武斗大会',
        lastPositionMs: 710000,
        durationMs: 1000000,
        watchedMs: 60000,
        lastWatchedAt: now,
        updatedAt: now,
      ),
    ],
    sources: [
      SourceItemRef(
        endpointId: 'local-1',
        providerItemId: 'item-4',
        kind: MediaSourceKind.localFile,
        seriesCanonicalId: 's-1',
        episodeKey: 'ep-4',
      ),
    ],
    selection: SourceSelectionPolicy(
      identity: IdentityResolutionEngine(const <IdentityOverride>[]),
    ),
  );

  return WorkspaceDrawerModel(
    seriesCanonicalId: 's-1',
    title: '乱世千金倪亚·里斯顿',
    subtitle: '共 24 集 · 2024',
    primaryActionLabel: '继续播放 第 4 集',
    primaryAction: action,
    gradientPlaceholder: CoverGradientSpec.fromTitle('乱世千金倪亚·里斯顿'),
    matchStatus: WorkspaceMatchStatus.matched,
    bangumiLabel: '已匹配 Bangumi',
    danmakuSummary: '已命中 2 个弹幕来源 · 共 1,240 条',
    preference: preference,
    availableQualitySlots: const [
      WorkspaceQualitySlotOption(slotRef: '0', label: '原画直通'),
      WorkspaceQualitySlotOption(slotRef: '1', label: '超分 4K'),
    ],
    availableAudioLanguages: const ['jpn', 'chi'],
    availableSubtitleLanguages: const ['chi', 'eng'],
    availableSources: const [
      WorkspaceDrawerSourceOption(
        sourceKey: (endpointId: 'local-1', providerItemId: 'item-4'),
        endpointName: '本地目录',
        protocol: MediaSourceProtocol.localDirectory,
        availability: SourceItemAvailability.available,
        summaryLabel: '1080p HEVC · 840 MB',
        isSelected: true,
      ),
      WorkspaceDrawerSourceOption(
        sourceKey: (endpointId: 'emby-1', providerItemId: 'emby-4'),
        endpointName: 'Emby 家庭库',
        protocol: MediaSourceProtocol.emby,
        availability: SourceItemAvailability.available,
        summaryLabel: '1080p · Direct Play',
      ),
    ],
    selectedSourceKey: (endpointId: 'local-1', providerItemId: 'item-4'),
    canRevertMerge: canRevertMerge,
    episodes: [
      WorkspaceDrawerEpisodeModel(
        episodeKey: 'ep-1',
        episodeNumber: 1,
        title: '转生之始',
        originalFileName: '[Fansub] Nia Liston - 01 [1080p HEVC].mkv',
        durationLabel: '23:59',
        completed: true,
        sources: const [
          WorkspaceDrawerSourceOption(
            sourceKey: (endpointId: 'local-1', providerItemId: 'item-1'),
            endpointName: '本地目录',
            protocol: MediaSourceProtocol.localDirectory,
            availability: SourceItemAvailability.available,
            summaryLabel: '1080p · BD · episode01.mkv',
          ),
          WorkspaceDrawerSourceOption(
            sourceKey: (endpointId: 'local-1', providerItemId: 'item-1-hd'),
            endpointName: '本地目录',
            protocol: MediaSourceProtocol.localDirectory,
            availability: SourceItemAvailability.available,
            summaryLabel: '4K · Remux · episode01.mkv',
          ),
        ],
      ),
      WorkspaceDrawerEpisodeModel(
        episodeKey: 'ep-4',
        episodeNumber: 4,
        title: '武斗大会',
        originalFileName: '[Fansub] Nia Liston - 04 [1080p HEVC].mkv',
        durationLabel: '23:59',
        progress: 0.71,
        isCurrent: true,
        sources: const [
          WorkspaceDrawerSourceOption(
            sourceKey: (endpointId: 'local-1', providerItemId: 'item-4'),
            endpointName: '本地目录',
            protocol: MediaSourceProtocol.localDirectory,
            availability: SourceItemAvailability.available,
            summaryLabel: '1080p',
          ),
        ],
      ),
    ],
  );
}

List<WorkspaceSourceEndpointModel> _sampleEndpoints() {
  return [
    WorkspaceSourceEndpointModel(
      endpoint: MediaSourceEndpoint(
        endpointId: 'local-1',
        kind: MediaSourceKind.localFile,
        protocol: MediaSourceProtocol.localDirectory,
        displayName: '动漫收藏',
        baseUri: Uri.directory('D:/Anime'),
        lastScannedAt: DateTime.utc(2026, 12, 14, 10, 30),
      ),
      availability: SourceItemAvailability.available,
      seriesCount: 64,
      episodeCount: 780,
      credentialProtected: false,
    ),
    WorkspaceSourceEndpointModel(
      endpoint: MediaSourceEndpoint(
        endpointId: 'emby-1',
        kind: MediaSourceKind.privateCloud,
        protocol: MediaSourceProtocol.emby,
        displayName: 'Emby 家庭媒体库',
        baseUri: Uri.parse('https://emby.example.com:8920'),
        credentialRef: 'cred-emby-1',
        lastScannedAt: DateTime.utc(2026, 12, 14, 11, 50),
      ),
      availability: SourceItemAvailability.available,
      seriesCount: 32,
      episodeCount: 416,
      connectionReport: ConnectionReport(
        status: ConnectionStatus.ok,
        serverName: 'emby',
        serverVersion: '4.8.10.0',
        latencyMs: 12,
      ),
      views: const [
        WorkspaceSourceLibraryViewOption(
          viewId: 'view-anime',
          title: '新番动画',
          enabled: true,
          itemCount: 24,
        ),
        WorkspaceSourceLibraryViewOption(
          viewId: 'view-movie',
          title: '剧场版',
          enabled: false,
          itemCount: 8,
        ),
      ],
      scanProgress: const WorkspaceSourceScanProgress(
        statusLabel: '正在增量同步剧集元数据…',
        processedCount: 16,
        totalCount: 32,
        fraction: 0.5,
      ),
    ),
  ];
}

void main() {
  testWidgets('season picker keeps original indices and opens the playing season', (tester) async {
    final labels = <String>[
      for (final (season, size) in [25, 12, 22, 24].indexed)
        for (var i = 0; i < size; i++) EpisodeGroups.label('BD', season: season + 1),
      EpisodeGroups.label('SP', special: true),
      EpisodeGroups.label('小剧场', special: true),
      EpisodeGroups.label('NCOP', special: true),
    ];
    int? played;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: EpisodeGroups(
      labels: labels, current: 30, builder: (indices) => TextButton(
        onPressed: () => played = indices.first, child: Text('${indices.first} / ${indices.length}')),
    ))));
    await tester.pumpAndSettle();
    expect(find.text('25 / 12'), findsOneWidget);
    for (final (label, index, count) in [('第四季',59,24),('特典',83,1),('小剧场',84,1),('其他',85,1)]) {
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
      await tester.tap(find.text('$index / $count'));
      expect(played, index);
    }
  });

  testWidgets('season switch keeps the episode key and separates extras', (tester) async {
    final base = _sampleDrawerModel();
    final model = WorkspaceDrawerModel(seriesCanonicalId: 'root', title: '作品',
      subtitle: '4 季', primaryActionLabel: '播放', primaryAction: base.primaryAction,
      episodes: [
        for (final i in [1,2,3,4]) WorkspaceDrawerEpisodeModel(
          episodeKey: 's0${i}e01', title: '篇章$i', seasonNumber: i, episodeNumber: 1,
          isCurrent: i == 2, sources: base.episodes.last.sources),
        WorkspaceDrawerEpisodeModel(episodeKey: 'sp_a', title: '特典 SP1'),
      ]);
    String? played;
    await tester.pumpWidget(MaterialApp(home: VelaAppearanceScope(
      tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
      child: Scaffold(body: Stack(children: [WorkspaceSeriesDrawer(isOpen: true,
        model: model, onClose: () {}, onPrimaryPlay: (_) {},
        onPlayEpisode: (ep) => played = ep.episodeKey)])))));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('workspace-drawer-episode-s01e01')), findsNothing);
    expect(find.byKey(const ValueKey('workspace-drawer-episode-s02e01')), findsOneWidget);
    await tester.tap(find.text('第四季'));
    await tester.pumpAndSettle();
    final tile = find.byKey(const ValueKey('workspace-drawer-episode-s04e01'));
    await tester.ensureVisible(tile);
    await tester.tap(tile);
    expect(played, 's04e01');
    await tester.tap(find.text('特典'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('workspace-drawer-episode-sp_a')), findsOneWidget);
  });

  testWidgets('SeriesDrawer anti-click-through: scrim blocks taps while open AND during close animation', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    var isOpen = true;
    var underlyingPlays = 0;
    var closes = 0;
    final model = _sampleDrawerModel();

    await tester.pumpWidget(
      MaterialApp(
        home: VelaAppearanceScope(
          tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
          child: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => Stack(
                children: [
                  Positioned(
                    top: 64,
                    left: 40,
                    width: 220,
                    child: VelaPosterCard(
                      key: const ValueKey<String>('underlying-poster'),
                      title: '底层海报卡片',
                      subtitle: '共 12 集',
                      onTap: () => underlyingPlays++,
                    ),
                  ),
                  WorkspaceSeriesDrawer(
                    isOpen: isOpen,
                    model: model,
                    onClose: () {
                      closes++;
                      setState(() => isOpen = false);
                    },
                    onPrimaryPlay: (_) {},
                    onPlayEpisode: (_) {},
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Verify top: 48 and width in [360, 420] (at 1280px, 30vw = 384).
    final panelRect = tester.getRect(
      find.byKey(const ValueKey<String>('workspace-series-drawer-panel')),
    );
    expect(panelRect.top, 48.0);
    expect(panelRect.width, closeTo(384.0, 0.1));

    // Clicking scrim while open closes drawer and does NOT play underlying poster.
    final underlyingCenter = tester.getCenter(
      find.byKey(const ValueKey<String>('underlying-poster')),
    );
    await tester.tapAt(underlyingCenter);
    expect(closes, 1);
    expect(underlyingPlays, 0);

    // Advance 50ms into the 160ms closing animation and tap again over underlying poster!
    await tester.pump(const Duration(milliseconds: 50));
    final drawerState = tester.state<WorkspaceSeriesDrawerState>(
      find.byType(WorkspaceSeriesDrawer),
    );
    expect(drawerState.isAnimating, isTrue);
    await tester.tapAt(underlyingCenter);
    expect(underlyingPlays, 0, reason: 'Click leaked through closing scrim!');

    // Once close animation finishes, tapping underlying poster works normally.
    await tester.pumpAndSettle();
    expect(drawerState.isVisibleOrClosing, isFalse);
    await tester.tap(find.byKey(const ValueKey<String>('underlying-poster')));
    expect(underlyingPlays, 1);
  });

  testWidgets('episode title and exact version taps are independent', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final events = <String>[];
    await tester.pumpWidget(MaterialApp(
      home: VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
        child: Scaffold(body: Stack(children: [
          WorkspaceSeriesDrawer(
            isOpen: true,
            model: _sampleDrawerModel(),
            onClose: () {},
            onPrimaryPlay: (_) {},
            onPlayEpisode: (ep) => events.add(ep.episodeKey),
            onPlayVersion: (ep, key) => events.add(key.providerItemId),
          ),
        ])),
      ),
    ));
    await tester.pumpAndSettle();
    for (final text in ['版本 2 · 4K', '转生之始']) {
      final target = find.textContaining(text);
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      await tester.tap(target);
    }
    expect(events, ['item-1-hd', 'ep-1']);
    await tester.ensureVisible(find.text('查看详情'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('查看详情'));
    await tester.pumpAndSettle();
    final detail = tester.widget<WorkDetailView>(find.byType(WorkDetailView));
    expect(detail.model.title, _sampleDrawerModel().title);
    expect(detail.model.allChapters.length, _sampleDrawerModel().episodes.length);
    final episode = find.byKey(const ValueKey('work-detail-chapter-ep-1'));
    await tester.ensureVisible(episode);
    await tester.pumpAndSettle();
    await tester.tap(episode);
    await tester.pumpAndSettle();
    expect(events, ['item-1-hd', 'ep-1', 'ep-1']);
  });

  testWidgets('SeriesDrawer renders match/danmaku sections, long filename tooltip, preference null vs 0, and Esc close', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    var pref = const SeriesPreference();
    var closes = 0;
    var rebinds = 0;
    var merges = 0;
    var reverts = 0;
    final playedEpisodes = <String>[];

    await tester.pumpWidget(
      MaterialApp(
        home: VelaAppearanceScope(
          tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
          child: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => Stack(
                children: [
                  WorkspaceSeriesDrawer(
                    isOpen: true,
                    model: _sampleDrawerModel(preference: pref),
                    onClose: () => closes++,
                    onPrimaryPlay: (_) {},
                    onPlayEpisode: (ep) => playedEpisodes.add(ep.episodeKey),
                    onPreferenceChanged: (next) => setState(() => pref = next),
                    onRebindBangumi: (_) => rebinds++,
                    onMergeSeries: (_) => merges++,
                    onRevertMerge: (_) => reverts++,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('剧集匹配'), findsOneWidget);
    expect(find.text('弹幕聚合'), findsOneWidget);
    expect(find.text('已命中 2 个弹幕来源 · 共 1,240 条'), findsOneWidget);

    // Raw long filename is not shown inline, but placed in Tooltip semantics.
    expect(find.text('[Fansub] Nia Liston - 01 [1080p HEVC].mkv'), findsNothing);
    expect(
      find.byTooltip('[Fansub] Nia Liston - 01 [1080p HEVC].mkv'),
      findsOneWidget,
    );

    // Explicit 0 vs null (follow global) danmaku offset.
    expect(find.text('跟随全局'), findsWidgets);
    await tester.ensureVisible(
      find.byKey(const ValueKey<String>('workspace-drawer-offset-zero')),
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('workspace-drawer-offset-zero')),
    );
    await tester.pump();
    expect(pref.danmakuOffsetMs, 0);
    expect(find.text('0.0s（已设零偏移）'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('workspace-drawer-offset-plus')),
    );
    await tester.pump();
    expect(pref.danmakuOffsetMs, 500);

    await tester.tap(
      find.byKey(const ValueKey<String>('workspace-drawer-offset-global')),
    );
    await tester.pump();
    expect(pref.danmakuOffsetMs, isNull);

    // Rebind, merge, revert callbacks (Ruling 3A).
    await tester.ensureVisible(
      find.byKey(const ValueKey<String>('workspace-drawer-rebind')),
    );
    await tester.tap(find.byKey(const ValueKey<String>('workspace-drawer-rebind')));
    await tester.tap(find.byKey(const ValueKey<String>('workspace-drawer-merge')));
    await tester.tap(find.byKey(const ValueKey<String>('workspace-drawer-revert-merge')));
    expect(rebinds, 1);
    expect(merges, 1);
    expect(reverts, 1);

    // Episode tap.
    await tester.ensureVisible(
      find.byKey(const ValueKey<String>('workspace-drawer-episode-ep-1')),
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('workspace-drawer-episode-ep-1')),
    );
    expect(playedEpisodes, ['ep-1']);
    expect(find.textContaining('版本 1 · 1080p · BD'), findsOneWidget);
    expect(find.textContaining('版本 2 · 4K · Remux'), findsOneWidget);

    // Escape closes drawer via independent FocusScope.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(closes, 1);

    // Zero forbidden jargon.
    for (final widget in tester.widgetList<Text>(find.byType(Text))) {
      final text = widget.data ?? '';
      for (final forbidden in _forbiddenJargon) {
        expect(text, isNot(contains(forbidden)));
      }
    }
  });

  testWidgets('SourcesView distinguishes 401, disabled and 403 in both labels', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final server = _sampleEndpoints().last;
    final tokens = VelaVisualTokens.fromPreferences(AppearancePreferences.defaults);
    for (final (status, enabled, label) in [
      (ConnectionStatus.authFailed, true, '需要认证'),
      (ConnectionStatus.forbidden, false, '已禁用'),
      (ConnectionStatus.forbidden, true, '无访问权限'),
    ]) {
      final item = WorkspaceSourceEndpointModel(
        endpoint: MediaSourceEndpoint.fromJson({
          ...server.endpoint.toJson(),
          'enabled': enabled,
        }),
        availability: SourceItemAvailability.authenticationRequired,
        connectionReport: ConnectionReport(status: status),
        seriesCount: server.seriesCount,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: tokens,
            child: Scaffold(
              body: WorkspaceSourcesView(
                endpoints: [item],
                selectedEndpointId: item.endpoint.endpointId,
                onSelectEndpoint: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(label), findsOneWidget, reason: 'detail pill for $status');
      expect(find.text('Emby · $label · 32 部'), findsOneWidget);
      if (enabled) {
        expect(find.textContaining(status.safeMessage), findsOneWidget);
      }
      if (status == ConnectionStatus.forbidden) {
        expect(find.textContaining('需要认证'), findsNothing);
      }
    }
  });

  testWidgets('SourcesView enforces single solid accent CTA, obscured secret never echoed, safe ConnectionReport, and non-destructive remove confirmation', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final endpoints = _sampleEndpoints();
    var selectedId = 'emby-1';
    final savedDrafts = <WorkspaceSourceDraft>[];
    final removedIds = <String>[];
    final testedIds = <String>[];
    final cancelledIds = <String>[];
    final tokens = VelaVisualTokens.fromPreferences(AppearancePreferences.defaults);

    await tester.pumpWidget(
      MaterialApp(
        home: VelaAppearanceScope(
          tokens: tokens,
          child: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => WorkspaceSourcesView(
                endpoints: endpoints,
                selectedEndpointId: selectedId,
                onSelectEndpoint: (id) => setState(() => selectedId = id),
                onSaveEndpoint: savedDrafts.add,
                onRemoveEndpoint: removedIds.add,
                onTestConnection: testedIds.add,
                onCancelScan: cancelledIds.add,
                onScanAll: () {},
                onToggleEndpointEnabled: (_, _) {},
                onToggleLibraryView: (_, _, _) {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Only ONE solid accent FilledButton on the entire page (+ 添加片源).
    final filledButtons = tester.widgetList<FilledButton>(find.byType(FilledButton));
    expect(filledButtons.length, 1);
    expect(
      find.byKey(const ValueKey<String>('workspace-sources-add-primary-cta')),
      findsOneWidget,
    );

    // Safe ConnectionReport & scan progress bar.
    expect(
      find.byKey(const ValueKey<String>('workspace-sources-connection-report')),
      findsOneWidget,
    );
    expect(find.textContaining('连接成功 · Emby · 4.8.10.0 · 12 ms'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('workspace-sources-test-connection')),
    );
    expect(testedIds, ['emby-1']);
    await tester.tap(
      find.byKey(const ValueKey<String>('workspace-sources-cancel-scan')),
    );
    expect(cancelledIds, ['emby-1']);

    // Edit form must obscure secret and NEVER prefill plaintext secret.
    await tester.tap(find.byKey(const ValueKey<String>('workspace-sources-edit')));
    await tester.pumpAndSettle();
    // Still ONLY 1 FilledButton even when form is open!
    expect(tester.widgetList<FilledButton>(find.byType(FilledButton)).length, 1);
    final secretField = tester.widget<TextField>(
      find.byKey(const ValueKey<String>('workspace-source-secret-field')),
    );
    expect(secretField.obscureText, isTrue);
    expect(secretField.controller!.text, isEmpty);
    await tester.enterText(
      find.byKey(const ValueKey<String>('workspace-source-location-field')),
      'http://new-server.example',
    );
    final save = find.byKey(const ValueKey<String>('workspace-sources-save-button'));
    await tester.ensureVisible(save);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(savedDrafts, isEmpty);
    expect(find.textContaining('请重新输入凭据'), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey<String>('workspace-source-secret-field')),
      'top-secret-token',
    );
    await tester.ensureVisible(
      find.byKey(const ValueKey<String>('workspace-sources-save-button')),
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('workspace-sources-save-button')),
    );
    await tester.pumpAndSettle();
    expect(savedDrafts.single.endpointId, 'emby-1');
    expect(savedDrafts.single.secret, 'top-secret-token');

    // Remove confirmation explicitly promises original files and history are kept.
    await tester.tap(find.byKey(const ValueKey<String>('workspace-sources-remove')));
    await tester.pumpAndSettle();
    expect(find.textContaining('不会删除原始文件'), findsOneWidget);
    expect(find.textContaining('保留已有的历史观看与进度记录'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('workspace-sources-confirm-remove')),
    );
    await tester.pumpAndSettle();
    expect(removedIds, ['emby-1']);

    // Zero forbidden jargon and zero idle animations.
    for (final widget in tester.widgetList<Text>(find.byType(Text))) {
      final text = widget.data ?? '';
      for (final forbidden in _forbiddenJargon) {
        expect(text, isNot(contains(forbidden)));
      }
    }
    expect(tester.binding.transientCallbackCount, 0);
  });
}
