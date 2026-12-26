import 'package:flutter/foundation.dart';

/// Owns the root controller across system sleep. The shell initializes each
/// fresh controller after mounting, without replaying the startup arguments.
final class SleepRecovery<T extends ChangeNotifier> extends ChangeNotifier
    implements ValueListenable<T> {
  SleepRecovery(this._create, this._attach, this._reportFailure) {
    _current = _build();
  }

  final T Function() _create;
  final void Function(T, void Function(bool)) _attach;
  final void Function(T) _reportFailure;
  late T _current;
  bool _disposed = false;

  @override
  T get value => _current;

  T _build() {
    final controller = _create();
    _attach(controller, (failed) {
      if (_disposed || !identical(controller, _current)) return;
      // Detach the old Win32 method handler before installing its successor.
      controller.dispose();
      _current = _build();
      if (failed) _reportFailure(_current);
      notifyListeners();
    });
    return controller;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _current.dispose();
    super.dispose();
  }
}
