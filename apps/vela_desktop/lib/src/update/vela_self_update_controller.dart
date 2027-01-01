import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../app/app_settings_store.dart';
import '../app/app_version.dart';
import '../app/release_update_check.dart';
import '../quality/enhancement_downloader.dart';
import '../quality/windows_proxy_resolver.dart';
import '../quality/vela_http_client_factory.dart';
import '../startup/startup_env_probe.dart';
import 'installer_update_state.dart';
import 'update_route_sampling.dart';
import 'windows_update_handoff.dart';

/// One shared channel and verified payload for settings and workspace notices.
class VelaSelfUpdateController {
  VelaSelfUpdateController({
    required this._settings,
    ReleaseUpdateChecker? checker,
    String currentVersion = kAppVersion,
    WindowsUpdateHandoff? windows,
    WindowsProxyResolver? proxyResolver,
    EnhancementDownloader Function(String cacheDir)? downloader,
    this._shutdownPlayback,
    this.beforeShutdown,
    void Function()? exitApplication,
  }) : _checker = checker ?? ReleaseUpdateChecker(
         currentVersion: currentVersion,
         sources: () => _settings.downloadSourcePreferences,
         proxyResolver: proxyResolver,
       ),
       _ownsChecker = checker == null,
       _windows = windows ?? WindowsUpdateHandoff(),
       _proxyResolver = proxyResolver ?? WindowsProxyResolver(),
       _downloader = downloader ?? ((path) => EnhancementDownloader(cacheDir: path)),
       _exitApplication = exitApplication ?? (() => exit(0));

  final AppSettingsStore _settings;
  ValueListenable<AppRuntimePreferences> get runtimePreferences =>
      _settings.runtimePreferencesListenable;

  Future<void> setDownloadSource(DownloadSourcePreferences value) =>
      _settings.setDownloadSourcePreferences(value);
  final ReleaseUpdateChecker _checker;
  final bool _ownsChecker;
  final WindowsUpdateHandoff _windows;
  final WindowsProxyResolver _proxyResolver;
  final EnhancementDownloader Function(String cacheDir) _downloader;
  final Future<void> Function()? _shutdownPlayback;
  final void Function() _exitApplication;

  /// The shell can register and await release of its thumbnail worker here.
  Future<void> Function()? beforeShutdown;

  late final _installerState = InstallerUpdateState(_windows.updates);
  final _installerFailure = ValueNotifier<InstallerUpdateFailure?>(null);

  /// Available after [load]. Call [readInstallerFailure] to refresh after a
  /// detached installer finishes while this app is open.
  InstallerUpdateFailure? get installerFailure => _installerFailure.value;
  ValueListenable<InstallerUpdateFailure?> get installerFailureListenable =>
      _installerFailure;

  Future<InstallerUpdateFailure?> readInstallerFailure() async {
    final failure = await _installerState.read();
    if (!_disposed) _installerFailure.value = failure;
    return failure;
  }

  final _channel = ValueNotifier(UpdateChannel.stable);
  final _progress = ValueNotifier(
    const UpdateProgressSnapshot(phase: UpdatePhase.idle),
  );
  ValueListenable<UpdateChannel> get channel => _channel;
  ValueListenable<UpdateProgressSnapshot> get progress => _progress;

  VelaReleaseInfo? _release;
  VelaReleaseInfo? get release => _release;

  Directory? _work;
  String? _payloadPath;
  DownloadCancelToken? _cancelToken;
  Future<void> Function()? _retry;
  Future<void>? _loading;
  bool _running = false;
  bool _ordinaryDownload = false;
  bool get canPause => _ordinaryDownload && _cancelToken?.isInterrupted == false &&
      _progress.value.phase == UpdatePhase.downloading;
  bool _disposed = false;
  bool _handedOff = false;
  bool _retainWorkspace = false;

  Future<void> load() => _loading ??= _load();

  Future<void> _load() async {
    await _settings.load();
    await readInstallerFailure();
    if (!_disposed) _channel.value = _settings.updateChannel;
  }

  Future<void> setChannel(UpdateChannel value) => _run(
    retry: () => setChannel(value),
    action: () async {
      await load();
      await _settings.setUpdateChannel(value);
      if (_disposed) return;
      _channel.value = value;
      _release = null;
      await _releaseWorkspace();
      _emit(const UpdateProgressSnapshot(phase: UpdatePhase.idle));
    },
  );

