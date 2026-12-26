import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../app/stream_play/management_index.dart';
import '../../../app/playback_orchestrator/index.dart' show StreamRuleSnapshotSaveOutcome;
import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';
import '../stream_repository_view.dart';
import '../stream_rule_binding.dart';
import '../stream_source_snapshot_binding.dart';
import 'binding.dart';

final class RepositoryRemoteSession {
  RepositoryRemoteSession({
    required this.repositoryId,
    required this.repositoryName,
    required this.location,
    required this.index,
    required Map<String, String> collectionIds,
  }) : collectionIds = Map<String, String>.from(collectionIds);

  final String repositoryId;
  final String repositoryName;
  final StreamRepositoryLocation location;
  StreamRepositoryIndexSnapshot index;
  final Map<String, String> collectionIds;
}

final class GroupPreview {
  GroupPreview({
    required this.session,
    required this.collectionId,
    required this.selectedNames,
    required this.resultsByKey,
    required this.expectedDigests,
    required this.fingerprint,
    Set<String> qualifiedNames = const <String>{},
  }) : qualifiedNames = Set<String>.from(qualifiedNames);

  final RepositoryRemoteSession session;
  final String collectionId;
  final Set<String> selectedNames;
  final Map<String, StreamRepositoryRuleResult> resultsByKey;
  final Map<String, String> expectedDigests;
  String fingerprint;
  Set<String> qualifiedNames;
}

final class PendingInstall {
  PendingInstall({
    required this.baseSnapshotId,
    required this.groups,
    required this.viewPreview,
    required this.downloadsBytes,
  });

  final String? baseSnapshotId;
  final List<GroupPreview> groups;
  StreamRepositoryPreview viewPreview;
  int downloadsBytes;
}

