import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

final _start = DateTime.utc(2026);

void main() {
  test('default endpoint change pauses shared playback without fallback', () {
    final policy = SystemAutoPausePolicy();
    expect(_audio(policy, oldEndpoint: null), same(SystemAutoPauseDecision.none));
    expect(_audio(policy, newEndpoint: 'old'), same(SystemAutoPauseDecision.none));

    final decision = _audio(policy);
    expect(decision.reason, SystemAutoPauseReason.audioDeviceDisconnected);
    expect(decision.shouldPause, isTrue);
    expect(decision.requiresAudioSafeFallback, isFalse);
    expect(decision.shouldAutoResume, isFalse);
    expect(decision.toastTitle, isNotEmpty);
  });

  test('detects disappearance of selected device and backend WASAPI loss', () {
    final policy = SystemAutoPausePolicy();
    final selected = _audio(
      policy, device: 'speakers', newDevices: ['auto'], newEndpoint: 'old',
    );
    expect(selected.shouldPause, isTrue);
    expect(selected.requiresAudioSafeFallback, isTrue);

    final backend = _audio(
      policy, offset: 1600, newEndpoint: 'old', backendLost: true,
    );
    expect(backend.shouldPause, isTrue);
    expect(backend.requiresAudioSafeFallback, isFalse);
    expect(
      _audio(policy, offset: 3200, newEndpoint: 'old', backendLost: true,
          spdif: true).requiresAudioSafeFallback,
      isTrue,
    );
  });

  test('cooldown suppresses noisy pauses and still allows safe fallback', () {
    final policy = SystemAutoPausePolicy();
    expect(_audio(policy, exclusive: true).shouldPause, isTrue);
    final suppressed = _audio(policy, offset: 1499, spdif: true);
    expect(suppressed.shouldPause, isFalse);
    expect(suppressed.toastTitle, isNull);
    expect(suppressed.requiresAudioSafeFallback, isTrue);
    expect(_audio(policy, offset: 1500).shouldPause, isTrue);

    final shorter = SystemAutoPausePolicy(
      audioEventCooldown: const Duration(milliseconds: 25),
    );
    expect(_audio(shorter).shouldPause, isTrue);
    expect(_audio(shorter, offset: 24).shouldPause, isFalse);
    expect(_audio(shorter, offset: 25).shouldPause, isTrue);
  });

  test('inactive or disabled playback has silent fallback and no pause', () {
    final policy = SystemAutoPausePolicy();
    expect(_audio(policy, playing: false), same(SystemAutoPauseDecision.none));
    for (final decision in [
      _audio(policy, playing: false, device: 'speakers', newDevices: ['auto']),
      _audio(policy, enabled: false, exclusive: true),
    ]) {
      expect(decision.shouldPause, isFalse);
      expect(decision.toastTitle, isNull);
      expect(decision.toastSubtitle, isNull);
      expect(decision.requiresAudioSafeFallback, isTrue);
    }
    expect(_audio(policy).shouldPause, isTrue);
  });

  test('tracks lock, unlock, re-lock and reset without automatic resume', () {
    final policy = SystemAutoPausePolicy();
    SystemAutoPauseDecision lock(bool locked) => policy.onSessionLockChanged(
      locked: locked, isPlaying: true, pauseOnLockEnabled: true,
    );

    expect(lock(true).reason, SystemAutoPauseReason.systemLocked);
    expect(policy.isSystemLocked, isTrue);
    expect(policy.pausedBySystemLock, isTrue);
    expect(lock(true), same(SystemAutoPauseDecision.none));
    expect(lock(false).shouldAutoResume, isFalse);
    expect(policy.isSystemLocked, isFalse);
    expect(policy.pausedBySystemLock, isFalse);
    expect(lock(true).shouldPause, isTrue);
    expect(_audio(policy).shouldPause, isTrue);

    policy.reset();
    expect(policy.isSystemLocked, isFalse);
    expect(policy.pausedBySystemLock, isFalse);
    expect(_audio(policy).shouldPause, isTrue);
  });

  test('suspend or wake pauses active playback, honoring the setting', () {
    final policy = SystemAutoPausePolicy();
    expect(policy.onSessionLockChanged(
      locked: true, isPlaying: false, pauseOnLockEnabled: true,
    ), same(SystemAutoPauseDecision.none));
    expect(policy.isSystemLocked, isTrue);
    expect(policy.pausedBySystemLock, isFalse);
    expect(policy.onSystemSuspendOrResume(
      isPlaying: true, pauseOnLockEnabled: false,
    ), same(SystemAutoPauseDecision.none));
    final decision = policy.onSystemSuspendOrResume(
      isPlaying: true, pauseOnLockEnabled: true,
    );
    expect(decision.shouldPause, isTrue);
    expect(decision.reason, SystemAutoPauseReason.systemSuspended);
    expect(decision.shouldAutoResume, isFalse);
    expect(policy.pausedBySystemLock, isTrue);
  });

  test('unlock clears a wake pause when no matching lock arrived', () {
    final policy = SystemAutoPausePolicy();
    expect(policy.onSystemSuspendOrResume(
      isPlaying: true, pauseOnLockEnabled: true,
    ).shouldPause, isTrue);
    expect(policy.isSystemLocked, isFalse);
    expect(policy.pausedBySystemLock, isTrue);

    final unlock = policy.onSessionLockChanged(
      locked: false, isPlaying: false, pauseOnLockEnabled: true,
    );
    expect(unlock.shouldAutoResume, isFalse);
    expect(policy.pausedBySystemLock, isFalse);
  });
}

SystemAutoPauseDecision _audio(
  SystemAutoPausePolicy policy, {
  String? oldEndpoint = 'old',
  String? newEndpoint = 'new',
  String device = 'auto',
  List<String> newDevices = const ['auto', 'speakers'],
  bool playing = true,
  bool enabled = true,
  bool exclusive = false,
  bool spdif = false,
  bool backendLost = false,
  int offset = 0,
}) => policy.onAudioEndpointChanged(
  previousDefaultEndpointId: oldEndpoint,
  currentDefaultEndpointId: newEndpoint,
  previousDeviceNames: const ['auto', 'speakers'],
  currentDeviceNames: newDevices,
  configuredDeviceName: device,
  isPlaying: playing,
  pauseOnDisconnectEnabled: enabled,
  wasapiExclusiveActive: exclusive,
  spdifActive: spdif,
  now: _start.add(Duration(milliseconds: offset)),
  backendReportedDeviceLost: backendLost,
);