  Future<void> check() => _run(
    retry: check,
    action: () async {
      final token = _cancelToken = DownloadCancelToken();
      token.addListener(_checker.cancel);
      _emit(const UpdateProgressSnapshot(phase: UpdatePhase.checking));
      _release = null;
      await _releaseWorkspace();
      await load();
      _checkCancelled(token);
      final release = await _checker.checkChannel(_channel.value);
      _checkCancelled(token);
      _release = release;
      _emit(UpdateProgressSnapshot(
        phase: _release == null ? UpdatePhase.upToDate : UpdatePhase.available,
        targetVersion: _release?.tagName,
        origin: _release == null ? null : UpdatePackageOrigin.remoteRelease,
      ));
    },
  );

  /// Only a user gesture on this particular remote release grants permission
  /// to install. A manual import, a failed check or a stale click cannot do so.
  Future<void> updateNow({required bool Function() mayRestart}) async {
    final release = _release;
    final state = _progress.value;
    if (_running || _disposed || release == null || !mayRestart() ||
        state.origin != UpdatePackageOrigin.remoteRelease ||
        state.targetVersion != release.tagName) {
      return;
    }
    if (state.phase == UpdatePhase.available) await download();
    final ready = _progress.value;
    if (_disposed || !identical(release, _release) ||
        ready.phase != UpdatePhase.readyToApply ||
        ready.origin != UpdatePackageOrigin.remoteRelease ||
        ready.targetVersion != release.tagName || ready.expectedSha256 == null ||
        ready.actualSha256 != ready.expectedSha256 || !mayRestart()) {
      return;
    }
    await apply(mayRestart: mayRestart);
  }

  Future<void> download() {
    final selected = _release;
    if (selected == null) return Future<void>.value();
    return _run(retry: download, action: () => _downloadRelease(selected));
  }

  Future<void> _downloadRelease(VelaReleaseInfo selected, {bool recovery = false}) async {
    _ordinaryDownload = !recovery;
    final token = _cancelToken = DownloadCancelToken();
    final source = _settings.downloadSourcePreferences;
    _emit(UpdateProgressSnapshot(
      phase: UpdatePhase.downloading, downloadStep: UpdateDownloadStep.manifest,
      targetVersion: selected.tagName,
      origin: UpdatePackageOrigin.remoteRelease,
    ));
    _checkCancelled(token);
    await _releaseWorkspace();
    _checkCancelled(token);
    final mode = await _windows.detectMode();
    _checkCancelled(token);
    final manifest = selected.checksums;
    if (manifest == null) throw const _UpdateFailure('missingChecksums', '发布版本缺少 SHA256SUMS.txt');
    final asset = selected.packageFor(mode);
    if (asset == null) {
      throw _UpdateFailure(
        'missingPackage',
        mode == UpdateInstallMode.installer
            ? '发布版本缺少 .exe 安装包'
            : '发布版本缺少 .zip 便携包',
      );
    }
    _emit(_progress.value.copyWith(installMode: mode, totalBytes: asset.size));
    _checkCancelled(token);
    final proxy = await _proxyResolver.resolveFromSettings();
    _checkCancelled(token);
    final checksumText = await _downloader(_windows.updates.path).readChecksums(
      manifest.url, proxy: proxy, cancelToken: token,
      sources: source, asset: asset.name,
      manifestDigest: manifest.sha256,
      packageDigest: asset.sha256,
    );
    _checkCancelled(token);
    final expected = Sha256SumsParser.lookup(Sha256SumsParser.parse(checksumText), asset.name);
    if (expected == null) throw const _UpdateFailure('missingDigest', 'SHA256SUMS.txt 未包含所选更新包');
    _emit(_progress.value.copyWith(expectedSha256: expected));
    _checkCancelled(token);
    final work = await _newWorkspace();
    _checkCancelled(token);
    final cache = await _windows.openDownloadCache(expected);
    _checkCancelled(token);
    final name = mode == UpdateInstallMode.installer ? 'update.exe' : 'update.zip';
    final lock = await File(p.join(cache.path, 'download.lock')).open(mode: FileMode.append);
    final String payload;
    try {
      _checkCancelled(token);
      await lock.lock();
      _checkCancelled(token);
      final routes = DownloadMirrorRouter.buildCandidateUris(asset.url, source);
      var listening = true;
      bool active() => listening && _active(token);
      token.routePreferences = source;
      token.onRoute = (notice) {
        if (active()) _emit(projectUpdateRoute(_progress.value, notice));
      };
      final verified = await _downloader(cache.path).downloadFile(
        uri: asset.url, candidateUris: routes,
        onSourceResolved: (hit) {
          if (active()) _emit(_progress.value.copyWith(source: hit));
        },
        fileName: name, sizeBytes: asset.size, sha256Hex: expected,
        proxy: proxy, cancelToken: token,
        onProgress: ({required receivedBytes, required totalBytes, required speedBytesPerSec, required resumed}) {
          if (!active()) return;
          final verifiedCache = _progress.value.phase == UpdatePhase.verifying && receivedBytes == totalBytes;
          _emit(_progress.value.copyWith(
            phase: verifiedCache ? UpdatePhase.verifying : UpdatePhase.downloading,
            downloadStep: UpdateDownloadStep.transfer,
            receivedBytes: receivedBytes,
            totalBytes: totalBytes,
            bytesPerSecond: speedBytesPerSec,
          ));
        },
        onVerifying: () {
          if (active()) _phase(UpdatePhase.verifying);
        },
      ).whenComplete(() { listening = false; });
      _checkCancelled(token);
      payload = (await File(verified).copy(p.join(work.path, name))).path;
      _checkCancelled(token);
      _phase(UpdatePhase.verifying);
      _checkCancelled(token);
      final copy = File(payload);
      if (await copy.length() != asset.size ||
          (await sha256.bind(copy.openRead().map((chunk) {
            _checkCancelled(token);
            return chunk;
          })).first).toString() != expected) {
        throw const _UpdateFailure('digestMismatch', '更新包本地校验失败');
      }
    } finally {
      token.onRoute = null;
      try {
        await lock.close();
      } catch (_) {
        _ordinaryDownload = false;
        rethrow;
      }
    }
    _checkCancelled(token);
    _emit(_progress.value.copyWith(actualSha256: expected));
    await _preparePayload(File(payload), work, mode, token);
  }

