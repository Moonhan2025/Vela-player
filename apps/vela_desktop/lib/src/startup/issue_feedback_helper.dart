import '../app/app_version.dart';
import 'startup_env_probe.dart';

/// Only structured environment fields may leave the app. Even a redacted
/// log tail can contain arbitrary filenames or account identifiers.
abstract final class IssueFeedbackHelper {
  static Future<String> buildRedactedIssueSummary(
    StartupEnvironmentSnapshot snapshot, {
    String appVersion = kAppVersion,
  }) async {
    final version = _version(appVersion);
    final summary = await StartupDiagnosticsSummary.buildFor(
      snapshot, appVersion: version,
    );
    final header = summary.split('--- vela_planb.log').first.split('\n');
    return StartupDiagnosticsSummary.redact([
      if (header.contains('应用版本: $version')) '应用版本: $version',
      if (header.any((line) => line.startsWith('检测结果: ${snapshot.status.name} ·')))
        '检测结果: ${snapshot.status.name}',
      '系统版本: ${snapshot.os.major}.${snapshot.os.minor}.${snapshot.os.build}',
      '显示适配器数量: ${snapshot.gpuAdapters.length}',
      'Vulkan 物理设备数: ${snapshot.vulkan.physicalDeviceCount}',
      '播放组件: ${snapshot.libmpvPresent ? '已找到' : '未找到'}',
    ].join('\n'));
  }

  static bool _numeric(String value) => value.isNotEmpty &&
      value.length <= 10 && value.codeUnits.every((c) => c >= 48 && c <= 57);

  static bool _triplet(String value) {
    final parts = value.split('.');
    return parts.length == 3 && parts.every(_numeric);
  }

  static String _version(String value) => _triplet(value) ? value : kAppVersion;

  static bool _publicField(String line) {
    final parts = line.split(': ');
    if (parts.length != 2) return false;
    final value = parts.last;
    return switch (parts.first) {
      '系统版本' || '应用版本' => _triplet(value),
      '显示适配器数量' || 'Vulkan 物理设备数' => _numeric(value),
      '检测结果' => StartupStatus.values.any((status) => status.name == value),
      '播放组件' => value == '已找到' || value == '未找到',
      _ => false,
    };
  }

  static Uri buildGitHubIssueUri({
    required String appVersion,
    required String environmentSummary,
    String? title,
  }) {
    final version = _version(appVersion);
    final fields = StartupDiagnosticsSummary.redact(environmentSummary)
        .split('\n').where(_publicField).toSet();
    Uri issue(String environment) => Uri.https(
      'github.com', '/Moonhan2025/Vela-player/issues/new',
      {
        'template': 'bug_report.yml',
        'version': version,
        'environment': environment,
        if (title == '问题反馈' || title == '播放问题') 'title': title!,
      },
    );

    // Bound the encoded URI at whole lines, never inside a UTF-8 escape.
    var result = issue('Vela $version');
    final lines = <String>[];
    for (final field in fields) {
      lines.add(field);
      final next = issue(lines.join('\n'));
      if (next.toString().length > 2000) break;
      result = next;
    }
    return result;
  }
}
