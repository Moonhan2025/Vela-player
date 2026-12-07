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

/// Resolves the sidecar `server.js` entry for both packaged layouts: the
/// vendored `danmu_api/server.js` folder and a flat `server.js` next to the
/// launcher. The launcher root stays the working directory so `config/` and
/// sibling resources resolve exactly like `start_danmu_api.ps1`.
Future<({String serverEntry, String workingDirectory})?>
    resolveSidecarServerEntry(String sidecarDir) async {
  final nested = p.join(sidecarDir, 'danmu_api', 'server.js');
  if (await File(nested).exists()) {
    return (serverEntry: nested, workingDirectory: sidecarDir);
  }
  final flat = p.join(sidecarDir, 'server.js');
  if (await File(flat).exists()) {
    return (serverEntry: flat, workingDirectory: sidecarDir);
  }
  return null;
}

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
    this.durationMs,
  });

  final int episodeId;
  final String episodeTitle;
  final String episodeNumber;
  final int? parsedEpisodeNumber;
  final int? durationMs;
}

/// Resolved episode plus the server that owns its episode id.
class DanmuMatchFetchResult {
  const DanmuMatchFetchResult({
    required this.label,
    required this.episodeId,
    required this.comments,
    required this.serverUrl,
    required this.serverLabel,
    this.bangumiId,
    this.bangumiTitle,
  });

  final String label;
  final int episodeId;
  final List<DanmakuComment> comments;
  final String serverUrl;
  final String serverLabel;
  final int? bangumiId;
  final String? bangumiTitle;
}

typedef _ServerMatch = ({
  int episodeId,
  String animeTitle,
  String episodeTitle,
  int? bangumiId,
  int? durationMs,
  bool hasHashMatch,
});

class _EpisodeCandidate {
  const _EpisodeCandidate({
    required this.server,
    required this.episodeId,
    required this.label,
    this.bangumiId,
    this.bangumiTitle,
    this.aliases = const [],
    this.episodeNumber,
    this.durationMs,
    this.hasHashMatch = false,
  });

  final DanmuServer server;
  final int episodeId;
  final String label;
  final int? bangumiId;
  final String? bangumiTitle;
  final List<String> aliases;
  final int? episodeNumber;
  final int? durationMs;
  final bool hasHashMatch;
}

/// Outcome of one endpoint call inside a parallel fan-out. A null [value]
/// covers both transport failures and breaker-skipped endpoints.
class _ServerOutcome<T> {
  _ServerOutcome.success(this.value);

  _ServerOutcome.failure() : value = null;

  _ServerOutcome.skipped() : value = null;

  final T? value;
}

/// Per-endpoint circuit breaker for the danmaku HTTP fan-out.
///
/// Transport-level failures (timeouts, refused connections, 5xx) increment a
/// consecutive-failure counter. Once [failureThreshold] is reached the
/// endpoint is skipped for [cooldown]; afterwards exactly one half-open probe
/// is allowed, and a successful probe resets the endpoint. Keeping this per
/// endpoint means one wedged proxy cannot slow down or poison the healthy
/// local sidecar.
class _ServerBreaker {
  _ServerBreaker({
    required this.failureThreshold,
    required this.cooldown,
    required this.clock,
  });

  final int failureThreshold;
  final Duration cooldown;
  final DateTime Function() clock;

  int _consecutiveFailures = 0;
  DateTime? _openedAt;
  bool _probeInFlight = false;

  bool get isOpen => _openedAt != null;

  bool tryAcquire() {
    final openedAt = _openedAt;
    if (openedAt == null) return true;
    if (_probeInFlight) return false;
    if (clock().difference(openedAt) < cooldown) return false;
    _probeInFlight = true;
    return true;
  }

  void recordSuccess() {
    _consecutiveFailures = 0;
    _openedAt = null;
    _probeInFlight = false;
  }

  void recordFailure() {
    _probeInFlight = false;
    _consecutiveFailures++;
    if (_consecutiveFailures >= failureThreshold) {
      _openedAt = clock();
    }
  }

  void reset() {
    _consecutiveFailures = 0;
    _openedAt = null;
    _probeInFlight = false;
  }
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
class DanmuApiSidecarClient implements SidecarLifecycle {
  DanmuApiSidecarClient({
    required this.baseEndpoint,
    this.launcherPath = '',
    List<DanmuServer>? serverEndpoints,
    http.Client? httpClient,
    this.searchRequestTimeout = const Duration(seconds: 15),
    this.searchDeadline = const Duration(seconds: 15),
    this.matchRequestTimeout = const Duration(seconds: 10),
    this.matchDeadline = const Duration(seconds: 15),
    this.episodeRequestTimeout = const Duration(seconds: 15),
    this.commentRequestTimeout = const Duration(seconds: 20),
    this.circuitFailureThreshold = 3,
    this.circuitCooldown = const Duration(seconds: 30),
    DateTime Function()? clock,
    Timer Function(Duration, void Function())? idleTimer,
    this._startProcess,
    this._probePort,
  })  : _client = httpClient ?? http.Client(),
        _servers = _normalizeServers(serverEndpoints, baseEndpoint),
        _clock = clock ?? DateTime.now,
        _createIdleTimer = idleTimer ?? Timer.new;

  final String baseEndpoint;
  final String launcherPath;
  final http.Client _client;
  final List<DanmuServer> _servers;

  /// Injectable wall clock so deterministic tests can drive the deadline and
  /// circuit-breaker budgets without real waiting.
  final DateTime Function() _clock;
  final Timer Function(Duration, void Function()) _createIdleTimer;
  final Future<Process?> Function()? _startProcess;
  final Future<bool> Function()? _probePort;

  /// Per-endpoint timeout for a single anime search request.
  final Duration searchRequestTimeout;

  /// Hard wall-clock budget for [searchAnime] across all endpoints.
  final Duration searchDeadline;

  /// Per-endpoint timeout for a single `/api/v2/match` request.
  final Duration matchRequestTimeout;

  /// Hard wall-clock budget for the whole [matchAndFetch] flow (search, hash
  /// match and the winning comment fetch).
  final Duration matchDeadline;

  /// Per-endpoint timeout for `/api/v2/bangumi/:id`.
  final Duration episodeRequestTimeout;

  /// Per-endpoint timeout for `/api/v2/comment/:id`.
  final Duration commentRequestTimeout;

  /// Consecutive transport failures before an endpoint is circuit-opened.
  final int circuitFailureThreshold;

  /// How long an opened endpoint is skipped before a half-open probe.
  final Duration circuitCooldown;

