import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import 'danmaku_parser.dart';

/// One danmaku API endpoint (danmu_api sidecar or a dandanplay-compatible
/// proxy such as the vendored `uosc_danmaku` default `api_server` list).
typedef DanmuServer = ({String url, String label});

/// Anime candidate returned by `GET /api/v2/search/anime`.
class DanmuAnimeSearchResult {
  const DanmuAnimeSearchResult({
    required this.bangumiId,
    required this.animeTitle,
    this.typeDescription = '',
    this.episodeCount = 0,
    this.source = '',
    this.aliases = const <String>[],
    this.serverUrl = '',
    this.serverLabel = '',
  });

  final String bangumiId;
  final String animeTitle;
  final String typeDescription;
  final int episodeCount;
  final String source;
  final List<String> aliases;

  /// Endpoint that produced this candidate; required to fetch its episodes.
  final String serverUrl;
  final String serverLabel;
}

/// Episode entry returned by `GET /api/v2/bangumi/:id`.
class DanmuEpisodeInfo {
  const DanmuEpisodeInfo({
    required this.episodeId,
    required this.episodeTitle,
    required this.episodeNumber,
    this.parsedEpisodeNumber,
  });

  final int episodeId;
  final String episodeTitle;
  final String episodeNumber;
  final int? parsedEpisodeNumber;
}

/// Resolved episode plus the server that owns its episode id.
class DanmuMatchFetchResult {
  const DanmuMatchFetchResult({
    required this.label,
    required this.episodeId,
    required this.comments,
    required this.serverUrl,
    required this.serverLabel,
  });

  final String label;
  final int episodeId;
  final List<DanmakuComment> comments;
  final String serverUrl;
  final String serverLabel;
}

class _EpisodeCandidate {
  const _EpisodeCandidate({
    required this.server,
    required this.episodeId,
    required this.label,
  });

  final DanmuServer server;
  final int episodeId;
  final String label;
}

/// Out-of-process HTTP/IPC client for the AGPL-3.0 `danmu_api` sidecar and
/// optional dandanplay-compatible servers.
///
/// Strictly communicates over local/remote HTTP so AGPL-3.0 code never enters
/// the Vela Flutter executable.
///
/// Matching mirrors the vendored `uosc_danmaku` script: a 16MB MD5 hash match
/// is attempted on every configured server, then a season-aware search
/// fallback maps absolute episode numbers onto season-local ones (e.g. S1 has
/// 14 episodes, so absolute 20 = S2 episode 6) and the richest comment pool
/// wins. This keeps Vela's danmaku volume on par with the mpv.net reference,
/// which queries 弹弹play first and the local sidecar second.
class DanmuApiSidecarClient {
  DanmuApiSidecarClient({
    required this.baseEndpoint,
    this.launcherPath = '',
    List<DanmuServer>? serverEndpoints,
    http.Client? httpClient,
  })  : _client = httpClient ?? http.Client(),
        _servers = _normalizeServers(serverEndpoints, baseEndpoint);

  final String baseEndpoint;
  final String launcherPath;
  final http.Client _client;
  final List<DanmuServer> _servers;

  Process? _spawnedProcess;
  Future<bool>? _launchFuture;
  IOSink? _logSink;
  bool _spawnExited = false;
  int? _spawnExitCode;
  String _lastError = '';
  String _sidecarLogPath = '';

  List<DanmuServer> get servers => List<DanmuServer>.unmodifiable(_servers);

  String get _primary => _servers.isEmpty ? '' : _servers.first.url;

  bool get isConfigured => _servers.isNotEmpty;

  /// Human-readable reason the sidecar could not be started, empty if none.
  String get lastError => _lastError;

  /// Where the direct node stdout/stderr mirror is written.
  String get sidecarLogPath => _sidecarLogPath;

  static List<DanmuServer> _normalizeServers(
    List<DanmuServer>? input,
    String primary,
  ) {
    final out = <DanmuServer>[];
    final seen = <String>{};

    void add(String rawUrl, String rawLabel) {
      var url = rawUrl.trim().replaceAll(RegExp(r'/+$'), '');
      if (url.isEmpty || !url.startsWith('http')) return;
      final key = url.toLowerCase();
      if (!seen.add(key)) return;
      out.add((url: url, label: rawLabel.trim().isEmpty ? url : rawLabel.trim()));
    }

    // The local sidecar stays first so health probes and launcher flows keep
    // working even when a remote dandanplay proxy is configured first on disk.
    add(primary, 'danmu_api');
    for (final server in input ?? const <DanmuServer>[]) {
      add(server.url, server.label);
    }
    return out;
  }

