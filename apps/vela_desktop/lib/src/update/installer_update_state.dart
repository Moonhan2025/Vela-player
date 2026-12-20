import 'dart:io';

import 'package:path/path.dart' as p;

import '../config/versioned_file_store.dart';
import '../startup/startup_env_probe.dart';

class InstallerUpdateFailure {
  const InstallerUpdateFailure({
    required this.summary,
    required this.directory,
  });

  /// Safe to display or include in a diagnostic report.
  final String summary;

  /// Local directory handle for opening the retained installer location.
  final Directory directory;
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
      if (await result.exists()) {
        final code = (await result.readAsString()).trim();
        message = switch (code) {
          '0' => null,
          '1' => '安装已取消',
          'ownerTimeout' => '等待原播放器退出超时，安装未开始',
          'checksum' => '安装包 SHA-256 校验失败，安装未开始',
          'protected' => '应用目录与受保护的数据目录重叠，安装未开始',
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
      );
    } on FileSystemException {
      return null;
    }
  }
}
