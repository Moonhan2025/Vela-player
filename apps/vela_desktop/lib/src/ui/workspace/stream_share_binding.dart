import 'dart:async';
import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../app/stream_play/management_index.dart';
import '../../app/playback_orchestrator/index.dart' show WorkspaceRepositoryResolver, StreamRuleSnapshotSaveOutcome;
import '../appearance_tokens_ext.dart';
import '../control_center/control_center_widgets.dart';
import 'stream_share_view.dart';
import 'stream_source_snapshot_binding.dart';

enum StreamShareReceiveOutcome {
  applied,
  rejected,
  expired,
  conflict,
  referencesOnly,
  failed,
}

final class StreamShareReceiveResult {
  const StreamShareReceiveResult._({
    required this.outcome,
    required this.message,
    this.importedCount = 0,
    this.skippedReferences = 0,
  });

  final StreamShareReceiveOutcome outcome;
  final String message;
  final int importedCount;
  final int skippedReferences;

  bool get applied => outcome == StreamShareReceiveOutcome.applied;
}

final class StreamShareBindingController extends ChangeNotifier {
  StreamShareBindingController({
    required this.repositoryResolver,
    this.clock,
    this.approvedPublicReferences = const <String>{},
    this.policies = const <String, StreamShareSourcePolicy>{},
    this.clipboard = const SystemStreamShareClipboardAdapter(),
    this.files = const FileSelectorStreamShareFileAdapter(),
  }) {
    _snapshotBinding = StreamSourceSnapshotBinding(
      repositoryResolver: repositoryResolver,
      clock: clock,
    );
  }

  final WorkspaceRepositoryResolver repositoryResolver;
  final DateTime Function()? clock;
  final Set<String> approvedPublicReferences;
  final Map<String, StreamShareSourcePolicy> policies;
  final StreamShareClipboardAdapter clipboard;
  final StreamShareFileAdapter files;

  late StreamSourceSnapshotBinding _snapshotBinding;
  StreamSourceSnapshotDocument? _document;
  bool _loading = true;
  bool _busy = false;
  String? _errorMessage;
  String? _noticeMessage;
  int _viewRevision = 0;
  String? _previewSnapshotId;
  final Set<String> _consumedPreviewKeys = <String>{};
  bool _disposed = false;

  StreamSourceSnapshotDocument? get document => _document;
  bool get isLoading => _loading;
  bool get isBusy => _busy;
  String? get errorMessage => _errorMessage;
  String? get noticeMessage => _noticeMessage;
  int get viewRevision => _viewRevision;

  StreamSourceSnapshotAggregate get aggregate =>
      _document?.aggregate ?? StreamSourceSnapshotAggregate.empty();

  Future<void> load() async {
    try {
      final document = await _snapshotBinding.read();
      if (_disposed) return;
      _document = document;
      _loading = false;
      notifyListeners();
    } catch (_) {
      if (_disposed) return;
      _loading = false;
      _errorMessage = '读取来源配置失败，已保留原配置。';
      notifyListeners();
    }
  }

  StreamSourceShareExportResult exportAll({
    bool includeEnabledState = false,
  }) {
    final entries = streamShareInstalledEntriesFromSnapshot(
      aggregate,
      policies: policies,
    );
    return const StreamSourceShareExporter().export(
      candidates: <StreamSourceShareCandidate>[
        for (final entry in entries) entry.toCandidate(),
      ],
      includeEnabledState: includeEnabledState,
      approvedPublicReferences: approvedPublicReferences,
    );
  }

  Future<bool> writeShareText(String text) => clipboard.writeText(text);

  Future<bool> exportShareFile(String fileText) =>
      files.exportFile('vela-stream-share.json', fileText);

  StreamSourceSharePreviewResult previewText(String input) {
    final result = const StreamSourceShareReceiver().preview(
      input,
      existingRules: _existingDocuments(),
      approvedPublicReferences: approvedPublicReferences,
    );
    recordPreview(result);
    return result;
  }

  void recordPreview(StreamSourceSharePreviewResult preview) {
    _previewSnapshotId = _document?.snapshotId;
  }

  List<StreamRuleDocument> _existingDocuments() {
    final entries = streamShareInstalledEntriesFromSnapshot(
      aggregate,
      policies: policies,
    );
    return <StreamRuleDocument>[for (final entry in entries) entry.document];
  }

  String _previewSignature(StreamSourceSharePreviewResult preview) =>
      jsonEncode(preview.toJson());

  Set<String> _installedNames(StreamSourceSnapshotAggregate aggregate) {
    final names = <String>{};
    for (final rule in aggregate.ruleBinding.rules) {
      names.add(rule.document.name);
    }
    for (final repository in aggregate.collection.repositories) {
      for (final collection in repository.collections) {
        for (final item in collection.orderedItems) {
          names.add(item.name);
        }
      }
    }
    for (final item in aggregate.collection.directItems) {
      names.add(item.name);
    }
    return names;
  }

