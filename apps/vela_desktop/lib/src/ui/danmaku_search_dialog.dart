import 'dart:async';
import 'dart:ui';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../app/vela_player_controller.dart';
import '../danmaku/danmu_api_sidecar_client.dart';

/// Manual search-and-bind danmaku modal backed by the out-of-process
/// `danmu_api` sidecar (`GET /api/v2/search/anime` + `GET /api/v2/bangumi/:id`).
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
  late final TextEditingController _keywordCtrl = TextEditingController(
    text: widget.initialKeyword,
  );

  bool _loading = false;
  bool _binding = false;
  String? _errorText;
  List<DanmuAnimeSearchResult> _animes = const <DanmuAnimeSearchResult>[];
  DanmuAnimeSearchResult? _selectedAnime;
  List<DanmuEpisodeInfo> _episodes = const <DanmuEpisodeInfo>[];

  @override
  void initState() {
    super.initState();
    if (widget.initialKeyword.trim().isNotEmpty) {
      unawaited(_runAnimeSearch());
    }
  }

  @override
  void dispose() {
    _keywordCtrl.dispose();
    super.dispose();
  }

  Future<void> _runAnimeSearch() async {
    final kw = _keywordCtrl.text.trim();
    if (kw.isEmpty) return;
    setState(() {
      _loading = true;
      _errorText = null;
      _selectedAnime = null;
      _episodes = const <DanmuEpisodeInfo>[];
    });
    try {
      final results = await widget.controller.searchDanmakuAnime(kw);
      if (!mounted) return;
      setState(() {
        _animes = results;
        _loading = false;
        if (results.isEmpty) {
          final sidecarError = widget.controller.danmakuSidecarError;
          _errorText = sidecarError.trim().isNotEmpty
              ? 'danmu_api 侧车不可用：$sidecarError'
              : '未搜到相关番剧；中文关键词无结果时可尝试罗马音或英文别名'
                    '（如 Bocchi the Rock、Sousou no Frieren）';
        }
      });
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _errorText = '搜索失败：$err';
      });
    }
  }

  Future<void> _selectAnime(DanmuAnimeSearchResult anime) async {
    setState(() {
      _selectedAnime = anime;
      _loading = true;
      _errorText = null;
      _episodes = const <DanmuEpisodeInfo>[];
    });
    try {
      final eps = await widget.controller.fetchDanmakuEpisodes(
        anime.bangumiId,
        serverUrl: anime.serverUrl,
      );
      if (!mounted) return;
      setState(() {
        _episodes = eps;
        _loading = false;
        if (eps.isEmpty) {
          _errorText = '该番剧暂无可选分集';
        }
      });
    } catch (err) {
      if (!mounted) return;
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
    );
    if (!mounted) return;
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
            constraints: const BoxConstraints(maxHeight: 540),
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
                              : () {
                                  setState(() {
                                    _selectedAnime = null;
                                    _episodes = const <DanmuEpisodeInfo>[];
                                    _errorText = null;
                                  });
                                },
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
                Flexible(
                  child: _loading || _binding
                      ? Center(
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
                                  style: const TextStyle(
                                    color: Colors.white60,
                                    fontSize: 12,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        )
                      : (_selectedAnime == null
                          ? _buildAnimeList()
                          : _buildEpisodeList()),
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

  Widget _buildAnimeList() {
    if (_animes.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 28),
        child: Center(
          child: Text(
            '输入关键词后按 Enter 搜索全网聚合弹幕库',
            style: TextStyle(color: Colors.white38, fontSize: 12.5),
          ),
        ),
      );
    }
    return ListView.separated(
      shrinkWrap: true,
      itemCount: _animes.length,
      separatorBuilder: (_, _) => const SizedBox(height: 6),
      itemBuilder: (context, index) {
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
      },
    );
  }

  Widget _buildEpisodeList() {
    return ListView.separated(
      shrinkWrap: true,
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
