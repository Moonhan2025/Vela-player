import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:file_selector/file_selector.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:vela_core/vela_core.dart';

import '../../media/stream_rule_adapter.dart';
import '../../media/stream_rule_import.dart';
import '../../media/stream_source_collection.dart';
import '../../media/stream_source_share.dart';
import '../appearance_tokens_ext.dart';
import '../control_center/control_center_widgets.dart';
import 'stream_source_snapshot_binding.dart';

enum StreamShareTab { send, receive }

typedef StreamShareWriteClipboard = Future<bool> Function(String text);
typedef StreamShareReadClipboard = Future<String?> Function();
typedef StreamSharePickImportFile = Future<String?> Function();
typedef StreamShareExportFile = Future<bool> Function(
  String suggestedName,
  String content,
);
typedef StreamShareReceiveHandler = Future<bool> Function(
  StreamShareReceiveRequest request,
);

abstract interface class StreamShareClipboardAdapter {
  Future<bool> writeText(String text);

  Future<String?> readText();
}

final class SystemStreamShareClipboardAdapter
    implements StreamShareClipboardAdapter {
  const SystemStreamShareClipboardAdapter();

  @override
  Future<bool> writeText(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    return true;
  }

  @override
  Future<String?> readText() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    return data?.text;
  }
}

abstract interface class StreamShareFileAdapter {
  Future<String?> pickImportFile();

  Future<bool> exportFile(String suggestedName, String content);
}

final class FileSelectorStreamShareFileAdapter
    implements StreamShareFileAdapter {
  const FileSelectorStreamShareFileAdapter();

  @override
  Future<String?> pickImportFile() async {
    final file = await openFile(
      acceptedTypeGroups: const <XTypeGroup>[
        XTypeGroup(
          label: 'Vela 分享文件',
          extensions: <String>['json'],
        ),
      ],
    );
    if (file == null) return null;
    return file.readAsString();
  }

  @override
  Future<bool> exportFile(String suggestedName, String content) async {
    final location = await getSaveLocation(
      suggestedName: suggestedName,
      acceptedTypeGroups: const <XTypeGroup>[
        XTypeGroup(
          label: 'Vela 分享文件',
          extensions: <String>['json'],
        ),
      ],
    );
    if (location == null) return false;
    await File(location.path).writeAsString(content, flush: true);
    return true;
  }
}

abstract final class StreamShareEntryKeys {
  static String nativeRule(String ruleId) => 'rule:$ruleId';

  static String collectionItem(
    String repositoryId,
    String collectionId,
    String itemId,
  ) =>
      'repo:$repositoryId:$collectionId:$itemId';

  static String directItem(String itemId) => 'direct:$itemId';
}

@immutable
final class StreamShareSourcePolicy {
  const StreamShareSourcePolicy({
    this.reference,
    this.redistributable = false,
    this.verified = false,
    this.licenseName,
    this.licenseNotice,
  });

  final String? reference;
  final bool redistributable;
  final bool verified;
  final String? licenseName;
  final String? licenseNotice;
}

@immutable
final class StreamShareInstalledEntry {
  const StreamShareInstalledEntry({
    required this.entryId,
    required this.name,
    required this.version,
    required this.useNativePlayer,
    required this.antiCrawlerEnabled,
    required this.author,
    required this.lastUpdate,
    required this.enabled,
    required this.document,
    required this.policy,
    this.blocked = false,
  });

  final String entryId;
  final String name;
  final String version;
  final bool useNativePlayer;
  final bool antiCrawlerEnabled;
  final String author;
  final String lastUpdate;
  final bool enabled;
  final StreamRuleDocument document;
  final StreamShareSourcePolicy policy;
  final bool blocked;

  StreamSourceShareCandidate toCandidate() => StreamSourceShareCandidate(
    name: name,
    version: version,
    useNativePlayer: useNativePlayer,
    antiCrawlerEnabled: antiCrawlerEnabled,
    author: author,
    lastUpdate: lastUpdate,
    enabled: enabled,
    reference: policy.reference,
    content: blocked ? null : _shareContentPayload(document),
    redistributable: policy.redistributable,
    verified: policy.verified,
    licenseName: policy.licenseName,
    licenseNotice: policy.licenseNotice,
  );
}

const List<String> _shareDeclarationKeys = <String>[
  'redistributable',
  'verified',
  'licenseName',
  'licenseNotice',
  'publicReference',
  'reference',
];

Map<String, Object?> _shareContentPayload(StreamRuleDocument document) {
  final payload = Map<String, Object?>.from(document.payload);
  for (final key in _shareDeclarationKeys) {
    payload.remove(key);
  }
  return payload;
}

StreamShareSourcePolicy _policyFromDocument(StreamRuleDocument document) {
  final payload = document.payload;
  final referenceRaw = payload['publicReference'] ?? payload['reference'];
  final licenseNameRaw = payload['licenseName'];
  final licenseNoticeRaw = payload['licenseNotice'];
  return StreamShareSourcePolicy(
    reference: referenceRaw is String ? referenceRaw : null,
    redistributable: payload['redistributable'] == true,
    verified: payload['verified'] == true,
    licenseName: licenseNameRaw is String ? licenseNameRaw : null,
    licenseNotice: licenseNoticeRaw is String ? licenseNoticeRaw : null,
  );
}

