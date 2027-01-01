/// Last observed availability and ownership of the danmaku sidecar.
enum SidecarLifecycleState {
  /// No availability check has been attempted for a configured server.
  idle,

  /// A probe or launch is in progress.
  starting,

  /// A process owned by this application was found reachable.
  running,

  /// The owned process exited, availability failed, or the client was disposed.
  stopped,

  /// The endpoint was reachable without a process handle owned by this app.
  external,
}

abstract interface class SidecarLifecycle {
  SidecarLifecycleState get state;
  String get lastError;
  String get sidecarLogPath;

  /// Probes availability and reuses or starts the sidecar on demand.
  Future<bool> ensureSidecarAvailable();
}
