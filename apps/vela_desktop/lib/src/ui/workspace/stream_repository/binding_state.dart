import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../media/remote/auth/stream_transport.dart';
import '../../../media/stream_repository_index.dart';
import '../../../media/stream_source_collection.dart';
import '../../../storage/sqlite_library_repository.dart';
import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';
import '../stream_repository_view.dart';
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
  StreamSourceSnapshotDocument? repoDocument;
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
    repoDisposed = true;
    repoGeneration += 1;
    repoCancellation?.cancel();
    super.dispose();
  }

  StreamRepositoryFetcher _fetcherFor(StreamRepositoryLocation location) {
    final injected = widget.repositoryFetcher;
    if (injected != null) return injected;
    return StreamTransportRepositoryFetcher(
      StreamRepositoryBindingView.defaultTransportForHost(location.host),
    );
  }

  StreamRepositoryClient clientFor(StreamRepositoryLocation location) =>
      StreamRepositoryClient(
        fetcher: _fetcherFor(location),
        capabilities: widget.repositoryCapabilities,
      );

  Future<void> _reload() async {
    final token = repoGeneration;
    final document = await repoSnapshotBinding.read();
    if (repoDisposed || token != repoGeneration) return;
    setState(() {
      repoDocument = document;
      repoLoading = false;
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
    repoForcedTab = tab;
    repoViewRevision += 1;
  }

  Future<void> cancelLoading() async {
    repoCancellation?.cancel();
    repoGeneration += 1;
    finishBusy(error: '已取消，未写入任何更改。');
  }

  Future<bool> commitCollection(
    StreamSourceCollectionSnapshot nextCollection, {
    String? notice,
    bool preservePendingInstall = false,
    int? guardToken,
  }) async {
    if (repoDisposed || (guardToken != null && guardToken != repoGeneration)) {
      return false;
    }
    final base = repoDocument;
    final aggregate = repoAggregate.copyWith(collection: nextCollection);
    final preview = repoSnapshotBinding.previewFrom(base, aggregate);
    if (repoDisposed || (guardToken != null && guardToken != repoGeneration)) {
      return false;
    }
    final result = await repoSnapshotBinding.confirm(preview);
    if (repoDisposed) return false;
    if (result.outcome != StreamRuleSnapshotSaveOutcome.added) {
      finishBusy(error: '保存来源配置冲突或失败，已保留原配置。');
      return false;
    }
    final updated = await repoSnapshotBinding.read();
    if (repoDisposed) return false;
    setState(() {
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
          '${location.host} · ${location.directoryUri}\n索引：${location.indexUri}\n播放来源文件：同目录 <name>.json',
          style: const TextStyle(
            color: Colors.white70,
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
          style: const TextStyle(
            color: Colors.white,
            fontSize: VelaTypographyTokens.display,
            fontWeight: FontWeight.w700,
          ),
        ),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                ...lines,
                const Text(
                  '确认后仅访问上述 HTTPS 同域同目录的 index.json 与播放来源文件；'
                  '不访问播放来源内站点，不注册系统协议，不提供默认仓库或推荐。',
                  style: controlCenterSecondaryText,
                ),
              ],
            ),
          ),
        ),
        actions: <Widget>[
          TextButton(
            key: const ValueKey<String>('repository-network-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey<String>('repository-network-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: tokens.accentColor,
              foregroundColor: tokens.onAccentColor,
              shape: const RoundedRectangleBorder(
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
              ),
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认范围并访问'),
          ),
        ],
      ),
    );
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
        repoLoadingStage = '正在读取仓库索引…';
        repoErrorMessage = null;
      });
      if (repositoryId != null) {
        repoStatus[repositoryId] = StreamRepositoryStatus.refreshing;
      }
    }
    final client = sharedClient ?? clientFor(location);
    try {
      final index = await client.loadIndex(
        location.directoryUri.toString(),
        cancellation: cancellation,
      );
      if (repoDisposed || token != repoGeneration) return;
      final session = _prepareSession(
        location: location,
        index: index,
        existingRepositoryId: repositoryId,
      );
      repoSessions[session.repositoryId] = session;
      repoNetworkFailure = false;
      repoLastFailedLocation = null;
      repoLastFailedRepositoryId = null;
      repoPendingInstall = null;
      repoInstallPreview = null;
      if (repositoryId != null) {
        repoStatus[repositoryId] = StreamRepositoryStatus.ready;
        repoStatusMessage.remove(repositoryId);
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
      repoNetworkFailure = true;
      repoLastFailedLocation = location;
      repoLastFailedRepositoryId = repositoryId;
      if (repositoryId != null) {
        repoStatus[repositoryId] = StreamRepositoryStatus.networkFailure;
        repoStatusMessage[repositoryId] = error.message;
      }
      if (!cancelAfter) {
        finishBusy(error: error.message.isEmpty ? '仓库请求失败' : error.message);
      }
    } catch (_) {
      if (repoDisposed || token != repoGeneration) return;
      repoNetworkFailure = true;
      if (!cancelAfter) finishBusy(error: '仓库请求失败');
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
        if (repo.upstreamId == location.directoryUri.toString() &&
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
    final repoIds = <String>{
      for (final repo in collection.repositories) repo.repositoryId,
      for (final session in repoSessions.values) session.repositoryId,
    };
    final repositoryId = _allocateId(repoIds, 'repo');
    var probe = collection;
    final repoName = _suggestName(location);
    probe = addSourceRepository(
      probe,
      repositoryId: repositoryId,
      upstreamId: location.directoryUri.toString(),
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
    final path = location.directoryUri.path;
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
        upstreamId: session.location.directoryUri.toString(),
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
}