  void _setError(String message) {
    if (_disposed) return;
    _busy = false;
    _errorMessage = message;
    _noticeMessage = null;
    notifyListeners();
  }

  Future<StreamShareReceiveResult> confirmReceive({
    required StreamSourceSharePreviewResult preview,
    required bool explicitlyReauthorized,
    ValueChanged<Future<void>>? onSaving,
    VoidCallback? onSaved,
  }) async {
    if (_busy) {
      return const StreamShareReceiveResult._(
        outcome: StreamShareReceiveOutcome.rejected,
        message: '正在处理上一次接收。',
      );
    }
    if (!explicitlyReauthorized) {
      _setError('需要用户明确重新授权后才能接收。');
      return const StreamShareReceiveResult._(
        outcome: StreamShareReceiveOutcome.rejected,
        message: '需要用户明确重新授权后才能接收。',
      );
    }
    final previewKey = _previewSignature(preview);
    if (_consumedPreviewKeys.contains(previewKey)) {
      _setError('该预览授权已使用或已过期，请重新预览并确认。');
      return const StreamShareReceiveResult._(
        outcome: StreamShareReceiveOutcome.expired,
        message: '该预览授权已使用或已过期，请重新预览并确认。',
      );
    }
    if (preview.items.any(
      (item) =>
          item.warnings.contains(StreamSourceShareIssueCode.referenceInvalid) ||
          item.warnings.contains(StreamSourceShareIssueCode.revisionDrift),
    )) {
      const message = '预览包含引用失效或修订漂移，已取消写入。请重新预览处理后再确认。';
      _setError(message);
      return const StreamShareReceiveResult._(
        outcome: StreamShareReceiveOutcome.rejected,
        message: message,
      );
    }
    _busy = true;
    _errorMessage = null;
    _noticeMessage = null;
    notifyListeners();
    final acknowledged = Completer<void>();
    onSaving?.call(acknowledged.future);
    try {
      final latest = await _snapshotBinding.read();
      if (_disposed) {
        return const StreamShareReceiveResult._(
          outcome: StreamShareReceiveOutcome.failed,
          message: '已关闭。',
        );
      }
      if (latest?.snapshotId != _previewSnapshotId) {
        _document = latest;
        _setError('预览已过期或来源配置已变更，请重新预览并确认。');
        return const StreamShareReceiveResult._(
          outcome: StreamShareReceiveOutcome.expired,
          message: '预览已过期或来源配置已变更，请重新预览并确认。',
        );
      }
      final aggregate = latest?.aggregate ?? StreamSourceSnapshotAggregate.empty();
      final contentItems = <StreamSourceSharePreviewItem>[
        for (final item in preview.items)
          if (item.kind == StreamSourceShareItemKind.content &&
              item.content != null)
            item,
      ];
      final skippedReferences = preview.items
          .where((item) => item.kind == StreamSourceShareItemKind.reference)
          .length;
      if (contentItems.isEmpty) {
        if (skippedReferences > 0) {
          const message = '公共引用仅预览，不会自动联网获取或写入。';
          _setError(message);
          return StreamShareReceiveResult._(
            outcome: StreamShareReceiveOutcome.referencesOnly,
            message: message,
            skippedReferences: skippedReferences,
          );
        }
        const message = '预览没有可接收条目，已取消写入。';
        _setError(message);
        return const StreamShareReceiveResult._(
          outcome: StreamShareReceiveOutcome.rejected,
          message: message,
        );
      }
      final existingNames = _installedNames(aggregate);
      for (final item in contentItems) {
        if (existingNames.contains(item.name)) {
          const message = '接收内容与已安装来源重名，已取消写入。';
          _setError(message);
          return const StreamShareReceiveResult._(
            outcome: StreamShareReceiveOutcome.rejected,
            message: message,
          );
        }
      }
      final safePayloads = <Map<String, Object?>>[];
      for (final item in contentItems) {
        final payload = Map<String, Object?>.from(item.content!);
        payload['useNativePlayer'] = false;
        payload['antiCrawlerEnabled'] = false;
        payload['useWebview'] = false;
        final batch = const StreamRuleImporter().importPayload(payload);
        final entry = batch.entries.length == 1 ? batch.entries.single : null;
        if (entry == null ||
            entry.disposition != StreamRuleImportDisposition.added ||
            entry.rule == null ||
            entry.compiled == null) {
          const message = '接收内容校验失败，已取消写入。';
          _setError(message);
          return const StreamShareReceiveResult._(
            outcome: StreamShareReceiveOutcome.rejected,
            message: message,
          );
        }
        final cleanPayload = Map<String, Object?>.from(entry.rule!.payload);
        cleanPayload['useNativePlayer'] = false;
        cleanPayload['antiCrawlerEnabled'] = false;
        cleanPayload['useWebview'] = false;
        safePayloads.add(cleanPayload);
      }
      var collection = aggregate.collection;
      for (final safePayload in safePayloads) {
        try {
          collection = importDirectSourceRule(
            collection,
            ruleJson: jsonEncode(safePayload),
            enabled: false,
          );
        } on StreamSourceCollectionException {
          const message = '接收内容校验失败，已取消写入。';
          _setError(message);
          return const StreamShareReceiveResult._(
            outcome: StreamShareReceiveOutcome.rejected,
            message: message,
          );
        }
      }
      final nextAggregate = aggregate.copyWith(collection: collection);
      final snapshotPreview = _snapshotBinding.previewFrom(
        latest,
        nextAggregate,
      );
      final result = await _snapshotBinding.confirm(snapshotPreview);
      // The dialog may already be gone. Publish the CAS before reloading.
      if (result.outcome == StreamRuleSnapshotSaveOutcome.added) onSaved?.call();
      acknowledged.complete();
      if (_disposed) {
        return const StreamShareReceiveResult._(
          outcome: StreamShareReceiveOutcome.failed,
          message: '已关闭。',
        );
      }
      if (result.outcome != StreamRuleSnapshotSaveOutcome.added) {
        final refreshed = await _snapshotBinding.read();
        if (_disposed) {
          return const StreamShareReceiveResult._(
            outcome: StreamShareReceiveOutcome.failed,
            message: '已关闭。',
          );
        }
        _document = refreshed ?? _document;
        final message = result.outcome == StreamRuleSnapshotSaveOutcome.conflict
            ? '保存冲突，来源配置已被其他操作更新，已保留原配置。'
            : '接收内容未写入，已保留原配置。';
        _busy = false;
        _errorMessage = message;
        _noticeMessage = null;
        notifyListeners();
        return StreamShareReceiveResult._(
          outcome: result.outcome == StreamRuleSnapshotSaveOutcome.conflict
              ? StreamShareReceiveOutcome.conflict
              : StreamShareReceiveOutcome.rejected,
          message: message,
        );
      }
      final updated = await _snapshotBinding.read();
      if (_disposed) {
        return const StreamShareReceiveResult._(
          outcome: StreamShareReceiveOutcome.failed,
          message: '已关闭。',
        );
      }
      _consumedPreviewKeys.add(previewKey);
      _previewSnapshotId = null;
      _document = updated ?? _document;
      _busy = false;
      _errorMessage = null;
      final message =
          '已接收 ${contentItems.length} 条规则；来源宣称权限已清除并保持停用，请重新确认权限后启用。'
          '${skippedReferences > 0 ? '公共引用仅预览，未联网获取。' : ''}';
      _noticeMessage = message;
      _viewRevision += 1;
      notifyListeners();
      return StreamShareReceiveResult._(
        outcome: StreamShareReceiveOutcome.applied,
        message: message,
        importedCount: contentItems.length,
        skippedReferences: skippedReferences,
      );
    } catch (_) {
      const message = '接收失败，已保留原配置。';
      _setError(message);
      return const StreamShareReceiveResult._(
        outcome: StreamShareReceiveOutcome.failed,
        message: message,
      );
    } finally {
      if (!acknowledged.isCompleted) acknowledged.complete();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

class StreamShareBinding extends StatefulWidget {
  const StreamShareBinding({
    super.key,
    required this.repositoryResolver,
    this.onSaving,
    this.onSaved,
    this.initialText,
    this.clock,
    this.approvedPublicReferences = const <String>{},
    this.policies = const <String, StreamShareSourcePolicy>{},
    this.clipboard = const SystemStreamShareClipboardAdapter(),
    this.files = const FileSelectorStreamShareFileAdapter(),
    this.initialTab = StreamShareTab.send,
  });

  final WorkspaceRepositoryResolver repositoryResolver;
  final ValueChanged<Future<void>>? onSaving;
  final VoidCallback? onSaved;
  final String? initialText;
  final DateTime Function()? clock;
  final Set<String> approvedPublicReferences;
  final Map<String, StreamShareSourcePolicy> policies;
  final StreamShareClipboardAdapter clipboard;
  final StreamShareFileAdapter files;
  final StreamShareTab initialTab;

  static Future<bool> open(
    BuildContext context, {
    required WorkspaceRepositoryResolver repositoryResolver,
    String? initialText,
    DateTime Function()? clock,
    Set<String> approvedPublicReferences = const <String>{},
    Map<String, StreamShareSourcePolicy> policies =
        const <String, StreamShareSourcePolicy>{},
    StreamShareClipboardAdapter clipboard =
        const SystemStreamShareClipboardAdapter(),
    StreamShareFileAdapter files = const FileSelectorStreamShareFileAdapter(),
    StreamShareTab initialTab = StreamShareTab.send,
  }) async {
    var saved = false;
    Future<void>? saving;
    await showControlCenterDialog<void>(
      context: context,
      builder: (dialogContext) => Dialog(
        insetPadding: const EdgeInsets.all(24),
        backgroundColor: VelaAppearanceScope.of(dialogContext).surfaceColor,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1040, maxHeight: 820),
          child: ClipRRect(
            borderRadius: VelaVisualTokensFlutterX.dialogRadius,
            child: StreamShareBinding(
              repositoryResolver: repositoryResolver,
              onSaving: (pending) => saving = pending,
              onSaved: () => saved = true,
              initialText: initialText,
              clock: clock,
              approvedPublicReferences: approvedPublicReferences,
              policies: policies,
              clipboard: clipboard,
              files: files,
              initialTab: initialTab,
            ),
          ),
        ),
      ),
    );
    await saving;
    return saved;
  }

  @override
  State<StreamShareBinding> createState() => _StreamShareBindingState();
}

class _StreamShareBindingState extends State<StreamShareBinding> {
  late StreamShareBindingController _controller;
  bool _initialTextPending = false;

