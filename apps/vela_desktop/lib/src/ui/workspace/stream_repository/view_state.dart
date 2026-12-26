import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';
import 'models.dart';
import 'view.dart';

abstract class RepositoryViewState extends State<StreamRepositoryView> {
  late StreamRepositoryTab _standaloneTab;

  StreamRepositoryTab get repoTab =>
      widget.onTabChanged == null ? _standaloneTab : widget.model.initialTab;

  void selectRepositoryTab(StreamRepositoryTab tab) {
    final onTabChanged = widget.onTabChanged;
    if (onTabChanged != null) {
      onTabChanged(tab);
    } else {
      setState(() => _standaloneTab = tab);
    }
  }

  final Set<String> repoSelected = <String>{};
  final TextEditingController repoHttpsController = TextEditingController();
  bool repoHelpExpanded = false;
  String? repoHttpsError;
  bool repoPermissionAcknowledged = false;
  String _previewSignature = '';

  @override
  void initState() {
    super.initState();
    _standaloneTab = widget.model.initialTab;
    _previewSignature = _signatureOf(widget.model);
  }

  @override
  void didUpdateWidget(covariant StreamRepositoryView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final eligibleKeys = _eligibleCandidates(widget.model)
        .map((source) => source.candidateKey)
        .toSet();
    repoSelected.removeWhere((key) => !eligibleKeys.contains(key));
    final nextSignature = _signatureOf(widget.model);
    if (nextSignature != _previewSignature) {
      _previewSignature = nextSignature;
      repoPermissionAcknowledged = false;
    }
  }

  @override
  void dispose() {
    repoHttpsController.dispose();
    super.dispose();
  }

  String _signatureOf(StreamRepositoryViewModel model) {
    final preview = model.installPreview;
    if (preview == null) return 'null';
    return preview.entries
        .map(
          (entry) =>
              '${entry.kind.name}:${entry.name}:${entry.version}:'
              '${entry.permissionExpansion}:${entry.retryable}',
        )
        .join('|');
  }

  bool isRepositoryEnabled(StreamRepositoryViewModel model, String id) {
    for (final repository in model.repositories) {
      if (repository.repositoryId == id) return repository.enabled;
    }
    return true;
  }

  List<StreamRepositorySourceViewData> _eligibleCandidates(
    StreamRepositoryViewModel model,
  ) => <StreamRepositorySourceViewData>[
    for (final source in model.sources)
      if (source.eligible && isRepositoryEnabled(model, source.repositoryId))
        source,
  ];

  void toggleSelection(StreamRepositorySourceViewData source) {
    if (!source.eligible) return;
    setState(() {
      final key = source.candidateKey;
      if (!repoSelected.add(key)) repoSelected.remove(key);
    });
  }

  void selectAllEligible() {
    setState(() {
      repoSelected
        ..clear()
        ..addAll(
          _eligibleCandidates(widget.model)
              .map((source) => source.candidateKey),
        );
    });
  }

  void clearSelection() {
    setState(repoSelected.clear);
  }

  void requestPreview() {
    final refs = <StreamRepositoryCandidateRef>[];
    for (final source in _eligibleCandidates(widget.model)) {
      if (!repoSelected.contains(source.candidateKey)) continue;
      refs.add(
        StreamRepositoryCandidateRef(
          repositoryId: source.repositoryId,
          collectionId: source.collectionId,
          name: source.name,
        ),
      );
    }
    if (refs.isEmpty) return;
    widget.onPreviewSelection?.call(
      StreamRepositorySelectionRequest(refs: refs),
    );
  }

  void submitHttps() {
    final text = repoHttpsController.text.trim();
    if (text.isEmpty) {
      setState(() {
        repoHttpsError = '请输入 HTTPS 仓库目录、索引或单站 .json 地址';
      });
      return;
    }
    setState(() {
      repoHttpsError = null;
    });
    widget.onReviewHttpsRepository?.call(text);
  }

