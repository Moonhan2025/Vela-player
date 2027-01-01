import 'dart:async';
import 'dart:convert';

import 'package:file_selector/file_selector.dart';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../app/stream_play/management_index.dart';
import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';
import '../stream_repository_view.dart';
import '../stream_rule_binding.dart';
import '../stream_share_view.dart' show SystemStreamShareClipboardAdapter;
import '../stream_workspace/store.dart' show normalizeDirectRuleText;
import '../stream_source_snapshot_binding.dart';
import 'binding_state.dart';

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

mixin DirectImportActions on RepositoryBindingState {
  static const _maxBytes = 256 * 1024;
  static const _maxBatch = 1024 * 1024;
  static const _tooLarge = '超出直导大小限制（单文件 256 KiB，合计 1 MiB）。';

  Future<List<String>?> _pickFiles() async {
    final token = repoGeneration;
    final files = await openFiles(acceptedTypeGroups: const [
      XTypeGroup(label: '播放来源规则 JSON', extensions: ['json']),
    ]);
    final result = <String>[];
    var total = 0;
    for (final file in files) {
      if (token != repoGeneration) return null;
      final length = await file.length();
      if (token != repoGeneration) return null;
      total += length;
      if (length > _maxBytes || total > _maxBatch) throw const FormatException(_tooLarge);
      result.add(await utf8.decoder.bind(file.openRead(0, length)).join());
    }
    return result;
  }

  Future<List<String>?> _paste() async {
    final read = widget.pasteDirectRuleText ??
        const SystemStreamShareClipboardAdapter().readText;
    final text = await read();
    return text == null ? null : [text];
  }

  Future<void> readDirect({required bool files}) async {
    final token = ++repoGeneration;
    setState(() {
      repoBusy = true;
      repoCancellation = StreamRequestCancellation();
      repoErrorMessage = repoNoticeMessage = null;
      repoLoadingStage = '正在读取播放来源…';
    });
    try {
      final useDefault = files
          ? widget.pickDirectRuleFiles == null
          : widget.pasteDirectRuleText == null;
      final read = files ? widget.pickDirectRuleFiles ?? _pickFiles : _paste;
      final inputs = await read();
      if (repoDisposed || token != repoGeneration) return;
      if (inputs == null || inputs.isEmpty) {
        finishBusy();
        return;
      }
      var total = 0;
      for (final text in inputs) {
        if (text.length > _maxBytes) throw const FormatException(_tooLarge);
        final length = utf8.encode(text).length;
        total += length;
        if (length > _maxBytes || total > _maxBatch) throw const FormatException(_tooLarge);
      }
      if (inputs.every((s) => s.trim().isEmpty)) {
        finishBusy(error: '播放来源内容为空，请重试。');
        return;
      }
      await previewDirectImport(useDefault
          ? inputs.map(normalizeDirectRuleText).toList()
          : List.unmodifiable(inputs));
    } catch (error) {
      if (repoDisposed || token != repoGeneration) return;
      finishBusy(error: error is FormatException && error.message == _tooLarge
          ? _tooLarge : '读取播放来源失败，请重试。');
    }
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
    final base = await repoSnapshotBinding.read();
    if (repoDisposed) return null;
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
      final oldDocument = incoming == null ? null : existingById[incoming.id];
      final differences = <String>[];
      final expansions = <String>[];
      final declared = <String>[];
      if (incoming != null) {
        declared.addAll(_directDeclaredPermissions(incoming));
        if (oldDocument != null) {
          differences.addAll(_directDifferences(oldDocument, incoming));
          expansions.addAll(_directPermissionExpansions(oldDocument, incoming));
        }
      }
      final messages = <String>[
        for (final diagnostic in entry.diagnostics)
          if (diagnostic.userMessage.trim().isNotEmpty) diagnostic.userMessage,
      ];
      entries.add(
        _DirectPreviewEntry(
          name:
              incoming?.name ??
              entry.preview?.name ??
              '条目 ${entries.length + 1}',
          dispositionLabel: dispositionLabel,
          versionLabel: incoming == null
              ? (entry.preview?.version ?? '')
              : [
                  if (oldDocument != null) _ruleVersionLabel(oldDocument),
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
      addedCount: batch.count(StreamRuleImportDisposition.added),
      conflictCount: batch.count(StreamRuleImportDisposition.conflict),
      duplicateCount: batch.count(StreamRuleImportDisposition.duplicate),
      invalidCount: batch.count(StreamRuleImportDisposition.invalid),
      unsupportedCount: batch.count(StreamRuleImportDisposition.unsupported),
    );
  }

  @override
  Future<void> previewDirectImport(List<String> payloads) async {
    final token = ++repoGeneration;
    setState(() {
      repoBusy = true;
      repoLoadingStage = '正在校验直导播放来源…';
      repoInstallResult = null;
      repoErrorMessage = null;
    });
    try {
      final pending = await _buildDirectPreview(payloads);
      if (!mounted ||
          repoDisposed ||
          token != repoGeneration ||
          pending == null) {
        return;
      }
      if (pending.addedCount + pending.conflictCount == 0) {
        finishBusy(error: '没有可导入的播放来源。重复 ${pending.duplicateCount}，'
            '无效 ${pending.invalidCount}，不支持 ${pending.unsupportedCount}。');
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
            title: Text(
              '直导播放来源确认',
              style: TextStyle(
                color: tokens.textPrimaryColor,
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
                      '仅导入当前内容，不添加订阅。请核对差异与权限扩大，取消不会写入播放来源。',
                      style: TextStyle(
                        color: tokens.textSecondaryColor,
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
                          for (final (index, entry) in pending.entries.indexed)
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
                                    style: TextStyle(
                                      color: tokens.textPrimaryColor,
                                      fontSize: VelaTypographyTokens.label,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  if (entry.message.isNotEmpty)
                                    Text(
                                      entry.message,
                                      style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
                                    ),
                                  for (final difference in entry.differences)
                                    Text(
                                      '差异：$difference',
                                      style: TextStyle(
                                        color: tokens.textSecondaryColor,
                                        fontSize: VelaTypographyTokens.caption,
                                        height: 1.4,
                                      ),
                                    ),
                                  for (final expansion
                                      in entry.permissionExpansions)
                                    Text(
                                      '权限扩大：$expansion',
                                      style: TextStyle(
                                        color: tokens.statusFg(kControlCenterWarning),
                                        fontSize: VelaTypographyTokens.caption,
                                        height: 1.4,
                                      ),
                                    ),
                                  if (entry.declaredPermissions.isNotEmpty)
                                    Text(
                                      '权限声明：${entry.declaredPermissions.join('、')}',
                                      style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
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
                            checkColor: tokens.onAccentColor,
                            onChanged: (value) => setDialogState(
                              () => acknowledged = value ?? false,
                            ),
                          ),
                          Expanded(
                            child: Text(
                              '我已了解冲突差异与权限扩大，确认覆盖并保留旧版本',
                              style: TextStyle(
                                color: tokens.textPrimaryColor,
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
      if (repoDisposed || token != repoGeneration) return;
      if (!mounted || confirmed != true) {
        finishBusy(notice: '已取消直导，未写入播放来源。');
        return;
      }
      final latest = await repoSnapshotBinding.read();
      if (repoDisposed || token != repoGeneration) return;
      if (latest?.snapshotId != pending.baseSnapshotId) {
        finishBusy(error: '播放来源配置已变化，请重新预览后再保存。');
        return;
      }
      final controller = StreamRuleBindingController(
        readSnapshot: repoSnapshotBinding.readRuleSnapshot,
        writeSnapshot: repoSnapshotBinding.writeRuleSnapshot,
        clock: widget.clock,
      );
      try {
        await controller.initialize();
        if (repoDisposed || token != repoGeneration) return;
        controller.previewImport(pending.payloads);
        final preview = controller.viewModel.preview;
        if (preview == null || !preview.hasActionableEntries) {
          finishBusy(error: '直导内容没有可导入的新增或更新播放来源。');
          return;
        }
        final beforeWrite = await repoSnapshotBinding.read();
        if (repoDisposed || token != repoGeneration) return;
        if (beforeWrite?.snapshotId != pending.baseSnapshotId) {
          finishBusy(error: '播放来源配置已变化，请重新预览后再保存。');
          return;
        }
        setState(() {
          repoCancellation = null;
          repoLoadingStage = '正在保存播放来源…';
        });
        final saved = await controller.confirmImport(
          conflictUpdateConfirmed: pending.requiresAcknowledgement,
        );
        if (repoDisposed || token != repoGeneration) return;
        if (!saved) {
          finishBusy(error: controller.errorMessage ?? '直导失败，已保留原配置。');
          return;
        }
        final updated = await repoSnapshotBinding.read().timeout(const Duration(seconds: 5), onTimeout: () => null);
        if (repoDisposed || token != repoGeneration) return;
        if (!controller.matchesSavedSnapshot(updated)) {
          finishBusy(error: '已提交直导，但未能确认当前配置。请重新打开核对，避免重复导入。');
          return;
        }
        final canContinue =
            repoContinueAfterSourceAdded &&
            widget.onContinueOriginalIntent != null;
        setState(() {
          health = {};
          repoDocument = updated;
          repoInstallResult = StreamRepositoryResult(
            title: '直导结果',
            message: canContinue ? '已保存直导播放来源；可继续原请求，不会自动播放。' : '已保存直导播放来源。',
            added: pending.addedCount,
            updated: pending.conflictCount,
            duplicate: pending.duplicateCount,
            failed: pending.invalidCount,
            excluded: pending.unsupportedCount,
            canContinue: canContinue,
          );
        });
        finishBusy(notice: '直导播放来源已保存。');
        widget.onSaved?.call();
      } finally {
        controller.dispose();
      }
    } catch (_) {
      if (!repoDisposed && token == repoGeneration) {
        finishBusy(error: '直导失败，已保留原配置。');
      }
    }
  }
}
