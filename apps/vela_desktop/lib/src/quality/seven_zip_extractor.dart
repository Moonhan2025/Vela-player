import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import 'download_cancel_token.dart';

export 'download_cancel_token.dart';

/// Result of probing for a supported 7-Zip extractor executable.
@immutable
class ArchiveExtractorProbe {
  const ArchiveExtractorProbe({
    required this.available,
    this.executablePath = '',
    this.sourceLabel = '',
    this.error,
  });

  final bool available;
  final String executablePath;
  final String sourceLabel;
  final String? error;
}

/// Metadata for one entry returned by `7zr.exe l -slt`.
@immutable
class ArchiveEntryInfo {
  const ArchiveEntryInfo({
    required this.path,
    this.isDirectory = false,
    this.attributes = '',
    this.symbolicLink = '',
    this.hardLink = '',
    this.mode = '',
  });

  final String path;
  final bool isDirectory;
  final String attributes;
  final String symbolicLink;
  final String hardLink;
  final String mode;

  /// True when the entry is a Windows reparse point/symlink (`Attributes`
  /// contains `L`), POSIX symlink (`Mode` starts with `l`), or declares a
  /// non-empty `Symbolic Link` / `Hard Link`.
  bool get isLink =>
      attributes.toUpperCase().contains('L') ||
      symbolicLink.trim().isNotEmpty ||
      hardLink.trim().isNotEmpty ||
      mode.trim().toLowerCase().startsWith('l');
}

/// Abstraction over safe 7z listing and extraction (injectable for unit tests).
abstract interface class ArchiveExtractor {
  Future<ArchiveExtractorProbe> probe();

  Future<List<ArchiveEntryInfo>> listEntries(String archivePath);

  Future<void> extract({
    required String archivePath,
    required String destinationDir,
    required void Function(double fraction) onProgress,
    required DownloadCancelToken cancelToken,
  });
}

/// Scheme 1A 7-Zip extractor:
/// 1. `<appExeDir>/tools/7zr.exe` (bundled production path);
/// 2. `VELA_7ZR_BIN` environment override;
/// 3. System `7z.exe` / `7zr.exe` on `PATH` or `%ProgramFiles%\7-Zip\`.
///
/// Always validates archive entries via `l -slt` before extraction to reject
/// Zip-Slip paths and symlinks/hardlinks.
class SevenZipArchiveExtractor implements ArchiveExtractor {
  SevenZipArchiveExtractor({
    this.appExeDirOverride,
    this.environmentOverride,
  });

  final String? appExeDirOverride;
  final Map<String, String>? environmentOverride;

  static final RegExp _percentPattern = RegExp(r'(\d{1,3})%');

  @override
  Future<ArchiveExtractorProbe> probe() async {
    final env = environmentOverride ?? Platform.environment;

    // 1. Bundled <appExeDir>/tools/7zr.exe
    final exeDir = _resolveAppExeDir();
    if (exeDir != null && exeDir.isNotEmpty) {
      final bundled = p.join(exeDir, 'tools', '7zr.exe');
      if (await File(bundled).exists()) {
        return ArchiveExtractorProbe(
          available: true,
          executablePath: bundled,
          sourceLabel: '内置 7zr.exe',
        );
      }
    }

    // 2. VELA_7ZR_BIN environment variable
    final envBin = _readEnv(env, 'VELA_7ZR_BIN');
    if (envBin != null && await File(envBin).exists()) {
      return ArchiveExtractorProbe(
        available: true,
        executablePath: envBin,
        sourceLabel: 'VELA_7ZR_BIN',
      );
    }

    // 3. System 7z.exe / 7zr.exe via PATH and %ProgramFiles%\7-Zip
    final pathRaw = _readEnv(env, 'PATH') ?? '';
    final pathSeparator = Platform.isWindows ? ';' : ':';
    final candidates = <String>[];
    for (final dir in pathRaw.split(pathSeparator)) {
      final trimmed = dir.trim();
      if (trimmed.isEmpty) continue;
      candidates.add(p.join(trimmed, '7z.exe'));
      candidates.add(p.join(trimmed, '7zr.exe'));
      if (!Platform.isWindows) {
        candidates.add(p.join(trimmed, '7z'));
        candidates.add(p.join(trimmed, '7zr'));
      }
    }
    for (final pfKey in const <String>['ProgramFiles', 'ProgramFiles(x86)']) {
      final pf = _readEnv(env, pfKey);
      if (pf != null) {
        candidates.add(p.join(pf, '7-Zip', '7z.exe'));
        candidates.add(p.join(pf, '7-Zip', '7zr.exe'));
      }
    }

    for (final candidate in candidates) {
      try {
        if (await File(candidate).exists()) {
          return ArchiveExtractorProbe(
            available: true,
            executablePath: candidate,
            sourceLabel: '系统 ${p.basename(candidate)}',
          );
        }
      } catch (_) {
        // Ignore inaccessible PATH directories.
      }
    }

    return const ArchiveExtractorProbe(
      available: false,
      error: '未找到 7zr.exe 或系统 7-Zip（请确认安装包内 tools/7zr.exe 完整或安装 7-Zip）',
    );
  }

