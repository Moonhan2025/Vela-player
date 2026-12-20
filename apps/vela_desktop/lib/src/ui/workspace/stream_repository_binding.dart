import 'dart:async';
import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../media/remote/auth/stream_transport.dart';
import '../../media/stream_repository_index.dart';
import '../../media/stream_rule_adapter.dart';
import '../../media/stream_rule_import.dart';
import '../../media/stream_source_collection.dart';
import '../../storage/sqlite_library_repository.dart';
import '../appearance_tokens_ext.dart';
import '../control_center/control_center_widgets.dart';
import 'stream_repository_view.dart';
import 'stream_rule_binding.dart';
import 'stream_share_binding.dart';
import 'stream_share_view.dart';
import 'stream_source_snapshot_binding.dart';

class StreamRepositoryBindingView extends StatefulWidget {
  const StreamRepositoryBindingView({
    super.key,
    required this.repositoryResolver,
    this.repositoryFetcher,
    this.repositoryCapabilities = const StreamRepositoryCapabilities.standard(),
    this.pickDirectRuleFiles,
    this.pasteDirectRuleText,
    this.shareEntry,
    this.shareClipboard,
    this.shareFiles,
    this.approvedPublicReferences = const <String>{},
    this.sharePolicies = const <String, StreamShareSourcePolicy>{},
    this.onContinueOriginalIntent,
    this.clock,
    this.initialTab = StreamRepositoryTab.discover,
  });

  final Future<SqliteLibraryRepository?> Function() repositoryResolver;
  final StreamRepositoryFetcher? repositoryFetcher;
  final StreamRepositoryCapabilities repositoryCapabilities;
  final Future<List<String>?> Function()? pickDirectRuleFiles;
  final Future<String?> Function()? pasteDirectRuleText;
  final ValueChanged<String>? shareEntry;
  final StreamShareClipboardAdapter? shareClipboard;
  final StreamShareFileAdapter? shareFiles;
  final Set<String> approvedPublicReferences;
  final Map<String, StreamShareSourcePolicy> sharePolicies;
  final VoidCallback? onContinueOriginalIntent;
  final DateTime Function()? clock;
  final StreamRepositoryTab initialTab;

  static StreamTransport defaultTransportForHost(String host) => StreamTransport(
    allowedHosts: <String>{host},
    addressPolicy: const StreamAddressPolicy.desktop(),
  );

  @override
  State<StreamRepositoryBindingView> createState() =>
      _StreamRepositoryBindingViewState();
}