  /// Ensures the sidecar is listening, starting it directly from the bundled
  /// node runtime when needed.
  ///
  /// The old VBS -> PowerShell -> node chain discarded all diagnostics and
  /// probed once after 900 ms, so a slow cold start looked exactly like "no
  /// danmaku found". This path keeps stdout/stderr mirrored, polls the TCP
  /// port for up to 15 s and surfaces the failure reason to the UI.
  Future<bool> ensureSidecarAvailable() async {
    if (!isConfigured) return false;
    if (await _probeHealth()) {
      _lastError = '';
      return true;
    }
    if (await _probeTcp()) {
      _lastError = '';
      return true;
    }
    final pending = _launchFuture;
    if (pending != null) return pending;
    final future = _launchAndWait();
    _launchFuture = future;
    try {
      return await future;
    } finally {
      _launchFuture = null;
    }
  }

  Future<bool> _launchAndWait() async {
    _lastError = '';
    _spawnExited = false;
    _spawnExitCode = null;
    if (!await _spawnSidecar()) {
      return false;
    }
    const attempts = 38; // 38 x 400 ms = 15 s
    for (var i = 0; i < attempts; i++) {
      if (await _probeTcp()) {
        _lastError = '';
        return true;
      }
      if (_spawnExited) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
    final exitSuffix =
        _spawnExitCode == null ? '' : '（进程已退出，code=$_spawnExitCode）';
    _lastError = 'danmu_api 未在 15 秒内监听 $_probeHost:$_sidecarPort$exitSuffix';
    _appendLog('[vela] $_lastError');
    return false;
  }

  Future<bool> _spawnSidecar() async {
    final launcher = launcherPath.trim();
    if (launcher.isEmpty || !await File(launcher).exists()) {
      _lastError = '未找到侧车启动器：${launcher.isEmpty ? '(未配置)' : launcher}';
      return false;
    }
    final sidecarDir = p.dirname(launcher);
    final serverEntry = p.join(sidecarDir, 'danmu_api', 'server.js');
    if (!await File(serverEntry).exists()) {
      _lastError = '未找到 danmu_api/server.js：$serverEntry';
      return _spawnLegacyLauncher(launcher);
    }
    final envNode = (Platform.environment['VELA_NODE_BIN'] ?? '').trim();
    final candidates = <String>[
      p.join(sidecarDir, 'node.exe'),
      if (envNode.isNotEmpty) envNode,
      'node.exe',
    ];
    final failures = <String>[];
    for (final candidate in candidates) {
      if (p.isAbsolute(candidate) && !await File(candidate).exists()) {
        continue;
      }
      try {
        final process = await Process.start(
          candidate,
          <String>[serverEntry],
          workingDirectory: sidecarDir,
          runInShell: false,
        );
        _spawnedProcess = process;
        _attachProcess(process);
        _appendLog(
          '[vela] spawned "$candidate" "$serverEntry" '
          '(pid=${process.pid}, cwd=$sidecarDir)',
        );
        return true;
      } catch (error) {
        failures.add('$candidate: $error');
      }
    }
    _lastError = failures.isEmpty
        ? '未找到 Node 运行时（可设置 VELA_NODE_BIN 或随包放置 node.exe）'
        : 'Node 启动失败：${failures.join('; ')}';
    _appendLog('[vela] $_lastError');
    return false;
  }

  Future<bool> _spawnLegacyLauncher(String launcher) async {
    try {
      if (launcher.toLowerCase().endsWith('.vbs')) {
        await Process.start(
          'wscript.exe',
          <String>['//B', launcher],
          mode: ProcessStartMode.detached,
        );
      } else if (launcher.toLowerCase().endsWith('.ps1')) {
        await Process.start(
          'powershell.exe',
          <String>['-NoProfile', '-WindowStyle', 'Hidden', '-File', launcher],
          mode: ProcessStartMode.detached,
        );
      } else {
        _lastError = '不支持的侧车启动器：$launcher';
        return false;
      }
      _appendLog('[vela] fallback launcher "$launcher"');
      return true;
    } catch (error) {
      _lastError = '侧车启动失败：$error';
      return false;
    }
  }

  void _attachProcess(Process process) {
    _sidecarLogPath = p.join(Directory.systemTemp.path, 'vela_danmu_api.log');
    try {
      _logSink ??= File(_sidecarLogPath).openWrite(mode: FileMode.append);
      _logSink!
          .writeln('[vela] sidecar started ${DateTime.now().toIso8601String()}');
      unawaited(_logSink!.flush());
    } catch (_) {
      _logSink = null;
    }
    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) => _appendLog('[out] $line'));
    process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) => _appendLog('[err] $line'));
    unawaited(
      process.exitCode.then((code) {
        _spawnExited = true;
        _spawnExitCode = code;
        _appendLog('[vela] sidecar exited code=$code');
      }),
    );
  }

  void _appendLog(String line) {
    final sink = _logSink;
    if (sink == null) return;
    try {
      sink.writeln(line);
      unawaited(sink.flush());
    } catch (_) {
      // Log mirroring is best-effort.
    }
  }

  Future<bool> _probeHealth() async {
    try {
      final resp = await _client
          .get(Uri.parse('$_primary/api/v2/favorite/list'))
          .timeout(const Duration(milliseconds: 1500));
      return resp.statusCode >= 200 && resp.statusCode < 500;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _probeTcp() async {
    try {
      final socket = await Socket.connect(
        _probeHost,
        _sidecarPort,
        timeout: const Duration(milliseconds: 600),
      );
      socket.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  String get _probeHost {
    final uri = Uri.tryParse(_primary);
    return (uri != null && uri.host.isNotEmpty) ? uri.host : '127.0.0.1';
  }

  int get _sidecarPort {
    final uri = Uri.tryParse(_primary);
    return uri != null && uri.hasPort ? uri.port : 9321;
  }

  /// Resolves the best (richest) comment pool for [fileNameForMatch] across
  /// all configured servers.
  Future<DanmuMatchFetchResult?> matchAndFetch({
    required String sourceId,
    required String fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    int videoDurationSeconds = 0,
    String? fallbackTitle,
    int? fallbackEpisodeNumber,
  }) async {
    if (!isConfigured) return null;

    final candidates = <_EpisodeCandidate>[];
    final title = (fallbackTitle ?? '').trim();
    if (fallbackEpisodeNumber != null) {
      // Episode-number-verified candidates (absolute or season-mapped) are the
      // only trustworthy pool for TV episodes: server-side hash/filename
      // "matches" can point at a neighbouring episode (e.g. dandanplay episode
      // 4 vs the correct season-2 episode 6 for absolute 20).
      candidates.addAll(
        await _resolveViaSearch(
          titles: _searchTitles(title, fileName),
          episodeNumber: fallbackEpisodeNumber,
        ),
      );
    }
    if (candidates.isEmpty) {
      candidates.addAll(
        await _matchAcrossServers(
          fileName: fileName,
          fileHash16Mb: fileHash16Mb,
          fileSizeBytes: fileSizeBytes,
          videoDurationSeconds: videoDurationSeconds,
        ),
      );
    }

    if (candidates.isEmpty) return null;

    final limited = candidates.take(6).toList(growable: false);
    final fetched = await Future.wait(
      limited.map((candidate) async {
        final comments = await fetchCommentsByEpisodeId(
          candidate.episodeId,
          sourceId: sourceId,
          server: candidate.server.url,
        );
        return (candidate: candidate, comments: comments);
      }),
    );

    _EpisodeCandidate? best;
    List<DanmakuComment>? bestComments;
    for (final entry in fetched) {
      if (best == null || entry.comments.length > bestComments!.length) {
        best = entry.candidate;
        bestComments = entry.comments;
      }
    }
    if (best == null || bestComments == null || bestComments.isEmpty) {
      return null;
    }
    return DanmuMatchFetchResult(
      label: best.label,
      episodeId: best.episodeId,
      comments: bestComments,
      serverUrl: best.server.url,
      serverLabel: best.server.label,
    );
  }

  Future<List<_EpisodeCandidate>> _matchAcrossServers({
    required String fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    int videoDurationSeconds = 0,
  }) async {
    final out = <_EpisodeCandidate>[];
    for (final server in _servers) {
      try {
        final body = <String, Object?>{
          'fileName': fileName,
          'fileHash': fileHash16Mb ?? '00000000000000000000000000000000',
          'fileSize': fileSizeBytes,
          'videoDuration': videoDurationSeconds,
          'matchMode':
              fileHash16Mb != null ? 'hashAndFileName' : 'fileNameOnly',
        };
        final resp = await _client
            .post(
              Uri.parse('${server.url}/api/v2/match'),
              headers: const <String, String>{
                'Content-Type': 'application/json',
                'Accept': 'application/json',
                'User-Agent': 'mpv_danmaku/1.0',
              },
              body: jsonEncode(body),
            )
            .timeout(const Duration(seconds: 10));
        if (resp.statusCode != 200) continue;
        final decoded =
            jsonDecode(utf8.decode(resp.bodyBytes, allowMalformed: true));
        if (decoded is! Map<String, Object?> ||
            decoded['isMatched'] != true) {
          continue;
        }
        final matches = decoded['matches'];
        if (matches is! List<Object?>) continue;
        for (final raw in matches.take(2)) {
          if (raw is! Map<Object?, Object?>) continue;
          final episodeId = (raw['episodeId'] as num?)?.toInt();
          if (episodeId == null) continue;
          final animeTitle = (raw['animeTitle'] as String? ?? '').trim();
          final episodeTitle = (raw['episodeTitle'] as String? ?? '').trim();
          final label = animeTitle.isEmpty
              ? 'danmu_api'
              : (episodeTitle.isEmpty
                  ? animeTitle
                  : '$animeTitle · $episodeTitle');
          out.add(
            _EpisodeCandidate(
              server: server,
              episodeId: episodeId,
              label: label,
            ),
          );
        }
      } catch (_) {
        // Server unavailable or rejected the match request; others may work.
      }
    }
    return out;
  }

  List<String> _searchTitles(String primary, String fileName) {
    final titles = <String>[];
    void add(String? value) {
      final trimmed = (value ?? '').trim();
      if (trimmed.isEmpty) return;
      final key = trimmed.toLowerCase();
      if (titles.any((t) => t.toLowerCase() == key)) return;
      titles.add(trimmed);
    }

    add(primary);
    add(_titleFromFileName(fileName));
    return titles;
  }

  static String _titleFromFileName(String fileName) {
    var value = fileName;
    value = value.replaceAll(RegExp(r'\[[^\]]*\]'), ' ');
    value = value.replaceAll(RegExp(r'\([^)]*\)'), ' ');
    value = value.replaceAll(RegExp(r'（[^）]*）'), ' ');
    value = value.replaceAll(RegExp(r'\.[A-Za-z0-9]{1,5}$'), ' ');
    value = value.replaceAll(RegExp(r'\s+-\s+\d+.*$'), ' ');
    return value.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  Future<List<_EpisodeCandidate>> _resolveViaSearch({
    required List<String> titles,
    required int episodeNumber,
  }) async {
    final found = <({DanmuServer server, DanmuAnimeSearchResult anime})>[];
    final seen = <String>{};
    for (final title in titles) {
      for (final server in _servers) {
        final results = await _searchAnimeOn(server, title);
        for (final anime in results) {
          final key = '${server.url}|${anime.bangumiId}';
          if (seen.add(key)) {
            found.add((server: server, anime: anime));
          }
        }
      }
    }
    if (found.isEmpty) return const <_EpisodeCandidate>[];

    final bases = titles
        .map(_baseTitleOf)
        .where((value) => value.isNotEmpty)
        .toList(growable: false);
    // dandanplay proxies often return no aliases, so cluster two ways: direct
    // title/alias matches, plus every candidate sharing a matched base title
    // (covers the same show on another server).
    final directlyMatched = found
        .where(
          (entry) => bases.any(
            (base) => _similarTitle(
              base,
              _baseTitleOf(entry.anime.animeTitle),
              entry.anime.aliases,
            ),
          ),
        )
        .toList(growable: false);
    final matchedBases = directlyMatched
        .map((entry) => _baseTitleOf(entry.anime.animeTitle))
        .where((base) => base.isNotEmpty)
        .toSet();
    final clustered = found
        .where(
          (entry) => matchedBases.contains(
            _baseTitleOf(entry.anime.animeTitle),
          ),
        )
        .toList(growable: false);
    final pool = clustered.isNotEmpty
        ? clustered
        : (directlyMatched.isNotEmpty ? directlyMatched : found);

    final episodesPerAnime = await Future.wait(
      pool.map(
        (entry) => _fetchEpisodesOn(entry.server, entry.anime.bangumiId),
      ),
    );

    // Group by season and derive how many episodes precede each season so an
    // absolute number like 20 maps onto season 2 episode 6 when S1 has 14.
    final seasonOf = <int, int>{};
    final seasonEpisodes = <int, int>{};
    for (var i = 0; i < pool.length; i++) {
      final season = _seasonOf(pool[i].anime.animeTitle);
      seasonOf[i] = season;
      // Official episodeCount excludes SP/OVA entries that inflate the
      // bangumi episode array (animeko returns 16 items for a 14-ep season,
      // which would otherwise shift absolute 20 to season-2 episode 4).
      final count = pool[i].anime.episodeCount > 0
          ? pool[i].anime.episodeCount
          : episodesPerAnime[i].length;
      final previous = seasonEpisodes[season] ?? 0;
      if (count > previous) seasonEpisodes[season] = count;
    }
    final seasons = seasonEpisodes.keys.toList()..sort();
    final cumulativeBefore = <int, int>{};
    var cumulative = 0;
    for (final season in seasons) {
      cumulativeBefore[season] = cumulative;
      cumulative += seasonEpisodes[season] ?? 0;
    }

    final out = <_EpisodeCandidate>[];
    final addedEpisodes = <String>{};
    for (var i = 0; i < pool.length; i++) {
      final episodes = episodesPerAnime[i];
      if (episodes.isEmpty) continue;
      final season = seasonOf[i] ?? 1;
      final seasonLocal =
          episodeNumber - (cumulativeBefore[season] ?? 0);
      DanmuEpisodeInfo? direct;
      for (final ep in episodes) {
        if (ep.parsedEpisodeNumber == episodeNumber) {
          direct = ep;
          break;
        }
      }
      DanmuEpisodeInfo? local;
      if (seasonLocal >= 1) {
        for (final ep in episodes) {
          if (ep.parsedEpisodeNumber == seasonLocal) {
            local = ep;
            break;
          }
        }
      }
      for (final ep in <DanmuEpisodeInfo?>[direct, local]) {
        if (ep == null) continue;
        final key = '${pool[i].server.url}|${ep.episodeId}';
        if (!addedEpisodes.add(key)) continue;
        out.add(
          _EpisodeCandidate(
            server: pool[i].server,
            episodeId: ep.episodeId,
            label: '${pool[i].anime.animeTitle} · ${ep.episodeTitle}',
          ),
        );
      }
    }
    return out;
  }

  static String _baseTitleOf(String raw) {
    var value = raw.trim();
    value = value.replaceAll(RegExp(r'【[^】]*】'), ' ');
    value = value.replaceAll(RegExp(r'（[^）]*）'), ' ');
    value = value.replaceAll(RegExp(r'\([^)]*\)'), ' ');
    value = value.replaceAll(
      RegExp(r'\bfrom\s+\S+', caseSensitive: false),
      ' ',
    );
    value = value.replaceAll(
      RegExp(r'第\s*[一二三四五六七八九十百\d]+\s*[季部]\s*$'),
      ' ',
    );
    value = value.replaceAll(
      RegExp(r'\d+(?:st|nd|rd|th)?\s*season\s*$', caseSensitive: false),
      ' ',
    );
    value = value.replaceAll(
      RegExp(r'\bS\d+\s*$', caseSensitive: false),
      ' ',
    );
    return value.replaceAll(RegExp(r'\s+'), ' ').trim().toLowerCase();
  }

  static int _seasonOf(String raw) {
    final chinese = RegExp(r'第\s*([一二三四五六七八九十百\d]+)\s*[季部]')
        .firstMatch(raw);
    if (chinese != null) {
      final parsed = _parseNumberToken(chinese.group(1)!);
      if (parsed > 0) return parsed;
    }
    final latin =
        RegExp(r'(?:Season|S)\s*(\d+)', caseSensitive: false).firstMatch(raw);
    if (latin != null) {
      final parsed = int.tryParse(latin.group(1)!);
      if (parsed != null && parsed > 0) return parsed;
    }
    return 1;
  }

  static int _parseNumberToken(String token) {
    final asInt = int.tryParse(token);
    if (asInt != null) return asInt;
    const digits = <String, int>{
      '一': 1,
      '二': 2,
      '三': 3,
      '四': 4,
      '五': 5,
      '六': 6,
      '七': 7,
      '八': 8,
      '九': 9,
    };
    if (token == '十') return 10;
    if (token.contains('十')) {
      final parts = token.split('十');
      final tens = parts.first.isEmpty ? 1 : (digits[parts.first] ?? 0);
      final ones = parts.length > 1 && parts[1].isNotEmpty
          ? (digits[parts[1]] ?? 0)
          : 0;
      return tens * 10 + ones;
    }
    return digits[token] ?? 0;
  }

  static bool _similarTitle(
    String queryBase,
    String candidateBase,
    List<String> aliases,
  ) {
    if (queryBase.isEmpty || candidateBase.isEmpty) return false;
    if (queryBase == candidateBase) return true;
    if (candidateBase.contains(queryBase) ||
        queryBase.contains(candidateBase)) {
      return true;
    }
    for (final alias in aliases) {
      final aliasBase = _baseTitleOf(alias);
      if (aliasBase.isEmpty) continue;
      if (aliasBase == queryBase ||
          aliasBase.contains(queryBase) ||
          queryBase.contains(aliasBase)) {
        return true;
      }
    }
    return false;
  }

  /// Searches anime candidates via `GET /api/v2/search/anime`.
  ///
  /// Without [server] every configured endpoint is queried and results are
  /// merged (same bangumiId on different servers stays distinct so binding can
  /// target the richer pool).
  Future<List<DanmuAnimeSearchResult>> searchAnime(
    String keyword, {
    String? server,
  }) async {
    final trimmed = keyword.trim();
    if (!isConfigured || trimmed.isEmpty) {
      return const <DanmuAnimeSearchResult>[];
    }
    final targets = server != null && server.trim().isNotEmpty
        ? <DanmuServer>[
            (
              url: server.trim().replaceAll(RegExp(r'/+$'), ''),
              label: '',
            ),
          ]
        : _servers;
    final out = <DanmuAnimeSearchResult>[];
    final seen = <String>{};
    for (final target in targets) {
      for (final result in await _searchAnimeOn(target, trimmed)) {
        final key = '${target.url}|${result.bangumiId}';
        if (seen.add(key)) out.add(result);
      }
    }
    return out;
  }

  Future<List<DanmuAnimeSearchResult>> _searchAnimeOn(
    DanmuServer server,
    String keyword,
  ) async {
    try {
      final searchUri = Uri.parse(
        '${server.url}/api/v2/search/anime?keyword=${Uri.encodeQueryComponent(keyword)}',
      );
      final resp = await _client
          .get(
            searchUri,
            headers: const <String, String>{
              'Accept': 'application/json',
              'User-Agent': 'mpv_danmaku/1.0',
            },
          )
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) {
        return const <DanmuAnimeSearchResult>[];
      }
      final decoded =
          jsonDecode(utf8.decode(resp.bodyBytes, allowMalformed: true));
      if (decoded is! Map<String, Object?>) {
        return const <DanmuAnimeSearchResult>[];
      }
      final animes = decoded['animes'];
      if (animes is! List<Object?>) return const <DanmuAnimeSearchResult>[];

      final results = <DanmuAnimeSearchResult>[];
      for (final raw in animes) {
        if (raw is! Map<Object?, Object?>) continue;
        final rawId = raw['bangumiId'] ?? raw['animeId'];
        final title = (raw['animeTitle'] as String? ?? '').trim();
        if (rawId == null || title.isEmpty) continue;
        final aliasesRaw = raw['aliases'];
        final aliases = aliasesRaw is List<Object?>
            ? aliasesRaw.whereType<String>().toList(growable: false)
            : const <String>[];
        results.add(
          DanmuAnimeSearchResult(
            bangumiId: '$rawId',
            animeTitle: title,
            typeDescription:
                (raw['typeDescription'] as String? ?? raw['type'] as String? ?? '')
                    .trim(),
            episodeCount: (raw['episodeCount'] as num?)?.toInt() ?? 0,
            source: (raw['source'] as String? ?? '').trim(),
            aliases: aliases,
            serverUrl: server.url,
            serverLabel: server.label,
          ),
        );
      }
      return results;
    } catch (_) {
      return const <DanmuAnimeSearchResult>[];
    }
  }

  /// Fetches episode list for [bangumiId] via `GET /api/v2/bangumi/:id`.
  Future<List<DanmuEpisodeInfo>> fetchBangumiEpisodes(
    String bangumiId, {
    String? server,
  }) async {
    final trimmed = bangumiId.trim();
    if (!isConfigured || trimmed.isEmpty) {
      return const <DanmuEpisodeInfo>[];
    }
    final target = (server != null && server.trim().isNotEmpty)
        ? (url: server.trim().replaceAll(RegExp(r'/+$'), ''), label: '')
        : (_servers.first);
    return _fetchEpisodesOn(target, trimmed);
  }

  Future<List<DanmuEpisodeInfo>> _fetchEpisodesOn(
    DanmuServer server,
    String bangumiId,
  ) async {
    try {
      final bangumiUri = Uri.parse('${server.url}/api/v2/bangumi/$bangumiId');
      final resp = await _client
          .get(
            bangumiUri,
            headers: const <String, String>{
              'Accept': 'application/json',
              'User-Agent': 'mpv_danmaku/1.0',
            },
          )
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) {
        return const <DanmuEpisodeInfo>[];
      }
      final decoded =
          jsonDecode(utf8.decode(resp.bodyBytes, allowMalformed: true));
      if (decoded is! Map<String, Object?>) {
        return const <DanmuEpisodeInfo>[];
      }
      final bangumi = decoded['bangumi'];
      if (bangumi is! Map<String, Object?>) {
        return const <DanmuEpisodeInfo>[];
      }
      final episodes = bangumi['episodes'];
      if (episodes is! List<Object?>) return const <DanmuEpisodeInfo>[];

      final list = <DanmuEpisodeInfo>[];
      for (final ep in episodes) {
        if (ep is! Map<Object?, Object?>) continue;
        final epId = (ep['episodeId'] as num?)?.toInt();
        if (epId == null) continue;
        final epNumRaw = '${ep['episodeNumber'] ?? ''}'.trim();
        final epNumMatch = RegExp(r'\d+').firstMatch(epNumRaw);
        final parsedNum =
            epNumMatch != null ? int.tryParse(epNumMatch.group(0)!) : null;
        final epTitle = (ep['episodeTitle'] as String? ?? '').trim();
        list.add(
          DanmuEpisodeInfo(
            episodeId: epId,
            episodeTitle: epTitle.isEmpty
                ? '第${epNumRaw.isEmpty ? '?' : epNumRaw}话'
                : epTitle,
            episodeNumber: epNumRaw,
            parsedEpisodeNumber: parsedNum,
          ),
        );
      }
      return list;
    } catch (_) {
      return const <DanmuEpisodeInfo>[];
    }
  }

  Future<List<DanmakuComment>> fetchCommentsByEpisodeId(
    int episodeId, {
    required String sourceId,
    String? server,
  }) async {
    if (!isConfigured) return const <DanmakuComment>[];
    final base = (server != null && server.trim().isNotEmpty)
        ? server.trim().replaceAll(RegExp(r'/+$'), '')
        : _primary;
    try {
      final uri = Uri.parse(
        '$base/api/v2/comment/$episodeId?withRelated=true&chConvert=1',
      );
      final resp = await _client
          .get(
            uri,
            headers: const <String, String>{
              'Accept': 'application/json',
              'User-Agent': 'mpv_danmaku/1.0',
            },
          )
          .timeout(const Duration(seconds: 20));
      if (resp.statusCode != 200) return const <DanmakuComment>[];
      return DanmakuParser.parseJson(
        utf8.decode(resp.bodyBytes, allowMalformed: true),
        sourceId: sourceId,
      );
    } catch (_) {
      return const <DanmakuComment>[];
    }
  }

  void dispose() {
    _client.close();
    final process = _spawnedProcess;
    _spawnedProcess = null;
    if (process != null && !_spawnExited) {
      try {
        process.kill();
      } catch (_) {
        // Best-effort shutdown; the next launch reuses or restarts the port.
      }
    }
    final sink = _logSink;
    _logSink = null;
    if (sink != null) {
      unawaited(sink.close());
    }
  }
}