  /// Discovery work (search / hash match) stops before [matchDeadline] so a
  /// wedged endpoint cannot starve the episode/comment resolution of
  /// candidates that already arrived from a healthy endpoint.
  Duration get matchDiscoveryDeadline {
    if (matchDeadline <= Duration.zero) return Duration.zero;
    return matchDeadline - matchDeadline ~/ 4;
  }

  final Map<String, _ServerBreaker> _breakers = <String, _ServerBreaker>{};

  Process? _spawnedProcess;
  Future<bool>? _ensureFuture;
  Future<void>? _stopFuture;
  Future<void>? _disposeFuture;
  IOSink? _logSink;
  Timer? _idleTimer;
  DateTime? _lastActivity;
  int _activeRequests = 0;
  int _generation = 0;
  bool _lowMemoryMode = false;
  bool _disposed = false;
  final _stateChanges = StreamController<SidecarLifecycleState>.broadcast();
  SidecarLifecycleState _state = SidecarLifecycleState.idle;
  int? _spawnExitCode;
  String _lastError = '';
  String _sidecarLogPath = '';

  List<DanmuServer> get servers => List<DanmuServer>.unmodifiable(_servers);

  String get _primary => _servers.isEmpty ? '' : _servers.first.url;

  bool get isConfigured => _servers.isNotEmpty;

  @override
  SidecarLifecycleState get state => _state;

  Stream<SidecarLifecycleState> get stateChanges => _stateChanges.stream;

  void _setState(SidecarLifecycleState value) {
    if (_state == value) return;
    _state = value;
    _stateChanges.add(value);
  }

  void setLowMemoryMode(bool enabled) {
    if (_lowMemoryMode == enabled || _disposed) return;
    _lowMemoryMode = enabled;
    _scheduleIdleStop();
  }

  void _recordActivity() {
    _lastActivity = _clock();
    _scheduleIdleStop();
  }

  void _scheduleIdleStop() {
    _idleTimer?.cancel();
    final lastActivity = _lastActivity;
    if (state != SidecarLifecycleState.running ||
        _activeRequests > 0 || lastActivity == null) {
      return;
    }
    final window = _lowMemoryMode
        ? const Duration(minutes: 1)
        : const Duration(minutes: 5);
    final remaining = window - _clock().difference(lastActivity);
    _idleTimer = _createIdleTimer(
      remaining.isNegative ? Duration.zero : remaining,
      () {
        if (_clock().difference(lastActivity) < window) {
          _scheduleIdleStop();
        } else {
          unawaited(stop());
        }
      },
    );
  }

  /// Human-readable reason the sidecar could not be started, empty if none.
  @override
  String get lastError => _lastError;

  /// Where the direct node stdout/stderr mirror is written.
  @override
  String get sidecarLogPath => _sidecarLogPath;