final class _RemoteSession {
  _RemoteSession({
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

final class _GroupPreview {
  _GroupPreview({
    required this.session,
    required this.collectionId,
    required this.selectedNames,
    required this.resultsByKey,
    required this.expectedDigests,
    required this.fingerprint,
    Set<String> qualifiedNames = const <String>{},
  }) : qualifiedNames = Set<String>.from(qualifiedNames);

  final _RemoteSession session;
  final String collectionId;
  final Set<String> selectedNames;
  final Map<String, StreamRepositoryRuleResult> resultsByKey;
  final Map<String, String> expectedDigests;
  String fingerprint;
  Set<String> qualifiedNames;
}

final class _PendingInstall {
  _PendingInstall({
    required this.baseSnapshotId,
    required this.groups,
    required this.viewPreview,
    required this.downloadsBytes,
  });

  final String? baseSnapshotId;
  final List<_GroupPreview> groups;
  StreamRepositoryPreview viewPreview;
  int downloadsBytes;
}

final class _DirectPreviewEntry {
  const _DirectPreviewEntry({
    required this.name,
    required this.dispositionLabel,
    required this.versionLabel,
    required this.message,
    this.differences = const <String>[],
    this.permissionExpansions = const <String>[],
    this.declaredPermissions = const <String>[],
  });

  final String name;
  final String dispositionLabel;
  final String versionLabel;
  final String message;
  final List<String> differences;
  final List<String> permissionExpansions;
  final List<String> declaredPermissions;
}

final class _PendingDirectImport {
  _PendingDirectImport({
    required this.baseSnapshotId,
    required this.payloads,
    required this.entries,
    required this.addedCount,
    required this.conflictCount,
    required this.duplicateCount,
    required this.invalidCount,
    required this.unsupportedCount,
  });

  final String? baseSnapshotId;
  final List<String> payloads;
  final List<_DirectPreviewEntry> entries;
  final int addedCount;
  final int conflictCount;
  final int duplicateCount;
  final int invalidCount;
  final int unsupportedCount;

  bool get requiresAcknowledgement =>
      conflictCount > 0 ||
      entries.any((entry) => entry.permissionExpansions.isNotEmpty);
}

final class _RepositoryShareClipboard implements StreamShareClipboardAdapter {
  const _RepositoryShareClipboard({
    this.delegate,
    this.onWrite,
  });

  final StreamShareClipboardAdapter? delegate;
  final ValueChanged<String>? onWrite;

  @override
  Future<bool> writeText(String text) async {
    final selected = delegate;
    if (selected != null) return selected.writeText(text);
    final callback = onWrite;
    if (callback != null) {
      callback(text);
      return true;
    }
    return const SystemStreamShareClipboardAdapter().writeText(text);
  }

  @override
  Future<String?> readText() async {
    final selected = delegate ?? const SystemStreamShareClipboardAdapter();
    return selected.readText();
  }
}

class _StreamRepositoryBindingViewState
    extends State<StreamRepositoryBindingView> {
  late final StreamSourceSnapshotBinding _snapshotBinding;
  StreamSourceSnapshotDocument? _document;
  bool _loading = true;
  bool _busy = false;
  String? _loadingStage;
  String? _errorMessage;
  String? _noticeMessage;
  StreamRequestCancellation? _cancellation;
  int _generation = 0;
  bool _disposed = false;
  StreamRepositoryTab? _forcedTab;
  int _viewRevision = 0;

  final Map<String, _RemoteSession> _sessions =
      <String, _RemoteSession>{};
  final Map<String, StreamRepositoryStatus> _repoStatus =
      <String, StreamRepositoryStatus>{};
  final Map<String, String> _repoStatusMessage = <String, String>{};
  _PendingInstall? _pendingInstall;
  StreamRepositoryPreview? _installPreview;
  StreamRepositoryResult? _installResult;
  bool _networkFailure = false;
  bool _continueAfterSourceAdded = false;
  StreamRepositoryLocation? _lastFailedLocation;
  String? _lastFailedRepositoryId;

  StreamSourceSnapshotAggregate get _aggregate =>
      _document?.aggregate ?? StreamSourceSnapshotAggregate.empty();

  StreamSourceCollectionSnapshot get _collection => _aggregate.collection;

  DateTime _now() => (widget.clock ?? DateTime.now)();

  @override
  void initState() {
    super.initState();
    _snapshotBinding = StreamSourceSnapshotBinding(
      repositoryResolver: widget.repositoryResolver,
      clock: widget.clock,
    );
    unawaited(_reload());
  }

  @override
  void dispose() {
    _disposed = true;
    _generation += 1;
    _cancellation?.cancel();
    super.dispose();
  }

  StreamRepositoryFetcher _fetcherFor(StreamRepositoryLocation location) {
    final injected = widget.repositoryFetcher;
    if (injected != null) return injected;
    return StreamTransportRepositoryFetcher(
      StreamRepositoryBindingView.defaultTransportForHost(location.host),
    );
  }

  StreamRepositoryClient _clientFor(StreamRepositoryLocation location) =>
      StreamRepositoryClient(
        fetcher: _fetcherFor(location),
        capabilities: widget.repositoryCapabilities,
      );

  Future<void> _reload() async {
    final token = _generation;
    final document = await _snapshotBinding.read();
    if (_disposed || token != _generation) return;
    setState(() {
      _document = document;
      _loading = false;
    });
  }

  void _finishBusy({String? error, String? notice}) {
    _cancellation = null;
    if (!mounted) return;
    setState(() {
      _busy = false;
      _loadingStage = null;
      _errorMessage = error;
      _noticeMessage = notice;
    });
  }

  void _forceTab(StreamRepositoryTab tab) {
    _forcedTab = tab;
    _viewRevision += 1;
  }

  Future<void> _cancelLoading() async {
    _cancellation?.cancel();
    _generation += 1;
    _finishBusy(error: '已取消，未写入任何更改。');
  }

  Future<bool> _commitCollection(
    StreamSourceCollectionSnapshot nextCollection, {
    String? notice,
    bool preservePendingInstall = false,
    int? guardToken,
  }) async {
    if (_disposed || (guardToken != null && guardToken != _generation)) {
      return false;
    }
    final base = _document;
    final aggregate = _aggregate.copyWith(collection: nextCollection);
    final preview = _snapshotBinding.previewFrom(base, aggregate);
    if (_disposed || (guardToken != null && guardToken != _generation)) {
      return false;
    }
    final result = await _snapshotBinding.confirm(preview);
    if (_disposed) return false;
    if (result.outcome != StreamRuleSnapshotSaveOutcome.added) {
      _finishBusy(error: '保存来源配置冲突或失败，已保留原配置。');
      return false;
    }
    final updated = await _snapshotBinding.read();
    if (_disposed) return false;
    setState(() {
      _document = updated ?? _document;
      if (!preservePendingInstall) {
        _pendingInstall = null;
        _installPreview = null;
        _installResult = null;
      }
      _errorMessage = null;
      _noticeMessage = notice ?? '已保存。';
    });
    return true;
  }

  void _clearPendingInstallState() {
    _pendingInstall = null;
    _installPreview = null;
  }

  void _rejectPendingInstall(String message) {
    if (!mounted) return;
    setState(() {
      _clearPendingInstallState();
      _installResult = null;
    });
    _finishBusy(error: message);
  }

  // ----------------------------------------------------------------- HTTPS

  Future<void> _reviewHttps(String raw) async {
    if (_busy) return;
    final StreamRepositoryLocation location;
    try {
      location = StreamRepositoryLocation.parse(raw);
    } on StreamRepositoryException catch (error) {
      if (mounted) setState(() => _errorMessage = error.message);
      return;
    }
    final confirmed = await _confirmScope(<StreamRepositoryLocation>[location]);
    if (confirmed != true || !mounted) return;
    await _fetchRemote(location: location);
  }

  Future<bool?> _confirmScope(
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

  Future<void> _fetchRemote({
    required StreamRepositoryLocation location,
    String? repositoryId,
    bool cancelAfter = false,
    StreamRequestCancellation? sharedCancellation,
    StreamRepositoryClient? sharedClient,
  }) async {
    final token = repositoryId == null ? ++_generation : _generation;
    final cancellation = sharedCancellation ?? StreamRequestCancellation();
    if (!cancelAfter) _cancellation = cancellation;
    if (mounted) {
      setState(() {
        _busy = true;
        _loadingStage = '正在读取仓库索引…';
        _errorMessage = null;
      });
      if (repositoryId != null) {
        _repoStatus[repositoryId] = StreamRepositoryStatus.refreshing;
      }
    }
    final client = sharedClient ?? _clientFor(location);
    try {
      final index = await client.loadIndex(
        location.directoryUri.toString(),
        cancellation: cancellation,
      );
      if (_disposed || token != _generation) return;
      final session = _prepareSession(
        location: location,
        index: index,
        existingRepositoryId: repositoryId,
      );
      _sessions[session.repositoryId] = session;
      _networkFailure = false;
      _lastFailedLocation = null;
      _lastFailedRepositoryId = null;
      _pendingInstall = null;
      _installPreview = null;
      if (repositoryId != null) {
        _repoStatus[repositoryId] = StreamRepositoryStatus.ready;
        _repoStatusMessage.remove(repositoryId);
      }
      if (!cancelAfter) {
        _finishBusy(
          notice: '已读取索引 ${index.entries.length} 项；索引不代表可播放，请选择后预览。',
        );
        if (_forcedTab != StreamRepositoryTab.discover && mounted) {
          setState(() => _forceTab(StreamRepositoryTab.discover));
        }
      } else if (mounted) {
        setState(() {});
      }
    } on StreamRepositoryException catch (error) {
      if (_disposed || token != _generation) return;
      _networkFailure = true;
      _lastFailedLocation = location;
      _lastFailedRepositoryId = repositoryId;
      if (repositoryId != null) {
        _repoStatus[repositoryId] = StreamRepositoryStatus.networkFailure;
        _repoStatusMessage[repositoryId] = error.message;
      }
      if (!cancelAfter) {
        _finishBusy(error: error.message.isEmpty ? '仓库请求失败' : error.message);
      }
    } catch (_) {
      if (_disposed || token != _generation) return;
      _networkFailure = true;
      if (!cancelAfter) _finishBusy(error: '仓库请求失败');
    }
  }

  _RemoteSession _prepareSession({
    required StreamRepositoryLocation location,
    required StreamRepositoryIndexSnapshot index,
    String? existingRepositoryId,
  }) {
    final collection = _collection;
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
      return _RemoteSession(
        repositoryId: existing.repositoryId,
        repositoryName: existing.name,
        location: location,
        index: index,
        collectionIds: collectionIds,
      );
    }
    final repoIds = <String>{
      for (final repo in collection.repositories) repo.repositoryId,
      for (final session in _sessions.values) session.repositoryId,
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
    return _RemoteSession(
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

  StreamSourceCollectionSnapshot _withShells(
    StreamSourceCollectionSnapshot base,
    _RemoteSession session,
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

  // --------------------------------------------------------------- preview

  Future<void> _runPreviewSelection(
    StreamRepositorySelectionRequest request,
  ) async {
    if (_busy) return;
    final token = ++_generation;
    final cancellation = StreamRequestCancellation();
    _cancellation = cancellation;
    setState(() {
      _busy = true;
      _loadingStage = '正在下载并校验所选播放来源…';
      _errorMessage = null;
      _pendingInstall = null;
      _installPreview = null;
      _installResult = null;
    });
    try {
      final grouped = <String, Map<String, List<StreamRepositoryCandidateRef>>>{};
      for (final ref in request.refs) {
        grouped
            .putIfAbsent(ref.repositoryId, () => <String, List<StreamRepositoryCandidateRef>>{})
            .putIfAbsent(ref.collectionId, () => <StreamRepositoryCandidateRef>[])
            .add(ref);
      }
      final groups = <_GroupPreview>[];
      var totalBytes = 0;
      for (final repoEntry in grouped.entries) {
        final session = _sessions[repoEntry.key];
        if (session == null) {
          _finishBusy(error: '仓库索引尚未加载，请先手动刷新仓库。');
          return;
        }
        final client = _clientFor(session.location);
        for (final collectionEntry in repoEntry.value.entries) {
          final selected = collectionEntry.value;
          final selectedNames = selected.map((ref) => ref.name).toSet();
          final entries = <StreamRepositoryEntry>[];
          for (final entry in session.index.entries) {
            if (session.collectionIds[entry.collection] != collectionEntry.key) {
              continue;
            }
            if (selectedNames.contains(entry.name)) entries.add(entry);
          }
          if (entries.isEmpty) {
            _finishBusy(error: '所选条目与当前索引不匹配，请重新读取仓库。');
            return;
          }
          final keys = entries.map((entry) => entry.key).toSet();
          final batch = await client.downloadRules(
            session.index,
            keys: keys,
            cancellation: cancellation,
          );
          if (_disposed || token != _generation) return;
          final resultsByKey = <String, StreamRepositoryRuleResult>{
            for (final result in batch.results) result.entry.key: result,
          };
          totalBytes += batch.totalBytes;
          final expectedDigests = <String, String>{
            for (final result in batch.results)
              if (result.digest != null) result.entry.key: result.digest!,
          };
          final confirmed = client.confirmBatch(
            session.index,
            batch,
            expectedDigests: expectedDigests,
          );
          final confirmedByKey = <String, StreamRepositoryRuleResult>{
            for (final result in confirmed.results)
              result.entry.key: result,
          };
          final selectionResults = <String, StreamRepositoryRuleResult>{
            for (final entry in entries)
              entry.key: confirmedByKey[entry.key] ?? resultsByKey[entry.key]!,
          };
          final ruleJsonByFile = _ruleJsonByFile(selectionResults, selectedNames);
          final candidate = _withShells(_collection, session);
          final preview = previewSourceUpdates(
            candidate,
            repositoryId: session.repositoryId,
            collectionId: collectionEntry.key,
            index: session.index,
            ruleJsonByFile: ruleJsonByFile,
          );
          if (!preview.indexReachable ||
              preview.updatesStopped ||
              preview.collectionPaused) {
            _finishBusy(
              error: !preview.indexReachable
                  ? '仓库来源已失效，已停止更新。'
                  : preview.updatesStopped
                  ? '仓库已停用或停止更新，已停止更新。'
                  : '集合已暂停，已停止更新。',
            );
            return;
          }
          final qualifiedNames = _qualifiedNamesFor(preview, selectedNames);
          final fingerprint = _previewFingerprint(preview, qualifiedNames);
          groups.add(
            _GroupPreview(
              session: session,
              collectionId: collectionEntry.key,
              selectedNames: selectedNames,
              resultsByKey: selectionResults,
              expectedDigests: expectedDigests,
              fingerprint: fingerprint,
              qualifiedNames: qualifiedNames,
            ),
          );
        }
      }
      final pending = _PendingInstall(
        baseSnapshotId: _document?.snapshotId,
        groups: groups,
        viewPreview: _buildInstallPreviewModel(groups),
        downloadsBytes: totalBytes,
      );
      if (_disposed || token != _generation) return;
      _pendingInstall = pending;
      _installPreview = pending.viewPreview;
      if (_forcedTab != StreamRepositoryTab.discover && mounted) {
        setState(() {
          _forcedTab = StreamRepositoryTab.discover;
          _viewRevision += 1;
        });
      }
      _finishBusy(notice: '预览已生成，确认前不会写入配置。');
    } on StreamRepositoryException catch (error) {
      if (!_disposed && token == _generation) {
        _finishBusy(error: error.message.isEmpty ? '仓库请求失败' : error.message);
      }
    } catch (error) {
      if (!_disposed && token == _generation) {
        _finishBusy(error: error is StreamSourceCollectionException
            ? error.message
            : '预览失败，未写入配置。');
      }
    }
  }

  Map<String, String> _ruleJsonByFile(
    Map<String, StreamRepositoryRuleResult> results,
    Set<String> selectedNames,
  ) {
    final map = <String, String>{};
    for (final result in results.values) {
      if (!selectedNames.contains(result.entry.name)) continue;
      final rule = result.rule;
      if (result.status != StreamRepositoryRuleStatus.confirmed || rule == null) {
        continue;
      }
      map['${result.entry.name}.json'] = jsonEncode(rule.payload);
    }
    return map;
  }

  bool _isApplicableChangeKind(StreamSourceUpdateKind kind) =>
      kind == StreamSourceUpdateKind.added ||
      kind == StreamSourceUpdateKind.versionChanged ||
      kind == StreamSourceUpdateKind.contentChanged ||
      kind == StreamSourceUpdateKind.metadataChanged ||
      kind == StreamSourceUpdateKind.permissionExpanded;

  Set<String> _qualifiedNamesFor(
    StreamSourceUpdatePreview preview,
    Set<String> selectedNames,
  ) {
    final changesByKey = <String, StreamSourceUpdateChange>{
      for (final change in preview.changes) change.key: change,
    };
    final qualified = <String>{};
    for (final name in selectedNames) {
      final change = changesByKey[name];
      if (change != null &&
          change.canApply &&
          _isApplicableChangeKind(change.kind)) {
        qualified.add(name);
      }
    }
    return qualified;
  }

  String _previewFingerprint(
    StreamSourceUpdatePreview preview,
    Set<String> selectedNames,
  ) {
    final changes = <String>[];
    for (final change in preview.changes) {
      if (!selectedNames.contains(change.key)) continue;
      final draftPermissions = change.draft?.permissions.toJson().toString() ?? '';
      changes.add(
        '${change.kind.name}:${change.key}:${change.oldItem?.version}:'
        '${change.newVersion}:${change.oldRuleDigest}:${change.newRuleDigest}:'
        '${change.permissionExpanded}:${change.canApply}:${change.reasonCode}:'
        '$draftPermissions',
      );
    }
    changes.sort();
    return '${preview.indexDigest}|${preview.localRevision}|'
        '${preview.indexReachable}|${preview.updatesStopped}|'
        '${preview.collectionPaused}|${changes.join('||')}';
  }

  StreamRepositoryPreview _buildInstallPreviewModel(
    List<_GroupPreview> groups,
  ) {
    final entries = <StreamRepositoryPreviewEntry>[];
    for (final group in groups) {
      final session = group.session;
      final r1Collection = session.index.collections.firstWhere(
        (collection) =>
            session.collectionIds[collection.name] == group.collectionId,
        orElse: () => session.index.collections.first,
      );
      final candidate = _withShells(_collection, session);
      final ruleJsonByFile = _ruleJsonByFile(
        group.resultsByKey,
        group.selectedNames,
      );
      final preview = previewSourceUpdates(
        candidate,
        repositoryId: session.repositoryId,
        collectionId: group.collectionId,
        index: session.index,
        ruleJsonByFile: ruleJsonByFile,
      );
      final byKey = <String, StreamSourceUpdateChange>{
        for (final change in preview.changes) change.key: change,
      };
      final collection = candidate.collectionOrNull(
        session.repositoryId,
        group.collectionId,
      );
      final existingByUpstream = <String, StreamSourceItem>{
        for (final item in collection?.items ?? const <StreamSourceItem>[])
          if (item.upstreamId != null) item.upstreamId!: item,
      };
      final resultsByName = <String, StreamRepositoryRuleResult>{
        for (final result in group.resultsByKey.values)
          result.entry.name: result,
      };
      for (final entry in session.index.entries) {
        if (entry.collection != r1Collection.name) continue;
        if (!group.selectedNames.contains(entry.name)) continue;
        final change = byKey[entry.name];
        if (change == null) {
          if (existingByUpstream.containsKey(entry.name)) {
            entries.add(
              StreamRepositoryPreviewEntry(
                kind: StreamRepositoryPreviewKind.duplicate,
                name: entry.name,
                version: entry.version,
                message: '已安装且内容一致',
                repositoryId: session.repositoryId,
                collectionId: group.collectionId,
                qualifiedOverride: false,
              ),
            );
          }
          continue;
        }
        final result = resultsByName[entry.name];
        final detail = result == null
            ? null
            : [
                result.status.label,
                if (result.message.trim().isNotEmpty) result.message.trim(),
                if (result.code.trim().isNotEmpty) result.code.trim(),
              ].join(' · ');
        entries.add(
          _mapChange(
            session.repositoryId,
            group.collectionId,
            change,
            detail: detail,
          ),
        );
      }
      for (final change in preview.changes) {
        if (change.kind == StreamSourceUpdateKind.delisted) {
          entries.add(
            _mapChange(
              session.repositoryId,
              group.collectionId,
              change,
              overrideMessage: '播放来源已下架；不会随本次确认自动下架，请在已安装中单独处理',
            ),
          );
        }
      }
      for (final rejected in session.index.rejectedEntries) {
        if (rejected.collection != r1Collection.name) continue;
        final message = rejected.message.trim().isEmpty
            ? rejected.code
            : '${rejected.message.trim()} · ${rejected.code}';
        entries.add(
          StreamRepositoryPreviewEntry(
            kind: rejected.code == 'duplicateEntry'
                ? StreamRepositoryPreviewKind.conflict
                : StreamRepositoryPreviewKind.excluded,
            name: rejected.name ?? 'rejected-${rejected.sourceOrder}',
            message: message,
            repositoryId: session.repositoryId,
            collectionId: group.collectionId,
            qualifiedOverride: false,
          ),
        );
      }
    }
    return StreamRepositoryPreview(entries: entries);
  }

  StreamRepositoryPreviewEntry _mapChange(
    String repositoryId,
    String collectionId,
    StreamSourceUpdateChange change, {
    String? detail,
    String? overrideMessage,
  }) {
    final kind = switch (change.kind) {
      StreamSourceUpdateKind.added => StreamRepositoryPreviewKind.added,
      StreamSourceUpdateKind.versionChanged ||
      StreamSourceUpdateKind.contentChanged ||
      StreamSourceUpdateKind.metadataChanged ||
      StreamSourceUpdateKind.permissionExpanded =>
        StreamRepositoryPreviewKind.updated,
      StreamSourceUpdateKind.delisted => StreamRepositoryPreviewKind.removed,
      StreamSourceUpdateKind.lost ||
      StreamSourceUpdateKind.invalid => StreamRepositoryPreviewKind.failed,
      StreamSourceUpdateKind.dangerous ||
      StreamSourceUpdateKind.blocked => StreamRepositoryPreviewKind.excluded,
    };
    var message = overrideMessage ?? change.reasonMessage;
    if (overrideMessage == null &&
        detail != null &&
        detail.trim().isNotEmpty &&
        detail.trim() != message.trim()) {
      message = message.trim().isEmpty ? detail.trim() : '${message.trim()}：${detail.trim()}';
    }
    return StreamRepositoryPreviewEntry(
      kind: kind,
      name: change.upstreamId,
      version: change.newVersion ?? change.oldVersion,
      message: message,
      permissionExpansion: change.permissionExpanded,
      retryable:
          change.kind == StreamSourceUpdateKind.lost ||
          change.kind == StreamSourceUpdateKind.invalid,
      repositoryId: repositoryId,
      collectionId: collectionId,
      qualifiedOverride:
          change.canApply && _isApplicableChangeKind(change.kind),
    );
  }

  Future<void> _retryPreviewFailure(StreamRepositoryPreviewEntry entry) async {
    final pending = _pendingInstall;
    if (pending == null || _busy) return;
    final repoId = entry.repositoryId;
    final collectionId = entry.collectionId;
    if (repoId == null || collectionId == null) return;
    final group = pending.groups
        .where((g) =>
            g.session.repositoryId == repoId && g.collectionId == collectionId)
        .firstOrNull;
    if (group == null) return;
    final storedKey = group.resultsByKey.keys.firstWhere(
      (item) => item.endsWith('/${entry.name}'),
      orElse: () => group.session.index.entries
          .firstWhere(
            (item) =>
                item.name == entry.name &&
                group.session.collectionIds[item.collection] == collectionId,
            orElse: () => group.session.index.entries.first,
          )
          .key,
    );
    final token = _generation;
    final cancellation = StreamRequestCancellation();
    _cancellation = cancellation;
    setState(() {
      _busy = true;
      _loadingStage = '正在重试失败项…';
      _errorMessage = null;
    });
    try {
      final client = _clientFor(group.session.location);
      final result = await client.retryEntry(
        group.session.index,
        storedKey,
        cancellation: cancellation,
      );
      if (_disposed || token != _generation) return;
      final updatedResults = Map<String, StreamRepositoryRuleResult>.from(
        group.resultsByKey,
      );
      updatedResults[result.entry.key] = result;
      final updatedDigests = Map<String, String>.from(group.expectedDigests);
      if (result.digest != null) {
        updatedDigests[result.entry.key] = result.digest!;
      }
      final batch = StreamRepositoryDownloadBatch(
        results: updatedResults.values.toList(growable: false),
      );
      final confirmed = client.confirmBatch(
        group.session.index,
        batch,
        expectedDigests: updatedDigests,
      );
      final confirmedByKey = <String, StreamRepositoryRuleResult>{
        for (final item in confirmed.results) item.entry.key: item,
      };
      for (final item in updatedResults.entries) {
        final replacement = confirmedByKey[item.key];
        if (replacement != null) updatedResults[item.key] = replacement;
      }
      final ruleJsonByFile = _ruleJsonByFile(
        updatedResults,
        group.selectedNames,
      );
      final candidate = _withShells(_collection, group.session);
      final preview = previewSourceUpdates(
        candidate,
        repositoryId: group.session.repositoryId,
        collectionId: group.collectionId,
        index: group.session.index,
        ruleJsonByFile: ruleJsonByFile,
      );
      if (!preview.indexReachable ||
          preview.updatesStopped ||
          preview.collectionPaused) {
        _finishBusy(error: '仓库或集合状态已失效，已停止更新。');
        return;
      }
      final qualifiedNames = _qualifiedNamesFor(preview, group.selectedNames);
      group.qualifiedNames = qualifiedNames;
      group.fingerprint = _previewFingerprint(preview, qualifiedNames);
      final rebuiltGroups = pending.groups
          .map(
            (item) => identical(item, group)
                ? _GroupPreview(
                    session: group.session,
                    collectionId: group.collectionId,
                    selectedNames: group.selectedNames,
                    resultsByKey: updatedResults,
                    expectedDigests: updatedDigests,
                    fingerprint: group.fingerprint,
                    qualifiedNames: qualifiedNames,
                  )
                : item,
          )
          .toList(growable: false);
      final nextPending = _PendingInstall(
        baseSnapshotId: pending.baseSnapshotId,
        groups: rebuiltGroups,
        viewPreview: _buildInstallPreviewModel(rebuiltGroups),
        downloadsBytes: pending.downloadsBytes,
      );
      _pendingInstall = nextPending;
      _installPreview = nextPending.viewPreview;
      _finishBusy(notice: '失败项已重试并重新预览。');
    } on StreamRepositoryException catch (error) {
      if (!_disposed && token == _generation) {
        _finishBusy(error: error.message);
      }
    } catch (_) {
      if (!_disposed && token == _generation) {
        _finishBusy(error: '重试失败，未写入配置。');
      }
    }
  }

  Future<void> _cancelInstallPreview() async {
    if (_busy) return;
    setState(() {
      _pendingInstall = null;
      _installPreview = null;
      _installResult = null;
      _continueAfterSourceAdded = false;
      _errorMessage = null;
      _noticeMessage = '已取消预览，未写入任何更改。';
    });
  }

  Future<void> _dismissResult() async {
    if (_busy) return;
    if (mounted) {
      setState(() {
        _installResult = null;
        _continueAfterSourceAdded = false;
      });
    }
  }

  Future<void> _continueFromResult() async {
    if (_busy) return;
    final result = _installResult;
    if (result == null || !result.canContinue) return;
    setState(() {
      _installResult = null;
    });
    if (_continueAfterSourceAdded) {
      _continueAfterSourceAdded = false;
      widget.onContinueOriginalIntent?.call();
    }
  }

  Future<void> _confirmInstallPreview() async {
    final pending = _pendingInstall;
    if (pending == null || _busy) return;
    final previewSummary = pending.viewPreview;
    final token = ++_generation;
    final cancellation = StreamRequestCancellation();
    _cancellation = cancellation;
    setState(() {
      _busy = true;
      _loadingStage = '正在复核索引、权限与本地修订…';
      _errorMessage = null;
    });
    try {
      final latestDoc = await _snapshotBinding.read();
      if (_disposed || token != _generation) return;
      final latestCollection = latestDoc?.aggregate.collection ?? _collection;
      for (final group in pending.groups) {
        final repo = latestCollection.repositoryOrNull(
          group.session.repositoryId,
        );
        if (repo == null) continue;
        final collection = repo.collectionOrNull(group.collectionId);
        if (!repo.enabled ||
            repo.updatesStopped ||
            repo.detached ||
            (collection != null && collection.paused)) {
          _rejectPendingInstall('仓库或集合状态已失效，已停止更新。');
          return;
        }
      }
      if (latestDoc?.snapshotId != pending.baseSnapshotId) {
        _rejectPendingInstall('播放来源配置已变化，请重新预览。');
        return;
      }
      if (!pending.groups.any((group) => group.qualifiedNames.isNotEmpty)) {
        _rejectPendingInstall('没有可应用的合格播放来源，请重试失败项或取消。');
        return;
      }
      var evolving = latestCollection;
      for (final group in pending.groups) {
        evolving = _withShells(evolving, group.session);
        final currentRepo = evolving.repositoryOrNull(
          group.session.repositoryId,
        );
        final currentCollection = currentRepo?.collectionOrNull(
          group.collectionId,
        );
        if (currentRepo == null ||
            !currentRepo.enabled ||
            currentRepo.updatesStopped ||
            currentRepo.detached ||
            currentCollection == null ||
            currentCollection.paused) {
          _rejectPendingInstall('仓库或集合状态已失效，已停止更新。');
          return;
        }
        final client = _clientFor(group.session.location);
        final latestIndex = await client.loadIndex(
          group.session.location.indexUri.toString(),
          cancellation: cancellation,
        );
        if (_disposed || token != _generation) return;
        if (latestIndex.indexDigest != group.session.index.indexDigest ||
            latestIndex.recomputeIndexDigest() !=
                group.session.index.indexDigest ||
            latestIndex.origin != group.session.index.origin) {
          _rejectPendingInstall('索引正文已变化，请重新读取并预览。');
          return;
        }
        final qualifiedNames = group.qualifiedNames;
        if (qualifiedNames.isEmpty) continue;
        final selectedEntries = <StreamRepositoryEntry>[];
        for (final entry in latestIndex.entries) {
          final localCollectionId =
              group.session.collectionIds[entry.collection];
          if (localCollectionId != group.collectionId) continue;
          if (!qualifiedNames.contains(entry.name)) continue;
          selectedEntries.add(entry);
        }
        final foundNames = selectedEntries.map((entry) => entry.name).toSet();
        if (foundNames.length != qualifiedNames.length ||
            !foundNames.containsAll(qualifiedNames)) {
          _rejectPendingInstall('选中的合格播放来源索引条目已变化，请重新预览。');
          return;
        }
        final keys = selectedEntries.map((entry) => entry.key).toSet();
        final freshBatch = await client.downloadRules(
          latestIndex,
          keys: keys,
          cancellation: cancellation,
        );
        if (_disposed || token != _generation) return;
        final freshByKey = <String, StreamRepositoryRuleResult>{
          for (final result in freshBatch.results) result.entry.key: result,
        };
        final freshConfirmedResults = <String, StreamRepositoryRuleResult>{};
        final freshExpectedDigests = <String, String>{};
        for (final entry in selectedEntries) {
          final fresh = freshByKey[entry.key];
          if (fresh == null) {
            _rejectPendingInstall('复核失败：未返回选中的播放来源正文，请重新预览。');
            return;
          }
          if ((fresh.status != StreamRepositoryRuleStatus.pendingConfirmation &&
                  fresh.status != StreamRepositoryRuleStatus.confirmed) ||
              fresh.digest == null) {
            _rejectPendingInstall(
              '复核失败：部分播放来源正文获取或校验失败，请重新预览或重试。',
            );
            return;
          }
          final oldDigest = group.expectedDigests[entry.key];
          if (oldDigest != null &&
              oldDigest.toLowerCase() != fresh.digest!.toLowerCase()) {
            _rejectPendingInstall('播放来源正文在预览后已变化，请重新预览。');
            return;
          }
          freshExpectedDigests[entry.key] = fresh.digest!;
          freshConfirmedResults[entry.key] = fresh;
        }
        final rechecked = client.confirmBatch(
          latestIndex,
          freshBatch,
          expectedDigests: freshExpectedDigests,
        );
        final recheckedByKey = <String, StreamRepositoryRuleResult>{
          for (final result in rechecked.results) result.entry.key: result,
        };
        for (final entry in selectedEntries) {
          final result = recheckedByKey[entry.key];
          if (result == null ||
              result.status != StreamRepositoryRuleStatus.confirmed ||
              result.rule == null) {
            _rejectPendingInstall('复核失败：选中播放来源正文未通过确认，请重新预览。');
            return;
          }
          freshConfirmedResults[entry.key] = result;
        }
        final ruleJsonByFile = _ruleJsonByFile(
          freshConfirmedResults,
          qualifiedNames,
        );
        if (ruleJsonByFile.length != qualifiedNames.length) {
          _rejectPendingInstall('复核失败：选中播放来源正文不完整，请重新预览。');
          return;
        }
        final freshPreview = previewSourceUpdates(
          evolving,
          repositoryId: group.session.repositoryId,
          collectionId: group.collectionId,
          index: latestIndex,
          ruleJsonByFile: ruleJsonByFile,
          onlyKeys: qualifiedNames,
        );
        if (!freshPreview.indexReachable ||
            freshPreview.updatesStopped ||
            freshPreview.collectionPaused) {
          _rejectPendingInstall('仓库或集合状态已失效，已停止更新。');
          return;
        }
        final freshFingerprint = _previewFingerprint(
          freshPreview,
          qualifiedNames,
        );
        if (freshFingerprint != group.fingerprint) {
          _rejectPendingInstall('播放来源正文、权限或本地修订已变化，请重新预览。');
          return;
        }
        final changesByKey = <String, StreamSourceUpdateChange>{
          for (final change in freshPreview.changes) change.key: change,
        };
        final applyKeys = <String>{};
        for (final name in qualifiedNames) {
          final change = changesByKey[name];
          if (change == null ||
              !change.canApply ||
              !_isApplicableChangeKind(change.kind)) {
            _rejectPendingInstall('选中的合格播放来源已变化，请重新预览。');
            return;
          }
          applyKeys.add(name);
        }
        if (applyKeys.isEmpty) {
          _rejectPendingInstall('没有可应用的合格播放来源，请重试失败项或取消。');
          return;
        }
        final ticket = createSourceUpdateTicket(
          freshPreview,
          selectedKeys: applyKeys,
          now: _now(),
          ttl: const Duration(minutes: 10),
        );
        final applyResult = applySourceUpdate(
          evolving,
          ticket,
          index: latestIndex,
          ruleJsonByFile: ruleJsonByFile,
          now: _now(),
        );
        if (!applyResult.applied) {
          _rejectPendingInstall(applyResult.message);
          return;
        }
        evolving = applyResult.snapshot;
        group.session.index = latestIndex;
      }
      if (_disposed || token != _generation) return;
      _busy = false;
      _loadingStage = null;
      final saved = await _commitCollection(
        evolving,
        notice: '已应用所选更新。',
        preservePendingInstall: true,
        guardToken: token,
      );
      if (_disposed || token != _generation || !saved || !mounted) return;
      final canContinue =
          _continueAfterSourceAdded && widget.onContinueOriginalIntent != null;
      final appliedCount =
          previewSummary.countOf(StreamRepositoryPreviewKind.added) +
          previewSummary.countOf(StreamRepositoryPreviewKind.updated);
      final skippedCount = previewSummary.entries
          .where((entry) => !entry.qualified)
          .length;
      setState(() {
        _clearPendingInstallState();
        _installResult = StreamRepositoryResult(
          title: '安装结果',
          message: canContinue
              ? skippedCount > 0
                    ? '已保存 $appliedCount 项合格播放来源；其余 $skippedCount 项未应用，可继续原请求，不会自动播放。'
                    : '已保存 $appliedCount 项合格播放来源；可继续原请求，不会自动播放。'
              : skippedCount > 0
              ? '已保存 $appliedCount 项合格播放来源；其余 $skippedCount 项未应用。'
              : '已保存 $appliedCount 项合格播放来源。',
          added: previewSummary.countOf(StreamRepositoryPreviewKind.added),
          updated: previewSummary.countOf(StreamRepositoryPreviewKind.updated),
          removed: 0,
          duplicate: previewSummary.countOf(StreamRepositoryPreviewKind.duplicate),
          conflict: previewSummary.countOf(StreamRepositoryPreviewKind.conflict),
          failed: previewSummary.countOf(StreamRepositoryPreviewKind.failed),
          excluded: previewSummary.countOf(StreamRepositoryPreviewKind.excluded),
          canContinue: canContinue,
        );
      });
    } on StreamRepositoryException catch (error) {
      if (!_disposed && token == _generation) {
        _rejectPendingInstall(error.message);
      }
    } catch (error) {
      if (!_disposed && token == _generation) {
        _rejectPendingInstall(
          error is StreamSourceCollectionException
              ? error.message
              : error is StreamStorageRejected
              ? error.message
              : '确认失败，未写入配置。',
        );
      }
    }
  }

  // ------------------------------------------------------- repository mgmt

  Future<void> _refreshRepository(String repositoryId) async {
    if (_busy) return;
    final repo = _collection.repositoryOrNull(repositoryId);
    if (repo == null) return;
    final raw = repo.upstreamId;
    if (raw == null || !raw.startsWith('https://')) {
      setState(() => _errorMessage = '该仓库没有可刷新的 HTTPS 地址。');
      return;
    }
    final StreamRepositoryLocation location;
    try {
      location = StreamRepositoryLocation.parse(raw);
    } on StreamRepositoryException catch (error) {
      setState(() => _errorMessage = error.message);
      return;
    }
    if (await _confirmScope(<StreamRepositoryLocation>[location]) != true ||
        !mounted) {
      return;
    }
    await _fetchRemote(location: location, repositoryId: repositoryId);
  }

  Future<void> _toggleRepository(String id, bool enabled) async {
    if (_busy) return;
    try {
      final next = setRepositoryEnabled(_collection, id, enabled);
      await _commitCollection(next, notice: enabled ? '已启用仓库。' : '已停用仓库。');
    } on StreamSourceCollectionException catch (error) {
      if (mounted) setState(() => _errorMessage = error.message);
    }
  }

  Future<void> _removeRepository(
    String id,
    StreamRepositoryRemovalAction action,
  ) async {
    if (_busy) return;
    final choice = switch (action) {
      StreamRepositoryRemovalAction.keepSources => StreamSourceRemovalChoice.keep,
      StreamRepositoryRemovalAction.disableRepository =>
        StreamSourceRemovalChoice.disable,
      StreamRepositoryRemovalAction.removeSources =>
        StreamSourceRemovalChoice.removeInstalled,
    };
    try {
      final next = removeSourceRepository(
        _collection,
        repositoryId: id,
        choice: choice,
      );
      if (action != StreamRepositoryRemovalAction.disableRepository) {
        _sessions.remove(id);
      }
      await _commitCollection(next, notice: '已处理仓库移除要求。');
    } on StreamSourceCollectionException catch (error) {
      if (mounted) setState(() => _errorMessage = error.message);
    }
  }

  Future<void> _rollbackRepository(String id) async {
    if (_busy) return;
    final result = rollbackSourceRepository(_collection, repositoryId: id);
    if (!result.applied) {
      if (mounted) setState(() => _errorMessage = result.message);
      return;
    }
    await _commitCollection(result.snapshot, notice: result.message);
  }

  // ------------------------------------------------------ collection/items

  Future<void> _toggleCollectionPaused(
    String repositoryId,
    String collectionId,
    bool paused,
  ) async {
    if (_busy) return;
    try {
      final next = setCollectionPaused(
        _collection,
        repositoryId,
        collectionId,
        paused,
      );
      await _commitCollection(next, notice: paused ? '已暂停集合。' : '已恢复集合。');
    } on StreamSourceCollectionException catch (error) {
      if (mounted) setState(() => _errorMessage = error.message);
    }
  }

  Future<void> _pauseAll(bool paused) async {
    if (_busy) return;
    var next = _collection;
    var changed = false;
    try {
      for (final repo in _collection.repositories) {
        for (final collection in repo.collections) {
          if (collection.paused == paused) continue;
          next = setCollectionPaused(
            next,
            repo.repositoryId,
            collection.collectionId,
            paused,
          );
          changed = true;
        }
      }
      if (!changed) {
        setState(() => _noticeMessage = paused ? '所有集合已暂停。' : '所有集合已恢复。');
        return;
      }
      await _commitCollection(next, notice: paused ? '已暂停全部集合。' : '已恢复全部集合。');
    } on StreamSourceCollectionException catch (error) {
      if (mounted) setState(() => _errorMessage = error.message);
    }
  }

  Future<void> _toggleItemPaused(
    StreamRepositoryItemRef ref,
    bool paused,
  ) async {
    if (_busy) return;
    try {
      final next = setSourceItemEnabled(
        _collection,
        ref.repositoryId,
        ref.collectionId,
        ref.itemId,
        !paused,
      );
      await _commitCollection(next, notice: paused ? '已暂停单项。' : '已恢复单项。');
    } on StreamSourceCollectionException catch (error) {
      if (mounted) setState(() => _errorMessage = error.message);
    }
  }

  Future<void> _overrideItem(StreamRepositoryItemRef ref) async {
    if (_busy) return;
    final collection = _collection.collectionOrNull(
      ref.repositoryId,
      ref.collectionId,
    );
    final item = collection?.itemOrNull(ref.itemId);
    if (collection == null || item == null) return;
    final nextPreferred = !collection.preferredItemIds.contains(item.itemId);
    try {
      final next = setSourceItemPreferred(
        _collection,
        ref.repositoryId,
        ref.collectionId,
        ref.itemId,
        nextPreferred,
      );
      await _commitCollection(next, notice: nextPreferred ? '已单项覆盖。' : '已取消单项覆盖。');
    } on StreamSourceCollectionException catch (error) {
      if (mounted) setState(() => _errorMessage = error.message);
    }
  }

  Future<void> _moveItem(StreamRepositoryItemRef ref, int toIndex) async {
    if (_busy) return;
    final collection = _collection.collectionOrNull(
      ref.repositoryId,
      ref.collectionId,
    );
    if (collection == null) return;
    final order = collection.orderedItems.map((item) => item.itemId).toList();
    final from = order.indexOf(ref.itemId);
    if (from < 0 || toIndex < 0 || toIndex >= order.length || from == toIndex) {
      return;
    }
    final id = order.removeAt(from);
    order.insert(toIndex, id);
    try {
      final next = reorderSourceCollection(
        _collection,
        ref.repositoryId,
        ref.collectionId,
        order,
      );
      await _commitCollection(next, notice: '已保存排序。');
    } on StreamSourceCollectionException catch (error) {
      if (mounted) setState(() => _errorMessage = error.message);
    }
  }

  Future<void> _updateCollection(
    String repositoryId,
    String collectionId,
  ) async {
    if (_busy) return;
    final repo = _collection.repositoryOrNull(repositoryId);
    if (repo == null) return;
    final raw = repo.upstreamId;
    if (raw == null || !raw.startsWith('https://')) {
      setState(() => _errorMessage = '该集合所在仓库没有可刷新的 HTTPS 地址。');
      return;
    }
    final location = StreamRepositoryLocation.parse(raw);
    if (await _confirmScope(<StreamRepositoryLocation>[location]) != true ||
        !mounted) {
      return;
    }
    await _fetchRemote(location: location, repositoryId: repositoryId);
    if (!mounted || _busy) return;
    final session = _sessions[repositoryId];
    if (session == null) return;
    final refs = <StreamRepositoryCandidateRef>[];
    for (final entry in session.index.entries) {
      if (session.collectionIds[entry.collection] != collectionId) continue;
      refs.add(
        StreamRepositoryCandidateRef(
          repositoryId: repositoryId,
          collectionId: collectionId,
          name: entry.name,
        ),
      );
    }
    if (refs.isNotEmpty) {
      _finishBusy(); // clear previous fetch notice before preview
      await _runPreviewSelection(
        StreamRepositorySelectionRequest(refs: refs),
      );
    }
  }

  Future<void> _updateAllInstalled() async {
    if (_busy) return;
    final targets = <({StreamRepositoryLocation location, String repositoryId})>[];
    for (final repo in _collection.repositories) {
      final raw = repo.upstreamId;
      if (!repo.enabled || raw == null || !raw.startsWith('https://')) continue;
      try {
        targets.add((
          location: StreamRepositoryLocation.parse(raw),
          repositoryId: repo.repositoryId,
        ));
      } on StreamRepositoryException {
        continue;
      }
    }
    if (targets.isEmpty) {
      setState(() => _errorMessage = '没有可更新的 HTTPS 仓库。');
      return;
    }
    if (await _confirmScope(
          targets.map((item) => item.location).toList(),
          title: '确认批量更新访问范围',
        ) !=
        true || !mounted) {
      return;
    }
    final token = ++_generation;
    final cancellation = StreamRequestCancellation();
    _cancellation = cancellation;
    setState(() {
      _busy = true;
      _loadingStage = '正在刷新全部仓库…';
      _errorMessage = null;
    });
    for (final target in targets) {
      await _fetchRemote(
        location: target.location,
        repositoryId: target.repositoryId,
        cancelAfter: true,
        sharedCancellation: cancellation,
      );
      if (_disposed || token != _generation) return;
    }
    _cancellation = null;
    final refs = <StreamRepositoryCandidateRef>[];
    for (final target in targets) {
      final session = _sessions[target.repositoryId];
      if (session == null) continue;
      for (final entry in session.index.entries) {
        final collectionId = session.collectionIds[entry.collection];
        if (collectionId == null) continue;
        final item = _collection
            .collectionOrNull(target.repositoryId, collectionId)
            ?.items
            .where((candidate) => candidate.upstreamId == entry.name)
            .firstOrNull;
        if (item == null) continue;
        refs.add(
          StreamRepositoryCandidateRef(
            repositoryId: target.repositoryId,
            collectionId: collectionId,
            name: entry.name,
          ),
        );
      }
    }
    if (refs.isEmpty) {
      _finishBusy(error: '没有可更新的已安装来源。');
      return;
    }
    _finishBusy();
    await _runPreviewSelection(
      StreamRepositorySelectionRequest(refs: refs),
    );
  }

  Future<void> _retryNetwork() async {
    final location = _lastFailedLocation;
    final repoId = _lastFailedRepositoryId;
    if (location == null) {
      _networkFailure = false;
      if (mounted) setState(() {});
      return;
    }
    await _fetchRemote(location: location, repositoryId: repoId);
  }

  // ------------------------------------------------------------- direct import

  Future<void> _pickDirectRuleFiles() async {
    final picker = widget.pickDirectRuleFiles;
    if (picker == null || _busy) return;
    List<String>? payloads;
    try {
      payloads = await picker();
    } catch (_) {
      if (mounted) setState(() => _errorMessage = '读取播放来源文件失败，请重试。');
      return;
    }
    if (!mounted || payloads == null || payloads.isEmpty) return;
    await _directImport(payloads);
  }

  Future<void> _pasteDirectRuleText() async {
    final reader = widget.pasteDirectRuleText;
    if (reader == null || _busy) return;
    String? text;
    try {
      text = await reader();
    } catch (_) {
      if (mounted) setState(() => _errorMessage = '读取粘贴内容失败，请重试。');
      return;
    }
    if (!mounted) return;
    if (text == null || text.trim().isEmpty) {
      setState(() => _errorMessage = '未获取到粘贴的播放来源内容，未写入配置。');
      return;
    }
    await _directImport(<String>[text.trim()]);
  }

  String _ruleVersionLabel(StreamRuleDocument document) =>
      document.declaredVersion ?? document.version;

  Set<String> _ruleDomains(StreamRuleDocument document) {
    final hosts = <String>{};
    void visit(Object? value) {
      if (value is String) {
        final uri = Uri.tryParse(value.trim());
        if (uri != null &&
            (uri.scheme == 'http' || uri.scheme == 'https') &&
            uri.host.isNotEmpty) {
          hosts.add(uri.host.toLowerCase());
        }
        return;
      }
      if (value is List) {
        for (final item in value) {
          visit(item);
        }
        return;
      }
      if (value is Map) {
        for (final item in value.values) {
          visit(item);
        }
      }
    }

    visit(document.payload);
    return hosts;
  }

  List<String> _directPermissionExpansions(
    StreamRuleDocument oldDocument,
    StreamRuleDocument newDocument,
  ) {
    final changes = <String>[];
    bool enabled(StreamRuleDocument document, String key) =>
        document.payload[key] == true;
    if (!enabled(oldDocument, 'useNativePlayer') &&
        enabled(newDocument, 'useNativePlayer')) {
      changes.add('原生播放器');
    }
    if (!enabled(oldDocument, 'antiCrawlerEnabled') &&
        enabled(newDocument, 'antiCrawlerEnabled')) {
      changes.add('反爬能力');
    }
    if (!enabled(oldDocument, 'useWebview') &&
        enabled(newDocument, 'useWebview')) {
      changes.add('网页视图');
    }
    final addedDomains = _ruleDomains(
      newDocument,
    ).difference(_ruleDomains(oldDocument)).toList()..sort();
    if (addedDomains.isNotEmpty) {
      changes.add('域名 ${addedDomains.join('、')}');
    }
    return changes;
  }

  List<String> _directDeclaredPermissions(StreamRuleDocument document) {
    final values = <String>[];
    if (document.payload['useNativePlayer'] == true) {
      values.add('原生播放器');
    }
    if (document.payload['antiCrawlerEnabled'] == true) {
      values.add('反爬能力');
    }
    if (document.payload['useWebview'] == true) {
      values.add('网页视图');
    }
    return values;
  }

  List<String> _directDifferences(
    StreamRuleDocument oldDocument,
    StreamRuleDocument newDocument,
  ) {
    final differences = <String>[];
    if (oldDocument.name != newDocument.name) {
      differences.add('名称：${oldDocument.name} → ${newDocument.name}');
    }
    final oldVersion = _ruleVersionLabel(oldDocument);
    final newVersion = _ruleVersionLabel(newDocument);
    if (oldVersion != newVersion ||
        oldDocument.version != newDocument.version) {
      differences.add('版本：$oldVersion → $newVersion');
    }
    if (oldDocument.baseUrl != newDocument.baseUrl) {
      differences.add(
        '基础地址：${oldDocument.baseUrl ?? '未设置'} → ${newDocument.baseUrl ?? '未设置'}',
      );
    }
    const ignored = <String>{
      'name',
      'version',
      'baseUrl',
      'enabled',
      'useNativePlayer',
      'antiCrawlerEnabled',
      'useWebview',
    };
    final changedKeys = <String>[];
    final keys = <String>{
      ...oldDocument.payload.keys,
      ...newDocument.payload.keys,
    };
    for (final key in keys) {
      if (ignored.contains(key)) continue;
      if (jsonEncode(oldDocument.payload[key]) !=
          jsonEncode(newDocument.payload[key])) {
        changedKeys.add(key);
      }
    }
    if (changedKeys.isNotEmpty) {
      changedKeys.sort();
      differences.add('内容字段：${changedKeys.join('、')}');
    }
    if (oldDocument.enabled != newDocument.enabled) {
      differences.add('默认启用：${oldDocument.enabled} → ${newDocument.enabled}');
    }
    if (differences.isEmpty) differences.add('内容已变化');
    return differences;
  }

  Future<_PendingDirectImport?> _buildDirectPreview(
    List<String> payloads,
  ) async {
    final base = await _snapshotBinding.read();
    if (_disposed) return null;
    final baseSnapshotId = base?.snapshotId;
    final existingDocs = <StreamRuleDocument>[];
    if (base != null) {
      final top = StreamRuleBindingSnapshot.parseSnapshot(
        StreamSourceSnapshotCodec.encode(base.aggregate),
      );
      for (final rule in top.rules) {
        existingDocs.add(rule.document);
      }
    }
    final existingById = <String, StreamRuleDocument>{
      for (final document in existingDocs) document.id: document,
    };
    const importer = StreamRuleImporter();
    final batch = importer.importFiles(payloads, existing: existingDocs);
    final rawBatch = importer.importFiles(payloads);
    final rawByIndex = <String, StreamRuleDocument>{};
    for (final entry in rawBatch.entries) {
      final document = entry.rule;
      if (document == null) continue;
      rawByIndex['${entry.sourceIndex}:${entry.ruleIndex}'] = document;
    }
    final entries = <_DirectPreviewEntry>[];
    var added = 0;
    var conflicts = 0;
    var duplicates = 0;
    var invalid = 0;
    var unsupported = 0;
    for (final entry in batch.entries) {
      final incoming =
          entry.rule ?? rawByIndex['${entry.sourceIndex}:${entry.ruleIndex}'];
      final dispositionLabel = switch (entry.disposition) {
        StreamRuleImportDisposition.added => '新增',
        StreamRuleImportDisposition.duplicate => '重复',
        StreamRuleImportDisposition.conflict => '冲突',
        StreamRuleImportDisposition.invalid => '无效',
        StreamRuleImportDisposition.unsupported => '不支持',
      };
      if (entry.disposition == StreamRuleImportDisposition.added) added += 1;
      if (entry.disposition == StreamRuleImportDisposition.conflict) {
        conflicts += 1;
      }
      if (entry.disposition == StreamRuleImportDisposition.duplicate) {
        duplicates += 1;
      }
      if (entry.disposition == StreamRuleImportDisposition.invalid) invalid += 1;
      if (entry.disposition == StreamRuleImportDisposition.unsupported) {
        unsupported += 1;
      }
      final oldDocument = incoming == null ? null : existingById[incoming.id];
      final differences = <String>[];
      final expansions = <String>[];
      final declared = <String>[];
      if (incoming != null) {
        declared.addAll(_directDeclaredPermissions(incoming));
        if (oldDocument != null) {
          differences.addAll(_directDifferences(oldDocument, incoming));
          expansions.addAll(
            _directPermissionExpansions(oldDocument, incoming),
          );
        }
      }
      final messages = <String>[
        for (final diagnostic in entry.diagnostics)
          if (diagnostic.message.trim().isNotEmpty) diagnostic.message,
      ];
      entries.add(
        _DirectPreviewEntry(
          name: incoming?.name ??
              entry.preview?.name ??
              '条目 ${entries.length + 1}',
          dispositionLabel: dispositionLabel,
          versionLabel: incoming == null
              ? (entry.preview?.version ?? '')
              : [
                  if (oldDocument != null)
                    _ruleVersionLabel(oldDocument),
                  _ruleVersionLabel(incoming),
                ].join(' → '),
          message: messages.join('；'),
          differences: List<String>.unmodifiable(differences),
          permissionExpansions: List<String>.unmodifiable(expansions),
          declaredPermissions: List<String>.unmodifiable(declared),
        ),
      );
    }
    return _PendingDirectImport(
      baseSnapshotId: baseSnapshotId,
      payloads: List<String>.unmodifiable(payloads),
      entries: List<_DirectPreviewEntry>.unmodifiable(entries),
      addedCount: added,
      conflictCount: conflicts,
      duplicateCount: duplicates,
      invalidCount: invalid,
      unsupportedCount: unsupported,
    );
  }

  Future<void> _directImport(List<String> payloads) async {
    final token = ++_generation;
    setState(() {
      _busy = true;
      _loadingStage = '正在校验直导播放来源…';
      _errorMessage = null;
    });
    try {
      final pending = await _buildDirectPreview(payloads);
      if (!mounted || _disposed || token != _generation || pending == null) {
        return;
      }
      if (pending.addedCount + pending.conflictCount == 0) {
        _finishBusy(error: '直导内容没有可导入的新增或更新播放来源。');
        return;
      }
      final tokens = VelaAppearanceScope.of(context);
      var acknowledged = !pending.requiresAcknowledgement;
      final confirmed = await showControlCenterDialog<bool>(
        context: context,
        builder: (dialogContext) => StatefulBuilder(
          builder: (dialogContext, setDialogState) => AlertDialog(
            backgroundColor: tokens.surfaceColor,
            shape: RoundedRectangleBorder(
              borderRadius: VelaVisualTokensFlutterX.dialogRadius,
              side: BorderSide(color: tokens.hairlineBorderColor),
            ),
            title: const Text(
              '直导播放来源确认',
              style: TextStyle(
                color: Colors.white,
                fontSize: VelaTypographyTokens.display,
                fontWeight: FontWeight.w700,
              ),
            ),
            content: SizedBox(
              width: 520,
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      '新增 ${pending.addedCount} · 冲突 ${pending.conflictCount} · '
                      '重复 ${pending.duplicateCount} · 无效 ${pending.invalidCount} · '
                      '不支持 ${pending.unsupportedCount}。\n'
                      '请核对差异与权限扩大；取消不会写入播放来源。',
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: VelaTypographyTokens.body,
                        height: 1.5,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Container(
                      key: const ValueKey<String>('repository-direct-preview'),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: tokens.insetSurfaceColor,
                        borderRadius: VelaVisualTokensFlutterX.controlRadius,
                        border: Border.all(color: tokens.hairlineBorderColor),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: <Widget>[
                          for (final (index, entry)
                              in pending.entries.indexed)
                            Padding(
                              key: ValueKey<String>(
                                'repository-direct-preview-entry-$index',
                              ),
                              padding: const EdgeInsets.only(bottom: 6),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: <Widget>[
                                  Text(
                                    '${entry.name} · ${entry.dispositionLabel}'
                                    '${entry.versionLabel.isEmpty ? '' : ' · v${entry.versionLabel}'}',
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: VelaTypographyTokens.label,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  if (entry.message.isNotEmpty)
                                    Text(
                                      entry.message,
                                      style: controlCenterSecondaryText,
                                    ),
                                  for (final difference in entry.differences)
                                    Text(
                                      '差异：$difference',
                                      style: const TextStyle(
                                        color: Colors.white70,
                                        fontSize: VelaTypographyTokens.caption,
                                        height: 1.4,
                                      ),
                                    ),
                                  for (final expansion
                                      in entry.permissionExpansions)
                                    Text(
                                      '权限扩大：$expansion',
                                      style: const TextStyle(
                                        color: kControlCenterWarning,
                                        fontSize: VelaTypographyTokens.caption,
                                        height: 1.4,
                                      ),
                                    ),
                                  if (entry.declaredPermissions.isNotEmpty)
                                    Text(
                                      '权限声明：${entry.declaredPermissions.join('、')}',
                                      style: controlCenterSecondaryText,
                                    ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                    if (pending.requiresAcknowledgement) ...<Widget>[
                      const SizedBox(height: 8),
                      Row(
                        children: <Widget>[
                          Checkbox(
                            key: const ValueKey<String>(
                              'repository-direct-confirm-ack',
                            ),
                            value: acknowledged,
                            activeColor: tokens.accentColor,
                            onChanged: (value) => setDialogState(
                              () => acknowledged = value ?? false,
                            ),
                          ),
                          const Expanded(
                            child: Text(
                              '我已了解冲突差异与权限扩大，确认覆盖并保留旧版本',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: VelaTypographyTokens.label,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
            actions: <Widget>[
              TextButton(
                key: const ValueKey<String>('repository-direct-cancel'),
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('取消'),
              ),
              FilledButton(
                key: const ValueKey<String>('repository-direct-confirm'),
                style: FilledButton.styleFrom(
                  backgroundColor: tokens.accentColor,
                  foregroundColor: tokens.onAccentColor,
                ),
                onPressed: acknowledged
                    ? () => Navigator.of(dialogContext).pop(true)
                    : null,
                child: const Text('确认保存'),
              ),
            ],
          ),
        ),
      );
      if (_disposed || token != _generation) return;
      if (!mounted || confirmed != true) {
        _finishBusy(notice: '已取消直导，未写入播放来源。');
        return;
      }
      final latest = await _snapshotBinding.read();
      if (_disposed || token != _generation) return;
      if (latest?.snapshotId != pending.baseSnapshotId) {
        _finishBusy(error: '播放来源配置已变化，请重新预览后再保存。');
        return;
      }
      final controller = StreamRuleBindingController(
        readSnapshot: _snapshotBinding.readRuleSnapshot,
        writeSnapshot: _snapshotBinding.writeRuleSnapshot,
        clock: widget.clock,
      );
      try {
        await controller.initialize();
        if (!mounted || _disposed || token != _generation) {
          controller.dispose();
          return;
        }
        controller.previewImport(pending.payloads);
        final preview = controller.viewModel.preview;
        if (preview == null || !preview.hasActionableEntries) {
          controller.dispose();
          _finishBusy(error: '直导内容没有可导入的新增或更新播放来源。');
          return;
        }
        final beforeWrite = await _snapshotBinding.read();
        if (!mounted || _disposed || token != _generation) {
          controller.dispose();
          return;
        }
        if (beforeWrite?.snapshotId != pending.baseSnapshotId) {
          controller.dispose();
          _finishBusy(error: '播放来源配置已变化，请重新预览后再保存。');
          return;
        }
        final saved = await controller.confirmImport(
          conflictUpdateConfirmed: pending.requiresAcknowledgement,
        );
        controller.dispose();
        if (_disposed || token != _generation) return;
        if (!saved) {
          _finishBusy(error: '直导失败，已保留原配置。');
          return;
        }
        final updated = await _snapshotBinding.read();
        if (_disposed || !mounted) return;
        final canContinue =
            _continueAfterSourceAdded && widget.onContinueOriginalIntent != null;
        setState(() {
          _document = updated ?? _document;
          _installResult = StreamRepositoryResult(
            title: '直导结果',
            message: canContinue
                ? '已保存直导播放来源；可继续原请求，不会自动播放。'
                : '已保存直导播放来源。',
            added: pending.addedCount,
            updated: pending.conflictCount,
            duplicate: pending.duplicateCount,
            failed: pending.invalidCount,
            excluded: pending.unsupportedCount,
            canContinue: canContinue,
          );
        });
        _finishBusy(notice: '直导播放来源已保存。');
      } catch (_) {
        controller.dispose();
        if (!_disposed && token == _generation) {
          _finishBusy(error: '直导失败，已保留原配置。');
        }
      }
    } catch (_) {
      if (!_disposed && token == _generation) {
        _finishBusy(error: '直导失败，已保留原配置。');
      }
    }
  }

  // ------------------------------------------------------------- unified share

  Future<void> _openShare() async {
    if (!mounted) return;
    await StreamShareBinding.open(
      context,
      repositoryResolver: widget.repositoryResolver,
      clock: widget.clock,
      approvedPublicReferences: widget.approvedPublicReferences,
      policies: widget.sharePolicies,
      clipboard: _RepositoryShareClipboard(
        delegate: widget.shareClipboard,
        onWrite: widget.shareEntry,
      ),
      files: widget.shareFiles ?? const FileSelectorStreamShareFileAdapter(),
      initialTab: StreamShareTab.send,
    );
    if (_disposed || !mounted) return;
    final updated = await _snapshotBinding.read();
    if (_disposed || !mounted) return;
    setState(() {
      _document = updated ?? _document;
    });
  }

  void _addSourceAndContinue() {
    _continueAfterSourceAdded = true;
    setState(() {
      _installResult = null;
      _noticeMessage = '请添加播放来源；保存成功后将继续原请求。';
      _forceTab(StreamRepositoryTab.manage);
    });
  }

  void _cancelMissingSource() {
    _continueAfterSourceAdded = false;
    if (mounted) {
      setState(() {
        _noticeMessage = '已取消添加播放来源，不会触发播放。';
        _errorMessage = null;
      });
    }
  }

  // -------------------------------------------------------------- view model

  StreamRepositoryViewModel _buildViewModel() {
    final aggregate = _aggregate;
    final collection = aggregate.collection;
    final topSnapshot = StreamRuleBindingSnapshot.parseSnapshot(
      StreamSourceSnapshotCodec.encode(aggregate),
    );
    final topVersionById = <String, String>{
      for (final rule in topSnapshot.rules)
        rule.document.id: rule.document.version,
    };
    DateTime? recentFor(String ruleId) {
      final version = topVersionById[ruleId];
      if (version == null) {
        final entries = aggregate.ruleBinding.recentPlayback[ruleId];
        if (entries != null && entries.isNotEmpty) {
          final values = entries.values.toList()..sort();
          return values.last;
        }
        return null;
      }
      return aggregate.projectedRecentPlayback[ruleId]?[version] ??
          aggregate.ruleBinding.recentPlayback[ruleId]?[version];
    }

    final repositories = <StreamRepositoryViewData>[];
    final collections = <StreamRepositoryCollectionViewData>[];
    final installed = <StreamRepositorySourceViewData>[];
    for (final repo in collection.repositories) {
      final syntheticEntries = <StreamRepositoryEntry>[];
      for (final col in repo.collections) {
        collections.add(
          StreamRepositoryCollectionViewData(
            repositoryId: repo.repositoryId,
            repositoryName: repo.name,
            collectionId: col.collectionId,
            name: col.name,
            paused: col.paused,
            enabled: repo.enabled,
            itemCount: col.items.length,
          ),
        );
        for (final (index, item) in col.orderedItems.indexed) {
          syntheticEntries.add(_entryFromItem(item, col, index));
          final projectedId =
              StreamSourceSnapshotCodec.projectedRepositoryRuleId(
                repositoryId: repo.repositoryId,
                collectionId: col.collectionId,
                itemId: item.itemId,
              );
          installed.add(
            StreamRepositorySourceViewData(
              repositoryId: repo.repositoryId,
              repositoryName: repo.name,
              entry: _entryFromItem(item, col, index),
              collectionId: col.collectionId,
              collectionName: col.name,
              itemId: item.itemId,
              maintainerDeclaration: '作者自述，未获 Vela 审核',
              compatible: !item.isBlocked,
              authorized: false,
              authorizationLabel: StreamSourceAuthorizationStatus.unreviewed.label,
              repositoryEnabled: repo.enabled,
              lastPlayedAt:
                  item.enabled &&
                      !item.isBlocked &&
                      repo.enabled &&
                      !col.paused
                  ? recentFor(projectedId)
                  : null,
              installedVersion: item.version,
              paused: !item.enabled,
              preferred: col.preferredItemIds.contains(item.itemId),
              blocked: item.isBlocked,
            ),
          );
        }
      }
      final status =
          _repoStatus[repo.repositoryId] ??
          (repo.updatesStopped
              ? StreamRepositoryStatus.idle
              : StreamRepositoryStatus.ready);
      repositories.add(
        StreamRepositoryViewData(
          repositoryId: repo.repositoryId,
          displayName: repo.name,
          locationLabel: repo.upstreamId ?? repo.sourceOrigin ?? '本地索引',
          enabled: repo.enabled,
          status: status,
          statusMessage:
              _repoStatusMessage[repo.repositoryId] ??
              (repo.detached ? '仓库已分离，仅保留已安装来源' : null),
          canRollback: repo.safeVersion != null,
          entries: syntheticEntries,
        ),
      );
    }
    for (final rule in aggregate.ruleBinding.rules) {
      final payload = rule.document.payload;
      final nativeRecentMap =
          aggregate.ruleBinding.recentPlayback[rule.document.id];
      final nativeRecent = nativeRecentMap?[rule.document.version];
      final nativeEntry = StreamRepositoryEntry(
        collection: 'direct',
        sourceOrder: 0,
        name: rule.document.name,
        version: rule.document.declaredVersion ?? rule.document.version,
        useNativePlayer: payload['useNativePlayer'] == true,
        antiCrawlerEnabled: payload['antiCrawlerEnabled'] == true,
        requiredCapabilities: const <String>[],
        extra: const <String, Object?>{},
        author: rule.document.author,
        lastUpdate: '',
      );
      installed.add(
        StreamRepositorySourceViewData(
          repositoryId: 'direct-native',
          repositoryName: '直导播放来源',
          entry: nativeEntry,
          collectionId: 'direct',
          collectionName: '直导播放来源',
          itemId: rule.document.id,
          maintainerDeclaration: '作者自述，未获 Vela 审核',
          compatible: rule.compiled.compatible &&
              (rule.compiled.playReady || rule.compiled.requiresWebview),
          authorized: false,
          authorizationLabel: StreamSourceAuthorizationStatus.unreviewed.label,
          repositoryEnabled: true,
          lastPlayedAt: rule.enabled ? nativeRecent : null,
          installedVersion: rule.document.version,
          paused: !rule.enabled,
          blocked: false,
          readOnly: true,
        ),
      );
    }

    final sources = <StreamRepositorySourceViewData>[];
    for (final session in _sessions.values) {
      final repo = collection.repositoryOrNull(session.repositoryId);
      final repoEnabled = repo?.enabled ?? true;
      for (final r1Collection in session.index.collections) {
        final localCollectionId = session.collectionIds[r1Collection.name];
        if (localCollectionId == null) continue;
        final localCollection =
            repo?.collectionOrNull(localCollectionId)?.items ??
            (collection.collectionOrNull(
                  session.repositoryId,
                  localCollectionId,
                )?.items ??
                const <StreamSourceItem>[]);
        for (final entry in session.index.entries) {
          if (entry.collection != r1Collection.name) continue;
          final existing = localCollection
              .where((item) => item.upstreamId == entry.name)
              .firstOrNull;
          final caps = <String>[
            ...entry.requiredCapabilities,
            if (entry.useNativePlayer) 'nativeplayer',
            if (entry.antiCrawlerEnabled) 'anticrawler',
          ];
          final verdict = widget.repositoryCapabilities.evaluate(caps);
          DateTime? recent;
          if (existing != null) {
            final projectedId =
                StreamSourceSnapshotCodec.projectedRepositoryRuleId(
                  repositoryId: session.repositoryId,
                  collectionId: localCollectionId,
                  itemId: existing.itemId,
                );
            recent = recentFor(projectedId);
          }
          sources.add(
            StreamRepositorySourceViewData(
              repositoryId: session.repositoryId,
              repositoryName: repo?.name ?? session.repositoryName,
              entry: entry,
              collectionId: localCollectionId,
              collectionName: r1Collection.name == 'default'
                  ? '默认集合'
                  : r1Collection.name,
              itemId: existing?.itemId,
              maintainerDeclaration: '作者自述，未获 Vela 审核',
              compatible: verdict.allowed,
              authorized: false,
              authorizationLabel: StreamSourceAuthorizationStatus.unreviewed.label,
              repositoryEnabled: repoEnabled,
              lastPlayedAt:
                  existing != null &&
                      existing.enabled &&
                      !existing.isBlocked &&
                      repoEnabled
                  ? recent
                  : null,
              installedVersion: existing?.version,
              paused: existing == null ? false : !existing.enabled,
              preferred:
                  existing != null &&
                  (collection
                          .collectionOrNull(
                            session.repositoryId,
                            localCollectionId,
                          )
                          ?.preferredItemIds
                          .contains(existing.itemId) ??
                      false),
              blocked: existing?.isBlocked ?? false,
            ),
          );
        }
      }
    }

    final anyActive = collection.repositories.any((repo) {
      if (!repo.enabled) return false;
      for (final col in repo.collections) {
        if (activeItemsInCollection(
          collection,
          repo.repositoryId,
          col.collectionId,
        ).isNotEmpty) {
          return true;
        }
      }
      return false;
    }) ||
        activeDirectItems(collection).isNotEmpty ||
        aggregate.ruleBinding.rules.any((rule) => rule.enabled);

    final sourceState = _networkFailure
        ? StreamRepositorySourceState.networkFailure
        : repositories.isEmpty &&
              _sessions.isEmpty &&
              aggregate.ruleBinding.rules.isEmpty
        ? StreamRepositorySourceState.noConfiguration
        : repositories.isNotEmpty &&
              repositories.every((repo) => !repo.enabled) &&
              _sessions.isEmpty &&
              aggregate.ruleBinding.rules.isEmpty
        ? StreamRepositorySourceState.allDisabled
        : _sessions.isNotEmpty && repositories.isEmpty
        ? StreamRepositorySourceState.ready
        : anyActive
        ? StreamRepositorySourceState.ready
        : StreamRepositorySourceState.noEpisodeSource;

    return StreamRepositoryViewModel(
      repositories: repositories,
      collections: collections,
      sources: sources,
      installed: installed,
      installPreview: _installPreview,
      installResult: _installResult,
      episodeSourceAvailable: anyActive,
      networkFailure: _networkFailure,
      sourceStateOverride: sourceState,
      initialTab: _forcedTab ?? widget.initialTab,
      isLoading: _busy || _loading,
      loadingStageLabel: _loading
          ? '正在恢复来源配置…'
          : _loadingStage,
      actionErrorMessage: _errorMessage,
      actionNoticeMessage: _noticeMessage,
    );
  }

  StreamRepositoryEntry _entryFromItem(
    StreamSourceItem item,
    StreamSourceCollection collection,
    int order,
  ) => StreamRepositoryEntry(
    collection: collection.upstreamId ?? collection.collectionId,
    sourceOrder: order,
    name: item.name,
    version: item.version,
    useNativePlayer: item.useNativePlayer,
    antiCrawlerEnabled: item.antiCrawlerEnabled,
    requiredCapabilities: const <String>[],
    extra: const <String, Object?>{},
    author: item.author,
    lastUpdate: item.lastUpdate,
  );

  @override
  Widget build(BuildContext context) {
    final viewModel = _buildViewModel();
    return StreamRepositoryView(
      key: ValueKey<String>('stream-repository-binding-view-$_viewRevision'),
      model: viewModel,
      onReviewHttpsRepository: (value) => unawaited(_reviewHttps(value)),
      onPickDirectRuleFiles: () => unawaited(_pickDirectRuleFiles()),
      onPasteDirectRuleText: () => unawaited(_pasteDirectRuleText()),
      onRefreshRepository: (id) => unawaited(_refreshRepository(id)),
      onToggleRepositoryEnabled: (id, enabled) =>
          unawaited(_toggleRepository(id, enabled)),
      onRemoveRepository: (id, action) =>
          unawaited(_removeRepository(id, action)),
      onRollbackRepository: (id) => unawaited(_rollbackRepository(id)),
      onPreviewSelection: (request) => unawaited(_runPreviewSelection(request)),
      onRetryInstallFailed: (entry) => unawaited(_retryPreviewFailure(entry)),
      onConfirmInstallPreview: () => unawaited(_confirmInstallPreview()),
      onCancelInstallPreview: () => unawaited(_cancelInstallPreview()),
      onPauseAllInstalled: () => unawaited(_pauseAll(true)),
      onResumeAllInstalled: () => unawaited(_pauseAll(false)),
      onUpdateAllInstalled: () => unawaited(_updateAllInstalled()),
      onToggleCollectionPaused: (repoId, collectionId, paused) =>
          unawaited(_toggleCollectionPaused(repoId, collectionId, paused)),
      onUpdateCollection: (repoId, collectionId) =>
          unawaited(_updateCollection(repoId, collectionId)),
      onToggleInstalledPaused: (ref, paused) =>
          unawaited(_toggleItemPaused(ref, paused)),
      onOverrideInstalled: (ref) => unawaited(_overrideItem(ref)),
      onMoveInstalled: (ref, toIndex) => unawaited(_moveItem(ref, toIndex)),
      onOpenShare: () => unawaited(_openShare()),
      onExportShare: () => unawaited(_openShare()),
      onRetryNetwork: () => unawaited(_retryNetwork()),
      onAddSourceAndContinue: _addSourceAndContinue,
      onCancelMissingSource: _cancelMissingSource,
      onCancelLoading: () => unawaited(_cancelLoading()),
      onContinueResult: () => unawaited(_continueFromResult()),
      onDismissResult: () => unawaited(_dismissResult()),
    );
  }
}
