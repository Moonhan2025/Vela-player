import 'dart:io';

import 'package:path/path.dart' as p;

import '../config/versioned_file_store.dart';
import '../startup/startup_env_probe.dart';

/// Only known helper outcomes may become user-facing installation actions.
(String, String)? installerIssue(String reason) => switch (reason) {
  'playerElevated' => ('playerElevated', '当前 Vela 以管理员身份运行，请以普通用户权限重新启动后再执行自动更新'),
  'tokenUnknown' => ('tokenUnknown', '无法确认当前进程权限，已停止自动更新'),
  '20' || 'permissionDenied' => ('installPermissionDenied', '当前安装目录需要管理员权限'),
  '21' || 'fileInUse' => ('installFileInUse', '程序文件被占用，请关闭相关进程后重试'),
  'scanIncomplete' => ('installScanIncomplete', '无法完整检查程序文件占用，请检查安装目录读取权限后重试'),
  '22' || 'writeFailed' => ('installWriteFailed', '安装文件写入失败'),
  '23' || 'targetChanged' => ('installTargetChanged', '安装目录、账户或登记位置已变更'),
  'targetMissing' => ('installTargetChanged', '安装目录不存在，请重新安装'),
  'unsafeTarget' => ('installUnsafeTarget', '安装目录未通过安全检查'),
  'protected' => ('protected', '应用目录与受保护的数据目录重叠，安装未开始'),
  'readOnlyVolume' => ('installReadOnly', '安装目录所在介质只读'),
  'diskFull' => ('installDiskFull', '安装目录所在磁盘空间不足'),
  'probeConflict' => ('installProbeFailed', '目录写入探测发生冲突，请稍后重试'),
  'probeCleanupFailed' => ('installProbeCleanupFailed', '无法确认目录探测文件已清理'),
  'probeFailed' => ('installProbeFailed', '无法确认安装目录可写'),
  'uacCancelled' => ('installUacCancelled', '已取消管理员权限请求，安装未开始'),
  'uacUnavailable' => ('installUacUnavailable', '无法启动管理员安装，请重新获取官方安装包'),
  'checksum' => ('digestMismatch', '安装包 SHA-256 校验失败，安装未开始'),
  _ => null,
};

class InstallerUpdateFailure {
  const InstallerUpdateFailure({
    required this.summary,
    required this.directory,
    this.permissionDenied = false,
  });

  /// Safe to display or include in a diagnostic report.
  final String summary;

  /// Local directory handle for opening the retained installer location.
  final Directory directory;
  final bool permissionDenied;
}

/// Uses the existing versioned store for the current installer attempt. The
/// detached helper only publishes a small outcome code in that attempt's work.
class InstallerUpdateState {
  InstallerUpdateState(this._updates);

  final Directory _updates;
  File get _index => File(p.join(_updates.path, 'installer_attempt.json'));

  VersionedFileStore _store(File file) => VersionedFileStore(
    fileName: p.basename(file.path),
    file: file,
    schemaVersion: 1,
  );

  Future<void> begin(Directory work) async {
    final previous = File(p.join(work.path, 'installer_failure.json'));
    if (await previous.exists()) await previous.delete();
    await _store(_index).write({'workspace': p.basename(work.path)});
  }

  Future<void> fail(Directory work, String message) =>
      _store(File(p.join(work.path, 'installer_failure.json')))
          .write({'message': StartupDiagnosticsSummary.redact(message)});

  Future<InstallerUpdateFailure?> read() async {
    if (!_index.existsSync()) return null;
    final name = (await _store(_index).read())?['workspace'];
    if (name is! String || !RegExp(r'^work-[a-zA-Z0-9_-]+$').hasMatch(name)) {
      return null;
    }
    final work = Directory(p.join(_updates.path, name));
    try {
      if (await FileSystemEntity.type(work.path, followLinks: false) !=
              FileSystemEntityType.directory ||
          !await File(p.join(work.path, 'update.exe')).exists()) {
        return null;
      }
      final result = File(p.join(work.path, 'installer.result'));
      String? message;
      var permissionDenied = false;
      if (await result.exists()) {
        final code = (await result.readAsString()).trim();
        permissionDenied = code == '20' || code == 'permissionDenied';
        message = installerIssue(code)?.$2 ?? switch (code) {
          '0' => null,
          '1' => '安装已取消',
          'ownerTimeout' => '等待原播放器退出超时，安装未开始',
          'handoff' => '无法交接安装程序',
          'relaunch' => '安装已完成，但自动重启新版本失败',
          _ => int.tryParse(code) == null ? null : '安装失败（退出码 $code）',
        };
      } else {
        final stored = await _store(
          File(p.join(work.path, 'installer_failure.json')),
        ).read();
        if (stored?['message'] case final String value) {
          message =
              RegExp(r'Exception|runtimeType|[A-Za-z]+Error').hasMatch(value)
              ? '安装未完成，请重新尝试'
              : StartupDiagnosticsSummary.redact(value);
        }
      }
      if (message == null || message.isEmpty) return null;
      return InstallerUpdateFailure(
        summary: '$message。安装包目录：updates/$name',
        directory: work,
        permissionDenied: permissionDenied,
      );
    } on FileSystemException {
      return null;
    }
  }
}