  static List<DanmuServer> _normalizeServers(
    List<DanmuServer>? input,
    String primary,
  ) {
    final out = <DanmuServer>[];
    final seen = <String>{};

    void add(String rawUrl, String rawLabel) {
      final url = _normalizeUrl(rawUrl);
      if (url.isEmpty || !url.startsWith('http')) return;
      if (!seen.add(url.toLowerCase())) return;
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

  static String _normalizeUrl(String raw) =>
      raw.trim().replaceAll(RegExp(r'/+$'), '');

  static const Map<String, String> _jsonGetHeaders = <String, String>{
    'Accept': 'application/json',
    'User-Agent': 'mpv_danmaku/1.0',
  };

  static const Map<String, String> _jsonPostHeaders = <String, String>{
    'Content-Type': 'application/json',
    'Accept': 'application/json',
    'User-Agent': 'mpv_danmaku/1.0',
  };

  _ServerBreaker _breakerFor(String url) => _breakers.putIfAbsent(
        _normalizeUrl(url).toLowerCase(),
        () => _ServerBreaker(
          failureThreshold: circuitFailureThreshold,
          cooldown: circuitCooldown,
          clock: _clock,
        ),
      );

  void _resetBreaker(String url) => _breakerFor(url).reset();

  /// Whether [serverUrl] is currently circuit-open and therefore skipped.
  bool isServerCircuitOpen(String serverUrl) =>
      _breakers[_normalizeUrl(serverUrl).toLowerCase()]?.isOpen ?? false;

  /// Remaining wall-clock budget, capped by the per-request timeout.
  Duration _remainingBudget(
    DateTime startedAt,
    Duration deadline,
    Duration cap,
  ) {
    final remaining = deadline - _clock().difference(startedAt);
    if (remaining <= Duration.zero) return Duration.zero;
    return remaining < cap ? remaining : cap;
  }

  /// Runs [call] behind the per-endpoint breaker with a hard [budget].
  ///
  /// Transport errors are contained here so one failed endpoint can never
  /// abort a fan-out that other endpoints may satisfy.
  Future<_ServerOutcome<T>> _guarded<T>(
    int generation,
    DanmuServer server,
    Duration budget,
    Future<T> Function(Duration budget) call,
  ) async {
    if (!_isCurrent(generation) || budget <= Duration.zero) {
      return _ServerOutcome<T>.skipped();
    }
    final breaker = _breakerFor(server.url);
    if (!breaker.tryAcquire()) return _ServerOutcome<T>.skipped();
    _activeRequests++;
    _recordActivity();
    try {
      final value = await call(budget);
      breaker.recordSuccess();
      if (!_isCurrent(generation)) return _ServerOutcome<T>.skipped();
      return _ServerOutcome<T>.success(value);
    } catch (_) {
      breaker.recordFailure();
      return _ServerOutcome<T>.failure();
    } finally {
      _activeRequests--;
      _recordActivity();
    }
  }

  /// Ensures the sidecar is listening, starting it directly from the bundled
  /// node runtime when needed.
  @override
  Future<bool> ensureSidecarAvailable() {
    if (!isConfigured || _disposed) return Future<bool>.value(false);
    final stopping = _stopFuture;
    if (stopping != null) {
      final generation = _generation;
      return stopping.then((_) {
        if (!_isCurrent(generation)) return false;
        return ensureSidecarAvailable();
      });
    }
    if (state == SidecarLifecycleState.running) {
      _recordActivity();
      return Future<bool>.value(true);
    }
    final inFlight = _ensureFuture;
    if (inFlight != null) return inFlight;
    _setState(SidecarLifecycleState.starting);
    return _ensureFuture = _ensureSidecarAvailableImpl(_generation);
  }

  bool _isCurrent(int generation) => !_disposed && _generation == generation;

  Future<bool> _ensureSidecarAvailableImpl(int generation) async {
    try {
      _lastError = '';
      final reachable = await _probeHealth() ||
          (_isCurrent(generation) && await _probeTcp());
      if (!_isCurrent(generation)) return false;
      if (reachable) {
        _resetBreaker(_primary);
        _setState(SidecarLifecycleState.external);
        return true;
      }
      final started = await _launchAndWait(generation);
      if (!_isCurrent(generation)) return false;
      if (!started || _spawnedProcess == null) {
        await _stopOwnedProcess();
        if (_isCurrent(generation)) _setState(SidecarLifecycleState.stopped);
        return false;
      }
      _resetBreaker(_primary);
      _setState(SidecarLifecycleState.running);
      _recordActivity();
      return true;
    } finally {
      _ensureFuture = null;
    }
  }

  Future<bool> _launchAndWait(int generation) async {
    _spawnExitCode = null;
    final start = _startProcess;
    final process = await (start == null ? _spawnSidecar(generation) : start());
    if (process == null) return false;
    _spawnedProcess = process;
    _attachProcess(process, mirrorLogs: start == null);
    if (!_isCurrent(generation)) {
      await _stopOwnedProcess();
      return false;
    }
    final startup = Stopwatch()..start();
    while (startup.elapsed < const Duration(seconds: 15)) {
      if (!_isCurrent(generation)) return false;
      if (!identical(_spawnedProcess, process)) break;
      if (await _probeTcp()) return true;
      if (!_isCurrent(generation)) return false;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    final exitSuffix =
        _spawnExitCode == null ? '' : '（进程已退出，code=$_spawnExitCode）';
    _lastError = 'danmu_api 未能在启动窗口内监听$exitSuffix';
    _appendLog('[vela] $_lastError');
    return false;
  }

  // Windows Process.kill terminates Node without running its signal handlers.
  // EOF on the owned child's stdin invokes the server's normal cleanup path,
  // even if the player exits before its Dart shutdown futures can finish.
  static const _nodeBootstrap = '''
const { pathToFileURL } = require('node:url');
const ready = import(pathToFileURL(process.argv[1]).href);
process.stdin.once('end', async () => {
  setTimeout(() => process.exit(1), 2500).unref();
  await ready;
  if (!process.emit('SIGTERM')) process.exit(0);
});
process.stdin.resume();
ready.catch((error) => {
  console.error(error);
  process.exit(1);
});
''';

  Future<Process?> _spawnSidecar(int generation) async {
    final launcher = launcherPath.trim();
    if (launcher.isEmpty || !await File(launcher).exists()) {
      _lastError = '未找到侧车启动器';
      return null;
    }
    final sidecarDir = p.dirname(p.absolute(launcher));
    final server = await resolveSidecarServerEntry(sidecarDir);
    if (server == null) {
      // Detached launchers cannot return an owned Node handle. A detached
      // instance already listening is discovered by the probe above.
      _lastError = '未找到 danmu_api/server.js';
      return null;
    }
    final envNode = (Platform.environment['VELA_NODE_BIN'] ?? '').trim();
    final candidates = <String>[
      p.join(sidecarDir, 'node.exe'),
      if (envNode.isNotEmpty) envNode,
      'node.exe',
    ];
    var failedToStart = false;
    for (final candidate in candidates) {
      if (p.isAbsolute(candidate) && !await File(candidate).exists()) {
        continue;
      }
      if (!_isCurrent(generation)) return null;
      try {
        return await Process.start(
          candidate,
          <String>[
            '--input-type=commonjs',
            '--eval',
            _nodeBootstrap,
            '--',
            server.serverEntry,
          ],
          workingDirectory: server.workingDirectory,
          runInShell: false,
        );
      } on ProcessException {
        failedToStart = true;
      }
    }
    _lastError = failedToStart
        ? 'Node 启动失败'
        : '未找到 Node 运行时（可设置 VELA_NODE_BIN 或随包放置 node.exe）';
    _appendLog('[vela] $_lastError');
    return null;
  }

  void _attachProcess(Process process, {required bool mirrorLogs}) {
    if (mirrorLogs) {
      _sidecarLogPath = p.join(Directory.systemTemp.path, 'vela_danmu_api.log');
      try {
        _logSink ??= File(_sidecarLogPath).openWrite(mode: FileMode.append);
        unawaited(_logSink!.done.then<void>((_) {}, onError: (Object _) {}));
        _appendLog('[vela] sidecar started at ${_clock().toIso8601String()}');
      } catch (_) {
        _logSink = null;
      }
    }
    process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) => _appendLog('[out] $line'));
    process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) => _appendLog('[err] $line'));
    unawaited(
      process.exitCode.then((code) {
        if (identical(_spawnedProcess, process)) {
          _spawnedProcess = null;
          _spawnExitCode = code;
          if (state == SidecarLifecycleState.running) {
            _idleTimer?.cancel();
            _setState(SidecarLifecycleState.stopped);
          }
        }
        _appendLog('[vela] sidecar exited code=$code');
      }),
    );
  }