@immutable
final class StreamShareReceiveRequest {
  StreamShareReceiveRequest({
    required this.preview,
    required Set<String> reauthorizedNames,
    required this.explicitlyReauthorized,
  }) : reauthorizedNames = Set<String>.unmodifiable(reauthorizedNames);

  final StreamSourceSharePreviewResult preview;
  final Set<String> reauthorizedNames;
  final bool explicitlyReauthorized;

  bool get networkAllowed => false;

  bool get autoEnableAllowed => false;
}

List<StreamShareInstalledEntry> streamShareInstalledEntriesFromSnapshot(
  StreamSourceSnapshotAggregate aggregate, {
  Map<String, StreamShareSourcePolicy> policies =
      const <String, StreamShareSourcePolicy>{},
}) {
  final entries = <StreamShareInstalledEntry>[];
  for (final rule in aggregate.ruleBinding.rules) {
    final key = StreamShareEntryKeys.nativeRule(rule.document.id);
    final payload = rule.document.payload;
    final version = _nonEmpty(rule.document.declaredVersion) ??
        _asString(payload['version']) ??
        '1';
    entries.add(
      StreamShareInstalledEntry(
        entryId: key,
        name: rule.document.name,
        version: version,
        useNativePlayer: payload['useNativePlayer'] == true,
        antiCrawlerEnabled: payload['antiCrawlerEnabled'] == true,
        author: _nonEmpty(rule.document.author) ??
            _asString(payload['author']) ??
            '',
        lastUpdate: _asString(payload['lastUpdate']) ?? '',
        enabled: rule.enabled,
        document: rule.document,
        policy: policies[key] ?? _policyFromDocument(rule.document),
      ),
    );
  }
  for (final repository in aggregate.collection.repositories) {
    for (final collection in repository.collections) {
      for (final item in collection.orderedItems) {
        final document = _documentFromItem(item);
        if (document == null) continue;
        final key = StreamShareEntryKeys.collectionItem(
          repository.repositoryId,
          collection.collectionId,
          item.itemId,
        );
        final blocked = item.safety != StreamSourceItemSafety.active ||
            aggregate.collection.blockForIdentity(
                  repositoryId: repository.repositoryId,
                  upstreamId: item.upstreamId,
                  itemId: item.itemId,
                ) !=
                null;
        entries.add(
          StreamShareInstalledEntry(
            entryId: key,
            name: item.name,
            version: item.version.isNotEmpty ? item.version : versionOf(document),
            useNativePlayer: item.useNativePlayer,
            antiCrawlerEnabled: item.antiCrawlerEnabled,
            author: item.author.isNotEmpty
                ? item.author
                : (_nonEmpty(document.author) ?? ''),
            lastUpdate: item.lastUpdate,
            enabled: item.enabled,
            document: document,
            policy: policies[key] ?? _policyFromDocument(document),
            blocked: blocked,
          ),
        );
      }
    }
  }
  for (final item in aggregate.collection.directItems) {
    final document = _documentFromItem(item);
    if (document == null) continue;
    final key = StreamShareEntryKeys.directItem(item.itemId);
    final blocked = item.safety != StreamSourceItemSafety.active ||
        aggregate.collection.blockForIdentity(
              repositoryId: null,
              upstreamId: item.upstreamId,
              itemId: item.itemId,
            ) !=
            null;
    entries.add(
      StreamShareInstalledEntry(
        entryId: key,
        name: item.name,
        version: item.version.isNotEmpty ? item.version : versionOf(document),
        useNativePlayer: item.useNativePlayer,
        antiCrawlerEnabled: item.antiCrawlerEnabled,
        author: item.author.isNotEmpty
            ? item.author
            : (_nonEmpty(document.author) ?? ''),
        lastUpdate: item.lastUpdate,
        enabled: item.enabled,
        document: document,
        policy: policies[key] ?? _policyFromDocument(document),
        blocked: blocked,
      ),
    );
  }
  return List<StreamShareInstalledEntry>.unmodifiable(entries);
}

String? _nonEmpty(String? value) =>
    value == null || value.trim().isEmpty ? null : value.trim();

String? _asString(Object? value) {
  if (value is String) return value;
  if (value is num) return value.toString();
  return null;
}

String versionOf(StreamRuleDocument document) =>
    _nonEmpty(document.declaredVersion) ??
    _asString(document.payload['version']) ??
    '1';

StreamRuleDocument? _documentFromItem(StreamSourceItem item) {
  try {
    final batch = const StreamRuleImporter().importPersistedJson(item.ruleJson);
    if (batch.entries.length != 1) return null;
    return batch.entries.single.rule;
  } catch (_) {
    return null;
  }
}