  Future<void> importPackage(String sourcePath) => _run(
    retry: () => importPackage(sourcePath),
    action: () async {
      final token = _cancelToken = DownloadCancelToken();
      _emit(const UpdateProgressSnapshot(
        phase: UpdatePhase.verifying, origin: UpdatePackageOrigin.localImport,
      ));
      _checkCancelled(token);
      await _releaseWorkspace();
      final mode = switch (p.extension(sourcePath).toLowerCase()) {
        '.exe' => UpdateInstallMode.installer,
        '.zip' => UpdateInstallMode.portable,
        _ => throw const _UpdateFailure('packageType', '请选择 .exe 安装包或 .zip 便携包'),
      };
      if (await _windows.detectMode() != mode) {
        throw const _UpdateFailure(
          'modeMismatch', '更新包与当前运行形态不符。安装版使用 .exe，便携版使用 .zip。',
        );
      }
      final source = File(sourcePath);
      final sums = File(p.join(source.parent.path, 'SHA256SUMS.txt'));
      final expected = await sums.exists()
          ? Sha256SumsParser.lookup(
              Sha256SumsParser.parse(await _readLocalChecksums(sums)),
              p.basename(source.path),
            )
          : null;
      if (expected == null) {
        throw const _UpdateFailure(
          'missingDigest', '请将包含此更新包校验值的官方 SHA256SUMS.txt 放在更新包同目录后重试。',
        );
      }
      final size = await source.length();
      if (size == 0) throw const FormatException('更新包为空');
      _emit(_progress.value.copyWith(
        installMode: mode, expectedSha256: expected, totalBytes: size,
      ));
      final work = await _newWorkspace();
      final payload = File(p.join(work.path, 'update${p.extension(sourcePath).toLowerCase()}'));
      final out = await payload.open(mode: FileMode.write);
      final Digest digest;
      try {
        digest = await sha256.bind(source.openRead().asyncMap((chunk) async {
          _checkCancelled(token);
          await out.writeFrom(chunk);
          return chunk;
        })).first;
        await out.flush();
      } finally {
        await out.close();
      }
      _checkCancelled(token);
      final actual = digest.toString();
      _emit(_progress.value.copyWith(
        receivedBytes: await payload.length(), actualSha256: actual,
      ));
      if (actual != expected) {
        throw const _UpdateFailure('digestMismatch', '本地包 SHA-256 与旁侧校验清单不一致');
      }
      await _preparePayload(payload, work, mode, token);
    },
  );