  void _appendLog(String line) {
    final sink = _logSink;
    if (sink == null) return;
    try {
      sink.writeln(line);
      unawaited(sink.flush().then<void>((_) {}, onError: (Object _) {}));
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
    final probe = _probePort;
    if (probe != null) return probe();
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
    return uri?.port ?? 9321;
  }

  /// Resolves the best (richest) comment pool for [fileNameForMatch] across
  /// all configured servers.
  /// [deadlineOverride] lets a caller that already owns a larger budget (for
  /// example the C2 auto-load coordinator's remaining 5.5 s) shrink or extend
  /// this flow so the two budgets never stack.
  Future<DanmuMatchFetchResult?> matchAndFetch({
    required String sourceId,
    required String fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    int videoDurationSeconds = 0,
    String? fallbackTitle,
    int? fallbackEpisodeNumber,
    List<String> extraTitles = const <String>[],
    Duration? deadlineOverride,
  }) async {
    if (!isConfigured) return null;
    final generation = _generation;

    // One wall-clock budget covers search, hash fallback and the comment fetch
    // so a wedged proxy can never stack the old 15 s + 10 s + 20 s worst case.
    final effectiveDeadline = deadlineOverride ?? matchDeadline;
    final effectiveDiscoveryDeadline = effectiveDeadline <= Duration.zero
        ? Duration.zero
        : effectiveDeadline - effectiveDeadline ~/ 4;
    final startedAt = _clock();
    final title = (fallbackTitle ?? '').trim();
    final plan = _buildSearchPlan(title, fileName, extraTitles);
    final seenEpisodeKeys = <String>{};
    final scoredPool = <({
      _EpisodeCandidate candidate,
      List<DanmakuComment> comments,
      DanmakuMatchScore score,
    })>[];
    var discoveredAnyCandidate = false;

    Future<void> evaluateBatch(List<_EpisodeCandidate> batch) async {
      if (batch.isEmpty || !_isCurrent(generation)) return;
      discoveredAnyCandidate = true;
      final uniqueBatch = <_EpisodeCandidate>[];
      for (final candidate in batch) {
        final key = '${candidate.server.url}|${candidate.episodeId}';
        if (seenEpisodeKeys.add(key)) {
          uniqueBatch.add(candidate);
        }
      }
      if (uniqueBatch.isEmpty) return;

      final scores = <_EpisodeCandidate, DanmakuMatchScore>{
        for (final candidate in uniqueBatch)
          candidate: _scoreCandidate(
            candidate,
            queryTitle: plan.scoringQueryTitle,
            queryAliases: plan.queryAliases,
            episodeNumber: fallbackEpisodeNumber,
            durationSeconds: videoDurationSeconds,
          ),
      };
      final ranked = uniqueBatch.indexed.toList()
        ..sort((a, b) {
          final scoreOrder =
              scores[b.$2]!.totalScore.compareTo(scores[a.$2]!.totalScore);
          return scoreOrder == 0 ? a.$1.compareTo(b.$1) : scoreOrder;
        });
      final fetched = await Future.wait(
        ranked.take(6).map((entry) async {
          final candidate = entry.$2;
          final budget = _remainingBudget(
            startedAt,
            effectiveDeadline,
            commentRequestTimeout,
          );
          final outcome = await _guarded(
            generation,
            candidate.server,
            budget,
            (timeout) => _fetchCommentsOn(
              candidate.server,
              candidate.episodeId,
              sourceId: sourceId,
              timeout: timeout,
            ),
          );
          return (
            candidate: candidate,
            comments: outcome.value ?? const <DanmakuComment>[],
            score: scores[candidate]!,
          );
        }),
      );
      if (!_isCurrent(generation)) return;
      scoredPool.addAll(fetched);
    }

    ({
      _EpisodeCandidate candidate,
      List<DanmakuComment> comments,
      DanmakuMatchScore score,
    })? bestFromPool() {
      ({
        _EpisodeCandidate candidate,
        List<DanmakuComment> comments,
        DanmakuMatchScore score,
      })? best;
      for (final entry in scoredPool) {
        if (entry.comments.isEmpty) continue;
        if (best == null) {
          best = entry;
          continue;
        }
        final cmp = entry.score.totalScore.compareTo(best.score.totalScore);
        if (cmp > 0 ||
            (cmp == 0 && entry.comments.length > best.comments.length)) {
          best = entry;
        }
      }
      return best;
    }

    if (fallbackEpisodeNumber != null) {
      // Episode-number-verified candidates (absolute or season-mapped) are the
      // only trustworthy pool for TV episodes: server-side hash/filename
      // "matches" can point at a neighbouring episode (e.g. dandanplay episode
      // 4 vs the correct season-2 episode 6 for absolute 20).
      if (plan.tier1.isNotEmpty) {
        final tier1Candidates = await _resolveViaSearch(
          generation: generation,
          titles: plan.tier1,
          matchTitles: plan.matchTitles,
          episodeNumber: fallbackEpisodeNumber,
          startedAt: startedAt,
          deadline: effectiveDiscoveryDeadline,
          episodeDeadline: effectiveDeadline,
        );
        await evaluateBatch(tier1Candidates);
      }

      var currentBest = bestFromPool();
      if ((currentBest == null || !currentBest.score.isHighConfidence) &&
          _isCurrent(generation)) {
        for (final fallbackKeyword in plan.tier2) {
          if (!_isCurrent(generation)) break;
          final budget = _remainingBudget(
            startedAt,
            effectiveDiscoveryDeadline,
            searchRequestTimeout,
          );
          if (budget <= Duration.zero) break;
          final tier2Candidates = await _resolveViaSearch(
            generation: generation,
            titles: <String>[fallbackKeyword],
            matchTitles: plan.matchTitles,
            episodeNumber: fallbackEpisodeNumber,
            startedAt: startedAt,
            deadline: effectiveDiscoveryDeadline,
            episodeDeadline: effectiveDeadline,
          );
          await evaluateBatch(tier2Candidates);
          currentBest = bestFromPool();
          if (currentBest != null && currentBest.score.isHighConfidence) {
            break;
          }
        }
      }
    }

    if (!discoveredAnyCandidate && _isCurrent(generation)) {
      final hashCandidates = await _matchAcrossServers(
        generation: generation,
        fileName: fileName,
        fileHash16Mb: fileHash16Mb,
        fileSizeBytes: fileSizeBytes,
        videoDurationSeconds: videoDurationSeconds,
        startedAt: startedAt,
        deadline: effectiveDiscoveryDeadline,
      );
      await evaluateBatch(hashCandidates);
    }

    if (!_isCurrent(generation)) return null;
    final best = bestFromPool();
    if (best == null || best.comments.isEmpty) {
      return null;
    }
    return DanmuMatchFetchResult(
      label: best.candidate.label,
      episodeId: best.candidate.episodeId,
      comments: best.comments,
      serverUrl: best.candidate.server.url,
      serverLabel: best.candidate.server.label,
      bangumiId: best.candidate.bangumiId,
      bangumiTitle: best.candidate.bangumiTitle,
    );
  }

  static DanmakuMatchScore _scoreCandidate(
    _EpisodeCandidate candidate, {
    required String queryTitle,
    required List<String> queryAliases,
    required int? episodeNumber,
    required int durationSeconds,
  }) {
    DanmakuMatchScore? best;
    for (final title in <String>[candidate.bangumiTitle ?? '', ...candidate.aliases]) {
      final cleaned = _cleanProviderTitle(title);
      if (cleaned.isEmpty && (candidate.bangumiTitle ?? '').isNotEmpty) {
        continue;
      }
      final score = DanmakuMatchScorer.score(
        DanmakuMatchScoreInput(
          queryTitle: queryTitle,
          candidateTitle: cleaned,
          queryAliases: queryAliases,
          queryEpisode: episodeNumber,
          candidateEpisode: candidate.episodeNumber,
          mediaDurationMs: durationSeconds * 1000,
          candidateDurationMs: candidate.durationMs,
          hasHashMatch: candidate.hasHashMatch,
        ),
      );
      if (best == null || score.totalScore > best.totalScore) {
        best = score;
      }
    }
    return best ??
        DanmakuMatchScorer.score(
          DanmakuMatchScoreInput(
            queryTitle: queryTitle,
            candidateTitle: '',
            queryAliases: queryAliases,
            queryEpisode: episodeNumber,
            candidateEpisode: candidate.episodeNumber,
            mediaDurationMs: durationSeconds * 1000,
            candidateDurationMs: candidate.durationMs,
            hasHashMatch: candidate.hasHashMatch,
          ),
        );
  }

  /// Fetches danmaku directly for a known `(serverUrl, bangumiId, episodeNumber)`
  /// without running anime search.
  Future<DanmuMatchFetchResult?> fetchEpisodeByBangumiId({
    required String sourceId,
    required int bangumiId,
    required int episodeNumber,
    String? bangumiTitle,
    String? serverUrl,
    String? serverLabel,
    Duration? deadlineOverride,
  }) async {
    if (!isConfigured || bangumiId <= 0 || episodeNumber <= 0) return null;
    final generation = _generation;
    final target = _resolveTargetServer(serverUrl, fallbackLabel: serverLabel);
    final effectiveDeadline = deadlineOverride ?? matchDeadline;
    final startedAt = _clock();

    final episodesBudget = _remainingBudget(
      startedAt,
      effectiveDeadline,
      episodeRequestTimeout,
    );
    final episodesOutcome = await _guarded(
      generation,
      target,
      episodesBudget,
      (timeout) => _fetchEpisodesOn(target, '$bangumiId', timeout: timeout),
    );
    final episodes = episodesOutcome.value ?? const <DanmuEpisodeInfo>[];
    if (episodes.isEmpty) return null;

    DanmuEpisodeInfo? matchedEpisode;
    for (final ep in episodes) {
      if (ep.parsedEpisodeNumber == episodeNumber) {
        matchedEpisode = ep;
        break;
      }
    }
    if (matchedEpisode == null) return null;

    final commentsBudget = _remainingBudget(
      startedAt,
      effectiveDeadline,
      commentRequestTimeout,
    );
    final commentsOutcome = await _guarded(
      generation,
      target,
      commentsBudget,
      (timeout) => _fetchCommentsOn(
        target,
        matchedEpisode!.episodeId,
        sourceId: sourceId,
        timeout: timeout,
      ),
    );
    final comments = commentsOutcome.value ?? const <DanmakuComment>[];
    if (comments.isEmpty || !_isCurrent(generation)) return null;

    final title = (bangumiTitle ?? '').trim();
    final label = title.isEmpty
        ? matchedEpisode.episodeTitle
        : '$title · ${matchedEpisode.episodeTitle}';
    return DanmuMatchFetchResult(
      label: label,
      episodeId: matchedEpisode.episodeId,
      comments: comments,
      serverUrl: target.url,
      serverLabel: target.label,
      bangumiId: bangumiId,
      bangumiTitle: title.isEmpty ? null : title,
    );
  }

  DanmuServer _resolveTargetServer(String? serverUrl, {String? fallbackLabel}) {
    final normalized = serverUrl != null ? _normalizeUrl(serverUrl) : '';
    if (normalized.isEmpty) return _servers.first;
    for (final server in _servers) {
      if (server.url.toLowerCase() == normalized.toLowerCase()) {
        return server;
      }
    }
    final label = (fallbackLabel ?? '').trim();
    return (
      url: normalized,
      label: label.isEmpty ? normalized : label,
    );
  }

  static int? _parseBangumiId(Object? raw) {
    if (raw is num) return raw.toInt();
    if (raw is String) return int.tryParse(raw.trim());
    return null;
  }

  Future<List<_EpisodeCandidate>> _matchAcrossServers({
    required int generation,
    required String fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    int videoDurationSeconds = 0,
    required DateTime startedAt,
    required Duration deadline,
  }) async {
    final body = <String, Object?>{
      'fileName': fileName,
      'fileHash': fileHash16Mb ?? '00000000000000000000000000000000',
      'fileSize': fileSizeBytes,
      'videoDuration': videoDurationSeconds,
      'matchMode': fileHash16Mb != null ? 'hashAndFileName' : 'fileNameOnly',
    };
    final outcomes = await Future.wait(
      _servers.map((server) {
        final budget = _remainingBudget(
          startedAt,
          deadline,
          matchRequestTimeout,
        );
        return _guarded(
          generation,
          server,
          budget,
          (timeout) => _matchOnServer(server, body, timeout: timeout),
        );
      }),
    );

    final out = <_EpisodeCandidate>[];
    for (var i = 0; i < _servers.length; i++) {
      final server = _servers[i];
      for (final match in outcomes[i].value ?? const <_ServerMatch>[]) {
        final label = match.animeTitle.isEmpty
            ? 'danmu_api'
            : (match.episodeTitle.isEmpty
                ? match.animeTitle
                : '${match.animeTitle} · ${match.episodeTitle}');
        out.add(
          _EpisodeCandidate(
            server: server,
            episodeId: match.episodeId,
            label: label,
            bangumiId: match.bangumiId,
            bangumiTitle:
                match.animeTitle.isEmpty ? null : match.animeTitle,
            episodeNumber: MediaTitleSanitizer.parseEpisodeNumberFromLabel(
              '',
              episodeTitle: match.episodeTitle,
            ),
            durationMs: match.durationMs,
            hasHashMatch: match.hasHashMatch,
          ),
        );
      }
    }
    return out;
  }

  Future<List<_ServerMatch>> _matchOnServer(
    DanmuServer server,
    Map<String, Object?> body, {
    required Duration timeout,
  }) async {
    final uri = Uri.parse('${server.url}/api/v2/match');
    final resp = await _client
        .post(uri, headers: _jsonPostHeaders, body: jsonEncode(body))
        .timeout(timeout);
    if (resp.statusCode >= 500) {
      throw http.ClientException('HTTP ${resp.statusCode}', uri);
    }
    if (resp.statusCode != 200) return const <_ServerMatch>[];
    final decoded =
        jsonDecode(utf8.decode(resp.bodyBytes, allowMalformed: true));
    if (decoded is! Map<String, Object?> || decoded['isMatched'] != true) {
      return const <_ServerMatch>[];
    }
    final matches = decoded['matches'];
    if (matches is! List<Object?>) return const <_ServerMatch>[];
    final out = <_ServerMatch>[];
    for (final raw in matches.take(2)) {
      if (raw is! Map<Object?, Object?>) continue;
      final episodeId = (raw['episodeId'] as num?)?.toInt();
      if (episodeId == null) continue;
      out.add(
        (
          episodeId: episodeId,
          animeTitle: (raw['animeTitle'] as String? ?? '').trim(),
          episodeTitle: (raw['episodeTitle'] as String? ?? '').trim(),
          bangumiId: _parseBangumiId(raw['bangumiId'] ?? raw['animeId']),
          durationMs: _parseBangumiId(raw['durationMs']),
          hasHashMatch: body['matchMode'] == 'hashAndFileName' &&
              (raw['hasHashMatch'] == true || raw['matchType'] == 'hash'),
        ),
      );
    }
    return out;
  }

  static const int _maxSearchKeywords = 4;

  static ({
    List<String> tier1,
    List<String> tier2,
    String scoringQueryTitle,
    List<String> queryAliases,
    List<String> matchTitles,
  }) _buildSearchPlan(
    String primary,
    String fileName, [
    List<String> extraTitles = const <String>[],
  ]) {
    final trimmedPrimary = primary.trim();
    final fileClaims = MediaTitleSanitizer.parseFilename(fileName);
    final parsedFileTitle = fileClaims.cleanSeriesTitle.trim();

    final primaryCandidates = trimmedPrimary.isNotEmpty
        ? MediaTitleSanitizer.buildSearchCandidates(trimmedPrimary)
        : const <String>[];
    final fileCandidates = parsedFileTitle.isNotEmpty &&
            parsedFileTitle.toLowerCase() != trimmedPrimary.toLowerCase()
        ? MediaTitleSanitizer.buildSearchCandidates(parsedFileTitle)
        : const <String>[];

    final tier1 = <String>[];
    final tier2 = <String>[];
    final seenKeywords = <String>{};

    bool addKeyword(List<String> target, String? raw) {
      if (seenKeywords.length >= _maxSearchKeywords) return false;
      final trimmed = (raw ?? '').trim();
      if (trimmed.isEmpty) return false;
      if (!seenKeywords.add(trimmed.toLowerCase())) return false;
      target.add(trimmed);
      return true;
    }

    final cleanExtraTitles = <String>[];
    final seenExtra = <String>{};
    for (final raw in extraTitles) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;
      if (seenExtra.add(trimmed.toLowerCase())) {
        cleanExtraTitles.add(trimmed);
      }
    }

    if (cleanExtraTitles.isNotEmpty) {
      addKeyword(tier1, cleanExtraTitles.first);
    }
    if (primaryCandidates.isNotEmpty) {
      addKeyword(tier1, primaryCandidates.first);
    }
    if (fileCandidates.isNotEmpty) {
      addKeyword(tier1, fileCandidates.first);
    }
    for (final extra in cleanExtraTitles.skip(1)) {
      addKeyword(tier1, extra);
    }

    for (final candidate in primaryCandidates.skip(1)) {
      addKeyword(tier2, candidate);
    }
    for (final candidate in fileCandidates.skip(1)) {
      addKeyword(tier2, candidate);
    }

    if (tier1.isEmpty && tier2.isEmpty) {
      addKeyword(tier1, _titleFromFileName(fileName));
    }

    final rawScoringBase = trimmedPrimary.isNotEmpty
        ? trimmedPrimary
        : (parsedFileTitle.isNotEmpty
              ? parsedFileTitle
              : (cleanExtraTitles.isNotEmpty
                    ? cleanExtraTitles.first
                    : _titleFromFileName(fileName)));
    final fileSeason = fileClaims.seasonNumber;
    final scoringQueryTitle = rawScoringBase.isNotEmpty &&
            fileSeason != null &&
            fileSeason >= 2 &&
            MediaTitleSanitizer.extractSeasonHint(rawScoringBase) == null
        ? '$rawScoringBase S$fileSeason'
        : rawScoringBase;

    final queryAliases = <String>[];
    final seenAliases = <String>{};
    void addAlias(String? raw) {
      final trimmed = (raw ?? '').trim();
      if (trimmed.isEmpty) return;
      if (!seenAliases.add(trimmed.toLowerCase())) return;
      queryAliases.add(trimmed);
    }

    for (final extra in cleanExtraTitles) {
      addAlias(extra);
    }
    for (final candidate in primaryCandidates) {
      addAlias(candidate);
    }
    for (final candidate in fileCandidates) {
      addAlias(candidate);
    }
    addAlias(parsedFileTitle);

    final matchTitles = <String>[
      if (trimmedPrimary.isNotEmpty) trimmedPrimary,
      ...queryAliases,
    ];

    return (
      tier1: tier1,
      tier2: tier2,
      scoringQueryTitle: scoringQueryTitle,
      queryAliases: queryAliases,
      matchTitles: matchTitles,
    );
  }

