import 'dart:async';
import 'dart:ui';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import '../app/vela_player_controller.dart';
import '../media/local_file_media_source_provider.dart';
import 'appearance_tokens_ext.dart';
import 'vela_overlay_transition.dart';

/// Lightweight search-and-rebind modal for correcting a series's Bangumi
/// metadata binding from a home poster card's right-click menu.
class BangumiRebindDialog extends StatefulWidget {
  const BangumiRebindDialog({
    super.key,
    required this.controller,
    required this.entry,
  });

  final VelaPlayerController controller;
  final RecentWatchEntry entry;

  @override
  State<BangumiRebindDialog> createState() => _BangumiRebindDialogState();
}

class _BangumiRebindDialogState extends State<BangumiRebindDialog> {
  static const double _resultViewportHeight = 310;

  late final TextEditingController _keywordCtrl = TextEditingController(
    text: _initialKeywordFor(widget.entry),
  );

  bool _searching = false;
  bool _applying = false;
  int _searchGeneration = 0;
  Completer<void>? _activeSearchAbort;
  String? _errorText;
  List<BangumiSubjectCandidate> _candidates = const <BangumiSubjectCandidate>[];

  static String _initialKeywordFor(RecentWatchEntry entry) {
    final cleaned = entry.titleClaims.cleanSeriesTitle.trim();
    if (cleaned.isNotEmpty) return cleaned;
    return entry.homeTitle.trim();
  }

  @override
  void initState() {
    super.initState();
    if (_keywordCtrl.text.trim().isNotEmpty) {
      unawaited(_runSearch());
    }
  }

  @override
  void dispose() {
    _searchGeneration++;
    _abortInFlightSearch();
    _keywordCtrl.dispose();
    super.dispose();
  }

  void _abortInFlightSearch() {
    final abort = _activeSearchAbort;
    _activeSearchAbort = null;
    if (abort != null && !abort.isCompleted) {
      abort.complete();
    }
  }