  @override
  void initState() {
    super.initState();
    _initialTextPending = widget.initialText?.trim().isNotEmpty ?? false;
    _controller = _createController();
    _controller.addListener(_onControllerChanged);
    unawaited(_controller.load());
  }

  StreamShareBindingController _createController() =>
      StreamShareBindingController(
        repositoryResolver: widget.repositoryResolver,
        clock: widget.clock,
        approvedPublicReferences: widget.approvedPublicReferences,
        policies: widget.policies,
        clipboard: widget.clipboard,
        files: widget.files,
      );

  void _onControllerChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(covariant StreamShareBinding oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.repositoryResolver, widget.repositoryResolver)) {
      _controller.removeListener(_onControllerChanged);
      _controller.dispose();
      _initialTextPending = widget.initialText?.trim().isNotEmpty ?? false;
      _controller = _createController();
      _controller.addListener(_onControllerChanged);
      unawaited(_controller.load());
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_onControllerChanged);
    _controller.dispose();
    super.dispose();
  }

  Future<bool> _handleReceive(StreamShareReceiveRequest request) async {
    final result = await _controller.confirmReceive(
      preview: request.preview,
      explicitlyReauthorized: request.explicitlyReauthorized,
      onSaving: widget.onSaving,
      onSaved: widget.onSaved,
    );
    if (!mounted || !result.applied) return false;
    _initialTextPending = false;
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    if (_controller.isLoading) {
      return ColoredBox(
        color: tokens.surfaceColor,
        child: Center(
          child: Text(
            '正在读取来源配置…',
            key: const ValueKey<String>('stream-share-binding-loading'),
            style: TextStyle(color: tokens.textSecondaryColor),
          ),
        ),
      );
    }
    return ColoredBox(
      color: tokens.surfaceColor,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (_controller.errorMessage != null)
            Padding(
              key: const ValueKey<String>('stream-share-binding-error'),
              padding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
              child: Text(
                _controller.errorMessage!,
                style: TextStyle(
                  color: tokens.statusFg(kControlCenterWarning),
                  fontSize: VelaTypographyTokens.caption,
                  height: 1.4,
                ),
              ),
            ),
          if (_controller.noticeMessage != null)
            Padding(
              key: const ValueKey<String>('stream-share-binding-notice'),
              padding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
              child: Text(
                _controller.noticeMessage!,
                style: TextStyle(
                  color: tokens.textSecondaryColor,
                  fontSize: VelaTypographyTokens.caption,
                  height: 1.4,
                ),
              ),
            ),
          if (_controller.isBusy)
            const Padding(
              padding: EdgeInsets.fromLTRB(24, 8, 24, 0),
              child: LinearProgressIndicator(),
            ),
          Expanded(
            child: StreamShareView(
              key: ValueKey<String>(
                'stream-share-binding-view-${_controller.viewRevision}',
              ),
              installed: _controller.aggregate,
              policies: widget.policies,
              approvedPublicReferences: widget.approvedPublicReferences,
              exporter: const StreamSourceShareExporter(),
              receiver: const StreamSourceShareReceiver(),
              initialText: _initialTextPending ? widget.initialText : null,
              initialTab: widget.initialTab,
              onReceivePreview: _controller.recordPreview,
              onWriteClipboard: widget.clipboard.writeText,
              onReadClipboard: widget.clipboard.readText,
              onPickImportFile: widget.files.pickImportFile,
              onExportFile: widget.files.exportFile,
              onConfirmReceive: _handleReceive,
            ),
          ),
        ],
      ),
    );
  }
}
