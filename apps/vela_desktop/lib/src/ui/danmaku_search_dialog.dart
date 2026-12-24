import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../app/playback_orchestrator/index.dart';
import '../app/danmaku_session/search_index.dart' show DanmuAnimeSearchResult, DanmuEpisodeInfo, DanmuDirectUrlFetchResult, DanmuManualQuery, DanmuSearchTerms;
import 'appearance_tokens_ext.dart';
import 'control_center/control_center_widgets.dart';
import 'danmaku_source_status_widgets.dart';

class DanmakuScopeDialog extends StatefulWidget {
  const DanmakuScopeDialog({super.key, required this.title, required this.special, this.video, this.provider});
  final String title;
  final bool special;
  final int? video, provider;
  @override
  State<DanmakuScopeDialog> createState() => _ScopeState();
}

class _ScopeState extends State<DanmakuScopeDialog> {
  late bool series = !widget.special && !DanmuSearchTerms.nonTv(widget.title);
  @override
  Widget build(BuildContext context) {
    final a = widget.video, b = widget.provider;
    return AlertDialog(
      title: const Text('应用范围'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(widget.title),
            Wrap(
              spacing: 8,
              children: [
                ChoiceChip(
                  label: const Text('仅这一集'),
                  selected: !series,
                  onSelected: (_) => setState(() => series = false),
                ),
                ChoiceChip(
                  label: const Text('本季后续集'),
                  selected: series,
                  onSelected: widget.special ? null : (_) => setState(() => series = true),
                ),
              ],
            ),
            if (a != null && b != null && a != b) ...[
              const Text('视频集号 → 弹幕集号'),
              for (var i = 0; i < (series ? 3 : 1); i++) Text('第${a + i}集 → 第${b + i}集'),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(onPressed: () => Navigator.pop(context, series), child: const Text('确认匹配')),
      ],
    );
  }
}

/// Manual search-and-bind danmaku modal backed by the out-of-process
/// `danmu_api` sidecar (`GET /api/v2/search/anime` + `GET /api/v2/bangumi/:id`).
///
/// The result area renders the streamed batches from
/// [VelaPlayerController.searchDanmakuAnime] instead of waiting for the whole
/// fan-out: the first non-empty batch paints immediately, late batches are
/// folded behind a "slow source" bar, and rows are only ever appended so the
/// visible order (and the first row) never jumps while the dialog is open.
class DanmakuSearchDialog extends StatefulWidget {
  const DanmakuSearchDialog({
    super.key,
    required this.controller,
    required this.initialKeyword,
    this.guessedEpisodeNumber,
    this.triggeredAutomatically = false,
    this.onFetchByDirectUrl,
    this.sourceStatusSnapshots = const <DanmakuSourceStatusSnapshot>[],
  });
  final VelaPlayerController controller;
  final String initialKeyword;
  final int? guessedEpisodeNumber;
  final bool triggeredAutomatically;
  final Future<DanmuDirectUrlFetchResult> Function(String rawUrl)? onFetchByDirectUrl;
  final List<DanmakuSourceStatusSnapshot> sourceStatusSnapshots;
  @override
  State<DanmakuSearchDialog> createState() => _DanmakuSearchDialogState();
}

class _DanmakuSearchDialogState extends State<DanmakuSearchDialog> {
  Color get _accent => VelaAppearanceScope.of(context).accentColor;

  /// Fixed height of the result viewport.
  ///
  /// The list is the only growing region of the dialog, so pinning it stops a
  /// newly arrived candidate from re-centering (and visually jumping) the whole
  /// modal. [Flexible] still lets it shrink on short windows instead of
  /// overflowing.
  static const double _resultViewportHeight = 310;
  late final TextEditingController _keywordCtrl = TextEditingController(text: widget.initialKeyword);
  final TextEditingController _directUrlCtrl = TextEditingController();
  _SearchTab _tab = _SearchTab.keyword;
  bool _directUrlBusy = false;
  String? _directErrorText;
  String? _directSuccessText;
  int? _directHitCount;
  static const String _directUrlWhitelistHint = '支持哔哩哔哩、腾讯视频、爱奇艺、优酷、芒果TV、巴哈姆特动画疯、AcFun 与 YouTube 的公开视频链接';

  /// Episode fetch / bind busy flag; independent from the streaming search so
  /// the first streamed batch can close the full-area spinner immediately.
  bool get _loading => _query != null && _activeKeyword == null;
  bool _binding = false;

  /// True while the sidecar fan-out is still settling. Drives the lightweight
  /// "still searching other sources" strip, never the full-area spinner once
  /// at least one batch has been painted.
  bool get _searchInFlight => _query != null && _activeKeyword != null;
  String? _emptyKeyword;
  String? _activeKeyword;
  DanmuManualQuery? _query;
  Timer? _slowTimer;
  bool _waiting = false;