  static String _titleFromFileName(String fileName) {
    var value = fileName;
    value = value.replaceAll(RegExp(r'\[[^\]]*\]'), ' ');
    value = value.replaceAll(RegExp(r'【[^】]*】'), ' ');
    value = value.replaceAll(RegExp(r'\([^)]*\)'), ' ');
    value = value.replaceAll(RegExp(r'（[^）]*）'), ' ');
    value = value.replaceAll(RegExp(r'\.[A-Za-z0-9]{1,5}$'), ' ');
    value = value.replaceAll(RegExp(r'\s+-\s+\d+.*$'), ' ');
    return value.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  Future<List<_EpisodeCandidate>> _resolveViaSearch({
    required int generation,
    required List<String> titles,
    List<String>? matchTitles,
    required int episodeNumber,
    required DateTime startedAt,
    required Duration deadline,
    required Duration episodeDeadline,
  }) async {
    // Fan out over the whole "title x server" matrix: with two titles and the
    // default local + proxy pair this used to cost 4 serial 15 s timeouts.
    final queries = <({String title, DanmuServer server})>[
      for (final title in titles)
        for (final server in _servers) (title: title, server: server),
    ];
    final searchOutcomes = await Future.wait(
      queries.map((query) {
        final budget = _remainingBudget(
          startedAt,
          deadline,
          searchRequestTimeout,
        );
        return _guarded(
          generation,
          query.server,
          budget,
          (timeout) =>
              _searchAnimeOn(query.server, query.title, timeout: timeout),
        );
      }),
    );

    final found = <({DanmuServer server, DanmuAnimeSearchResult anime})>[];
    final seen = <String>{};
    for (var i = 0; i < queries.length; i++) {
      final server = queries[i].server;
      for (final anime in searchOutcomes[i].value ??
          const <DanmuAnimeSearchResult>[]) {
        final key = '${server.url}|${anime.bangumiId}';
        if (seen.add(key)) {
          found.add((server: server, anime: anime));
        }
      }
    }
    if (found.isEmpty) return const <_EpisodeCandidate>[];

    final bases = <String>[];
    final seenBases = <String>{};
    void addBase(String raw) {
      final base = _baseTitleOf(raw);
      if (base.isEmpty || !seenBases.add(base)) return;
      bases.add(base);
    }

    for (final raw in matchTitles ?? titles) {
      addBase(raw);
      final split = MediaTitleSanitizer.splitMixedScriptTitle(raw);
      if (split != null) {
        addBase(split.cjkSegment);
        addBase(split.spacedFullTitle);
        final latinAlphaNum =
            split.latinSegment.replaceAll(RegExp(r'[^A-Za-z0-9]'), '');
        if (latinAlphaNum.length >= 4) {
          addBase(split.latinSegment);
        }
      }
    }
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
    // A localized alias found on one endpoint also identifies the same
    // season on peers that only return the canonical title.
    final aliasesByTitle = <String, Set<String>>{};
    for (final entry in pool) {
      final title = _cleanProviderTitle(entry.anime.animeTitle).toLowerCase();
      (aliasesByTitle[title] ??= {}).addAll(entry.anime.aliases);
    }

    final episodeOutcomes = await Future.wait(
      pool.map((entry) {
        final budget =
            _remainingBudget(startedAt, episodeDeadline, episodeRequestTimeout);
        return _guarded(
          generation,
          entry.server,
          budget,
          (timeout) => _fetchEpisodesOn(
            entry.server,
            entry.anime.bangumiId,
            timeout: timeout,
          ),
        );
      }),
    );
    final episodesPerAnime = episodeOutcomes
        .map((outcome) => outcome.value ?? const <DanmuEpisodeInfo>[])
        .toList(growable: false);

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
            bangumiId: _parseBangumiId(pool[i].anime.bangumiId),
            bangumiTitle: pool[i].anime.animeTitle,
            aliases: aliasesByTitle[
              _cleanProviderTitle(pool[i].anime.animeTitle).toLowerCase()
            ]!.toList(growable: false),
            episodeNumber: episodeNumber,
            durationMs: ep.durationMs,
          ),
        );
      }
    }
    return out;
  }

  static String _cleanProviderTitle(String raw) {
    var value = raw.trim();
    value = value.replaceAll(RegExp(r'【[^】]*】'), ' ');
    value = value.replaceAll(RegExp(r'（[^）]*）'), ' ');
    value = value.replaceAll(RegExp(r'\([^)]*\)'), ' ');
    value = value.replaceAll(
      RegExp(r'\bfrom\s+\S+', caseSensitive: false),
      ' ',
    );
    return value.trim();
  }

  static String _baseTitleOf(String raw) {
    var value = _cleanProviderTitle(raw);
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
    return value
        .replaceAll(RegExp(r'[？?！!]+$'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim()
        .toLowerCase();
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
    bool matches(String a, String b) {
      if (a.isEmpty || b.isEmpty) return false;
      if (a == b) return true;
      return b.contains(a) || a.contains(b);
    }

    if (matches(queryBase, candidateBase)) return true;
    final candidateSplit =
        MediaTitleSanitizer.splitMixedScriptTitle(candidateBase);
    if (candidateSplit != null) {
      final cjk = _baseTitleOf(candidateSplit.cjkSegment);
      final latin = _baseTitleOf(candidateSplit.latinSegment);
      final latinAlphaNum =
          latin.replaceAll(RegExp(r'[^a-z0-9]'), '');
      if (matches(queryBase, cjk) ||
          (latinAlphaNum.length >= 4 && matches(queryBase, latin))) {
        return true;
      }
    }
    for (final alias in aliases) {
      final aliasBase = _baseTitleOf(alias);
      if (matches(queryBase, aliasBase)) return true;
      final aliasSplit = MediaTitleSanitizer.splitMixedScriptTitle(aliasBase);
      if (aliasSplit != null) {
        final cjk = _baseTitleOf(aliasSplit.cjkSegment);
        final latin = _baseTitleOf(aliasSplit.latinSegment);
        final latinAlphaNum =
            latin.replaceAll(RegExp(r'[^a-z0-9]'), '');
        if (matches(queryBase, cjk) ||
            (latinAlphaNum.length >= 4 && matches(queryBase, latin))) {
          return true;
        }
      }
    }
    return false;
  }

  /// Searches anime candidates via `GET /api/v2/search/anime`.
  ///
  /// Without [server] every configured endpoint is queried in parallel and
  /// results are merged in configured endpoint order (same bangumiId on
  /// different servers stays distinct so binding can target the richer pool).
  /// The whole fan-out is bounded by [searchDeadline]; a slow or wedged
  /// endpoint can no longer add its own timeout on top of the others.
  ///
  /// [onPartialResults] is invoked once for each endpoint that produces
  /// results, as soon as that endpoint settles, so a fast local sidecar can be
  /// rendered without waiting for a wedged peer. Batches arrive in completion
  /// order (not configured order), so consumers must merge by
  /// `serverUrl` + `bangumiId` rather than index-align them. Each result is
  /// emitted at most once across batches and is also present exactly once in
  /// the returned list, whose order stays the configured endpoint order.
  /// Failed, skipped (circuit-open) and deadline-expired endpoints emit
  /// nothing. The callback runs synchronously on the event loop and must stay
  /// cheap; its exceptions are contained so UI errors cannot abort the fan-out.
  Future<List<DanmuAnimeSearchResult>> searchAnime(
    String keyword, {
    String? server,
    void Function(List<DanmuAnimeSearchResult> batch)? onPartialResults,
  }) async {
    final trimmed = keyword.trim();
    if (!isConfigured || trimmed.isEmpty) {
      return const <DanmuAnimeSearchResult>[];
    }
    final generation = _generation;
    final targets = server != null && server.trim().isNotEmpty
        ? <DanmuServer>[
            (url: _normalizeUrl(server), label: ''),
          ]
        : _servers;
    final startedAt = _clock();
    final outcomes = await Future.wait(
      targets.map((target) async {
        final budget = _remainingBudget(
          startedAt,
          searchDeadline,
          searchRequestTimeout,
        );
        final outcome = await _guarded(
          generation,
          target,
          budget,
          (timeout) => _searchAnimeOn(target, trimmed, timeout: timeout),
        );
        if (_isCurrent(generation)) {
          _emitBatch(target, outcome.value, onPartialResults);
        }
        return outcome;
      }),
    );
    if (!_isCurrent(generation)) return const <DanmuAnimeSearchResult>[];
    final out = <DanmuAnimeSearchResult>[];
    final seen = <String>{};
    for (var i = 0; i < targets.length; i++) {
      for (final result in outcomes[i].value ??
          const <DanmuAnimeSearchResult>[]) {
        final key = '${targets[i].url}|${result.bangumiId}';
        if (seen.add(key)) out.add(result);
      }
    }
    return out;
  }

  /// Emits one endpoint's deduped batch to [onBatch], if any.
  ///
  /// Kept next to [searchAnime] because the caller-owned callback must never
  /// be able to reject the fan-out future.
  void _emitBatch(
    DanmuServer server,
    List<DanmuAnimeSearchResult>? results,
    void Function(List<DanmuAnimeSearchResult> batch)? onBatch,
  ) {
    if (onBatch == null || results == null || results.isEmpty) return;
    final batch = <DanmuAnimeSearchResult>[];
    final seen = <String>{};
    for (final result in results) {
      if (seen.add('${server.url}|${result.bangumiId}')) batch.add(result);
    }
    if (batch.isEmpty) return;
    try {
      onBatch(List<DanmuAnimeSearchResult>.unmodifiable(batch));
    } catch (_) {
      // A broken UI callback must not cancel or fail the underlying search.
    }
  }

  Future<List<DanmuAnimeSearchResult>> _searchAnimeOn(
    DanmuServer server,
    String keyword, {
    required Duration timeout,
  }) async {
    final searchUri = Uri.parse(
      '${server.url}/api/v2/search/anime?keyword=${Uri.encodeQueryComponent(keyword)}',
    );
    final resp = await _client
        .get(searchUri, headers: _jsonGetHeaders)
        .timeout(timeout);
    if (resp.statusCode >= 500) {
      throw http.ClientException('HTTP ${resp.statusCode}', searchUri);
    }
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
        ? (url: _normalizeUrl(server), label: '')
        : (_servers.first);
    final outcome = await _guarded(
      _generation,
      target,
      episodeRequestTimeout,
      (timeout) => _fetchEpisodesOn(target, trimmed, timeout: timeout),
    );
    return outcome.value ?? const <DanmuEpisodeInfo>[];
  }

  Future<List<DanmuEpisodeInfo>> _fetchEpisodesOn(
    DanmuServer server,
    String bangumiId, {
    required Duration timeout,
  }) async {
    final bangumiUri = Uri.parse('${server.url}/api/v2/bangumi/$bangumiId');
    final resp = await _client
        .get(bangumiUri, headers: _jsonGetHeaders)
        .timeout(timeout);
    if (resp.statusCode >= 500) {
      throw http.ClientException('HTTP ${resp.statusCode}', bangumiUri);
    }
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
      final epTitle = (ep['episodeTitle'] as String? ?? '').trim();
      final parsedNum = MediaTitleSanitizer.parseEpisodeNumberFromLabel(
        epNumRaw,
        episodeTitle: epTitle,
      );
      list.add(
        DanmuEpisodeInfo(
          episodeId: epId,
          episodeTitle: epTitle.isEmpty
              ? '第${epNumRaw.isEmpty ? '?' : epNumRaw}话'
              : epTitle,
          episodeNumber: epNumRaw,
          parsedEpisodeNumber: parsedNum,
          durationMs: _parseBangumiId(ep['durationMs']),
        ),
      );
    }
    return list;
  }

  /// [timeoutOverride] lets a caller with an outer deadline (the C2 auto-load
/// coordinator) cap a single fetch below [commentRequestTimeout]; a null value
/// keeps the existing behaviour exactly.
  Future<List<DanmakuComment>> fetchCommentsByEpisodeId(
    int episodeId, {
    required String sourceId,
    String? server,
    Duration? timeoutOverride,
  }) async {
    if (!isConfigured) return const <DanmakuComment>[];
    final target = (url: (server != null && server.trim().isNotEmpty)
        ? _normalizeUrl(server)
        : _primary, label: '');
    final budget = (timeoutOverride != null &&
            timeoutOverride > Duration.zero &&
            timeoutOverride < commentRequestTimeout)
        ? timeoutOverride
        : commentRequestTimeout;
    final outcome = await _guarded(
      _generation,
      target,
      budget,
      (timeout) => _fetchCommentsOn(
        target,
        episodeId,
        sourceId: sourceId,
        timeout: timeout,
      ),
    );
    return outcome.value ?? const <DanmakuComment>[];
  }

  Future<List<DanmakuComment>> _fetchCommentsOn(
    DanmuServer server,
    int episodeId, {
    required String sourceId,
    required Duration timeout,
  }) async {
    final uri = Uri.parse(
      '${server.url}/api/v2/comment/$episodeId?withRelated=true&chConvert=1',
    );
    final resp =
        await _client.get(uri, headers: _jsonGetHeaders).timeout(timeout);
    if (resp.statusCode >= 500) {
      throw http.ClientException('HTTP ${resp.statusCode}', uri);
    }
    if (resp.statusCode != 200) return const <DanmakuComment>[];
    return DanmakuParser.parseJson(
      utf8.decode(resp.bodyBytes, allowMalformed: true),
      sourceId: sourceId,
    );
  }

  Future<void> _stopOwnedProcess() async {
    final process = _spawnedProcess;
    if (process == null) return;
    _spawnedProcess = null;
    unawaited(process.stdin.close().then<void>((_) {}, onError: (Object _) {}));
    try {
      await process.exitCode.timeout(const Duration(seconds: 3));
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode.timeout(
        const Duration(seconds: 2),
        onTimeout: () => -1,
      );
    }
  }

  /// Withdraw the current startup or reap this client's child. A listening
  /// endpoint discovered without an owned handle stays available to its owner.
  Future<void> stop() {
    _generation++;
    _breakers.clear();
    _idleTimer?.cancel();
    final stopping = _stopFuture;
    if (stopping != null) return stopping;
    final starting = _ensureFuture;
    if (starting == null && _spawnedProcess == null) {
      return Future<void>.value();
    }
    _setState(SidecarLifecycleState.stopped);
    return _stopFuture = Future.wait<void>([
      _stopOwnedProcess(),
      if (starting != null) starting.then<void>((_) {}),
    ]).then<void>((_) {}).whenComplete(() => _stopFuture = null);
  }

  Future<void> dispose() => _disposeFuture ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    _client.close();
    final stopping = stop();
    _setState(SidecarLifecycleState.stopped);
    await stopping;
    final sink = _logSink;
    _logSink = null;
    try {
      await sink?.close();
    } catch (_) {
      // Log mirroring is best-effort.
    }
    unawaited(_stateChanges.close());
  }
}
