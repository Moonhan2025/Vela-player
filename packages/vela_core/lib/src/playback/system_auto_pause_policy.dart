import 'package:meta/meta.dart';

enum SystemAutoPauseReason {
  audioDeviceDisconnected,
  systemLocked,
  systemSuspended,
}

@immutable
final class SystemAutoPauseDecision {
  const SystemAutoPauseDecision({
    this.shouldPause = false,
    this.shouldAutoResume = false,
    this.requiresAudioSafeFallback = false,
    this.reason,
    this.toastTitle,
    this.toastSubtitle,
  });

  static const SystemAutoPauseDecision none = SystemAutoPauseDecision();

  final bool shouldPause;
  final bool shouldAutoResume;
  final bool requiresAudioSafeFallback;
  final SystemAutoPauseReason? reason;
  final String? toastTitle;
  final String? toastSubtitle;
}

final class SystemAutoPausePolicy {
  SystemAutoPausePolicy({
    this.audioEventCooldown = const Duration(milliseconds: 1500),
  });

  final Duration audioEventCooldown;
  bool _isSystemLocked = false;
  bool _pausedBySystemLock = false;
  DateTime? _lastAudioPauseAt;

  bool get isSystemLocked => _isSystemLocked;
  bool get pausedBySystemLock => _pausedBySystemLock;

  SystemAutoPauseDecision onAudioEndpointChanged({
    required String? previousDefaultEndpointId,
    required String? currentDefaultEndpointId,
    required List<String> previousDeviceNames,
    required List<String> currentDeviceNames,
    required String configuredDeviceName,
    required bool isPlaying,
    required bool pauseOnDisconnectEnabled,
    required bool wasapiExclusiveActive,
    required bool spdifActive,
    required DateTime now,
    bool backendReportedDeviceLost = false,
  }) {
    final defaultChanged = previousDefaultEndpointId != null &&
        previousDefaultEndpointId != currentDefaultEndpointId;
    final explicitlySelected =
        configuredDeviceName.isNotEmpty && configuredDeviceName != 'auto';
    final selectedDeviceLost = explicitlySelected &&
        previousDeviceNames.contains(configuredDeviceName) &&
        !currentDeviceNames.contains(configuredDeviceName);
    if (!defaultChanged && !selectedDeviceLost && !backendReportedDeviceLost) {
      return SystemAutoPauseDecision.none;
    }

    const reason = SystemAutoPauseReason.audioDeviceDisconnected;
    final fallback = selectedDeviceLost || wasapiExclusiveActive ||
        spdifActive || (explicitlySelected && backendReportedDeviceLost);
    final lastPause = _lastAudioPauseAt;
    final elapsed = lastPause == null ? null : now.difference(lastPause);
    final coolingDown = elapsed != null &&
        !elapsed.isNegative && elapsed < audioEventCooldown;
    if (!isPlaying || !pauseOnDisconnectEnabled || coolingDown) {
      return fallback
          ? const SystemAutoPauseDecision(
              requiresAudioSafeFallback: true,
              reason: reason,
            )
          : SystemAutoPauseDecision.none;
    }
    _lastAudioPauseAt = now;
    return SystemAutoPauseDecision(
      shouldPause: true,
      requiresAudioSafeFallback: fallback,
      reason: reason,
      toastTitle: '音频设备已断开，播放已暂停',
    );
  }

  SystemAutoPauseDecision onSessionLockChanged({
    required bool locked,
    required bool isPlaying,
    required bool pauseOnLockEnabled,
  }) {
    if (!locked) {
      _isSystemLocked = false;
      _pausedBySystemLock = false;
      return SystemAutoPauseDecision.none;
    }
    if (_isSystemLocked) return SystemAutoPauseDecision.none;
    _isSystemLocked = true;
    return _pauseForSystem(
      isPlaying && pauseOnLockEnabled,
      SystemAutoPauseReason.systemLocked,
      '系统已锁屏，播放已暂停',
    );
  }

  SystemAutoPauseDecision onSystemSuspendOrResume({
    required bool isPlaying,
    required bool pauseOnLockEnabled,
  }) => _pauseForSystem(
    isPlaying && pauseOnLockEnabled,
    SystemAutoPauseReason.systemSuspended,
    '系统休眠或挂起，播放已暂停',
  );

  SystemAutoPauseDecision _pauseForSystem(
    bool shouldPause,
    SystemAutoPauseReason reason,
    String title,
  ) {
    if (!shouldPause) return SystemAutoPauseDecision.none;
    _pausedBySystemLock = true;
    return SystemAutoPauseDecision(
      shouldPause: true,
      reason: reason,
      toastTitle: title,
    );
  }

  void reset() {
    _isSystemLocked = false;
    _pausedBySystemLock = false;
    _lastAudioPauseAt = null;
  }
}
