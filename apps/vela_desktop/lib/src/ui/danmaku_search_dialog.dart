import 'dart:async';
import 'dart:ui';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../app/vela_player_controller.dart';
import '../danmaku/danmu_api_sidecar_client.dart';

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
  });

  final VelaPlayerController controller;
  final String initialKeyword;
  final int? guessedEpisodeNumber;
  final bool triggeredAutomatically;

  @override
  State<DanmakuSearchDialog> createState() => _DanmakuSearchDialogState();
}

class _DanmakuSearchDialogState extends State<DanmakuSearchDialog> {
  /// Fixed height of the result viewport.
  ///
  /// The list is the only growing region of the dialog, so pinning it stops a
  /// newly arrived candidate from re-centering (and visually jumping) the whole
  /// modal. [Flexible] still lets it shrink on short windows instead of
  /// overflowing.
  static const double _resultViewportHeight = 310;

  late final TextEditingController _keywordCtrl = TextEditingController(
    text: widget.initialKeyword,
  );

  /// Episode fetch / bind busy flag; independent from the streaming search so
  /// the first streamed batch can close the full-area spinner immediately.
  bool _loading = false;
  bool _binding = false;

  /// True while the sidecar fan-out is still settling. Drives the lightweight
  /// "still searching other sources" strip, never the full-area spinner once
  /// at least one batch has been painted.
  bool _searchInFlight = false;

  /// Monotonic fence for the streamed search. Bumped by every new search, every
  /// anime pick (the list is left behind) and dispose; every partial batch and
  /// every awaited continuation validates it before touching this State.
  int _searchGeneration = 0;

  String? _errorText;
  List<DanmuAnimeSearchResult> _animes = const <DanmuAnimeSearchResult>[];