  Future<void> confirmRemove(StreamRepositoryViewData repository) async {
    final tokens = VelaAppearanceScope.of(context);
    final action = await showControlCenterDialog<StreamRepositoryRemovalAction>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: tokens.surfaceColor,
        shape: RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.dialogRadius,
          side: BorderSide(color: tokens.hairlineBorderColor),
        ),
        title: Text(
          '移除来源仓库',
          style: TextStyle(
            color: tokens.textPrimaryColor,
            fontSize: VelaTypographyTokens.display,
            fontWeight: FontWeight.w700,
          ),
        ),
        content: Text(
          '请选择如何处理仓库「${repository.displayName}」：'
          '可保留已安装来源、仅停用仓库，或同时移除仓库与已安装来源。',
          style: TextStyle(
            color: tokens.textSecondaryColor,
            fontSize: VelaTypographyTokens.body,
            height: 1.5,
          ),
        ),
        actions: <Widget>[
          TextButton(
            key: const ValueKey<String>('repository-remove-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
          OutlinedButton(
            key: const ValueKey<String>('repository-remove-keep'),
            onPressed: () =>
                Navigator.of(dialogContext)
                    .pop(StreamRepositoryRemovalAction.keepSources),
            child: const Text('保留已安装并移除'),
          ),
          OutlinedButton(
            key: const ValueKey<String>('repository-remove-disable'),
            onPressed: () =>
                Navigator.of(dialogContext)
                    .pop(StreamRepositoryRemovalAction.disableRepository),
            child: const Text('停用仓库'),
          ),
          OutlinedButton(
            key: const ValueKey<String>('repository-remove-all'),
            style: OutlinedButton.styleFrom(
              foregroundColor: tokens.statusFg(tokens.dangerColor),
              side: BorderSide(color: tokens.statusBorder(tokens.dangerColor)),
            ),
            onPressed: () =>
                Navigator.of(dialogContext)
                    .pop(StreamRepositoryRemovalAction.removeSources),
            child: const Text('移除仓库与已安装'),
          ),
        ],
      ),
    );
    if (action != null && mounted) {
      widget.onRemoveRepository?.call(repository.repositoryId, action);
    }
  }

  String formatDateTime(DateTime value) {
    final month = value.month.toString().padLeft(2, '0');
    final day = value.day.toString().padLeft(2, '0');
    final hour = value.hour.toString().padLeft(2, '0');
    final minute = value.minute.toString().padLeft(2, '0');
    return '${value.year}-$month-$day $hour:$minute';
  }

  Widget emptyCard(
    VelaVisualTokens tokens, {
    required Key key,
    required String text,
  }) {
    return Container(
      key: key,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: tokens.surfaceColor,
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Text(text, style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor)),
    );
  }

  Widget tag(VelaVisualTokens tokens, String label, {Key? key, Color? color}) {
    final status = tokens.statusColors(color ?? tokens.textMutedColor);
    return DecoratedBox(
      key: key,
      decoration: BoxDecoration(
        color: status.bg,
        borderRadius: VelaVisualTokensFlutterX.badgeRadius,
        border: Border.all(color: status.border),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Text(
          label,
          style: TextStyle(
            color: status.fg,
            fontSize: VelaTypographyTokens.caption,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }

  Color kindColor(VelaVisualTokens tokens, StreamRepositoryPreviewKind kind) => switch (kind) {
    StreamRepositoryPreviewKind.added => Color(VelaAccentPalette.emeraldMint.primaryArgb),
    StreamRepositoryPreviewKind.updated => tokens.brandCoolColor,
    StreamRepositoryPreviewKind.removed => kControlCenterWarning,
    StreamRepositoryPreviewKind.duplicate => tokens.textMutedColor,
    StreamRepositoryPreviewKind.conflict => kControlCenterWarning,
    StreamRepositoryPreviewKind.failed => kControlCenterDanger,
    StreamRepositoryPreviewKind.excluded => tokens.textMutedColor,
  };

  ButtonStyle secondaryStyle(VelaVisualTokens tokens) =>
      OutlinedButton.styleFrom(
        foregroundColor: tokens.textPrimaryColor,
        side: BorderSide(color: tokens.hairlineBorderColor),
        minimumSize: const Size(0, 32),
        padding: const EdgeInsets.symmetric(horizontal: 10),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: const RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
        ),
      );

  ButtonStyle accentOutlinedStyle(VelaVisualTokens tokens) =>
      OutlinedButton.styleFrom(
        foregroundColor: tokens.focusRingColor,
        side: BorderSide(color: tokens.accentColor),
        minimumSize: const Size(0, 34),
        padding: const EdgeInsets.symmetric(horizontal: 12),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: const RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
        ),
      );
}