String streamShareIssueLabel(StreamSourceShareIssueCode code) =>
    switch (code) {
      StreamSourceShareIssueCode.referenceInvalid => '引用失效',
      StreamSourceShareIssueCode.revisionDrift => '修订漂移',
      StreamSourceShareIssueCode.requiresReauthorization => '需要重新授权',
      StreamSourceShareIssueCode.missingLicenseAttribution => '缺少许可署名',
      StreamSourceShareIssueCode.referenceNotApproved => '公共引用未获批准',
      StreamSourceShareIssueCode.invalidReferenceName => '引用文件名无效',
      StreamSourceShareIssueCode.privateOrIntranetHost => '私服或内网地址',
      StreamSourceShareIssueCode.insecureScheme => '非 HTTPS 地址',
      StreamSourceShareIssueCode.credentialField => '含账号或凭据字段',
      StreamSourceShareIssueCode.credentialValue => '含账号或凭据',
      StreamSourceShareIssueCode.signatureParameter => '含签名参数',
      StreamSourceShareIssueCode.headerField => '含请求头字段',
      StreamSourceShareIssueCode.proxyField => '含代理字段',
      StreamSourceShareIssueCode.pathField => '含本机路径字段',
      StreamSourceShareIssueCode.historyField => '含历史记录字段',
      StreamSourceShareIssueCode.preferenceField => '含偏好设置字段',
      StreamSourceShareIssueCode.unknownField => '含未知字段',
      StreamSourceShareIssueCode.dangerousValue => '含危险内容',
      StreamSourceShareIssueCode.notRedistributable => '不允许再分发',
      StreamSourceShareIssueCode.notVerified => '尚未验证',
      StreamSourceShareIssueCode.tooLarge => '超过长度限制',
      StreamSourceShareIssueCode.tooManyItems => '规则数量超限',
      StreamSourceShareIssueCode.contentTooLarge => '内容超长',
      StreamSourceShareIssueCode.contentTooDeep => '内容嵌套过深',
      StreamSourceShareIssueCode.invalidRule => '规则无效',
      StreamSourceShareIssueCode.invalidFieldType => '字段类型无效',
      StreamSourceShareIssueCode.invalidEncoding => '链接编码无效',
      StreamSourceShareIssueCode.invalidJson => 'JSON 无效',
      StreamSourceShareIssueCode.duplicate => '重复规则',
      StreamSourceShareIssueCode.cancelled => '已取消',
      StreamSourceShareIssueCode.invalidInput => '输入无效',
      StreamSourceShareIssueCode.invalidShareSchema => '分享格式不支持',
    };

String _issueLabels(Iterable<StreamSourceShareIssueCode> codes) =>
    codes.map(streamShareIssueLabel).join('、');

Future<void> showStreamShareDialog(
  BuildContext context, {
  required StreamSourceSnapshotAggregate installed,
  Map<String, StreamShareSourcePolicy> policies =
      const <String, StreamShareSourcePolicy>{},
  Set<String> approvedPublicReferences = const <String>{},
  Map<String, String> existingRevisions = const <String, String>{},
  Iterable<StreamRuleDocument> existingRules = const <StreamRuleDocument>[],
  StreamSourceShareExporter exporter = const StreamSourceShareExporter(),
  StreamSourceShareReceiver receiver = const StreamSourceShareReceiver(),
  StreamShareWriteClipboard? onWriteClipboard,
  StreamShareReadClipboard? onReadClipboard,
  StreamSharePickImportFile? onPickImportFile,
  StreamShareExportFile? onExportFile,
  StreamShareReceiveHandler? onConfirmReceive,
  StreamShareTab initialTab = StreamShareTab.send,
}) async {
  await showControlCenterDialog<void>(
    context: context,
    builder: (dialogContext) => Dialog(
      insetPadding: const EdgeInsets.all(24),
      backgroundColor: Colors.transparent,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1040, maxHeight: 820),
        child: ClipRRect(
          borderRadius: VelaVisualTokensFlutterX.dialogRadius,
          child: StreamShareView(
            installed: installed,
            policies: policies,
            approvedPublicReferences: approvedPublicReferences,
            existingRevisions: existingRevisions,
            existingRules: existingRules,
            exporter: exporter,
            receiver: receiver,
            onWriteClipboard: onWriteClipboard,
            onReadClipboard: onReadClipboard,
            onPickImportFile: onPickImportFile,
            onExportFile: onExportFile,
            onConfirmReceive: onConfirmReceive,
            initialTab: initialTab,
          ),
        ),
      ),
    ),
  );
}

class StreamShareView extends StatefulWidget {
  const StreamShareView({
    super.key,
    required this.installed,
    this.policies = const <String, StreamShareSourcePolicy>{},
    this.approvedPublicReferences = const <String>{},
    this.existingRevisions = const <String, String>{},
    this.existingRules = const <StreamRuleDocument>[],
    this.exporter = const StreamSourceShareExporter(),
    this.receiver = const StreamSourceShareReceiver(),
    this.onWriteClipboard,
    this.onReadClipboard,
    this.onPickImportFile,
    this.onExportFile,
    this.onConfirmReceive,
    this.initialTab = StreamShareTab.send,
    this.initialText,
    this.onReceivePreview,
  });

  final StreamSourceSnapshotAggregate installed;
  final Map<String, StreamShareSourcePolicy> policies;
  final Set<String> approvedPublicReferences;
  final Map<String, String> existingRevisions;
  final Iterable<StreamRuleDocument> existingRules;
  final StreamSourceShareExporter exporter;
  final StreamSourceShareReceiver receiver;
  final StreamShareWriteClipboard? onWriteClipboard;
  final StreamShareReadClipboard? onReadClipboard;
  final StreamSharePickImportFile? onPickImportFile;
  final StreamShareExportFile? onExportFile;
  final StreamShareReceiveHandler? onConfirmReceive;
  final StreamShareTab initialTab;
  final String? initialText;
  final ValueChanged<StreamSourceSharePreviewResult>? onReceivePreview;