  Future<String> _readLocalChecksums(File file) async {
    const limit = 256 * 1024;
    final bytes = <int>[];
    await for (final chunk in file.openRead()) {
      if (chunk.length > limit - bytes.length) {
        throw const FormatException('SHA256SUMS.txt 体积超过限制');
      }
      bytes.addAll(chunk);
    }
    return utf8.decode(bytes);
  }

  Future<void> _preparePayload(
    File payload,
    Directory work,
    UpdateInstallMode mode,
    DownloadCancelToken token,
  ) async {
    _checkCancelled(token);
    if (mode == UpdateInstallMode.portable) {
      _phase(UpdatePhase.staging);
      _checkCancelled(token);
      await _windows.stageZip(payload, work);
    }
    _checkCancelled(token);
    _payloadPath = payload.path;
    _phase(UpdatePhase.readyToApply);
  }

  void pause() {
    if (canPause) _cancelToken!.pause();
  }

  Future<void> resume() async {
    if (_disposed || _running) return;
    final state = _progress.value;
    if (state.phase == UpdatePhase.paused && state.targetVersion == _release?.tagName &&
        state.origin == UpdatePackageOrigin.remoteRelease &&
        _channel.value == _settings.updateChannel) {
      await download();
    }
  }

  void cancel() {
    _cancelToken?.cancel();
    if (_disposed || _running || _progress.value.phase != UpdatePhase.paused) return;
    _emit(_progress.value.copyWith(
      phase: UpdatePhase.failed, errorCode: 'cancelled', errorMessage: '更新已取消',
    ));
  }
  Future<void> retry() => _retry?.call() ?? Future<void>.value();

  Future<void> apply({bool Function()? mayRestart}) {
    if (_progress.value.errorCode == 'installPermissionDenied') {
      return Future<void>.value();
    }
    return _apply(mayRestart: mayRestart);
  }

  Future<void> applyElevated(UpdateProgressSnapshot attempt) {
    if (_disposed || _running || _handedOff || !identical(attempt, _progress.value) ||
        attempt.phase != UpdatePhase.failed ||
        attempt.errorCode != 'installPermissionDenied' ||
        attempt.installMode != UpdateInstallMode.installer) {
      return Future<void>.value();
    }
    // A local SHA256SUMS file alone cannot establish publisher identity.
    if (!_verifiedInstaller(attempt)) {
      _emit(attempt.copyWith(
        errorCode: 'installUacUnavailable',
        errorMessage: '无法确认安装包的官方来源，请重新检查更新并下载官方安装包。',
        canRetry: false,
      ));
      return Future<void>.value();
    }
    return _apply(elevated: true);
  }

  bool _verifiedInstaller(UpdateProgressSnapshot attempt) {
    final release = _release;
    final expected = attempt.expectedSha256;
    return attempt.origin == UpdatePackageOrigin.remoteRelease &&
        attempt.installMode == UpdateInstallMode.installer &&
        release != null && release.tagName == attempt.targetVersion &&
        release.installer != null && expected != null &&
        expected == attempt.actualSha256 &&
        (release.installer!.sha256 == expected || release.checksums?.sha256 != null);
  }

  // A detached result is a hint only. Never reuse its executable or plan.
  Future<void> recoverInstallation(InstallerUpdateFailure failure) async {
    if (!failure.permissionDenied || !identical(failure, installerFailure)) return;
    await _run(
      retry: () => recoverInstallation(failure),
      action: () async {
        _windows.requireNormalToken();
        final token = _cancelToken = DownloadCancelToken();
        token.addListener(_checker.cancel);
        _release = null;
        _emit(const UpdateProgressSnapshot(phase: UpdatePhase.checking));
        await _releaseWorkspace();
        await load();
        _checkCancelled(token);
        final release = await _checker.checkChannel(_channel.value);
        _checkCancelled(token);
        if (release == null || release.installer == null ||
            await _windows.detectMode() != UpdateInstallMode.installer) {
          throw const _UpdateFailure('installUacUnavailable', '未找到适用于当前安装目录的官方更新');
        }
        _checkCancelled(token);
        _release = release;
        await _downloadRelease(release, recovery: true);
        _checkCancelled(_cancelToken!);
        final ready = _progress.value;
        if (!_verifiedInstaller(ready)) {
          throw const _UpdateFailure('installUacUnavailable', '无法确认安装包的官方来源');
        }
        _phase(UpdatePhase.verifying);
        _checkCancelled(_cancelToken!);
        await _windows.prepare(
          mode: UpdateInstallMode.installer, work: _work!, payloadPath: _payloadPath!,
          expectedSha256: ready.expectedSha256!, elevated: true,
        );
        _checkCancelled(_cancelToken!);
        // Require a separate click. applyElevated revalidates before shutdown.
        _retry = null;
        _emit(ready.copyWith(
          phase: UpdatePhase.failed,
          errorCode: 'installPermissionDenied',
          errorMessage: '已重新验证官方安装包和当前目录，请确认是否以管理员权限安装。',
          canRetry: false,
        ));
      },
    );
  }