abstract class RepositoryBindingState
    extends State<StreamRepositoryBindingView> {
  late final StreamSourceSnapshotBinding repoSnapshotBinding;
  StreamSourceSnapshotDocument? _document;
  StreamSourceSnapshotDocument? get repoDocument => _document;
  set repoDocument(StreamSourceSnapshotDocument? value) {
    final changed = !repoLoading && value?.snapshotId != _document?.snapshotId;
    _document = value;
    if (changed) widget.onSaved?.call();
  }

  Timer? backgroundTimer;
  StreamRequestCancellation? backgroundToken;
  StreamRequestCancellation? healthToken;
  Map<String, SourceHealthResult> health = {};
  bool repoLoading = true;
  bool repoBusy = false;
  String? repoLoadingStage;
  String? repoErrorMessage;
  String? repoNoticeMessage;
  StreamRequestCancellation? repoCancellation;
  int repoGeneration = 0;
  bool repoDisposed = false;
  StreamRepositoryTab? repoForcedTab;
  int repoViewRevision = 0;

  final Map<String, RepositoryRemoteSession> repoSessions =
      <String, RepositoryRemoteSession>{};
  final Map<String, StreamRepositoryStatus> repoStatus =
      <String, StreamRepositoryStatus>{};
  final Map<String, String> repoStatusMessage = <String, String>{};
  PendingInstall? repoPendingInstall;
  StreamRepositoryPreview? repoInstallPreview;
  StreamRepositoryResult? repoInstallResult;
  bool repoNetworkFailure = false;
  bool repoContinueAfterSourceAdded = false;
  StreamRepositoryLocation? repoLastFailedLocation;
  String? repoLastFailedRepositoryId;

  StreamSourceSnapshotAggregate get repoAggregate =>
      repoDocument?.aggregate ?? StreamSourceSnapshotAggregate.empty();

  StreamSourceCollectionSnapshot get repoCollection => repoAggregate.collection;

  DateTime repoNow() => (widget.clock ?? DateTime.now)();

  @override
  void initState() {
    super.initState();
    repoSnapshotBinding = StreamSourceSnapshotBinding(
      repositoryResolver: widget.repositoryResolver,
      clock: widget.clock,
    );
    unawaited(_reload());
  }

  @override
  void dispose() {
    backgroundTimer?.cancel();
    backgroundToken?.cancel();
    healthToken?.cancel();
    repoSnapshotBinding.cache.dispose();
    repoDisposed = true;
    repoGeneration += 1;
    repoCancellation?.cancel();
    repoCancellation = null;
    repoBusy = false;
    repoLoadingStage = null;
    super.dispose();
  }

  ({StreamRepositoryFetcher fetcher, void Function() close}) _openSession(String host) {
    final override = widget.transportForTesting;
    if (override != null) return override(host);
    final session = StreamRepositoryBindingView.defaultTransportForHost(host);
    return (fetcher: session.fetcher, close: session.close);
  }

  Future<T> withRepositoryClient<T>(
    StreamRepositoryLocation location,
    Future<T> Function(StreamRepositoryClient client) action, {
    StreamRepositoryClient? sharedClient,
  }) async {
    if (sharedClient != null) return action(sharedClient);
    final injected = widget.repositoryFetcher;
    if (injected != null) {
      return action(StreamRepositoryClient(fetcher: injected, capabilities: widget.repositoryCapabilities));
    }
    final session = _openSession(location.host);
    try {
      return await action(StreamRepositoryClient(fetcher: session.fetcher, capabilities: widget.repositoryCapabilities));
    } finally {
      session.close();
    }
  }

  Future<void> _reload() async {
    final token = repoGeneration;
    final document = await repoSnapshotBinding.read();
    if (repoDisposed || token != repoGeneration) return;
    setState(() {
      repoDocument = document;
      repoLoading = false;
    });
    _scheduleCheck();
  }

  bool repoActive = false;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final active = TickerMode.valuesOf(context).enabled;
    if (active == repoActive) return;
    repoActive = active;
    if (!active) {
      backgroundTimer?.cancel();
      backgroundToken?.cancel();
      healthToken?.cancel();
    } else {
      _scheduleCheck();
    }
  }

  void _scheduleCheck() {
    backgroundTimer?.cancel();
    if (!repoActive || !repoCollection.repositories.any(isSubscribed)) return;
    backgroundTimer = Timer(const Duration(seconds: 5), () {
      if (mounted && repoActive) unawaited(checkSubscriptions());
    });
  }

  void finishBusy({String? error, String? notice}) {
    repoCancellation = null;
    if (!mounted) return;
    setState(() {
      repoBusy = false;
      repoLoadingStage = null;
      repoErrorMessage = error;
      repoNoticeMessage = notice;
    });
  }

  void forceTab(StreamRepositoryTab tab) {
    if (widget.onTabChanged != null) {
      widget.onTabChanged!(tab);
      return;
    }
    repoForcedTab = tab;
    repoViewRevision += 1;
  }

  Future<void> cancelLoading([StreamRequestCancellation? expected]) async {
    final current = repoCancellation;
    if (repoDisposed || !repoBusy || current == null) return;
    if (expected != null && expected != current) return;
    current.cancel();
    repoGeneration += 1;
    finishBusy(error: '已取消，未写入任何更改。');
  }

  Future<bool> commitCollection(
    StreamSourceCollectionSnapshot nextCollection, {
    String? notice,
    bool preservePendingInstall = false,
    bool orderOnly = false,
    int? guardToken,
    StreamRuleBindingSnapshot? rules,
    Map<String, Object?>? preferences,
  }) async {
    final base = repoDocument;
    final aggregate = repoAggregate.copyWith(
      collection: nextCollection,
      ruleBinding: rules,
      workPreferences: preferences,
    );
    final preview = repoSnapshotBinding.previewFrom(base, aggregate);
    if (repoDisposed || (guardToken != null && guardToken != repoGeneration)) {
      return false;
    }
    final StreamSourceSnapshotDocument? updated;
    if (guardToken != null) {
      if (!repoBusy || repoCancellation == null) return false;
      setState(() {
        repoCancellation = null;
        repoLoadingStage = '正在保存来源配置…';
        repoNoticeMessage = null;
      });
      final saved = await saveRepositoryPreview(repoSnapshotBinding, preview, () => repoDisposed);
      if (repoDisposed) return false;
      updated = saved.document;
      if (saved.error != null) {
        if (updated != null && updated.snapshotId != base?.snapshotId) {
          health = {};
          clearStreamRuleSessions();
          repoDocument = updated;
        }
        rejectPendingInstall(saved.error!);
        return false;
      }
    } else {
      final result = await repoSnapshotBinding.confirm(preview);
      if (repoDisposed) return false;
      if (result.outcome != StreamRuleSnapshotSaveOutcome.added) {
        finishBusy(error: '保存来源配置冲突或失败，已保留原配置。');
        return false;
      }
      updated = await repoSnapshotBinding.read();
    }
    if (repoDisposed) return false;
    setState(() {
      if (!orderOnly) {
        health = {};
        clearStreamRuleSessions();
      }
      repoDocument = updated ?? repoDocument;
      if (!preservePendingInstall) {
        repoPendingInstall = null;
        repoInstallPreview = null;
        repoInstallResult = null;
      }
      repoErrorMessage = null;
      repoNoticeMessage = notice ?? '已保存。';
    });
    return true;
  }

  void clearPendingInstallState() {
    repoPendingInstall = null;
    repoInstallPreview = null;
  }

  void rejectPendingInstall(String message) {
    if (!mounted) return;
    setState(() {
      clearPendingInstallState();
      repoInstallResult = null;
    });
    finishBusy(error: message);
  }

  // ----------------------------------------------------------------- HTTPS

  Future<void> previewDirectImport(List<String> payloads);

  Future<void> reviewHttps(String raw) async {
    if (repoBusy) return;
    final StreamRepositoryLocation location;
    try {
      location = StreamRepositoryLocation.parse(raw);
    } on StreamRepositoryException catch (error) {
      if (mounted) setState(() => repoErrorMessage = error.message);
      return;
    }
    final confirmed = await confirmScope(<StreamRepositoryLocation>[location]);
    if (confirmed != true || !mounted) return;
    await fetchRemote(location: location);
  }

  Future<bool?> confirmScope(
    List<StreamRepositoryLocation> locations, {
    String? title,
  }) {
    final tokens = VelaAppearanceScope.of(context);
    final lines = <Widget>[];
    for (final location in locations) {
      lines.add(
        Text(
          '${location.host} · ${location.directoryUri}\n请求文件：${location.indexUri}\n播放来源文件：同目录 <name>.json',
          style: TextStyle(
            color: tokens.textSecondaryColor,
            fontSize: VelaTypographyTokens.label,
            height: 1.45,
          ),
        ),
      );
      lines.add(const SizedBox(height: 8));
    }
    return showControlCenterDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: tokens.surfaceColor,
        shape: RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.dialogRadius,
          side: BorderSide(color: tokens.hairlineBorderColor),
        ),
        title: Text(
          title ?? '确认网络访问范围',
          style: TextStyle(color: tokens.textPrimaryColor, fontSize: VelaTypographyTokens.display, fontWeight: FontWeight.w700),
        ),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                ...lines,
                Text(
                  '确认后仅读取上述 HTTPS 文件。若为索引，仅按选择访问同域同目录的规则文件。单站规则仅直导，不会订阅。'
                  '不访问播放来源内站点，不注册系统协议，不提供默认仓库或推荐。',
                  style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
                ),
              ],
            ),
          ),
        ),
        actions: <Widget>[
          TextButton(key: const ValueKey<String>('repository-network-cancel'), onPressed: () => Navigator.of(dialogContext).pop(false), child: const Text('取消')),
          FilledButton(
            key: const ValueKey<String>('repository-network-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: tokens.accentColor, foregroundColor: tokens.onAccentColor,
              shape: const RoundedRectangleBorder(borderRadius: VelaVisualTokensFlutterX.controlRadius),
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true), child: const Text('确认范围并访问'),
          ),
        ],
      ),
    );
  }

  Future<void> _previewSingle(String text) async {
    repoNetworkFailure = false;
    repoLastFailedLocation = null;
    repoLastFailedRepositoryId = null;
    clearPendingInstallState();
    repoInstallResult = null;
    await previewDirectImport([text]);
  }

  Future<void> fetchRemote({
    required StreamRepositoryLocation location,
    String? repositoryId,
    bool cancelAfter = false,
    StreamRequestCancellation? sharedCancellation,
    StreamRepositoryClient? sharedClient,
  }) async {
    final token = repositoryId == null ? ++repoGeneration : repoGeneration;
    final cancellation = sharedCancellation ?? StreamRequestCancellation();
    if (!cancelAfter) repoCancellation = cancellation;
    if (mounted) {
      setState(() {
        repoBusy = true;
        repoLoadingStage = '正在读取索引或单站规则…';
        repoErrorMessage = null;
      });
      if (repositoryId != null) {
        repoStatus[repositoryId] = StreamRepositoryStatus.refreshing;
      }
    }
    try {
      final preview = await withRepositoryClient(
        location, (c) => c.loadPreview(location, cancellation: cancellation), sharedClient: sharedClient,
      );
      if (repoDisposed || token != repoGeneration) return;
      final index = preview.index;
      if (index == null) {
        if (repositoryId != null) {
          throw const StreamRepositoryException(
            'notIndex',
            '仓库更新需要索引，收到的是单站规则。',
          );
        }
        await _previewSingle(preview.singleRule!);
        return;
      }
      final session = _prepareSession(
        location: location,
        index: index,
        existingRepositoryId: repositoryId,
      );
      repoSessions[session.repositoryId] = session;
      if (repositoryId == null &&
          repoCollection.repositoryOrNull(session.repositoryId) != null) {
        repoStatusMessage[session.repositoryId] = updateSummary(session);
      }
      repoNetworkFailure = false;
      repoLastFailedLocation = null;
      repoLastFailedRepositoryId = null;
      repoPendingInstall = null;
      repoInstallPreview = null;
      if (repositoryId != null) {
        repoStatus[repositoryId] = StreamRepositoryStatus.ready;
        repoStatusMessage[repositoryId] = updateSummary(session);
      }
      if (!cancelAfter) {
        finishBusy(notice: '已读取索引 ${index.entries.length} 项；索引不代表可播放，请选择后预览。');
        if (repoForcedTab != StreamRepositoryTab.discover && mounted) {
          setState(() => forceTab(StreamRepositoryTab.discover));
        }
      } else if (mounted) {
        setState(() {});
      }
    } on StreamRepositoryException catch (error) {
      if (repoDisposed || token != repoGeneration) return;
      repoNetworkFailure = error.isNetworkFailure;
      repoLastFailedLocation = location;
      repoLastFailedRepositoryId = repositoryId;
      if (repositoryId != null) {
        repoStatus[repositoryId] = error.isNetworkFailure
            ? StreamRepositoryStatus.networkFailure
            : StreamRepositoryStatus.idle;
        repoStatusMessage[repositoryId] = error.message;
      }
      if (!cancelAfter) {
        finishBusy(error: error.message.isEmpty ? '仓库请求失败' : error.message);
      }
    } catch (_) {
      if (repoDisposed || token != repoGeneration) return;
      repoNetworkFailure = false;
      const message = '处理仓库响应失败，请检查索引和规则格式。';
      if (repositoryId != null) {
        repoStatus[repositoryId] = StreamRepositoryStatus.idle;
        repoStatusMessage[repositoryId] = message;
      }
      if (!cancelAfter) finishBusy(error: message);
    }
  }

  RepositoryRemoteSession _prepareSession({
    required StreamRepositoryLocation location,
    required StreamRepositoryIndexSnapshot index,
    String? existingRepositoryId,
  }) {
    final collection = repoCollection;
    StreamSourceRepository? existing;
    if (existingRepositoryId != null) {
      existing = collection.repositoryOrNull(existingRepositoryId);
    } else {
      for (final repo in collection.repositories) {
        if (repo.upstreamId == location.upstreamId &&
            (repo.sourceOrigin == null || repo.sourceOrigin == index.origin)) {
          existing = repo;
          break;
        }
      }
    }
    if (existing != null) {
      final collectionIds = <String, String>{};
      final repo = existing;
      for (final r1Collection in index.collections) {
        String? localId;
        for (final local in repo.collections) {
          if (local.upstreamId == r1Collection.name) {
            localId = local.collectionId;
            break;
          }
        }
        if (localId == null) {
          final existingIds = repo.collections
              .map((item) => item.collectionId)
              .toSet();
          existingIds.addAll(collectionIds.values);
          localId = _allocateId(existingIds, 'collection');
        }
        collectionIds[r1Collection.name] = localId;
      }
      return RepositoryRemoteSession(
        repositoryId: existing.repositoryId,
        repositoryName: existing.name,
        location: location,
        index: index,
        collectionIds: collectionIds,
      );
    }
    final previous = repoSessions.values
        .where((s) => s.location.indexUri == location.indexUri)
        .firstOrNull;
    final repoIds = <String>{
      for (final repo in collection.repositories) repo.repositoryId,
      for (final session in repoSessions.values) session.repositoryId,
    };
    final repositoryId =
        existingRepositoryId ??
        previous?.repositoryId ??
        _allocateId(repoIds, 'repo');
    var probe = collection;
    final repoName = _suggestName(location);
    probe = addSourceRepository(
      probe,
      repositoryId: repositoryId,
      upstreamId: location.upstreamId,
      sourceOrigin: index.origin,
      name: repoName,
      kind: StreamSourceRepositoryKind.k1Index,
    );
    final collectionIds = <String, String>{};
    var currentRepo = probe.repositoryOrNull(repositoryId)!;
    for (final r1Collection in index.collections) {
      final localId = _allocateId(
        currentRepo.collections.map((c) => c.collectionId).toSet(),
        'collection',
      );
      probe = addSourceCollection(
        probe,
        repositoryId: repositoryId,
        collectionId: localId,
        upstreamId: r1Collection.name,
        name: r1Collection.name == 'default' ? '默认集合' : r1Collection.name,
      );
      collectionIds[r1Collection.name] = localId;
      currentRepo = probe.repositoryOrNull(repositoryId)!;
    }
    return RepositoryRemoteSession(
      repositoryId: repositoryId,
      repositoryName: repoName,
      location: location,
      index: index,
      collectionIds: collectionIds,
    );
  }

  String _allocateId(Iterable<String> existing, String prefix) {
    var max = 0;
    final pattern = RegExp('^${RegExp.escape(prefix)}-([0-9]+)\$');
    for (final id in existing) {
      final match = pattern.firstMatch(id);
      if (match == null) continue;
      final value = int.tryParse(match.group(1)!);
      if (value != null && value > max) max = value;
    }
    return '$prefix-${max + 1}';
  }

  String _suggestName(StreamRepositoryLocation location) {
    final path = Uri.parse(location.upstreamId).path;
    return path == '/' || path.isEmpty
        ? location.host
        : '${location.host}${path.endsWith('/') ? path.substring(0, path.length - 1) : path}';
  }

  StreamSourceCollectionSnapshot withShells(
    StreamSourceCollectionSnapshot base,
    RepositoryRemoteSession session,
  ) {
    var snapshot = base;
    var repository = snapshot.repositoryOrNull(session.repositoryId);
    if (repository == null) {
      snapshot = addSourceRepository(
        snapshot,
        repositoryId: session.repositoryId,
        upstreamId: session.location.upstreamId,
        sourceOrigin: session.index.origin,
        name: session.repositoryName,
        kind: StreamSourceRepositoryKind.k1Index,
      );
    }
    for (final r1Collection in session.index.collections) {
      final currentRepository = snapshot.repositoryOrNull(session.repositoryId);
      if (currentRepository == null) break;
      if (currentRepository.collections.any(
        (c) => c.upstreamId == r1Collection.name,
      )) {
        continue;
      }
      final localId =
          session.collectionIds[r1Collection.name] ??
          _allocateId(
            currentRepository.collections.map((c) => c.collectionId).toSet(),
            'collection',
          );
      session.collectionIds[r1Collection.name] = localId;
      snapshot = addSourceCollection(
        snapshot,
        repositoryId: session.repositoryId,
        collectionId: localId,
        upstreamId: r1Collection.name,
        name: r1Collection.name == 'default' ? '默认集合' : r1Collection.name,
      );
    }
    return snapshot;
  }

  bool isSubscribed(StreamSourceRepository repo) =>
      repo.enabled &&
      !repo.detached &&
      !repo.updatesStopped &&
      repo.upstreamId != null &&
      repoAggregate.workPreferences['subscription.${repo.repositoryId}'] ==
          repo.upstreamId;

  String updateSummary(RepositoryRemoteSession session) {
    final repo = repoCollection.repositoryOrNull(session.repositoryId);
    final versions = {
      for (final group in repo?.collections ?? <StreamSourceCollection>[])
        for (final item in group.items)
          (group.upstreamId, item.upstreamId): item.version,
    };
    final changed = session.index.entries.where((e) {
      final installed = versions[(e.collection, e.name)];
      return installed != null && installed != e.version;
    }).length;
    final rejected = session.index.rejectedEntries;
    return '已检查 ${session.index.entries.length} 项，$changed 项版本有变化。'
        '${rejected.isEmpty ? '' : '已跳过 ${rejected.length} 项：${rejected.first.message}'}';
  }

  Future<void> checkSubscriptions() async {
    final token = backgroundToken = StreamRequestCancellation();
    for (final repo
        in repoCollection.repositories.where(isSubscribed).toList()) {
      if (repoDisposed || token.isCancelled || repoBusy) return;
      final base = repoDocument;
      final generation = repoGeneration;
      if (repoCollection.repositoryOrNull(repo.repositoryId) != repo) continue;
      try {
        final location = StreamRepositoryLocation.parse(repo.upstreamId!);
        final index = await withRepositoryClient(location, (c) => c.loadIndex(repo.upstreamId!, cancellation: token));
        if (repoDisposed ||
            token.isCancelled ||
            repoBusy ||
            repoDocument != base ||
            generation != repoGeneration ||
            repoPendingInstall != null) {
          return;
        }
        final session = _prepareSession(
          location: location,
          index: index,
          existingRepositoryId: repo.repositoryId,
        );
        setState(() {
          repoSessions[repo.repositoryId] = session;
          repoStatusMessage[repo.repositoryId] = updateSummary(session);
        });
      } catch (_) {
        // A failed background refresh leaves the last good session untouched.
      }
    }
  }

  Future<void> editSubscription(String id) async {
    if (repoBusy) return;
    var value = repoCollection.repositoryOrNull(id)?.upstreamId ?? '';
    final raw = await showDialog<String>(
      context: context,
      builder: (ctx) => Theme(
        data: controlCenterTheme(ctx, VelaAppearanceScope.of(ctx)),
        child: AlertDialog(
          title: const Text('编辑订阅地址'),
          content: TextFormField(initialValue: value, onChanged: (s) => value = s),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, value), child: const Text('继续')),
          ],
        ),
      ),
    );
    if (raw != null && mounted) await subscribe(raw, id: id);
  }

  Future<void> subscribe(String raw, {String? id}) async {
    if (repoBusy || repoLoading) return;
    final base = repoDocument;
    final StreamRepositoryLocation location;
    try {
      location = StreamRepositoryLocation.parse(raw);
    } on StreamRepositoryException catch (e) {
      setState(() => repoErrorMessage = e.message);
      return;
    }
    final url = location.upstreamId;
    if (url.length > 128) {
      setState(() => repoErrorMessage = '请使用不超过 128 个字符的仓库目录地址。');
      return;
    }
    if (repoCollection.repositories.any(
      (r) => r.repositoryId != id && r.upstreamId == url,
    )) {
      setState(() => repoErrorMessage = '已添加这个仓库，请在原仓库上检查更新或编辑订阅。');
      return;
    }
    if (await confirmScope([
              location,
            ], title: '订阅后，每次打开来源页将自动检查更新。已安装的规则需手动确认更新。') !=
            true ||
        !mounted ||
        base != repoDocument ||
        repoBusy) {
      return;
    }
    final token = ++repoGeneration;
    final cancel = repoCancellation = StreamRequestCancellation();
    setState(() {
      repoBusy = true;
      repoNetworkFailure = false;
      repoErrorMessage = null;
      repoLoadingStage = '正在检查订阅…';
    });
    try {
      final preview = await withRepositoryClient(location, (c) => c.loadPreview(location, cancellation: cancel));
      if (repoDisposed || token != repoGeneration) return;
      if (base != repoDocument) {
        finishBusy(error: '配置已改变，请重试。');
        return;
      }
      final index = preview.index;
      if (index == null) {
        if (id != null) {
          finishBusy(error: '订阅更新需要仓库索引，单站规则请单独直导。');
          return;
        }
        await _previewSingle(preview.singleRule!);
        return;
      }
      final session = _prepareSession(
        location: location,
        index: index,
        existingRepositoryId: id,
      );
      final key = session.repositoryId;
      final old = repoCollection.repositoryOrNull(key);

      final next = old == null
          ? withShells(repoCollection, session)
          : repoCollection.copyWith(
              revision: repoCollection.revision + 1,
              repositories: [
                for (final r in repoCollection.repositories)
                  if (r == old)
                    r.copyWith(
                      upstreamId: url,
                      sourceOrigin: index.origin,
                      name: _suggestName(location),
                      clearLastIndexDigest: true,
                      clearSafeVersion: true,
                      updatesStopped: false,
                      detached: false,
                    )
                  else
                    r,
              ],
            );
      if (!await commitCollection(
        next,
        guardToken: token,
        preferences: {
          ...repoAggregate.workPreferences,
          'subscription.$key': url,
        },
      )) {
        return;
      }
      if (repoDisposed || token != repoGeneration) return;
      repoSessions.removeWhere(
        (_, s) => s.location.indexUri == location.indexUri,
      );
      repoSessions[key] = session;
      repoNetworkFailure = false;
      repoLastFailedLocation = null;
      repoLastFailedRepositoryId = null;
      repoStatus[key] = StreamRepositoryStatus.ready;
      repoStatusMessage[key] = updateSummary(session);
      finishBusy(notice: '已保存订阅，请在发现页选择要安装的来源。');
    } catch (e) {
      if (mounted && token == repoGeneration) {
        finishBusy(
          error: e is StreamRepositoryException
              ? e.message
              : '订阅保存失败，请检查仓库地址和索引内容。',
        );
      }
    }
  }

  Future<void> runHealth(Map<String, Uri?> targets) async {
    if (!repoActive || healthToken != null || repoBusy) return;
    final base = repoDocument;
    final cancel = StreamRequestCancellation();
    setState(() {
      healthToken = cancel;
      health = {};
    });
    try {
      final result =
          await const StreamSourceProbePool(
            maxConcurrency: 4,
            requestTimeout: Duration(seconds: 6),
          ).checkHealth(
            targets,
            cancellation: cancel,
            requestForTesting: widget.healthRequestForTesting,
          );
      if (mounted && !cancel.isCancelled && base == repoDocument) {
        applyStreamSourceHealth(result);
        setState(() => health = result);
      }
    } finally {
      cancel.cancel();
      if (mounted && repoActive) {
        setState(() => healthToken = null);
      } else {
        healthToken = null;
      }
    }
  }

  Future<void> disableDead({Set<String>? deprecated}) async {
    if (repoBusy) return;
    final dead = deprecated ?? health.keys
        .where((k) => health[k]?.status == SourceHealth.dead)
        .toSet();
    var next = repoCollection;
    final rules = repoAggregate.ruleBinding;
    for (final repo in repoCollection.repositories) {
      for (final group in repo.collections) {
        for (final item in group.items) {
          final id = StreamSourceSnapshotCodec.projectedRepositoryRuleId(
            repositoryId: repo.repositoryId,
            collectionId: group.collectionId,
            itemId: item.itemId,
          );
          if (dead.contains(id)) {
            next = setSourceItemEnabled(
              next,
              repo.repositoryId,
              group.collectionId,
              item.itemId,
              false,
            );
          }
        }
      }
    }
    bool deadDirect(StreamSourceItem item) => dead.contains(
      StreamSourceSnapshotCodec.projectedDirectRuleId(item.itemId),
    );
    if (next.directItems.any(deadDirect)) {
      next = next.copyWith(
        revision: next.revision + 1,
        directItems: [
          for (final item in next.directItems)
            deadDirect(item) ? item.copyWith(enabled: false) : item,
        ],
      );
    }
    await commitCollection(
      next,
      rules: rules.copyWith(
        rules: [
          for (final rule in rules.rules)
            dead.contains(rule.ruleId) ? rule.copyWith(enabled: false) : rule,
        ],
      ),
      notice: deprecated == null ? '已停用 ${dead.length} 个失效来源。' : '已停用 ${dead.length} 个下架来源。',
    );
  }

  String? healthLabel(String id) {
    final result = health[id];
    return result == null
        ? null
        : '${result.status.label} · ${result.elapsedMs} 毫秒 ${result.reason}'
              .trimRight();
  }
  Widget healthPanel(StreamRuleBindingSnapshot snapshot, {bool showResults = true}) {
    final tokens = VelaAppearanceScope.of(context);
    final targets = {for (final r in snapshot.rules) if (r.enabled) r.ruleId: r};
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('仅请求已启用来源的站点首页，不验证视频播放。每项最多 6 秒。', style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor)),
        if (healthToken != null) ...[
          Text('正在检查 ${targets.length} 个来源', style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor)),
          const LinearProgressIndicator(),
        ],
        Wrap(children: [
          FilledButton(
            onPressed: healthToken?.cancel ?? (targets.isEmpty || repoBusy ? null : () => runHealth({for (final r in targets.values) r.ruleId: r.compiled.baseUri})),
            child: Text(healthToken == null ? '一键本地测活' : '取消测活'),
          ),
          if (health.values.any((r) => r.status == SourceHealth.dead))
            TextButton(onPressed: disableDead, child: const Text('停用全部失效来源')),
        ]),
        if (showResults)
          for (final e in health.entries)
            if (targets.containsKey(e.key))
              Text('${targets[e.key]!.document.name} · ${healthLabel(e.key)}', style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor)),
      ],
    );
  }
}