  /// Late-source candidates riding behind the folded bar. Appended to [_animes]
  /// only on explicit user action, so a slow endpoint can never push rows above
  /// content the user is already reading.
  List<DanmuAnimeSearchResult> _deferredSlowAnimes =
      const <DanmuAnimeSearchResult>[];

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
    if (widget.initialKeyword.trim().isNotEmpty) {
      unawaited(_runAnimeSearch());
    }
  }

  @override
  void dispose() {
    // Fences any batch that is still in flight; `mounted` already guards it,
    // this keeps the counter honest for late final continuations.
    _searchGeneration++;
    _keywordCtrl.dispose();
    super.dispose();
  }

  /// Absorbs one batch without ever moving an already painted row.
  ///
  /// The first non-empty batch paints the list (closing the full-area spinner);
  /// anything arriving later is parked in [_deferredSlowAnimes].
  void _absorbBatch(int generation, List<DanmuAnimeSearchResult> results) {
    if (!mounted || generation != _searchGeneration) return;
    final fresh = <DanmuAnimeSearchResult>[];
    for (final result in results) {
      if (_seenResultKeys.add(_resultKey(result))) fresh.add(result);
    }
    if (fresh.isEmpty) return;
    final paintFirst = _animes.isEmpty;
    setState(() {
      if (paintFirst) {
        _animes = List<DanmuAnimeSearchResult>.unmodifiable(fresh);
      } else {
        _deferredSlowAnimes = List<DanmuAnimeSearchResult>.unmodifiable(
          <DanmuAnimeSearchResult>[..._deferredSlowAnimes, ...fresh],
        );
      }
    });
  }

  /// Appends the parked slow-source rows after the current tail.
  void _mergeDeferredAnimes() {
    if (_deferredSlowAnimes.isEmpty) return;
    setState(() {
      _animes = List<DanmuAnimeSearchResult>.unmodifiable(
        <DanmuAnimeSearchResult>[..._animes, ..._deferredSlowAnimes],
      );
      _deferredSlowAnimes = const <DanmuAnimeSearchResult>[];
    });
  }

  void _backToAnimeList() {
    _searchGeneration++;
    setState(() {
      _selectedAnime = null;
      _episodes = const <DanmuEpisodeInfo>[];
      _errorText = null;
      _loading = false;
    });
  }

  Future<void> _runAnimeSearch() async {
    final kw = _keywordCtrl.text.trim();
    if (kw.isEmpty) return;
    final generation = ++_searchGeneration;
    setState(() {
      _searchInFlight = true;
      _errorText = null;
      _selectedAnime = null;
      _episodes = const <DanmuEpisodeInfo>[];
      _animes = const <DanmuAnimeSearchResult>[];
      _deferredSlowAnimes = const <DanmuAnimeSearchResult>[];
      _seenResultKeys.clear();
    });
    try {
      final results = await widget.controller.searchDanmakuAnime(
        kw,
        // Batches arrive in endpoint completion order; the fence drops batches
        // from a superseded query and the key set keeps every row unique.
        onPartialResults: (batch) => _absorbBatch(generation, batch),
      );
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        _searchInFlight = false;
        if (_animes.isEmpty && results.isNotEmpty) {
          // Streaming callbacks can be absent (non-streaming pipeline); fill
          // once from the aggregate. Painted rows are never replaced here.
          _absorbSeenUnchecked(results);
        }
        if (_animes.isEmpty) {
          final sidecarError = widget.controller.danmakuSidecarError;
          _errorText = sidecarError.trim().isNotEmpty
              ? 'danmu_api 侧车不可用：$sidecarError'
              : '未搜到相关番剧；中文关键词无结果时可尝试罗马音或英文别名'
                    '（如 Bocchi the Rock、Sousou no Frieren）';
        }
      });
    } catch (err) {
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        _searchInFlight = false;
        _errorText = '搜索失败：$err';
      });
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
    _animes = List<DanmuAnimeSearchResult>.unmodifiable(fresh);
  }

  Future<void> _selectAnime(DanmuAnimeSearchResult anime) async {
    // Leaving the candidate list supersedes any batch still in flight.
    final generation = ++_searchGeneration;
    setState(() {
      _selectedAnime = anime;
      _searchInFlight = false;
      _loading = true;
      _errorText = null;
      _episodes = const <DanmuEpisodeInfo>[];
    });
    try {
      final eps = await widget.controller.fetchDanmakuEpisodes(
        anime.bangumiId,
        serverUrl: anime.serverUrl,
      );
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        _episodes = eps;
        _loading = false;
        if (eps.isEmpty) {
          _errorText = '该番剧暂无可选分集';
        }
      });
    } catch (err) {
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        _loading = false;
        _errorText = '获取分集失败：$err';
      });
    }
  }

  Future<void> _bindEpisode(DanmuEpisodeInfo episode) async {
    if (_binding) return;
    final anime = _selectedAnime;
    if (anime == null) return;
    final generation = _searchGeneration;
    setState(() {
      _binding = true;
      _errorText = null;
    });
    final label = '${anime.animeTitle} · ${episode.episodeTitle}';
    final ok = await widget.controller.bindDanmakuEpisode(
      episodeId: episode.episodeId,
      label: label,
      serverUrl: anime.serverUrl,
      serverLabel: anime.serverLabel,
      bangumiId: int.tryParse(anime.bangumiId),
      bangumiTitle: anime.animeTitle,
    );
    if (!mounted || generation != _searchGeneration) return;
    if (ok) {
      Navigator.of(context).pop(true);
    } else {
      setState(() {
        _binding = false;
        _errorText = '该集弹幕为空或拉取失败，请尝试其他来源或分集';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 32, vertical: 28),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
          child: Container(
            width: 560,
            constraints: const BoxConstraints(maxHeight: 600),
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: const Color(0xEA14161D),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: const Color(0x32FFFFFF), width: 1.0),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    const Icon(
                      Icons.manage_search_rounded,
                      color: Color(0xFF00AEEC),
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          const Text(
                            '搜索并绑定弹幕',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          Text(
                            widget.triggeredAutomatically
                                ? '未能自动匹配当前片源弹幕，请通过本地 danmu_api 手动选番绑定'
                                : '通过 danmu_api 侧车搜索番剧并绑定单集弹幕 (Ctrl+D)',
                            style: const TextStyle(
                              color: Colors.white54,
                              fontSize: 11.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: '关闭',
                      onPressed: () => Navigator.of(context).pop(false),
                      icon: const Icon(
                        Icons.close_rounded,
                        color: Colors.white60,
                        size: 18,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: TextField(
                        controller: _keywordCtrl,
                        autofocus: true,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                        ),
                        textInputAction: TextInputAction.search,
                        onSubmitted: (_) => unawaited(_runAnimeSearch()),
                        decoration: InputDecoration(
                          isDense: true,
                          filled: true,
                          fillColor: const Color(0xFF0D0F14),
                          hintText: '输入番剧名称（中文 / 罗马音 / 英文别名）…',
                          hintStyle: const TextStyle(
                            color: Colors.white38,
                            fontSize: 12.5,
                          ),
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: const BorderSide(
                              color: Color(0x28FFFFFF),
                            ),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: const BorderSide(
                              color: Color(0x28FFFFFF),
                            ),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: const BorderSide(
                              color: Color(0xFF00AEEC),
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: const Color(0xFFFB7299),
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 11,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      onPressed: _loading ? null : _runAnimeSearch,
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
                          onPressed: _loading || _binding
                              ? null
                              : _backToAnimeList,
                          icon: const Icon(Icons.arrow_back_rounded, size: 15),
                          label: const Text('返回番剧列表'),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            _selectedAnime!.animeTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Color(0xFF00AEEC),
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                if (_selectedAnime != null)
                  _buildEpisodeCalibrationHint(_selectedAnime!),
                if (_errorText != null)
                  Container(
                    margin: const EdgeInsets.only(bottom: 8),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0x28FFCA58),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: const Color(0x66FFCA58)),
                    ),
                    child: Text(
                      _errorText!,
                      style: const TextStyle(
                        color: Color(0xFFFFCA58),
                        fontSize: 12,
                      ),
                    ),
                  ),
                // Fixed-height result viewport: rows can never grow the modal
                // and re-center it (that was the visible top-edge jump). The
                // Flexible wrapper only kicks in on short windows so the dialog
                // shrinks instead of overflowing.
                Flexible(
                  child: SizedBox(
                    height: _resultViewportHeight,
                    child: _buildResultViewport(),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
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
    final outOfRange = anime.episodeCount > 0 &&
        guessed != null &&
        guessed > anime.episodeCount;
    final text = outOfRange
        ? '集号可能错位：${parts.join('；')}。SP/OVA 等番外不计入官方集数，请按实际剧情手动选择分集。'
        : '${parts.join('；')}。SP/OVA 等番外不计入官方集数；若集号对不上，请按实际剧情手动选择分集。';
    final accent =
        outOfRange ? const Color(0xFFFFCA58) : const Color(0xFF7FD4FF);
    return Container(
      key: const ValueKey<String>('danmaku-episode-calibration'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: outOfRange ? const Color(0x28FFCA58) : const Color(0x1A00AEEC),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: outOfRange ? const Color(0x66FFCA58) : const Color(0x4D00AEEC),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(
            outOfRange
                ? Icons.warning_amber_rounded
                : Icons.info_outline_rounded,
            size: 14,
            color: accent,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              text,
              style: TextStyle(color: accent, fontSize: 11.5, height: 1.35),
            ),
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
            const CircularProgressIndicator(
              strokeWidth: 2.5,
              color: Color(0xFFFB7299),
            ),
            const SizedBox(height: 10),
            Text(
              _binding ? '正在拉取并解析弹幕…' : '正在查询 danmu_api 侧车…',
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
    final metaParts = <String>[
      if (anime.typeDescription.isNotEmpty) anime.typeDescription,
      if (anime.episodeCount > 0) '${anime.episodeCount} 集',
      if (anime.source.isNotEmpty) anime.source,
      if (anime.serverLabel.isNotEmpty) anime.serverLabel,
    ];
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
                    anime.animeTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (metaParts.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 3),
                    Text(
                      metaParts.join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white54,
                        fontSize: 11,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const Icon(
              Icons.chevron_right_rounded,
              color: Colors.white54,
              size: 18,
            ),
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
        color: const Color(0x1A00AEEC),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0x3300AEEC)),
      ),
      child: const Row(
        children: <Widget>[
          SizedBox(
            width: 11,
            height: 11,
            child: CircularProgressIndicator(
              strokeWidth: 1.6,
              color: Color(0xFF00AEEC),
            ),
          ),
          SizedBox(width: 8),
          Expanded(
            child: Text(
              '正在检索其余源…',
              style: TextStyle(color: Color(0xCC7FD4FF), fontSize: 11),
            ),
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
              color: const Color(0x24FB7299),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: const Color(0x55FB7299)),
            ),
            child: Row(
              children: <Widget>[
                const Icon(
                  Icons.expand_more_rounded,
                  size: 15,
                  color: Color(0xFFFB7299),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '慢速源新返回 ${_deferredSlowAnimes.length} 条结果 · 点击追加到底部',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Color(0xFFFB7299),
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                    ),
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
        final isGuessed = widget.guessedEpisodeNumber != null &&
            ep.parsedEpisodeNumber == widget.guessedEpisodeNumber;
        return InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: () => unawaited(_bindEpisode(ep)),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: isGuessed
                  ? const Color(0x24FB7299)
                  : const Color(0x14FFFFFF),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: isGuessed
                    ? const Color(0x88FB7299)
                    : const Color(0x18FFFFFF),
              ),
            ),
            child: Row(
              children: <Widget>[
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: isGuessed
                        ? const Color(0xFFFB7299)
                        : const Color(0x2200AEEC),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    ep.episodeNumber.isEmpty ? '#${index + 1}' : 'EP ${ep.episodeNumber}',
                    style: TextStyle(
                      color: isGuessed ? Colors.white : const Color(0xFF00AEEC),
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    ep.episodeTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12.5,
                    ),
                  ),
                ),
                if (isGuessed)
                  const Text(
                    '推定匹配',
                    style: TextStyle(
                      color: Color(0xFFFB7299),
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}