  Future<void> _runSearch() async {
    final kw = _keywordCtrl.text.trim();
    if (kw.isEmpty) return;
    _abortInFlightSearch();
    final generation = ++_searchGeneration;
    final abort = _activeSearchAbort = Completer<void>();
    setState(() {
      _searching = true;
      _errorText = null;
      _candidates = const <BangumiSubjectCandidate>[];
    });
    try {
      final results = await widget.controller.searchBangumiAnime(
        kw,
        abortTrigger: abort.future,
      );
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        _searching = false;
        _candidates = List<BangumiSubjectCandidate>.unmodifiable(results);
        if (results.isEmpty) {
          _errorText = '未搜到相关 Bangumi 动画条目，可尝试中文名、日文原名或英文别名';
        }
      });
    } catch (err) {
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        _searching = false;
        _errorText = '搜索失败：$err';
      });
    } finally {
      if (identical(_activeSearchAbort, abort)) {
        _activeSearchAbort = null;
      }
    }
  }

  Future<void> _selectCandidate(BangumiSubjectCandidate candidate) async {
    if (_applying) return;
    final generation = ++_searchGeneration;
    _abortInFlightSearch();
    setState(() {
      _applying = true;
      _errorText = null;
    });
    try {
      final ok = await widget.controller.rebindRecentSeriesBangumi(
        widget.entry,
        candidate,
      );
      if (!mounted || generation != _searchGeneration) return;
      if (ok) {
        Navigator.of(context).pop(true);
      } else {
        setState(() {
          _applying = false;
          _errorText = '应用绑定失败，请重试';
        });
      }
    } catch (err) {
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        _applying = false;
        _errorText = '应用绑定失败：$err';
      });
    }
  }

  Future<void> _restoreAutoMatch() async {
    if (_applying) return;
    final generation = ++_searchGeneration;
    _abortInFlightSearch();
    setState(() {
      _applying = true;
      _errorText = null;
    });
    try {
      await widget.controller.restoreRecentSeriesAutoBangumi(widget.entry);
      if (!mounted || generation != _searchGeneration) return;
      Navigator.of(context).pop(true);
    } catch (err) {
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        _applying = false;
        _errorText = '恢复自动匹配失败：$err';
      });
    }
  }

  void _close() {
    if (!mounted) return;
    Navigator.of(context).pop(false);
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape) {
      _close();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final accent = tokens.accentColor;
    final manualBinding = widget.controller.manualBangumiBindingForRecent(
      widget.entry,
    );
    final currentSubjectId =
        manualBinding?.bangumiSubjectId ?? widget.entry.bangumiSubjectId;

    return FocusScope(
      autofocus: true,
      onKeyEvent: _handleKeyEvent,
      child: VelaOverlayTransition(
        child: Dialog(
          backgroundColor: Colors.transparent,
          insetPadding: const EdgeInsets.symmetric(horizontal: 32, vertical: 28),
          child: ClipRRect(
            borderRadius: VelaVisualTokensFlutterX.dialogRadius,
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
              child: Container(
                width: 560,
                constraints: const BoxConstraints(maxHeight: 620),
                padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(
                  color: tokens.surfaceColor.withValues(alpha: 0.94),
                  borderRadius: VelaVisualTokensFlutterX.dialogRadius,
                  border: Border.all(
                    color: tokens.hairlineBorderColor,
                    width: 1.0,
                  ),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    _buildHeader(accent, manualBinding),
                    const SizedBox(height: 12),
                    _buildSearchBar(tokens, accent),
                    const SizedBox(height: 12),
                    if (_errorText != null) _buildErrorBanner(_errorText!),
                    Flexible(
                      child: SizedBox(
                        height: _resultViewportHeight,
                        child: _buildViewport(accent, currentSubjectId),
                      ),
                    ),
                    const SizedBox(height: 12),
                    _buildFooter(tokens, manualBinding),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(
    Color accent,
    ManualBangumiSeriesBinding? manualBinding,
  ) {
    final subtitle = manualBinding != null
        ? '当前为手动绑定（#${manualBinding.bangumiSubjectId} · ${manualBinding.displayTitle}），修改将同步整部剧集'
        : '按剧集维度修正首页海报与官方译名，并同步重置自动弹幕绑定';
    return Row(
      children: <Widget>[
        Icon(Icons.auto_fix_high_rounded, color: accent, size: 20),
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              const Text(
                '修正 Bangumi 匹配',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white54, fontSize: 11.5),
              ),
            ],
          ),
        ),
        IconButton(
          tooltip: '关闭 (Esc)',
          onPressed: _close,
          icon: const Icon(
            Icons.close_rounded,
            color: Colors.white60,
            size: 18,
          ),
        ),
      ],
    );
  }

  Widget _buildSearchBar(VelaVisualTokens tokens, Color accent) {
    return Row(
      children: <Widget>[
        Expanded(
          child: TextField(
            controller: _keywordCtrl,
            autofocus: true,
            enabled: !_applying,
            style: const TextStyle(color: Colors.white, fontSize: 13),
            textInputAction: TextInputAction.search,
            onSubmitted: (_) => unawaited(_runSearch()),
            decoration: InputDecoration(
              isDense: true,
              filled: true,
              fillColor: tokens.insetSurfaceColor,
              hintText: '输入番剧名称（中文 / 日文原名 / 英文别名）…',
              hintStyle: const TextStyle(color: Colors.white38, fontSize: 12.5),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 10,
              ),
              border: OutlineInputBorder(
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
                borderSide: BorderSide(color: tokens.hairlineBorderColor),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
                borderSide: BorderSide(color: tokens.hairlineBorderColor),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
                borderSide: BorderSide(color: accent),
              ),
            ),
          ),
        ),
        const SizedBox(width: 8),
        FilledButton.icon(
          style: FilledButton.styleFrom(
            backgroundColor: accent,
            foregroundColor: Colors.white,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            shape: const RoundedRectangleBorder(
              borderRadius: VelaVisualTokensFlutterX.controlRadius,
            ),
          ),
          onPressed: _applying ? null : () => unawaited(_runSearch()),
          icon: const Icon(Icons.search_rounded, size: 16),
          label: const Text('搜索'),
        ),
      ],
    );
  }

  Widget _buildErrorBanner(String text) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0x28FFCA58),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0x66FFCA58)),
      ),
      child: Text(
        text,
        style: const TextStyle(color: Color(0xFFFFCA58), fontSize: 12),
      ),
    );
  }

  Widget _buildViewport(Color accent, int? currentSubjectId) {
    if (_searching || _applying) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              CircularProgressIndicator(strokeWidth: 2.5, color: accent),
              const SizedBox(height: 10),
              Text(
                _applying ? '正在保存剧集绑定…' : '正在检索 Bangumi 条目…',
                style: const TextStyle(color: Colors.white60, fontSize: 12),
              ),
            ],
          ),
        ),
      );
    }
    if (_candidates.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 20),
          child: Text(
            '输入番剧关键词并按 Enter 搜索，点击目标条目即可整部绑定',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.white38, fontSize: 12.5),
          ),
        ),
      );
    }
    return ListView.separated(
      key: const ValueKey<String>('bangumi-rebind-candidates'),
      itemCount: _candidates.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, index) => _buildCandidateTile(
        _candidates[index],
        accent: accent,
        isCurrent:
            currentSubjectId != null && _candidates[index].id == currentSubjectId,
      ),
    );
  }

  Widget _buildCandidateTile(
    BangumiSubjectCandidate candidate, {
    required Color accent,
    required bool isCurrent,
  }) {
    final cn = candidate.nameCn.trim();
    final original = candidate.name.trim();
    final primary = cn.isNotEmpty ? cn : original;
    final showOriginal = original.isNotEmpty && original != primary;
    final coverUrl = MediaDisplayInfo.normalizeCoverUrl(candidate.coverUrl);

    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: ValueKey<String>('bangumi-candidate-${candidate.id}'),
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        onTap: () => unawaited(_selectCandidate(candidate)),
        child: Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: isCurrent
                ? accent.withAlpha(0x22)
                : const Color(0x12FFFFFF),
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
            border: Border.all(
              color: isCurrent
                  ? accent.withAlpha(0x88)
                  : const Color(0x18FFFFFF),
            ),
          ),
          child: Row(
            children: <Widget>[
              _CandidatePosterThumb(coverUrl: coverUrl),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            primary,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        if (isCurrent) ...<Widget>[
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: accent.withAlpha(0x33),
                              borderRadius: BorderRadius.circular(5),
                            ),
                            child: Text(
                              '当前绑定',
                              style: TextStyle(
                                color: accent,
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    if (showOriginal) ...<Widget>[
                      const SizedBox(height: 3),
                      Text(
                        original,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white54,
                          fontSize: 11.5,
                        ),
                      ),
                    ],
                    const SizedBox(height: 4),
                    Text(
                      'Subject #${candidate.id}',
                      style: const TextStyle(
                        color: Colors.white38,
                        fontSize: 11,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Icon(
                isCurrent
                    ? Icons.check_circle_rounded
                    : Icons.chevron_right_rounded,
                color: isCurrent ? accent : Colors.white54,
                size: 18,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFooter(
    VelaVisualTokens tokens,
    ManualBangumiSeriesBinding? manualBinding,
  ) {
    return Row(
      children: <Widget>[
        OutlinedButton.icon(
          key: const ValueKey<String>('bangumi-restore-auto-button'),
          style: OutlinedButton.styleFrom(
            foregroundColor: Colors.white70,
            side: BorderSide(color: tokens.hairlineBorderColor),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            shape: const RoundedRectangleBorder(
              borderRadius: VelaVisualTokensFlutterX.controlRadius,
            ),
          ),
          onPressed: _applying ? null : () => unawaited(_restoreAutoMatch()),
          icon: const Icon(Icons.restart_alt_rounded, size: 16),
          label: const Text(
            '恢复自动匹配',
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500),
          ),
        ),
        if (manualBinding != null) ...<Widget>[
          const SizedBox(width: 10),
          const Expanded(
            child: Text(
              '已启用手动剧集绑定',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: Colors.white38, fontSize: 11),
            ),
          ),
        ] else
          const Spacer(),
        TextButton(
          onPressed: _applying ? null : _close,
          child: const Text(
            '取消',
            style: TextStyle(color: Colors.white60, fontSize: 12.5),
          ),
        ),
      ],
    );
  }
}

class _CandidatePosterThumb extends StatelessWidget {
  const _CandidatePosterThumb({required this.coverUrl});

  final String? coverUrl;

  @override
  Widget build(BuildContext context) {
    const placeholder = ColoredBox(
      color: Color(0xFF1B1D23),
      child: Center(
        child: Icon(Icons.movie_outlined, color: Colors.white24, size: 18),
      ),
    );

    return ClipRRect(
      borderRadius: BorderRadius.circular(6),
      child: SizedBox(
        width: 44,
        height: 62,
        child: coverUrl == null
            ? placeholder
            : Image.network(
                coverUrl!,
                fit: BoxFit.cover,
                alignment: Alignment.topCenter,
                errorBuilder: (_, _, _) => placeholder,
              ),
      ),
    );
  }
}
