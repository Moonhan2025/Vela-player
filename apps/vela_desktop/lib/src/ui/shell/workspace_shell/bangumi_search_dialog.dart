import 'dart:async';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import '../../../app/playback_orchestrator/index.dart';
import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';
import '../../vela_overlay_transition.dart';

Future<BangumiSubjectCandidate?> showWorkspaceBangumiSearchDialog(
  BuildContext context, {
  required VelaPlayerController Function() controller,
  required String initialKeyword,
}) => showControlCenterDialog<BangumiSubjectCandidate>(
  context: context,
  builder: (dialogContext) => _WorkspaceBangumiSearchDialog(
    controller: controller(),
    initialKeyword: initialKeyword,
  ),
);

class _WorkspaceBangumiSearchDialog extends StatefulWidget {
  const _WorkspaceBangumiSearchDialog({
    required this.controller,
    required this.initialKeyword,
  });

  final VelaPlayerController controller;
  final String initialKeyword;

  @override
  State<_WorkspaceBangumiSearchDialog> createState() =>
      _WorkspaceBangumiSearchDialogState();
}

class _WorkspaceBangumiSearchDialogState
    extends State<_WorkspaceBangumiSearchDialog> {
  late final TextEditingController _keywordCtrl = TextEditingController(
    text: widget.initialKeyword,
  );
  bool _searching = false;
  String? _error;
  List<BangumiSubjectCandidate> _candidates = const <BangumiSubjectCandidate>[];
  Completer<void>? _abort;

  @override
  void initState() {
    super.initState();
    if (_keywordCtrl.text.trim().isNotEmpty) unawaited(_search());
  }

  @override
  void dispose() {
    if (_abort != null && !_abort!.isCompleted) _abort!.complete();
    _keywordCtrl.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final kw = _keywordCtrl.text.trim();
    if (kw.isEmpty) return;
    if (_abort != null && !_abort!.isCompleted) _abort!.complete();
    final abort = _abort = Completer<void>();
    setState(() {
      _searching = true;
      _error = null;
    });
    try {
      final results = await widget.controller.searchBangumiAnime(
        kw,
        abortTrigger: abort.future,
      );
      if (!mounted || !identical(_abort, abort)) return;
      setState(() {
        _searching = false;
        _candidates = results;
        if (results.isEmpty) {
          _error = '未搜到相关 Bangumi 条目，可尝试日文原名或别名';
        }
      });
    } catch (e) {
      if (!mounted || !identical(_abort, abort)) return;
      setState(() {
        _searching = false;
        _error = '搜索失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return FocusScope(
      autofocus: true,
      onKeyEvent: (_, event) {
        if (event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.escape) {
          final composing = _keywordCtrl.value.composing;
          if (composing.isValid && !composing.isCollapsed) return KeyEventResult.skipRemainingHandlers;
          Navigator.of(context).pop();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: VelaOverlayTransition(followRoute: true,
        child: Dialog(
          backgroundColor: tokens.surfaceColor.withAlpha(0),
          child: Container(
            width: 520,
            constraints: const BoxConstraints(maxHeight: 540),
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: tokens.overlaySurfaceColor,
              borderRadius: VelaVisualTokensFlutterX.dialogRadius,
              border: tokens.overlayBorder,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Icon(
                      Icons.auto_fix_high_rounded,
                      color: tokens.accentColor,
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '修正 Bangumi 匹配',
                        style: TextStyle(
                          color: tokens.textPrimaryColor,
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    IconButton(
                      onPressed: () => Navigator.of(context).pop(),
                      icon: Icon(Icons.close_rounded, color: tokens.textSecondaryColor),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: TextField(
                        controller: _keywordCtrl,
                        style: TextStyle(color: tokens.textPrimaryColor, fontSize: 13),
                        onSubmitted: (_) => unawaited(_search()),
                        decoration: InputDecoration(
                          isDense: true,
                          filled: true,
                          fillColor: tokens.insetSurfaceColor,
                          hintText: '输入番剧名称…',
                          hintStyle: TextStyle(color: tokens.textMutedColor),
                          border: OutlineInputBorder(
                            borderRadius: VelaVisualTokensFlutterX.controlRadius,
                            borderSide: BorderSide(
                              color: tokens.hairlineBorderColor,
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        backgroundColor: tokens.actionAccentColor,
                        foregroundColor: tokens.onActionAccentColor,
                      ),
                      onPressed: () => unawaited(_search()),
                      child: const Text('搜索'),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      _error!,
                      style: TextStyle(
                        color: tokens.statusFg(kControlCenterWarning),
                        fontSize: 12,
                      ),
                    ),
                  ),
                Flexible(
                  child: _searching
                      ? Center(
                          child: CircularProgressIndicator(
                            color: tokens.accentColor,
                          ),
                        )
                      : ListView.separated(
                          shrinkWrap: true,
                          itemCount: _candidates.length,
                          separatorBuilder: (_, _) => const SizedBox(height: 6),
                          itemBuilder: (_, idx) {
                            final item = _candidates[idx];
                            final title = item.nameCn.trim().isNotEmpty
                                ? item.nameCn.trim()
                                : item.name.trim();
                            return Material(type: MaterialType.transparency, child: ListTile(
                              tileColor: tokens.insetSurfaceColor,
                              shape: RoundedRectangleBorder(
                                borderRadius:
                                    VelaVisualTokensFlutterX.controlRadius,
                                side: BorderSide(
                                  color: tokens.hairlineBorderColor,
                                ),
                              ),
                              title: Text(
                                title,
                                style: TextStyle(color: tokens.textPrimaryColor),
                              ),
                              subtitle: item.name.trim() != title
                                  ? Text(
                                      item.name,
                                      style: TextStyle(
                                        color: tokens.textSecondaryColor,
                                        fontSize: 12,
                                      ),
                                    )
                                  : null,
                              trailing: Text(
                                '#${item.id}',
                                style: TextStyle(color: tokens.textMutedColor),
                              ),
                              onTap: () => Navigator.of(context).pop(item),
                            ));
                          },
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