  void _invalidateQuery() {
    _searchGeneration++;
    _slowTimer?.cancel();
    _query?.cancel();
    _query = null;
    _activeKeyword = null;
    _waiting = false;
  }

  void _cancelQuery() {
    setState(() {
      _invalidateQuery();
      _selectedAnime = null;
      _errorText = '已取消查询';
    });
  }

  DanmuManualQuery _startQuery({String? keyword}) {
    _invalidateQuery();
    final run = _query = DanmuManualQuery();
    _activeKeyword = keyword;
    _slowTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted && _query == run) setState(() => _waiting = true);
    });
    return run;
  }

  void _finishQuery(int generation, DanmuManualQuery run, {String? keyword}) {
    if (!mounted || generation != _searchGeneration) return;
    setState(() {
      final empty = keyword == null ? _episodes.isEmpty : _animes.isEmpty;
      _errorText = run.notice(hasResults: !empty);
      if (!run.active && !run.timedOut && run.startupFailure == null) {
        _animes = const [];
        _episodes = const [];
        _selectedAnime = null;
        _errorText = '已取消查询';
      } else if (empty && !run.timedOut && !run.failed && !run.rateLimited &&
          run.cooldownMs == 0 && run.startupFailure == null) {
        _emptyKeyword = keyword;
        final miss = keyword == null ? '该番剧暂无可选分集'
            : widget.controller.danmakuSessionCoordinator.danmakuSearchTitles.isNotEmpty
            ? '当前来源未返回相关番剧，可尝试其他片名或视频链接'
            : '未搜到相关番剧，中文关键词无结果时可尝试罗马音或英文别名'
              '（如 Bocchi the Rock、Sousou no Frieren）';
        _errorText = [miss, ?_errorText].join('。');
      }
      _invalidateQuery();
    });
  }

  /// Monotonic fence for the streamed search. Bumped by every new search, every
  /// anime pick (the list is left behind) and dispose; every partial batch and
  /// every awaited continuation validates it before touching this State.
  int _searchGeneration = 0;
  String? _errorText;
  List<DanmuAnimeSearchResult> _animes = const <DanmuAnimeSearchResult>[];

  /// Late-source candidates riding behind the folded bar. Appended to [_animes]
  /// only on explicit user action, so a slow endpoint can never push rows above
  /// content the user is already reading.
  List<DanmuAnimeSearchResult> _deferredSlowAnimes = const <DanmuAnimeSearchResult>[];

  /// Identity keys (`serverUrl|bangumiId`) already painted or deferred, shared
  /// across batches because they arrive in completion order, not config order.
  final Set<String> _seenResultKeys = <String>{};
  DanmuAnimeSearchResult? _selectedAnime;
  List<DanmuEpisodeInfo> _episodes = const <DanmuEpisodeInfo>[];
  static String _resultKey(DanmuAnimeSearchResult result) =>
      '${result.serverUrl.trim().toLowerCase()}|${result.bangumiId}';
  @override
  void initState() {
    super.initState();
    _mediaGeneration = widget.controller.danmakuSessionCoordinator.mediaGeneration;
    widget.controller.addListener(_checkMedia);
    if (widget.initialKeyword.trim().isNotEmpty) {
      unawaited(_runAnimeSearch());
    }
  }

  late int _mediaGeneration;

  void _checkMedia() {
    final current = widget.controller.danmakuSessionCoordinator.mediaGeneration;
    if (!mounted || current == _mediaGeneration) return;
    _mediaGeneration = current;
    setState(() {
      _invalidateQuery();
      _binding = false;
      _animes = const [];
      _deferredSlowAnimes = const [];
      _episodes = const [];
      _selectedAnime = null;
      _emptyKeyword = null;
      _errorText = '播放内容已变化，请重新搜索';
    });
  }

  @override
  void dispose() {
    widget.controller.removeListener(_checkMedia);
    // Fences any batch that is still in flight; `mounted` already guards it,
    // this keeps the counter honest for late final continuations.
    _invalidateQuery();
    _keywordCtrl.dispose();
    _directUrlCtrl.dispose();
    super.dispose();
  }

  /// Absorbs one batch without ever moving an already painted row.
  ///
  /// Append the first matching edition immediately, even if a movie won
  /// the race. Other batches remain available in the expandable tail.
  void _absorbBatch(int generation, List<DanmuAnimeSearchResult> results) {
    if (!mounted || generation != _searchGeneration) return;
    final fresh = <DanmuAnimeSearchResult>[];
    for (final result in results) {
      if (_seenResultKeys.add(_resultKey(result))) fresh.add(result);
    }
    if (fresh.isEmpty) return;
    final word = _activeKeyword ?? '';
    bool relevant(DanmuAnimeSearchResult hit) =>
        DanmuSearchTerms.manualMatch(word, hit.animeTitle, hit.typeDescription);
    final paintFirst = _animes.isEmpty || (!_animes.any(relevant) && fresh.any(relevant));
    setState(() {
      if (paintFirst) {
        _animes = List<DanmuAnimeSearchResult>.unmodifiable([..._animes, ...fresh]);
      } else {
        _deferredSlowAnimes = List<DanmuAnimeSearchResult>.unmodifiable(<DanmuAnimeSearchResult>[
          ..._deferredSlowAnimes,
          ...fresh,
        ]);
      }
    });
  }

  /// Appends the parked slow-source rows after the current tail.
  void _mergeDeferredAnimes() {
    if (_deferredSlowAnimes.isEmpty) return;
    setState(() {
      _animes = List<DanmuAnimeSearchResult>.unmodifiable(<DanmuAnimeSearchResult>[
        ..._animes,
        ..._deferredSlowAnimes,
      ]);
      _deferredSlowAnimes = const <DanmuAnimeSearchResult>[];
    });
  }

  void _backToAnimeList() {
    _invalidateQuery();
    setState(() {
      _selectedAnime = null;
      _episodes = const <DanmuEpisodeInfo>[];
      _errorText = null;
    });
  }

  Future<void> _runAnimeSearch() async {
    final kw = _keywordCtrl.text.trim();
    if (_binding || kw.isEmpty || kw == _activeKeyword) return;
    final run = _startQuery(keyword: kw);
    final generation = _searchGeneration;
    setState(() {
      _emptyKeyword = null;
      _errorText = null;
      _selectedAnime = null;
      _episodes = const <DanmuEpisodeInfo>[];
      _animes = const <DanmuAnimeSearchResult>[];
      _deferredSlowAnimes = const <DanmuAnimeSearchResult>[];
      _seenResultKeys.clear();
    });
    try {
      final results = await widget.controller.danmakuSessionCoordinator.searchDanmakuAnime(
        kw,
        query: run,
        // Batches arrive in endpoint completion order; the fence drops batches
        // from a superseded query and the key set keeps every row unique.
        onPartialResults: (batch) => _absorbBatch(generation, batch),
      );
      if (!mounted || generation != _searchGeneration) return;
      if (_animes.isEmpty && results.isNotEmpty) _absorbSeenUnchecked(results);
    } catch (_) {
      run.failed = true;
    } finally {
      _finishQuery(generation, run, keyword: kw);
    }
  }

  /// Paints the aggregate list only when nothing has been streamed yet.
  ///
  /// Caller must be inside [setState]. Never used to overwrite painted rows:
  /// the aggregate keeps configured endpoint order, which would reshuffle (and
  /// jump) a list the user is already reading.
  void _absorbSeenUnchecked(List<DanmuAnimeSearchResult> results) {
    final fresh = <DanmuAnimeSearchResult>[
      for (final result in results)
        if (!_seenResultKeys.contains(_resultKey(result))) result,
    ];
    for (final result in fresh) {
      _seenResultKeys.add(_resultKey(result));
    }
    if (fresh.isEmpty) return;
    _animes = List<DanmuAnimeSearchResult>.unmodifiable([..._animes, ...fresh]);
  }

  Object? _episodeSession;

  Future<void> _selectAnime(DanmuAnimeSearchResult anime) async {
    final run = _startQuery();
    final generation = _searchGeneration;
    setState(() {
      _selectedAnime = anime;
      _errorText = null;
      _episodes = const [];
    });
    try {
      final eps = await widget.controller.danmakuSessionCoordinator.fetchDanmakuEpisodes(
        anime.bangumiId, serverUrl: anime.serverUrl, query: run,
      );
      if (mounted && generation == _searchGeneration) {
        _episodeSession = run.sidecarSessionId;
        _episodes = eps;
      }
    } catch (_) {
      run.failed = true;
    } finally {
      _finishQuery(generation, run);
    }
  }

  Future<void> _restoreAuto() async {
    final ctrl = widget.controller;
    final store = ctrl.library?.bindings;
    final item = ctrl.currentItem;
    final identity = ctrl.currentIdentity;
    if (store == null || item == null || _binding) return;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('恢复自动匹配？'),
        content: const Text('取消本集和本季的手动匹配，其他单独匹配的集数不变。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('恢复')),
        ],
      ),
    );
    if (!mounted || accepted != true || ctrl.currentItem != item || ctrl.currentIdentity != identity) return;
    setState(() => _binding = true);
    try {
      final ok = await ctrl.danmakuSessionCoordinator.restoreAutomaticMatch();
      if (!mounted || ctrl.currentItem != item) return;
      if (ok) {
        Navigator.pop(context, true);
      } else {
        setState(() => _errorText = '自动匹配未成功，请重试或手动选择分集');
      }
    } catch (_) {
      if (mounted) setState(() => _errorText = '暂时无法恢复，请稍后重试');
    } finally {
      if (mounted) setState(() => _binding = false);
    }
  }

  Future<void> _bindEpisode(DanmuEpisodeInfo episode) async {
    if (_binding) return;
    final anime = _selectedAnime;
    if (anime == null) return;
    final provider = episode.parsedEpisodeNumber ?? episode.labelledNumber;
    final item = widget.controller.currentItem;
    final inherit = await showDialog<bool>(
      context: context,
      builder: (_) => DanmakuScopeDialog(
        video: widget.guessedEpisodeNumber,
        provider: provider,
        title: '${anime.animeTitle} · ${episode.episodeTitle}'
            '${episode.labelledNumber != null && episode.labelledNumber != provider ? "（目录序号 $provider）" : ""}',
        special:
            DanmuSearchTerms.nonTv(anime.animeTitle, anime.typeDescription) ||
            provider == null ||
            item?.metadata['nonMain'] == 'true' ||
            episode.episodeTitle.contains('特殊篇') ||
            DanmuSearchTerms.special.hasMatch(
              '${item?.displayTitle} ${anime.animeTitle} ${episode.episodeNumber} ${episode.episodeTitle}',
            ),
      ),
    );
    if (!mounted || inherit == null || widget.controller.currentItem != item || anime != _selectedAnime) return;
    final generation = _searchGeneration;
    setState(() {
      _binding = true;
      _errorText = null;
    });
    final label = '${anime.animeTitle} · ${episode.episodeTitle}';
    final ok = await widget.controller.danmakuSessionCoordinator.bindDanmakuEpisode(
      providerEpisodeNumber: provider,
      inheritSeries: inherit,
      episodeId: episode.episodeId,
      label: label,
      serverUrl: anime.serverUrl,
      serverLabel: anime.serverLabel,
      sidecarSessionId: _episodeSession,
      catalogId: anime.bangumiId,
      bangumiId: int.tryParse(anime.bangumiId),
      bangumiTitle: anime.animeTitle,
    );
    if (!mounted || generation != _searchGeneration) return;
    if (ok) {
      Navigator.of(context).pop(true);
    } else {
      setState(() {
        _binding = false;
        _errorText = widget.controller.danmakuSessionCoordinator.commentRateLimited
            ? '弹幕请求过于频繁，请稍后重试此集'
            : '该集弹幕为空或拉取失败，请尝试其他来源或分集';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final sourceStatuses = widget.sourceStatusSnapshots.isNotEmpty
        ? widget.sourceStatusSnapshots
        : danmakuStatusSnapshotsFromSources(widget.controller.danmakuSources);
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 32, vertical: 28),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: Container(
          width: 560,
          constraints: const BoxConstraints(maxHeight: 600),
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: VelaAppearanceScope.of(context).overlaySurfaceColor,
            borderRadius: BorderRadius.circular(16),
            border: VelaAppearanceScope.of(context).overlayBorder,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(Icons.manage_search_rounded, color: _accent, size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        const Text(
                          '搜索并绑定弹幕',
                          style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w700),
                        ),
                        Text(
                          widget.triggeredAutomatically
                              ? '未能自动匹配当前片源弹幕，请通过弹幕服务手动选番绑定'
                              : '通过弹幕服务搜索番剧并绑定单集弹幕 (Ctrl+D)',
                          style: const TextStyle(color: Colors.white54, fontSize: 11.5),
                        ),
                      ],
                    ),
                  ),
                  if (widget.controller.library != null && widget.controller.currentItem != null)
                    TextButton(onPressed: _binding ? null : _restoreAuto, child: const Text('恢复自动匹配')),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: () {
                      _invalidateQuery();
                      Navigator.of(context).pop(false);
                    },
                    icon: const Icon(Icons.close_rounded, color: Colors.white60, size: 18),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              _buildTabSelector(),
              if (sourceStatuses.isNotEmpty) ...<Widget>[
                const SizedBox(height: 10),
                DanmakuSourceStatusBadgeStrip(
                  key: const ValueKey<String>('danmaku-dialog-source-statuses'),
                  snapshots: sourceStatuses,
                ),
              ],
              const SizedBox(height: 12),
              if (_tab == _SearchTab.keyword) ...<Widget>[
                Row(
                  children: <Widget>[
                    Expanded(
                      child: TextField(
                        controller: _keywordCtrl,
                        autofocus: true,
                        style: const TextStyle(color: Colors.white, fontSize: 13),
                        textInputAction: TextInputAction.search,
                        onSubmitted: (_) => unawaited(_runAnimeSearch()),
                        decoration: InputDecoration(
                          isDense: true,
                          filled: true,
                          fillColor: const Color(0xFF0D0F14),
                          hintText: '输入番剧名称（中文 / 罗马音 / 英文别名）…',
                          hintStyle: const TextStyle(color: Colors.white38, fontSize: 12.5),
                          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: const BorderSide(color: Color(0x28FFFFFF)),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: const BorderSide(color: Color(0x28FFFFFF)),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: BorderSide(color: _accent),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (_query != null)
                      TextButton(onPressed: _cancelQuery, child: const Text('取消')),
                    FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: _accent,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      ),
                      onPressed: _binding ? null : _runAnimeSearch,
                      icon: const Icon(Icons.search_rounded, size: 16),
                      label: const Text('搜索'),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                if (_selectedAnime != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Row(
                      children: <Widget>[
                        TextButton.icon(
                          onPressed: _loading || _binding ? null : _backToAnimeList,
                          icon: const Icon(Icons.arrow_back_rounded, size: 15),
                          label: const Text('返回番剧列表'),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            _selectedAnime!.animeTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: _accent, fontSize: 12.5, fontWeight: FontWeight.w600),
                          ),
                        ),
                      ],
                    ),
                  ),
                if (_selectedAnime != null) _buildEpisodeCalibrationHint(_selectedAnime!),
                if (_errorText != null)
                  Container(
                    margin: const EdgeInsets.only(bottom: 8),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: const Color(0x28FFCA58),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: const Color(0x66FFCA58)),
                    ),
                    child: Text(_errorText!, style: const TextStyle(color: Color(0xFFFFCA58), fontSize: 12)),
                  ),
                // Fixed-height result viewport: rows can never grow the modal
                // and re-center it (that was the visible top-edge jump). The
                // Flexible wrapper only kicks in on short windows so the dialog
                // shrinks instead of overflowing.
                Flexible(
                  child: SizedBox(height: _resultViewportHeight, child: _buildResultViewport()),
                ),
              ] else
                Flexible(child: SingleChildScrollView(child: _buildDirectUrlTab())),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTabSelector() {
    return Row(
      children: <Widget>[
        Expanded(
          child: _DialogTabButton(
            key: const ValueKey<String>('danmaku-search-tab-keyword'),
            label: '关键词搜索',
            icon: Icons.search_rounded,
            selected: _tab == _SearchTab.keyword,
            onTap: () => setState(() => _tab = _SearchTab.keyword),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: _DialogTabButton(
            key: const ValueKey<String>('danmaku-search-tab-direct-url'),
            label: '链接直取',
            icon: Icons.link_rounded,
            selected: _tab == _SearchTab.directUrl,
            onTap: () {
              if (_query != null) _cancelQuery();
              setState(() => _tab = _SearchTab.directUrl);
            },
          ),
        ),
      ],
    );
  }

  Widget _buildDirectUrlTab() {
    final rawText = _directUrlCtrl.text;
    final trimmed = rawText.trim();
    final validation = trimmed.isEmpty ? null : DanmakuDirectUrlPolicy.validate(rawText);
    final liveError = validation != null && !validation.isAllowed
        ? _directUrlErrorMessage(validation.errorCode)
        : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        ControlCenterTextField(
          fieldKey: const ValueKey<String>('danmaku-direct-url-input'),
          controller: _directUrlCtrl,
          enabled: !_directUrlBusy,
          autocorrect: false,
          textInputAction: TextInputAction.go,
          outline: true,
          labelText: '公开视频链接',
          hintText: '粘贴视频页面链接，例如 https://www.bilibili.com/video/…',
          errorText: liveError,
          errorMaxLines: 2,
          onChanged: (_) => setState(() {
            _directErrorText = null;
            _directSuccessText = null;
            _directHitCount = null;
          }),
          onSubmitted: (_) => unawaited(_submitDirectUrl()),
        ),
        const SizedBox(height: 6),
        const Text(
          _directUrlWhitelistHint,
          key: ValueKey<String>('danmaku-direct-url-whitelist'),
          style: TextStyle(color: Colors.white54, fontSize: 11.5, height: 1.35),
        ),
        const SizedBox(height: 10),
        Row(
          children: <Widget>[
            ControlCenterActionButton(
              buttonKey: const ValueKey<String>('danmaku-direct-url-submit'),
              variant: ControlCenterActionVariant.primary,
              icon: Icons.link_rounded,
              label: _directUrlBusy ? '正在获取…' : '直取弹幕',
              onPressed: _directUrlBusy ? null : () => unawaited(_submitDirectUrl()),
            ),
            if (_directUrlBusy) ...<Widget>[
              const SizedBox(width: 12),
              SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: _accent)),
              const SizedBox(width: 8),
              const Expanded(
                child: Text('正在获取链接弹幕…', style: TextStyle(color: Colors.white60, fontSize: 12)),
              ),
            ],
          ],
        ),
        if (_directErrorText != null) ...<Widget>[
          const SizedBox(height: 10),
          Container(
            key: const ValueKey<String>('danmaku-direct-url-error'),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: const Color(0x28FFCA58),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: const Color(0x66FFCA58)),
            ),
            child: Text(
              _directErrorText!,
              style: const TextStyle(color: Color(0xFFFFCA58), fontSize: 12, height: 1.35),
            ),
          ),
        ],
        if (_directSuccessText != null) ...<Widget>[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: _accent.withAlpha(0x1A),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: _accent.withAlpha(0x4D)),
            ),
            child: Text(
              _directSuccessText!,
              key: const ValueKey<String>('danmaku-direct-url-result'),
              style: TextStyle(
                color: (_directHitCount ?? 0) == 0 ? const Color(0xFFFFCA58) : _accent,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
        const SizedBox(height: 10),
        const Text(
          '直接粘贴公开视频页面链接即可获取对应弹幕，无需先搜索番剧。',
          style: TextStyle(color: Colors.white38, fontSize: 11.5, height: 1.4),
        ),
      ],
    );
  }

  static String _directUrlErrorMessage(String? code) => switch (code) {
    'empty_url' => '请粘贴公开视频链接',
    'invalid_characters' => '链接包含无效字符',
    'path_traversal_forbidden' => '链接路径不受支持',
    'batch_or_offset_forbidden' => '不支持合并多个链接或附带偏移参数',
    'encoded_path_forbidden' => '链接包含不支持的编码字符',
    'invalid_url' => '链接格式不正确',
    'unsupported_scheme' => '仅支持 https 链接',
    'userinfo_forbidden' => '链接不能包含账号信息',
    'non_standard_port' => '仅支持标准 HTTPS 端口',
    'disallowed_host' => '该网站不在支持的白名单内',
    'forbidden_query_parameter' => '链接包含不允许的参数',
    'invalid_query' => '链接参数格式不正确',
    'disallowed_path' => '链接不是受支持的视频页面',
    _ => '链接不符合支持范围',
  };
  static String _directResultErrorText(String? code) => switch (code) {
    'pipeline_unavailable' || 'sidecar_unconfigured' => '弹幕服务暂时不可用，请稍后重试',
    'superseded' => '链接请求已过期，请重新获取',
    'timeout' => '获取链接弹幕超时，请稍后重试',
    'circuit_open' || 'cooldown' => '该来源暂时冷却中，请稍后重试',
    'disallowed_host' ||
    'disallowed_path' ||
    'unsupported_scheme' ||
    'userinfo_forbidden' ||
    'non_standard_port' ||
    'forbidden_query_parameter' ||
    'invalid_url' ||
    'empty_url' ||
    'invalid_characters' ||
    'path_traversal_forbidden' ||
    'batch_or_offset_forbidden' ||
    'encoded_path_forbidden' ||
    'invalid_query' ||
    'invalid_direct_url' => _directUrlErrorMessage(code),
    _ => '直取失败，弹幕服务暂时不可用或该链接暂不支持，请稍后重试',
  };
  Future<void> _submitDirectUrl() async {
    if (_directUrlBusy) return;
    final raw = _directUrlCtrl.text;
    final validation = DanmakuDirectUrlPolicy.validate(raw);
    if (!validation.isAllowed || validation.normalizedUrl == null) {
      setState(() {
        _directErrorText = '${_directUrlErrorMessage(validation.errorCode)}。$_directUrlWhitelistHint';
        _directSuccessText = null;
        _directHitCount = null;
      });
      return;
    }
    setState(() {
      _directUrlBusy = true;
      _directErrorText = null;
      _directSuccessText = null;
      _directHitCount = null;
    });
    try {
      final fetcher = widget.onFetchByDirectUrl;
      final result = fetcher != null
          ? await fetcher(raw)
          : await widget.controller.danmakuSessionCoordinator.loadCommentsByDirectUrl(raw);
      if (!mounted) return;
      if (!result.isSuccess) {
        setState(() {
          _directUrlBusy = false;
          _directErrorText = _directResultErrorText(result.errorCode);
        });
        return;
      }
      final count = result.comments.length;
      setState(() {
        _directUrlBusy = false;
        _directHitCount = count;
        _directSuccessText = count > 0 ? '已命中 $count 条弹幕' : '未找到可用弹幕（命中 0 条）';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _directUrlBusy = false;
        _directErrorText = '直取失败，弹幕服务暂时不可用，请稍后重试';
      });
    }
  }

  /// Guides the user to align the local file with the official episode list.
  ///
  /// The sidecar `episodeCount` covers regular episodes only; SP/OVA extras are
  /// not counted, so a local episode number can legitimately run past it.
  Widget _buildEpisodeCalibrationHint(DanmuAnimeSearchResult anime) {
    final guessed = widget.guessedEpisodeNumber;
    if (anime.episodeCount <= 0 && guessed == null) {
      return const SizedBox.shrink();
    }
    final parts = <String>[
      if (anime.episodeCount > 0) '官方共 ${anime.episodeCount} 集',
      if (guessed != null) '当前片源识别为第 $guessed 集',
    ];
    final outOfRange = anime.episodeCount > 0 && guessed != null && guessed > anime.episodeCount;
    final text = outOfRange
        ? '集号可能错位：${parts.join('；')}。SP/OVA 等番外不计入官方集数，请按实际剧情手动选择分集。'
        : '${parts.join('；')}。SP/OVA 等番外不计入官方集数；若集号对不上，请按实际剧情手动选择分集。';
    final accent = outOfRange ? const Color(0xFFFFCA58) : _accent;
    return Container(
      key: const ValueKey<String>('danmaku-episode-calibration'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: outOfRange ? const Color(0x28FFCA58) : _accent.withAlpha(0x1A),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: outOfRange ? const Color(0x66FFCA58) : _accent.withAlpha(0x4D)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(outOfRange ? Icons.warning_amber_rounded : Icons.info_outline_rounded, size: 14, color: accent),
          const SizedBox(width: 6),
          Expanded(
            child: Text(text, style: TextStyle(color: accent, fontSize: 11.5, height: 1.35)),
          ),
        ],
      ),
    );
  }

  /// Routes the fixed viewport between the busy states, the candidate list,
  /// and the episode list. Only this region changes while streaming.
  Widget _buildResultViewport() {
    if (_loading || _binding) {
      return _buildBusyIndicator();
    }
    if (_selectedAnime != null) {
      return _buildEpisodeList();
    }
    return _buildAnimeResults();
  }

  Widget _buildBusyIndicator() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            CircularProgressIndicator(strokeWidth: 2.5, color: _accent),
            const SizedBox(height: 10),
            Text(
              _binding ? '正在拉取并解析弹幕…'
                  : _waiting ? '正在等待弹幕来源响应…' : '正在查询弹幕服务…',
              style: const TextStyle(color: Colors.white60, fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAnimeResults() {
    if (_animes.isEmpty) {
      if (_searchInFlight) {
        return _buildBusyIndicator();
      }
      final missed = _emptyKeyword;
      if (missed != null) {
        final plan = DanmuSearchTerms.buildSearchPlan(missed, '',
            widget.controller.danmakuSessionCoordinator.danmakuSearchTitles);
        final alternatives = [...plan.tier1, ...plan.tier2]
            .where((name) => name.toLowerCase() != missed.toLowerCase())
            .take(4);
        return Center(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (alternatives.isNotEmpty) ...[
                  const Text('换个片名试试', style: TextStyle(color: Colors.white70)),
                  const SizedBox(height: 8),
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      for (final name in alternatives)
                        OutlinedButton(
                          onPressed: () {
                            _keywordCtrl.text = name;
                            _runAnimeSearch();
                          },
                          child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                ],
                TextButton.icon(
                  onPressed: () => setState(() => _tab = _SearchTab.directUrl),
                  icon: const Icon(Icons.link_rounded, size: 18),
                  label: const Text('使用视频链接获取弹幕'),
                ),
              ],
            ),
          ),
        );
      }
      return const Center(
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 20),
          child: Text(
            '输入关键词后按 Enter 搜索全网聚合弹幕库',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.white38, fontSize: 12.5),
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (_searchInFlight) _buildStreamingStatusBar(),
        Expanded(
          child: ListView.separated(
            key: const ValueKey<String>('danmaku-anime-results'),
            padding: const EdgeInsets.only(top: 2),
            itemCount: _animes.length,
            separatorBuilder: (_, _) => const SizedBox(height: 6),
            itemBuilder: _buildAnimeRow,
          ),
        ),
        if (_deferredSlowAnimes.isNotEmpty) _buildDeferredSlowBanner(),
      ],
    );
  }

  Widget _buildAnimeRow(BuildContext context, int index) {
    final anime = _animes[index];
    // Only move the structured catalogue suffix. Years, parts and qualifiers
    // stay visible in the title, and binding keeps the untouched raw name.
    final suffix = RegExp(r'【([^】]+)】\s*from\s+(\S+)$').firstMatch(anime.animeTitle);
    final title = anime.animeTitle.substring(0, suffix?.start).trim();
    final metaParts = <String>{
      if (anime.episodeCount > 0) '${anime.episodeCount} 集',
      if (suffix != null) suffix[1]!,
      if (anime.typeDescription.isNotEmpty) anime.typeDescription,
      if (suffix != null) suffix[2]!,
      if (anime.source.isNotEmpty) anime.source,
      if (anime.serverLabel.isNotEmpty) anime.serverLabel,
    }.map((value) => value == 'danmu_api' ? 'Vela 聚合弹幕' : value).toSet();
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () => unawaited(_selectAnime(anime)),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: const Color(0x14FFFFFF),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: const Color(0x18FFFFFF)),
        ),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    title.isEmpty ? anime.animeTitle : title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600),
                  ),
                  if (metaParts.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 3),
                    Text(
                      metaParts.join(' · '),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white54, fontSize: 11),
                    ),
                  ],
                ],
              ),
            ),
            const Icon(Icons.chevron_right_rounded, color: Colors.white54, size: 18),
          ],
        ),
      ),
    );
  }

  /// Lightweight "more sources still flying" strip, shown instead of the
  /// full-area spinner once the first batch is on screen.
  Widget _buildStreamingStatusBar() {
    return Container(
      key: const ValueKey<String>('danmaku-search-streaming'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: _accent.withAlpha(0x1A),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: _accent.withAlpha(0x33)),
      ),
      child: Row(
        children: <Widget>[
          SizedBox(width: 11, height: 11, child: CircularProgressIndicator(strokeWidth: 1.6, color: _accent)),
          const SizedBox(width: 8),
          Expanded(
            child: Text('正在检索其余源…', style: TextStyle(color: _accent.withAlpha(0xCC), fontSize: 11)),
          ),
        ],
      ),
    );
  }

  /// Folded bar for candidates that arrived after the first paint. Tapping it
  /// appends them to the tail; rows already on screen never move.
  Widget _buildDeferredSlowBanner() {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: const ValueKey<String>('danmaku-deferred-results'),
          borderRadius: BorderRadius.circular(8),
          onTap: _mergeDeferredAnimes,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: _accent.withAlpha(0x24),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: _accent.withAlpha(0x55)),
            ),
            child: Row(
              children: <Widget>[
                Icon(Icons.expand_more_rounded, size: 15, color: _accent),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '慢速源新返回 ${_deferredSlowAnimes.length} 条结果 · 点击追加到底部',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: _accent, fontSize: 11.5, fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildEpisodeList() {
    return ListView.separated(
      key: const ValueKey<String>('danmaku-episode-results'),
      itemCount: _episodes.length,
      separatorBuilder: (_, _) => const SizedBox(height: 6),
      itemBuilder: (context, index) {
        final ep = _episodes[index];
        final isGuessed =
            widget.guessedEpisodeNumber != null && ep.parsedEpisodeNumber == widget.guessedEpisodeNumber;
        return InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: () => unawaited(_bindEpisode(ep)),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: isGuessed ? _accent.withAlpha(0x24) : const Color(0x14FFFFFF),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: isGuessed ? _accent.withAlpha(0x88) : const Color(0x18FFFFFF)),
            ),
            child: Row(
              children: <Widget>[
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: isGuessed ? _accent : _accent.withAlpha(0x22),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 84),
                    child: Text(
                      ep.episodeNumber.isEmpty ? '#${index + 1}' : 'EP ${ep.episodeNumber}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: isGuessed ? Colors.white : _accent,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    ep.episodeTitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white, fontSize: 12.5),
                  ),
                ),
                if (isGuessed)
                  Text(
                    '推定匹配',
                    style: TextStyle(color: _accent, fontSize: 11, fontWeight: FontWeight.w600),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

enum _SearchTab { keyword, directUrl }

class _DialogTabButton extends StatelessWidget {
  const _DialogTabButton({
    super.key,
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });
  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) {
    final accent = VelaAppearanceScope.of(context).accentColor;
    return Material(
      color: selected ? accent.withAlpha(0x29) : const Color(0x14FFFFFF),
      borderRadius: VelaVisualTokensFlutterX.controlRadius,
      child: InkWell(
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        onTap: onTap,
        child: Container(
          height: 34,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
            border: Border.all(color: selected ? accent.withAlpha(0xB3) : const Color(0x24FFFFFF)),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Icon(icon, size: 15, color: selected ? accent : Colors.white54),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: selected ? Colors.white : Colors.white70,
                    fontSize: 12.5,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
