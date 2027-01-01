import 'package:meta/meta.dart';

import '../json_fields.dart';
import 'danmaku_source_health.dart';

enum DanmakuSourceType { localSidecar, remote }

/// Only the built-in sidecar can be the default. Imported rows cannot
/// impersonate it, replace its URL or disable it.
@immutable
final class DanmakuSourcePreset {
  const DanmakuSourcePreset.localSidecar()
      : id = 'danmu_api',
        name = 'danmu_api',
        endpointUrl = 'http://127.0.0.1:9321/87654321',
        enabled = true,
        type = DanmakuSourceType.localSidecar;

  const DanmakuSourcePreset._remote({
    required this.id,
    required this.name,
    required this.endpointUrl,
    required this.enabled,
  }) : type = DanmakuSourceType.remote;

  final String id;
  final String name;
  final String endpointUrl;
  final bool enabled;
  final DanmakuSourceType type;
  bool get isDefault => type == DanmakuSourceType.localSidecar;
  String get sourceKey => id;

  DanmakuSourceStateEntry toSourceStateEntry() =>
      DanmakuSourceStateEntry(sourceKey: id, enabled: enabled);

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'endpointUrl': endpointUrl,
    'enabled': enabled,
    'isDefault': isDefault,
    'type': type.name,
  };

  /// Ordered, first valid ID and URL win. Keep disabled rows for editing.
  static List<DanmakuSourcePreset> parse(Object? raw) {
    const local = DanmakuSourcePreset.localSidecar();
    if (raw is! List<Object?>) return const [local];
    final result = [local];
    final ids = {local.id};
    final urls = {local.endpointUrl};
    for (final row in raw) {
      if (row is! Map<String, Object?>) continue;
      final id = jsonString(row['id'])?.trim() ?? '';
      final name = jsonString(row['name'])?.trim() ?? '';
      final url = jsonString(row['endpointUrl'])?.trim() ?? '';
      final uri = Uri.tryParse(url);
      if (id.isEmpty || name.isEmpty || ids.contains(id) ||
          (row.containsKey('type') && row['type'] != 'remote') ||
          (row.containsKey('enabled') && row['enabled'] is! bool) ||
          uri == null || !const {'http', 'https'}.contains(uri.scheme) ||
          uri.host.isEmpty || uri.userInfo.isNotEmpty ||
          uri.hasQuery || uri.hasFragment) {
        continue;
      }
      final normalized = uri.toString().replaceFirst(RegExp(r'/+$'), '');
      if (!urls.add(normalized)) continue;
      ids.add(id);
      result.add(DanmakuSourcePreset._remote(
        id: id,
        name: name,
        endpointUrl: normalized,
        enabled: jsonBool(row['enabled']) ?? true,
      ));
    }
    return List.unmodifiable(result);
  }
}