  static Future<void> open(
    BuildContext context, {
    required StreamSourceSnapshotAggregate installed,
    Map<String, StreamShareSourcePolicy> policies =
        const <String, StreamShareSourcePolicy>{},
    Set<String> approvedPublicReferences = const <String>{},
    Map<String, String> existingRevisions = const <String, String>{},
    Iterable<StreamRuleDocument> existingRules = const <StreamRuleDocument>[],
    StreamSourceShareExporter exporter = const StreamSourceShareExporter(),
    StreamSourceShareReceiver receiver = const StreamSourceShareReceiver(),
    StreamShareWriteClipboard? onWriteClipboard,
    StreamShareReadClipboard? onReadClipboard,
    StreamSharePickImportFile? onPickImportFile,
    StreamShareExportFile? onExportFile,
    StreamShareReceiveHandler? onConfirmReceive,
    StreamShareTab initialTab = StreamShareTab.send,
  }) =>
      showStreamShareDialog(
        context,
        installed: installed,
        policies: policies,
        approvedPublicReferences: approvedPublicReferences,
        existingRevisions: existingRevisions,
        existingRules: existingRules,
        exporter: exporter,
        receiver: receiver,
        onWriteClipboard: onWriteClipboard,
        onReadClipboard: onReadClipboard,
        onPickImportFile: onPickImportFile,
        onExportFile: onExportFile,
        onConfirmReceive: onConfirmReceive,
        initialTab: initialTab,
      );

  @override
  State<StreamShareView> createState() => _StreamShareViewState();
}

