import 'package:vela_core/vela_core.dart';

/// Sends launches already delivered to this Dart instance to its file handler.
class LocalStartupService implements SingleInstanceStartupService {
  const LocalStartupService(this._openPaths);

  final Future<void> Function(List<String>) _openPaths;

  @override
  Future<void> dispatch(SingleInstanceLaunchPayload payload) =>
      _openPaths(payload.arguments);
}