  Future<void> _apply({bool Function()? mayRestart, bool elevated = false}) {
    final work = _work;
    final payload = _payloadPath;
    final snapshot = _progress.value;
    final shutdown = _shutdownPlayback;
    if (work == null || payload == null) {
      return Future<void>.value();
    }
    return _run(
      retry: () => apply(mayRestart: mayRestart),
      action: () async {
        _windows.requireNormalToken();
        final digest = snapshot.expectedSha256;
        if (digest == null) {
          throw const _UpdateFailure('missingDigest', '应用更新前必须提供包含此更新包的 SHA256SUMS.txt');
        }
        if (shutdown == null) {
          throw const _UpdateFailure('unavailable', '当前会话无法执行应用内安装');
        }
        final mode = snapshot.installMode!;
        final installer = mode == UpdateInstallMode.installer;
        final token = _cancelToken = DownloadCancelToken();
        _phase(UpdatePhase.applying);
        if (installer) {
          await _installerState.begin(work);
          _retainWorkspace = true;
          _installerFailure.value = null;
        }
        try {
          final plan = await _windows.prepare(
            mode: mode, work: work, payloadPath: payload, expectedSha256: digest,
            elevated: elevated,
          );
          bool shouldDefer() {
            if (mayRestart == null || mayRestart()) return false;
            _retainWorkspace = false;
            _emit(snapshot);
            return true;
          }
          if (_disposed || shouldDefer()) return;
          _checkCancelled(token);
          await beforeShutdown?.call();
          if (_disposed || shouldDefer()) return;
          _checkCancelled(token);
          await shutdown().timeout(const Duration(seconds: 25));
          if (_disposed) return;
          await _windows.start(plan);
        } catch (error) {
          if (installer) {
            final (_, message) = _describeFailure(error);
            await _installerState.fail(work, message);
            await readInstallerFailure();
          }
          rethrow;
        }
        _handedOff = true;
        _exitApplication();
      },
    );
  }

  Future<void> _run({
    required Future<void> Function() action,
    required Future<void> Function() retry,
  }) async {
    if (_running || _disposed || _handedOff) return;
    _running = true;
    _retry = retry;
    var paused = false;
    try {
      await action();
    } catch (error) {
      final clean = _payloadPath == null && await _releaseWorkspace();
      final cancelled = _cancelToken?.isCancelled ?? false;
      if (clean && _ordinaryDownload && _cancelToken?.isPaused == true && !cancelled) {
        paused = true;
        _retry = null;
        return;
      }
      final (code, message) = _describeFailure(error);
      final canRetry = code != 'installPermissionDenied' &&
          code != 'playerElevated' && code != 'tokenUnknown' &&
          code != 'installUacUnavailable' && code != 'installUacCancelled' &&
          code != 'installUnsafeTarget' && code != 'installTargetChanged' &&
          code != 'protected' && code != 'installProbeCleanupFailed';
      if (!canRetry) _retry = null;
      _emit(_progress.value.copyWith(
        phase: UpdatePhase.failed, bytesPerSecond: null, source: null,
        errorCode: cancelled ? 'cancelled' : code,
        errorMessage: cancelled ? '更新已取消，可以重试' : message,
        canRetry: canRetry,
      ));
    } finally {
      _cancelToken = null;
      _ordinaryDownload = false;
      _running = false;
      if (paused) {
        _emit(_progress.value.copyWith(phase: UpdatePhase.paused, source: null, bytesPerSecond: null));
      }
      if (_disposed && !_handedOff) await _releaseWorkspace();
    }
  }