class _StreamShareViewState extends State<StreamShareView> {
  late StreamShareTab _tab;
  late List<StreamShareInstalledEntry> _entries;
  late Set<String> _selectedIds;
  bool _includeEnabled = false;
  bool _shareAll = true;
  final TextEditingController _receiveController = TextEditingController();
  StreamSourceSharePreviewResult? _receivePreview;
  String? _receiveError;
  String? _receiveNotice;
  String? _sendStatus;
  String? _receiveStatus;
  bool _reauthorizationChecked = false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _tab = widget.initialTab;
    _entries = streamShareInstalledEntriesFromSnapshot(
      widget.installed,
      policies: widget.policies,
    );
    _selectedIds = <String>{for (final entry in _entries) entry.entryId};
    final initial = widget.initialText?.trim();
    if (initial != null && initial.isNotEmpty) {
      _receiveController.text = initial;
      _tab = StreamShareTab.receive;
      final result = widget.receiver.preview(
        initial,
        existingRules: _existingDocuments(),
        existingRevisions: widget.existingRevisions,
        approvedPublicReferences: widget.approvedPublicReferences,
      );
      _receivePreview = result;
      widget.onReceivePreview?.call(result);
    }
  }

  @override
  void didUpdateWidget(covariant StreamShareView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.installed, widget.installed) ||
        !identical(oldWidget.policies, widget.policies)) {
      _entries = streamShareInstalledEntriesFromSnapshot(
        widget.installed,
        policies: widget.policies,
      );
      final validIds = <String>{for (final entry in _entries) entry.entryId};
      _selectedIds = _selectedIds.where(validIds.contains).toSet();
      if (oldWidget.installed != widget.installed && _selectedIds.isEmpty) {
        _selectedIds = <String>{for (final entry in _entries) entry.entryId};
      }
    }
  }

  @override
  void dispose() {
    _receiveController.dispose();
    super.dispose();
  }

  StreamSourceShareExportResult _buildExport() {
    final candidates = <StreamSourceShareCandidate>[
      for (final entry in _entries) entry.toCandidate(),
    ];
    final selectedIndexes = _shareAll
        ? null
        : <int>{
            for (var i = 0; i < _entries.length; i++)
              if (_selectedIds.contains(_entries[i].entryId)) i,
          };
    return widget.exporter.export(
      candidates: candidates,
      selectedIndexes: selectedIndexes,
      includeEnabledState: _includeEnabled,
      approvedPublicReferences: widget.approvedPublicReferences,
    );
  }

  List<StreamRuleDocument> _existingDocuments() => <StreamRuleDocument>[
    for (final entry in _entries) entry.document,
    ...widget.existingRules,
  ];

  void _previewReceiveText() {
    final text = _receiveController.text.trim();
    if (text.isEmpty) {
      setState(() {
        _receiveError = '请先粘贴分享文本或选择分享文件';
        _receivePreview = null;
        _reauthorizationChecked = false;
        _receiveStatus = null;
      });
      return;
    }
    _previewReceive(text);
  }

  void _previewReceive(String text) {
    final result = widget.receiver.preview(
      text,
      existingRules: _existingDocuments(),
      existingRevisions: widget.existingRevisions,
      approvedPublicReferences: widget.approvedPublicReferences,
    );
    setState(() {
      _receivePreview = result;
      _receiveError = null;
      _receiveNotice = null;
      _receiveStatus = null;
      _reauthorizationChecked = false;
    });
    widget.onReceivePreview?.call(result);
  }

  Future<void> _pasteFromClipboard() async {
    final reader = widget.onReadClipboard ?? _defaultReadClipboard;
    try {
      final text = await reader();
      if (!mounted) return;
      if (text == null || text.trim().isEmpty) {
        setState(() {
          _receiveError = '剪贴板中没有可预览的分享文本';
        });
        return;
      }
      _receiveController.text = text;
      _previewReceive(text);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _receiveError = '读取剪贴板失败';
      });
    }
  }

  Future<void> _pickImportFile() async {
    final picker = widget.onPickImportFile ?? _defaultPickImportFile;
    try {
      final text = await picker();
      if (!mounted) return;
      if (text == null) {
        setState(() {
          _receiveNotice = '已取消选择分享文件';
        });
        return;
      }
      _receiveController.text = text;
      _previewReceive(text);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _receiveError = '读取分享文件失败，请重试';
      });
    }
  }

  Future<void> _writeClipboard(String text) async {
    final writer = widget.onWriteClipboard ?? _defaultWriteClipboard;
    try {
      final ok = await writer(text);
      if (!mounted) return;
      setState(() {
        _sendStatus = ok ? '已复制到剪贴板' : '写入剪贴板失败';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _sendStatus = '写入剪贴板失败';
      });
    }
  }

  Future<void> _exportShareFile() async {
    final result = _buildExport();
    final fileText = result.fileText;
    if (fileText == null) return;
    final writer = widget.onExportFile ?? _defaultExportFile;
    try {
      final ok = await writer('vela-stream-share.json', fileText);
      if (!mounted) return;
      setState(() {
        _sendStatus = ok ? '已导出分享文件' : '已取消导出';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _sendStatus = '导出分享文件失败';
      });
    }
  }

  Future<void> _confirmReceive() async {
    final preview = _receivePreview;
    final handler = widget.onConfirmReceive;
    if (preview == null ||
        preview.items.isEmpty ||
        !_reauthorizationChecked ||
        handler == null ||
        _busy) {
      return;
    }
    final request = StreamShareReceiveRequest(
      preview: preview,
      reauthorizedNames: <String>{
        for (final item in preview.items) item.name,
      },
      explicitlyReauthorized: true,
    );
    setState(() {
      _busy = true;
      _receiveStatus = null;
    });
    bool applied = false;
    try {
      applied = await handler(request);
    } catch (_) {
      applied = false;
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _receiveStatus = applied ? '接收回调已完成' : '接收回调未完成';
    });
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final exportResult = _buildExport();
    return ColoredBox(
      color: tokens.surfaceColor,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 20, 24, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                const Expanded(
                  child: Text(
                    '分享来源',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: VelaTypographyTokens.display,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                _tabButton(
                  tokens,
                  key: const ValueKey<String>('stream-share-tab-send'),
                  label: '发送分享',
                  selected: _tab == StreamShareTab.send,
                  onTap: () => setState(() => _tab = StreamShareTab.send),
                ),
                const SizedBox(width: 8),
                _tabButton(
                  tokens,
                  key: const ValueKey<String>('stream-share-tab-receive'),
                  label: '接收预览',
                  selected: _tab == StreamShareTab.receive,
                  onTap: () => setState(() => _tab = StreamShareTab.receive),
                ),
              ],
            ),
            const SizedBox(height: 14),
            if (_tab == StreamShareTab.send)
              _buildSendTab(tokens, exportResult)
            else
              _buildReceiveTab(tokens),
          ],
        ),
      ),
    );
  }

  Widget _tabButton(
    VelaVisualTokens tokens, {
    required Key key,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final child = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      child: Text(label),
    );
    final style = ButtonStyle(
      backgroundColor: WidgetStatePropertyAll<Color>(
        selected ? tokens.accentColor : tokens.insetSurfaceColor,
      ),
      foregroundColor: WidgetStatePropertyAll<Color>(
        selected ? tokens.onAccentColor : Colors.white70,
      ),
      shape: const WidgetStatePropertyAll<OutlinedBorder>(
        RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
        ),
      ),
    );
    return TextButton(key: key, style: style, onPressed: onTap, child: child);
  }

  Widget _buildSendTab(
    VelaVisualTokens tokens,
    StreamSourceShareExportResult exportResult,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            const Text(
              '分享范围',
              style: TextStyle(
                color: Colors.white70,
                fontSize: VelaTypographyTokens.label,
              ),
            ),
            const SizedBox(width: 8),
            _scopeButton(
              tokens,
              key: const ValueKey<String>('stream-share-scope-full'),
              label: '整套',
              selected: _shareAll,
              onTap: () => setState(() => _shareAll = true),
            ),
            const SizedBox(width: 8),
            _scopeButton(
              tokens,
              key: const ValueKey<String>('stream-share-scope-selected'),
              label: '选定',
              selected: !_shareAll,
              onTap: () => setState(() => _shareAll = false),
            ),
            const SizedBox(width: 12),
            TextButton(
              key: const ValueKey<String>('stream-share-select-all'),
              onPressed: () => setState(() {
                _selectedIds = <String>{
                  for (final entry in _entries) entry.entryId,
                };
              }),
              child: const Text('全选'),
            ),
            TextButton(
              key: const ValueKey<String>('stream-share-select-none'),
              onPressed: () => setState(() => _selectedIds = <String>{}),
              child: const Text('清空'),
            ),
            const Spacer(),
            const Text(
              '携带启停状态',
              style: TextStyle(
                color: Colors.white70,
                fontSize: VelaTypographyTokens.label,
              ),
            ),
            Switch(
              key: const ValueKey<String>('stream-share-include-enabled'),
              value: _includeEnabled,
              onChanged: (value) => setState(() => _includeEnabled = value),
            ),
          ],
        ),
        const SizedBox(height: 10),
        for (var i = 0; i < _entries.length; i++)
          _buildInstalledRow(tokens, i, _entries[i]),
        const SizedBox(height: 14),
        Container(
          key: const ValueKey<String>('stream-share-export-preview'),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: tokens.insetSurfaceColor,
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
            border: Border.all(color: tokens.hairlineBorderColor),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                '分享预览 · ${_exportStatusLabel(exportResult.status)}',
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: VelaTypographyTokens.title,
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (exportResult.issues.isNotEmpty) ...<Widget>[
                const SizedBox(height: 6),
                Text(
                  '问题：${_issueLabels(exportResult.issues)}',
                  style: const TextStyle(
                    color: kControlCenterWarning,
                    fontSize: VelaTypographyTokens.caption,
                  ),
                ),
              ],
              const SizedBox(height: 8),
              if (exportResult.items.isEmpty)
                const Text(
                  '暂无可分享条目',
                  style: controlCenterSecondaryText,
                )
              else
                for (var i = 0; i < exportResult.items.length; i++)
                  _buildExportItem(tokens, i, exportResult.items[i]),
              const SizedBox(height: 10),
              Text(
                _exportExcludedSummary(exportResult),
                key: const ValueKey<String>('stream-share-export-excluded'),
                style: const TextStyle(
                  color: Colors.white70,
                  fontSize: VelaTypographyTokens.caption,
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  OutlinedButton.icon(
                    key: const ValueKey<String>('stream-share-copy-vela'),
                    onPressed: exportResult.velaLink == null
                        ? null
                        : () => unawaited(
                            _writeClipboard(exportResult.velaLink!),
                          ),
                    icon: const Icon(Icons.link_rounded, size: 16),
                    label: const Text('复制 vela 链接'),
                  ),
                  if (exportResult.kazumiLink != null)
                    OutlinedButton.icon(
                      key: const ValueKey<String>('stream-share-copy-kazumi'),
                      onPressed: () => unawaited(
                        _writeClipboard(exportResult.kazumiLink!),
                      ),
                      icon: const Icon(Icons.copy_rounded, size: 16),
                      label: const Text('复制 kazumi 链接'),
                    ),
                  OutlinedButton.icon(
                    key: const ValueKey<String>('stream-share-export-file'),
                    onPressed: exportResult.fileText == null
                        ? null
                        : () => unawaited(_exportShareFile()),
                    icon: const Icon(Icons.save_alt_rounded, size: 16),
                    label: const Text('导出 JSON 文件'),
                  ),
                ],
              ),
              if (_sendStatus != null) ...<Widget>[
                const SizedBox(height: 8),
                Text(
                  _sendStatus!,
                  key: const ValueKey<String>('stream-share-send-status'),
                  style: const TextStyle(
                    color: kControlCenterWarning,
                    fontSize: VelaTypographyTokens.caption,
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _scopeButton(
    VelaVisualTokens tokens, {
    required Key key,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final style = ButtonStyle(
      backgroundColor: WidgetStatePropertyAll<Color>(
        selected ? tokens.accentColor : tokens.insetSurfaceColor,
      ),
      foregroundColor: WidgetStatePropertyAll<Color>(
        selected ? tokens.onAccentColor : Colors.white70,
      ),
      shape: const WidgetStatePropertyAll<OutlinedBorder>(
        RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
        ),
      ),
    );
    return TextButton(
      key: key,
      style: style,
      onPressed: onTap,
      child: Text(label),
    );
  }

  Widget _buildInstalledRow(
    VelaVisualTokens tokens,
    int index,
    StreamShareInstalledEntry entry,
  ) {
    return Container(
      key: ValueKey<String>('stream-share-installed-$index'),
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: tokens.insetSurfaceColor,
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Row(
        children: <Widget>[
          Checkbox(
            key: ValueKey<String>('stream-share-select-${entry.entryId}'),
            value: _selectedIds.contains(entry.entryId),
            onChanged: (value) => setState(() {
              if (value ?? false) {
                _selectedIds.add(entry.entryId);
              } else {
                _selectedIds.remove(entry.entryId);
              }
            }),
          ),
          SizedBox(
            width: 28,
            child: Text(
              '#${index + 1}',
              style: controlCenterSecondaryText,
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  entry.name,
                  key: ValueKey<String>(
                    'stream-share-installed-name-$index',
                  ),
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: VelaTypographyTokens.body,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  'v${entry.version} · ${entry.enabled ? '启用' : '停用'}'
                  ' · ${entry.author} · ${entry.lastUpdate}'
                  '${entry.blocked ? ' · 已阻止' : ''}',
                  style: controlCenterSecondaryText,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildExportItem(
    VelaVisualTokens tokens,
    int index,
    StreamSourceShareItem item,
  ) {
    return Container(
      key: ValueKey<String>('stream-share-export-item-$index'),
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: tokens.surfaceColor,
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Text(
                '#${index + 1}',
                style: controlCenterSecondaryText,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  item.name,
                  key: ValueKey<String>('stream-share-export-name-$index'),
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: VelaTypographyTokens.body,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Text(
                item.kind == StreamSourceShareItemKind.reference
                    ? '公共引用'
                    : '规则内容',
                style: const TextStyle(
                  color: Colors.white70,
                  fontSize: VelaTypographyTokens.caption,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          if (item.kind == StreamSourceShareItemKind.reference)
            Text(
              '公共引用：${item.reference ?? ''} · 作者：${item.author}',
              style: controlCenterSecondaryText,
            )
          else
            Text(
              '许可署名：${item.licenseName ?? '未声明'}'
              ' · 作者：${item.author}'
              '${item.licenseNotice == null || item.licenseNotice!.isEmpty ? '' : ' · ${item.licenseNotice}'}',
              style: controlCenterSecondaryText,
            ),
          if (item.enabled != null) ...<Widget>[
            const SizedBox(height: 2),
            Text(
              item.enabled! ? '启停状态：启用' : '启停状态：停用',
              key: ValueKey<String>('stream-share-export-enabled-$index'),
              style: controlCenterSecondaryText,
            ),
          ],
        ],
      ),
    );
  }

  String _exportStatusLabel(StreamSourceShareStatus status) =>
      switch (status) {
        StreamSourceShareStatus.ok => '可分享',
        StreamSourceShareStatus.partial => '部分可分享',
        StreamSourceShareStatus.empty => '未选择来源',
        StreamSourceShareStatus.rejected => '没有可分享项',
        StreamSourceShareStatus.cancelled => '已取消',
      };

  String _exportExcludedSummary(StreamSourceShareExportResult result) {
    final buffer = StringBuffer('排除项（${result.excluded.length}）');
    if (result.excluded.isEmpty) {
      buffer.write('\n无排除项');
      return buffer.toString();
    }
    for (final exclusion in result.excluded) {
      final name = exclusion.index >= 0 && exclusion.index < _entries.length
          ? _entries[exclusion.index].name
          : '#${exclusion.index + 1}';
      buffer.write(
        '\n排除：$name · ${_issueLabels(exclusion.reasons)}',
      );
    }
    return buffer.toString();
  }

  Widget _buildReceiveTab(VelaVisualTokens tokens) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const Text(
          '粘贴分享文本或选择分享文件预览。仅预览，不会自动联网或启用；'
          'kazumi:// 与 vela:// 链接仅打开预览。',
          style: controlCenterSecondaryText,
        ),
        const SizedBox(height: 8),
        TextField(
          key: const ValueKey<String>('stream-share-receive-input'),
          controller: _receiveController,
          maxLines: 4,
          minLines: 3,
          style: const TextStyle(color: Colors.white),
          decoration: const InputDecoration(
            hintText: '粘贴 vela://、kazumi:// 或 JSON 分享文本',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            OutlinedButton.icon(
              key: const ValueKey<String>('stream-share-preview-text'),
              onPressed: _previewReceiveText,
              icon: const Icon(Icons.visibility_rounded, size: 16),
              label: const Text('预览文本'),
            ),
            OutlinedButton.icon(
              key: const ValueKey<String>('stream-share-paste-clipboard'),
              onPressed: () => unawaited(_pasteFromClipboard()),
              icon: const Icon(Icons.content_paste_rounded, size: 16),
              label: const Text('粘贴剪贴板并预览'),
            ),
            OutlinedButton.icon(
              key: const ValueKey<String>('stream-share-pick-file'),
              onPressed: () => unawaited(_pickImportFile()),
              icon: const Icon(Icons.folder_open_rounded, size: 16),
              label: const Text('选择分享文件预览'),
            ),
          ],
        ),
        if (_receiveError != null) ...<Widget>[
          const SizedBox(height: 8),
          Text(
            _receiveError!,
            key: const ValueKey<String>('stream-share-receive-error'),
            style: const TextStyle(
              color: kControlCenterWarning,
              fontSize: VelaTypographyTokens.caption,
            ),
          ),
        ],
        if (_receiveNotice != null) ...<Widget>[
          const SizedBox(height: 8),
          Text(
            _receiveNotice!,
            style: controlCenterSecondaryText,
          ),
        ],
        if (_receivePreview != null) ...<Widget>[
          const SizedBox(height: 12),
          _buildReceivePreview(tokens, _receivePreview!),
        ],
      ],
    );
  }

  Widget _buildReceivePreview(
    VelaVisualTokens tokens,
    StreamSourceSharePreviewResult preview,
  ) {
    final canConfirm = preview.items.isNotEmpty &&
        _reauthorizationChecked &&
        widget.onConfirmReceive != null &&
        !_busy;
    return Container(
      key: const ValueKey<String>('stream-share-receive-preview'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: tokens.insetSurfaceColor,
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            '接收预览 · ${_inputKindLabel(preview.inputKind)}',
            style: const TextStyle(
              color: Colors.white,
              fontSize: VelaTypographyTokens.title,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 4),
          const Text(
            '仅预览，不会自动联网或启用。',
            style: TextStyle(
              color: kControlCenterWarning,
              fontSize: VelaTypographyTokens.caption,
            ),
          ),
          if (preview.issues.isNotEmpty) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              '问题：${_issueLabels(preview.issues)}',
              style: const TextStyle(
                color: kControlCenterWarning,
                fontSize: VelaTypographyTokens.caption,
              ),
            ),
          ],
          const SizedBox(height: 8),
          if (preview.items.isEmpty)
            const Text(
              '没有可接收的预览条目',
              style: controlCenterSecondaryText,
            )
          else
            for (var i = 0; i < preview.items.length; i++)
              _buildReceiveItem(tokens, i, preview.items[i]),
          const SizedBox(height: 8),
          Text(
            _receiveExcludedSummary(preview),
            key: const ValueKey<String>('stream-share-receive-excluded'),
            style: const TextStyle(
              color: Colors.white70,
              fontSize: VelaTypographyTokens.caption,
              height: 1.5,
            ),
          ),
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Checkbox(
                key: const ValueKey<String>('stream-share-reauthorize-checkbox'),
                value: _reauthorizationChecked,
                onChanged: (value) => setState(() {
                  _reauthorizationChecked = value ?? false;
                }),
              ),
              const Expanded(
                child: Padding(
                  padding: EdgeInsets.only(top: 12),
                  child: Text(
                    '我已核对内容并明确重新授权接收（不信任分享载荷自报授权，不自动联网或启用）',
                    style: controlCenterSecondaryText,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton(
              key: const ValueKey<String>('stream-share-confirm-receive'),
              style: FilledButton.styleFrom(
                backgroundColor: tokens.accentColor,
                foregroundColor: tokens.onAccentColor,
                shape: const RoundedRectangleBorder(
                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                ),
              ),
              onPressed: canConfirm ? () => unawaited(_confirmReceive()) : null,
              child: const Text('确认接收'),
            ),
          ),
          if (_receiveStatus != null) ...<Widget>[
            const SizedBox(height: 8),
            Text(
              _receiveStatus!,
              key: const ValueKey<String>('stream-share-receive-status'),
              style: const TextStyle(
                color: kControlCenterWarning,
                fontSize: VelaTypographyTokens.caption,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildReceiveItem(
    VelaVisualTokens tokens,
    int index,
    StreamSourceSharePreviewItem item,
  ) {
    final warningText =
        item.warnings.isEmpty ? '无' : _issueLabels(item.warnings);
    return Container(
      key: ValueKey<String>('stream-share-receive-item-$index'),
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: tokens.surfaceColor,
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Text('#${index + 1}', style: controlCenterSecondaryText),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  item.name,
                  key: ValueKey<String>('stream-share-receive-name-$index'),
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: VelaTypographyTokens.body,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Text(
                item.kind == StreamSourceShareItemKind.reference
                    ? '公共引用'
                    : '规则内容',
                style: const TextStyle(
                  color: Colors.white70,
                  fontSize: VelaTypographyTokens.caption,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'v${item.version} · 作者：${item.author}'
            '${item.enabled == null ? '' : (item.enabled! ? ' · 启停状态：启用' : ' · 启停状态：停用')}',
            style: controlCenterSecondaryText,
          ),
          if (item.kind == StreamSourceShareItemKind.reference &&
              item.reference != null)
            Text(
              '公共引用：${item.reference}',
              style: controlCenterSecondaryText,
            ),
          if (item.kind == StreamSourceShareItemKind.content) ...<Widget>[
            Text(
              _sourcePermissionSummary(item.content),
              style: controlCenterSecondaryText,
            ),
          ],
          if (item.licenseName != null)
            Text(
              '许可署名：${item.licenseName}'
              '${item.licenseNotice == null || item.licenseNotice!.isEmpty ? '' : ' · ${item.licenseNotice}'}'
              ' · 作者：${item.author}',
              style: controlCenterSecondaryText,
            ),
          const SizedBox(height: 4),
          Text(
            '警告：$warningText',
            key: ValueKey<String>('stream-share-receive-warnings-$index'),
            style: TextStyle(
              color: item.warnings.isEmpty
                  ? Colors.white70
                  : kControlCenterWarning,
              fontSize: VelaTypographyTokens.caption,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }

  String _sourcePermissionSummary(Map<String, Object?>? content) {
    final claimed = <String>[
      if (content?['useNativePlayer'] == true) '原生播放',
      if (content?['antiCrawlerEnabled'] == true) '防爬',
      if (content?['useWebview'] == true) 'WebView',
    ];
    return '来源宣称权限：${claimed.isEmpty ? '无' : claimed.join('、')}'
        '（不信任，接收后需重新确认）';
  }

  String _inputKindLabel(StreamSourceShareInputKind kind) => switch (kind) {
    StreamSourceShareInputKind.fileJson => '文件文本（仅预览）',
    StreamSourceShareInputKind.kazumiLink => 'kazumi:// 链接（仅预览）',
    StreamSourceShareInputKind.velaLink => 'vela:// 链接（仅预览）',
  };

  String _receiveExcludedSummary(StreamSourceSharePreviewResult preview) {
    final buffer = StringBuffer('排除项（${preview.excluded.length}）');
    if (preview.excluded.isEmpty) {
      buffer.write('\n无排除项');
      return buffer.toString();
    }
    for (final exclusion in preview.excluded) {
      buffer.write(
        '\n排除：#${exclusion.index + 1} · ${_issueLabels(exclusion.reasons)}',
      );
    }
    return buffer.toString();
  }
}

Future<bool> _defaultWriteClipboard(String text) =>
    const SystemStreamShareClipboardAdapter().writeText(text);

Future<String?> _defaultReadClipboard() =>
    const SystemStreamShareClipboardAdapter().readText();

Future<String?> _defaultPickImportFile() =>
    const FileSelectorStreamShareFileAdapter().pickImportFile();

Future<bool> _defaultExportFile(
  String suggestedName,
  String content,
) =>
    const FileSelectorStreamShareFileAdapter().exportFile(
      suggestedName,
      content,
    );