  @override
  Future<List<ArchiveEntryInfo>> listEntries(String archivePath) async {
    final probed = await probe();
    if (!probed.available) {
      throw EnhancementInstallerException(
        EnhancementDownloadErrorCode.extractorMissing,
        probed.error ?? '未找到 7zr.exe 解压器',
      );
    }

    final result = await Process.run(
      probed.executablePath,
      <String>['l', '-slt', archivePath],
      runInShell: false,
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    if (result.exitCode != 0) {
      final err = '${result.stderr}'.trim();
      throw EnhancementInstallerException(
        EnhancementDownloadErrorCode.extractionFailed,
        err.isEmpty ? '读取压缩包索引失败 (exit=${result.exitCode})' : err,
      );
    }
    return parseSltOutput('${result.stdout}');
  }

  @override
  Future<void> extract({
    required String archivePath,
    required String destinationDir,
    required void Function(double fraction) onProgress,
    required DownloadCancelToken cancelToken,
  }) async {
    if (cancelToken.isInterrupted) {
      throw EnhancementInstallerException(
        EnhancementDownloadErrorCode.cancelled,
        cancelToken.isPaused ? '任务已暂停' : '任务已取消',
        isPause: cancelToken.isPaused,
      );
    }

    final probed = await probe();
    if (!probed.available) {
      throw EnhancementInstallerException(
        EnhancementDownloadErrorCode.extractorMissing,
        probed.error ?? '未找到 7zr.exe 解压器',
      );
    }

    // Mandatory Zip-Slip & Symlink Pre-Check before extraction.
    final entries = await listEntries(archivePath);
    for (final entry in entries) {
      if (entry.isLink) {
        throw EnhancementInstallerException(
          EnhancementDownloadErrorCode.unsafeArchivePath,
          '拒绝包含符号链接/硬链接的归档条目: ${entry.path}',
        );
      }
      if (!EnhancementDownloadPolicy.isSafeArchiveRelativePath(entry.path)) {
        throw EnhancementInstallerException(
          EnhancementDownloadErrorCode.unsafeArchivePath,
          '检测到不安全的归档路径: ${entry.path}',
        );
      }
    }

    if (cancelToken.isInterrupted) {
      throw EnhancementInstallerException(
        EnhancementDownloadErrorCode.cancelled,
        cancelToken.isPaused ? '任务已暂停' : '任务已取消',
        isPause: cancelToken.isPaused,
      );
    }

    await Directory(destinationDir).create(recursive: true);

    final process = await Process.start(
      probed.executablePath,
      <String>[
        'x',
        archivePath,
        '-o$destinationDir',
        '-y',
        '-bsp1',
        '-bb0',
      ],
      runInShell: false,
    );

    void onStop() {
      try {
        process.kill();
      } catch (_) {}
    }

    cancelToken.addListener(onStop);
    var lastFraction = 0.0;
    final stderrBuffer = StringBuffer();

    try {
      final stdoutDone = process.stdout
          .transform(const Utf8Decoder(allowMalformed: true))
          .listen((chunk) {
            final parsed = parseProgressPercentage(chunk);
            if (parsed != null && parsed > lastFraction) {
              lastFraction = parsed;
              onProgress(lastFraction);
            }
          })
          .asFuture<void>();

      final stderrDone = process.stderr
          .transform(const Utf8Decoder(allowMalformed: true))
          .listen((chunk) {
            if (stderrBuffer.length < 4096) {
              stderrBuffer.write(chunk);
            }
          })
          .asFuture<void>();

      final exitCode = await process.exitCode;
      await Future.wait(<Future<void>>[stdoutDone, stderrDone]);

      if (cancelToken.isInterrupted) {
        throw EnhancementInstallerException(
          EnhancementDownloadErrorCode.cancelled,
          cancelToken.isPaused ? '任务已暂停' : '任务已取消',
          isPause: cancelToken.isPaused,
        );
      }

      if (exitCode != 0) {
        final detail = stderrBuffer.toString().trim();
        throw EnhancementInstallerException(
          EnhancementDownloadErrorCode.extractionFailed,
          detail.isEmpty ? '7z 解压失败 (exit=$exitCode)' : detail,
        );
      }

      if (lastFraction < 1.0) {
        onProgress(1.0);
      }
    } finally {
      cancelToken.removeListener(onStop);
    }
  }

  /// Parses `7zr l -slt` stdout into [ArchiveEntryInfo] items (ignoring the
  /// archive metadata header before the `----------` separator).
  static List<ArchiveEntryInfo> parseSltOutput(String stdoutText) {
    final entries = <ArchiveEntryInfo>[];
    var inEntries = false;
    final current = <String, String>{};

    void flushBlock() {
      if (current.isEmpty) return;
      final path = (current['path'] ?? '').trim();
      if (path.isNotEmpty) {
        final folderFlag = (current['folder'] ?? '').trim();
        final attributes = (current['attributes'] ?? '').trim();
        entries.add(
          ArchiveEntryInfo(
            path: path,
            isDirectory:
                folderFlag == '+' || attributes.toUpperCase().contains('D'),
            attributes: attributes,
            symbolicLink: (current['symbolic link'] ?? '').trim(),
            hardLink: (current['hard link'] ?? '').trim(),
            mode: (current['mode'] ?? '').trim(),
          ),
        );
      }
      current.clear();
    }

    for (final rawLine in stdoutText.split(RegExp(r'\r?\n'))) {
      final line = rawLine.trim();
      if (!inEntries) {
        if (line.startsWith('----------')) {
          inEntries = true;
        }
        continue;
      }
      if (line.isEmpty) {
        flushBlock();
        continue;
      }
      final eq = line.indexOf('=');
      if (eq <= 0) continue;
      final key = line.substring(0, eq).trim().toLowerCase();
      final value = line.substring(eq + 1).trim();
      current[key] = value;
    }
    flushBlock();
    return List<ArchiveEntryInfo>.unmodifiable(entries);
  }

  /// Extracts the highest `0..100` percentage fraction from a `-bsp1` stdout chunk.
  static double? parseProgressPercentage(String chunk) {
    double? best;
    for (final match in _percentPattern.allMatches(chunk)) {
      final value = int.tryParse(match.group(1)!);
      if (value == null) continue;
      final clamped = (value / 100.0).clamp(0.0, 1.0);
      if (best == null || clamped > best) {
        best = clamped;
      }
    }
    return best;
  }

  String? _resolveAppExeDir() {
    if (appExeDirOverride != null) {
      return appExeDirOverride;
    }
    try {
      return File(Platform.resolvedExecutable).parent.path;
    } catch (_) {
      return null;
    }
  }

  static String? _readEnv(Map<String, String> env, String key) {
    final direct = env[key]?.trim();
    if (direct != null && direct.isNotEmpty) {
      return direct;
    }
    final lower = key.toLowerCase();
    for (final entry in env.entries) {
      if (entry.key.toLowerCase() == lower && entry.value.trim().isNotEmpty) {
        return entry.value.trim();
      }
    }
    return null;
  }
}
