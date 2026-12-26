import 'dart:async';
import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../app/stream_play/management_index.dart';
import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';
import '../stream_repository_view.dart';
import '../stream_rule_binding.dart';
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
  // ------------------------------------------------------------- direct import

  Future<void> repoPickDirectRuleFiles() async {
    final picker = widget.pickDirectRuleFiles;
    if (picker == null || repoBusy) return;
    List<String>? payloads;
    try {
      payloads = await picker();
    } catch (_) {
      if (mounted) setState(() => repoErrorMessage = '读取播放来源文件失败，请重试。');
      return;
    }
    if (!mounted || payloads == null || payloads.isEmpty) return;
    await previewDirectImport(payloads);
  }

  Future<void> repoPasteDirectRuleText() async {
    final reader = widget.pasteDirectRuleText;
    if (reader == null || repoBusy) return;
    String? text;
    try {
      text = await reader();
    } catch (_) {
      if (mounted) setState(() => repoErrorMessage = '读取粘贴内容失败，请重试。');
      return;
    }
    if (!mounted) return;
    if (text == null || text.trim().isEmpty) {
      setState(() => repoErrorMessage = '未获取到粘贴的播放来源内容，未写入配置。');
      return;
    }
    await previewDirectImport(<String>[text.trim()]);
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
      if (entry.disposition == StreamRuleImportDisposition.invalid) {
        invalid += 1;
      }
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
      addedCount: added,
      conflictCount: conflicts,
      duplicateCount: duplicates,
      invalidCount: invalid,
      unsupportedCount: unsupported,
    );
  }

  @override
  Future<void> previewDirectImport(List<String> payloads) async {
    final token = ++repoGeneration;
    setState(() {
      repoBusy = true;
      repoLoadingStage = '正在校验直导播放来源…';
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
        finishBusy(error: '直导内容没有可导入的新增或更新播放来源。');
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
        if (!mounted || repoDisposed || token != repoGeneration) {
          controller.dispose();
          return;
        }
        controller.previewImport(pending.payloads);
        final preview = controller.viewModel.preview;
        if (preview == null || !preview.hasActionableEntries) {
          controller.dispose();
          finishBusy(error: '直导内容没有可导入的新增或更新播放来源。');
          return;
        }
        final beforeWrite = await repoSnapshotBinding.read();
        if (!mounted || repoDisposed || token != repoGeneration) {
          controller.dispose();
          return;
        }
        if (beforeWrite?.snapshotId != pending.baseSnapshotId) {
          controller.dispose();
          finishBusy(error: '播放来源配置已变化，请重新预览后再保存。');
          return;
        }
        final saved = await controller.confirmImport(
          conflictUpdateConfirmed: pending.requiresAcknowledgement,
        );
        controller.dispose();
        if (repoDisposed || token != repoGeneration) return;
        if (!saved) {
          finishBusy(error: '直导失败，已保留原配置。');
          return;
        }
        final updated = await repoSnapshotBinding.read();
        if (repoDisposed || !mounted) return;
        final canContinue =
            repoContinueAfterSourceAdded &&
            widget.onContinueOriginalIntent != null;
        setState(() {
          health = {};
          repoDocument = updated ?? repoDocument;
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
      } catch (_) {
        controller.dispose();
        if (!repoDisposed && token == repoGeneration) {
          finishBusy(error: '直导失败，已保留原配置。');
        }
      }
    } catch (_) {
      if (!repoDisposed && token == repoGeneration) {
        finishBusy(error: '直导失败，已保留原配置。');
      }
    }
  }
}