  static (String, String) _describeFailure(Object error) {
    final (code, message) = switch (error) {
      InstallerPreflightFailure() => installerIssue(error.reason) ??
          ('installProbeFailed', '无法确认安装目录可写'),
      _UpdateFailure() => (error.code, error.message),
      EnhancementInstallerException() => (
        error.errorCode.name,
        switch (error.errorCode) {
          EnhancementDownloadErrorCode.proxyError => '无法连接代理，请检查代理设置或切换到直连',
          EnhancementDownloadErrorCode.timeout => '下载超时，请检查网络后重试',
          EnhancementDownloadErrorCode.digestMismatch ||
          EnhancementDownloadErrorCode.sizeMismatch => '更新包或清单校验失败，已停止安装，请重新下载',
          EnhancementDownloadErrorCode.insufficientDiskSpace => '磁盘空间不足，请清理后重试',
          _ => '无法下载更新包，请检查网络或更换下载源',
        },
      ),
      ProxyUnavailable() => ('proxyUnavailable', '代理无法连接，请启动代理服务或更改网络设置'),
      ReleaseLookupFailure(:final cause) when cause is TimeoutException => (
        'timeout',
        '更新服务器响应超时，请检查网络后重试',
      ),
      ReleaseLookupFailure(:final cause) when cause is FormatException => (
        'invalidRelease',
        '版本信息异常，请稍后重新检查',
      ),
      ReleaseLookupFailure(cause: HttpException(message: 'HTTP 429')) => (
        'rateLimit',
        '检查更新过于频繁，请稍后重试',
      ),
      ReleaseLookupFailure(
        cause: HttpException(message: 'HTTP 403'),
        mirrors: false,
      ) =>
        ('forbidden', '更新服务拒绝访问，请稍后重试或开启自动镜像'),
      ReleaseLookupFailure(mirrors: true) => (
        'mirrorsUnavailable',
        '更新镜像和官方源均不可用，请检查网络或稍后重试',
      ),
      ReleaseLookupFailure() ||
      SocketException() ||
      http.ClientException() => ('unreachable', '无法连接更新服务，请检查网络或切换代理'),
      HttpException() => ('manifestUnavailable', '无法获取更新校验信息，请检查网络后重试'),
      FormatException() => ('invalidUpdate', '更新信息格式异常，请重新获取版本或校验文件'),
      TimeoutException() => ('timeout', '更新操作超时，请检查网络后重试'),
      FileSystemException() => ('updateFailed', '无法访问更新文件，请检查磁盘空间和文件权限'),
      _ => ('updateFailed', '暂时无法完成更新，请稍后重试或导入本地安装包'),
    };
    return (code, StartupDiagnosticsSummary.redact(message));
  }

  Future<Directory> _newWorkspace() async {
    final updates = await _windows.openWorkspaceRoot();
    return _work = await updates.createTemp('work-');
  }

  Future<bool> _releaseWorkspace() async {
    final work = _work;
    final retain = _retainWorkspace;
    _work = null;
    _retainWorkspace = false;
    _payloadPath = null;
    if (work == null || retain) return true;
    try {
      await work.delete(recursive: true);
      return true;
    } on FileSystemException {
      return false; // A locked private workspace cannot count as paused.
    }
  }

  bool _active(DownloadCancelToken token) =>
      !_disposed && identical(token, _cancelToken) && !token.isInterrupted;

  void _checkCancelled(DownloadCancelToken token) {
    if (!_active(token)) throw const _UpdateFailure('cancelled', '更新已取消');
  }

  void _phase(UpdatePhase phase) => _emit(_progress.value.copyWith(
    phase: phase, errorCode: null, errorMessage: null, canRetry: false,
  ));

  void _emit(UpdateProgressSnapshot value) {
    if (_disposed) return;
    _progress.value = value.phase == UpdatePhase.downloading || value.bytesPerSecond == null
        ? value : value.copyWith(bytesPerSecond: null);
  }

  void dispose() {
    _disposed = true;
    _cancelToken?.cancel();
    if (!_running && !_handedOff) unawaited(_releaseWorkspace());
    if (_ownsChecker) _checker.close();
    _channel.dispose();
    _progress.dispose();
    _installerFailure.dispose();
  }
}

class _UpdateFailure implements Exception {
  const _UpdateFailure(this.code, this.message);
  final String code;
  final String message;
}
