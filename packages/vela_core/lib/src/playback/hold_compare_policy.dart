import 'package:meta/meta.dart';

const Duration kHoldCompareDebounce = Duration(milliseconds: 150);

enum HoldComparePhase {
  idle,
  pendingPress,
  comparingOriginal,
  pendingRelease,
}

enum HoldCompareCommand { none, switchToOriginal, restoreSlot }

@immutable
final class HoldCompareState {
  const HoldCompareState({
    this.phase = HoldComparePhase.idle,
    this.savedSlotIndex,
    this.transitionStartedAt,
  });

  static const HoldCompareState initial = HoldCompareState();

  final HoldComparePhase phase;
  final int? savedSlotIndex;
  final DateTime? transitionStartedAt;

  bool get isComparing =>
      phase == HoldComparePhase.comparingOriginal ||
      phase == HoldComparePhase.pendingRelease;
}

@immutable
final class HoldCompareStepResult {
  const HoldCompareStepResult({
    required this.state,
    required this.command,
    this.targetSlotIndex,
    this.scheduleTimerDelay,
  });

  final HoldCompareState state;
  final HoldCompareCommand command;
  final int? targetSlotIndex;
  final Duration? scheduleTimerDelay;
}

final class HoldCompareStateMachine {
  const HoldCompareStateMachine({this.debounce = kHoldCompareDebounce});

  final Duration debounce;

  HoldCompareStepResult onKeyDown(
    HoldCompareState current, {
    required int activeSlotIndex,
    required DateTime now,
  }) {
    switch (current.phase) {
      case HoldComparePhase.idle:
        // During comparison the active slot is also S0, so this belongs in idle.
        if (activeSlotIndex <= 0) return _unchanged(HoldCompareState.initial);
        return HoldCompareStepResult(
          state: HoldCompareState(
            phase: HoldComparePhase.pendingPress,
            savedSlotIndex: activeSlotIndex,
            transitionStartedAt: now,
          ),
          command: HoldCompareCommand.none,
          scheduleTimerDelay: debounce,
        );
      case HoldComparePhase.pendingRelease:
        return _unchanged(HoldCompareState(
          phase: HoldComparePhase.comparingOriginal,
          savedSlotIndex: current.savedSlotIndex,
        ));
      case HoldComparePhase.pendingPress:
      case HoldComparePhase.comparingOriginal:
        return _unchanged(current);
    }
  }

  HoldCompareStepResult onKeyUp(
    HoldCompareState current, {
    required DateTime now,
  }) {
    switch (current.phase) {
      case HoldComparePhase.pendingPress:
        return _unchanged(HoldCompareState.initial);
      case HoldComparePhase.comparingOriginal:
        return HoldCompareStepResult(
          state: HoldCompareState(
            phase: HoldComparePhase.pendingRelease,
            savedSlotIndex: current.savedSlotIndex,
            transitionStartedAt: now,
          ),
          command: HoldCompareCommand.none,
          scheduleTimerDelay: debounce,
        );
      case HoldComparePhase.idle:
      case HoldComparePhase.pendingRelease:
        return _unchanged(current);
    }
  }

  HoldCompareStepResult onTimerFired(
    HoldCompareState current, {
    required DateTime now,
  }) {
    final startedAt = current.transitionStartedAt;
    if (startedAt == null ||
        (current.phase != HoldComparePhase.pendingPress &&
            current.phase != HoldComparePhase.pendingRelease)) {
      return _unchanged(current);
    }
    final remaining = debounce - now.difference(startedAt);
    if (remaining > Duration.zero) {
      return HoldCompareStepResult(
        state: current,
        command: HoldCompareCommand.none,
        scheduleTimerDelay: remaining,
      );
    }

    switch (current.phase) {
      case HoldComparePhase.pendingPress:
        return HoldCompareStepResult(
          state: HoldCompareState(
            phase: HoldComparePhase.comparingOriginal,
            savedSlotIndex: current.savedSlotIndex,
          ),
          command: HoldCompareCommand.switchToOriginal,
          targetSlotIndex: 0,
        );
      case HoldComparePhase.pendingRelease:
        return _restore(current);
      case HoldComparePhase.idle:
      case HoldComparePhase.comparingOriginal:
        return _unchanged(current);
    }
  }

  HoldCompareStepResult onForceCancel(HoldCompareState current) {
    return current.isComparing
        ? _restore(current)
        : _unchanged(HoldCompareState.initial);
  }

  HoldCompareStepResult _restore(HoldCompareState current) {
    final savedSlot = current.savedSlotIndex;
    if (savedSlot == null || savedSlot <= 0) {
      return _unchanged(HoldCompareState.initial);
    }
    return HoldCompareStepResult(
      state: HoldCompareState.initial,
      command: HoldCompareCommand.restoreSlot,
      targetSlotIndex: savedSlot,
    );
  }

  HoldCompareStepResult _unchanged(HoldCompareState current) =>
      HoldCompareStepResult(state: current, command: HoldCompareCommand.none);
}
