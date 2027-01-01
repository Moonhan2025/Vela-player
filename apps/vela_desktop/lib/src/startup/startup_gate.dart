import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../app/playback_orchestrator/index.dart';
import '../config/index.dart' show StartupStatus, StartupEnvironmentSnapshot, StartupEnvironmentProbe, StartupTimingRecorder, StartupEnvCacheStore;
import '../ui/startup_error_page.dart';

/// Which UI the boot gate is currently showing.
enum StartupGatePhase {
  /// Native pre-flight in progress (opaque waiting cover).
  probing,

  /// Pre-flight failed (opaque, actionable error page).
  blocked,

  /// Pre-flight passed; [StartupGate.readyBuilder] may now mount the shell.
  ready,
}

/// Boot gate that runs the Vulkan/libmpv pre-flight **before** the player shell
/// exists.
///
/// When [cacheStore] is provided and [enableFastPass] is true, a matching
/// locally verified environment signature enters [StartupGatePhase.ready]
/// immediately while still running a full native verification in the
/// background. Any background verification failure immediately invalidates the
/// cache and switches back to [StartupErrorPage].
class StartupGate extends StatefulWidget {
  const StartupGate({
    super.key,
    required this.controller,
    required this.readyBuilder,
    this.probe = const StartupEnvironmentProbe(),
    this.theme,
    this.cacheStore,
    this.enableFastPass = true,
    this.disposeController = false,
    this.nowUtc,
    this.workerLost,
    this.admitPlayback,
    this.retryPlayback,
    this.abandonPlayback,
  });

  final VelaPlayerController controller;
  final ValueListenable<bool>? workerLost;
  final Future<void> Function()? abandonPlayback;
  final void Function(bool compatibility)? admitPlayback;
  final Future<bool> Function({required bool compatibility})? retryPlayback;

  /// Builds the real application once the pre-flight passes. Never invoked
  /// before [StartupGatePhase.ready].
  final WidgetBuilder readyBuilder;

  final StartupEnvironmentProbe probe;

  /// Theme used for the boot screens; typically `VelaDesktopApp`'s theme.
  final ThemeData? theme;

  /// Optional machine-local cache for optimistic fast-pass. Defaults to `null`
  /// so tests without an injected store preserve strict blocking behavior.
  final StartupEnvCacheStore? cacheStore;

  /// Whether optimistic fast-pass is enabled when [cacheStore] is present.
  final bool enableFastPass;

  /// Whether [StartupGate.dispose] should dispose [controller].
  final bool disposeController;

  /// Clock hook for deterministic cache age evaluation in tests.
  final DateTime Function()? nowUtc;

  @override
  State<StartupGate> createState() => _StartupGateState();
}

class _StartupGateState extends State<StartupGate> {
  StartupGatePhase _phase = StartupGatePhase.probing;
  StartupEnvironmentSnapshot? _snapshot;
  bool _probeInFlight = false;
  int _probeGeneration = 0;
  ({int generation, StartupEnvSignature optimisticSignature})?
      _pendingBackgroundVerification;

  @override
  void initState() {
    super.initState();
    widget.controller.openingMediaNotifier.addListener(_onOpeningMediaChanged);
    unawaited(_runProbe());
  }

  @override
  void didUpdateWidget(StartupGate oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.openingMediaNotifier
          .removeListener(_onOpeningMediaChanged);
      widget.controller.openingMediaNotifier
          .addListener(_onOpeningMediaChanged);
      if (widget.controller.openingMediaNotifier.value.isOpening) {
        _dispatchPendingBackgroundVerification();
      }
    }
  }

  @override
  void dispose() {
    widget.controller.openingMediaNotifier
        .removeListener(_onOpeningMediaChanged);
    _pendingBackgroundVerification = null;
    _probeGeneration++;
    if (widget.disposeController) {
      widget.controller.dispose();
    }
    super.dispose();
  }

  DateTime _currentNowUtc() => (widget.nowUtc ?? DateTime.now)().toUtc();

  Future<void> _runProbe() async {
    if (_probeInFlight) {
      return;
    }
    _probeInFlight = true;
    _pendingBackgroundVerification = null;
    final generation = ++_probeGeneration;
    if (mounted && _phase != StartupGatePhase.probing) {
      setState(() {
        _phase = StartupGatePhase.probing;
        _snapshot = null;
      });
    }
    try {
      final cacheStore = widget.cacheStore;
      if (widget.enableFastPass && cacheStore != null) {
        try {
          final cacheFuture = cacheStore.read();
          final sigFuture = widget.probe.readSignature(
            runtimeConfig: widget.controller.runtimeConfig,
          );
          final (cached, sigResult) = await (cacheFuture, sigFuture).wait;
          if (!mounted || generation != _probeGeneration) {
            return;
          }
          if (sigResult != null) {
            final evaluation = StartupEnvFastPassPolicy.evaluate(
              cached: cached,
              current: sigResult.signature,
              nowUtc: _currentNowUtc(),
            );
            if (evaluation.allowOptimistic) {
              StartupTimingRecorder.instance.markGateReady(
                fastPass: true,
                nativeProbeMs: sigResult.elapsedMs,
              );
              _armDeferredBackgroundVerification(
                generation,
                optimisticSignature: sigResult.signature,
              );
              setState(() {
                _phase = StartupGatePhase.ready;
              });
              if (widget.controller.openingMediaNotifier.value.isOpening) {
                _dispatchPendingBackgroundVerification(
                  expectedGeneration: generation,
                );
              }
              return;
            }
          }
        } catch (_) {
          // Fail closed to the full blocking probe when fast-pass cache or
          // signature lookup fails unexpectedly.
        }
      }

      final snapshot = await widget.probe.probe(
        runtimeConfig: widget.controller.runtimeConfig,
      );
      if (!mounted || generation != _probeGeneration) {
        return;
      }
      if (snapshot.ready) {
        widget.admitPlayback?.call(false);
        StartupTimingRecorder.instance.markGateReady(
          fastPass: false,
          nativeProbeMs: snapshot.vulkan.elapsedMs,
        );
        if (cacheStore != null) {
          unawaited(_persistVerifiedCache(cacheStore, snapshot));
        }
      } else {
        unawaited(_clearCacheBestEffort(cacheStore));
      }
      setState(() {
        _snapshot = snapshot;
        _phase = snapshot.ready
            ? StartupGatePhase.ready
            : StartupGatePhase.blocked;
      });
    } catch (error) {
      if (!mounted || generation != _probeGeneration) {
        return;
      }
      unawaited(_clearCacheBestEffort(widget.cacheStore));
      setState(() {
        _snapshot = StartupEnvironmentSnapshot.probeUnavailable(
          '启动检测异常：$error',
        );
        _phase = StartupGatePhase.blocked;
      });
    } finally {
      _probeInFlight = false;
    }
  }

  void _armDeferredBackgroundVerification(
    int generation, {
    required StartupEnvSignature optimisticSignature,
  }) {
    _pendingBackgroundVerification = (
      generation: generation,
      optimisticSignature: optimisticSignature,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || generation != _probeGeneration) {
        return;
      }
      if (_pendingBackgroundVerification?.generation != generation) {
        return;
      }
      if (!WidgetsBinding.instance.hasScheduledFrame) {
        WidgetsBinding.instance.scheduleFrame();
      }
      unawaited(_dispatchAfterFirstFrameEnd(generation));
    });
  }

  Future<void> _dispatchAfterFirstFrameEnd(int generation) async {
    try {
      await WidgetsBinding.instance.endOfFrame;
    } catch (_) {
      // Binding may shut down mid-test when widget tree is unmounted early.
    }
    if (!mounted || generation != _probeGeneration) {
      return;
    }
    _dispatchPendingBackgroundVerification(expectedGeneration: generation);
  }

  void _onOpeningMediaChanged() {
    if (!mounted || !widget.controller.openingMediaNotifier.value.isOpening) {
      return;
    }
    _dispatchPendingBackgroundVerification();
  }

  void _dispatchPendingBackgroundVerification({int? expectedGeneration}) {
    final pending = _pendingBackgroundVerification;
    if (pending == null) {
      return;
    }
    if (expectedGeneration != null &&
        pending.generation != expectedGeneration) {
      return;
    }
    if (!mounted || pending.generation != _probeGeneration) {
      _pendingBackgroundVerification = null;
      return;
    }
    _pendingBackgroundVerification = null;
    unawaited(
      _verifyInBackground(
        pending.generation,
        optimisticSignature: pending.optimisticSignature,
      ),
    );
  }

  Future<void> _verifyInBackground(
    int generation, {
    required StartupEnvSignature optimisticSignature,
  }) async {
    late final StartupEnvironmentSnapshot snapshot;
    try {
      snapshot = await widget.probe.probe(
        runtimeConfig: widget.controller.runtimeConfig,
      );
    } catch (error) {
      snapshot = StartupEnvironmentSnapshot.probeUnavailable(
        '后台启动复核异常：$error',
      );
    }
    final cacheStore = widget.cacheStore;
    if (!mounted || generation != _probeGeneration) {
      return;
    }
    if (snapshot.ready) {
      widget.admitPlayback?.call(false);
      if (cacheStore != null) {
        await _persistVerifiedCache(
          cacheStore,
          snapshot,
          fallbackSignature: optimisticSignature,
        );
      }
      return;
    }
    await _clearCacheBestEffort(cacheStore);
    if (!mounted || generation != _probeGeneration) {
      return;
    }
    setState(() {
      _snapshot = snapshot;
      _phase = StartupGatePhase.blocked;
    });
  }

  Future<void> _clearCacheBestEffort(StartupEnvCacheStore? cacheStore) async {
    if (cacheStore == null) {
      return;
    }
    try {
      await cacheStore.clear();
    } catch (_) {
      // Cache invalidation is best-effort; never interrupt error handling.
    }
  }

  Future<void> _persistVerifiedCache(
    StartupEnvCacheStore cacheStore,
    StartupEnvironmentSnapshot snapshot, {
    StartupEnvSignature? fallbackSignature,
  }) async {
    try {
      var signature = widget.probe.signatureForSnapshot(snapshot);
      signature ??= fallbackSignature ??
          (await widget.probe.readSignature(
            runtimeConfig: widget.controller.runtimeConfig,
          ))
              ?.signature;
      if (signature == null || !signature.hasRequiredBinaries) {
        return;
      }
      await cacheStore.write(
        StartupEnvCacheRecord(
          signature: signature,
          verifiedAtUtcIso: _currentNowUtc().toIso8601String(),
          lastStatusName: snapshot.status.name,
        ),
      );
    } catch (_) {
      // Cache persistence is best-effort; never interrupt a healthy boot.
    }
  }

  bool _testing = false, _usedCompatibility = false, _usedNormal = false;
  String? _reason;

  Future<void> _recover(bool compatibility) async {
    if (_testing || _probeInFlight || (compatibility ? _usedCompatibility : _usedNormal)) return;
    setState(() {
      _testing = true;
      if (compatibility) {
        _usedCompatibility = true;
      } else {
        _usedNormal = true;
      }
    });
    final generation = ++_probeGeneration;
    _pendingBackgroundVerification = null;
    bool current() => mounted && generation == _probeGeneration && !widget.controller.isDisposed;
    try {
      final probe = compatibility
          ? StartupEnvironmentProbe(channel: widget.probe.channel,
              vulkanLoaderPath: widget.probe.vulkanLoaderPath, playbackCompatibility: true)
          : widget.probe;
      final snapshot = await probe.probe(runtimeConfig: widget.controller.runtimeConfig);
      if (!current()) return;
      if (!snapshot.ready) {
        _reason = '图形环境检测未通过，未启动播放。';
        if (_phase == StartupGatePhase.blocked) _snapshot = snapshot;
        return;
      }
      if (widget.workerLost?.value == true) {
        final restored = await widget.retryPlayback!(compatibility: compatibility);
        if (!current()) return;
        if (!restored) {
          _reason = '暂时无法恢复播放，已保留上次确认的进度。';
          return;
        }
      } else {
        widget.admitPlayback!(compatibility);
      }
      _phase = StartupGatePhase.ready;
      _reason = null;
    } catch (_) {
      if (current()) _reason = '无法重新启动播放进程。';
    } finally {
      if (current()) setState(() => _testing = false);
    }
  }

  Future<void> _returnHome() async {
    if (_testing) return;
    setState(() => _testing = true);
    try {
      await widget.abandonPlayback!();
      _usedNormal = false;
      _reason = null;
    } catch (error) {
      debugPrint('Playback cleanup: ${error.runtimeType}');
      _reason = '未能完成播放清理。';
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Widget _choice(BuildContext context, {required bool running}) {
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.surface,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (running) ...[
                Icon(Icons.videocam_off_outlined, size: 38, color: theme.colorScheme.primary),
                const SizedBox(height: 12),
                Text('播放进程已停止', style: theme.textTheme.headlineSmall),
                const SizedBox(height: 8),
              ],
              Text(_testing ? '正在重新检测播放环境…' :
                  (_reason ?? (_usedCompatibility
                      ? '已保留上次确认的进度。'
                      : '兼容重试仅影响本次播放会话，Overwolf 叠加功能可能不可用。')),
                  textAlign: TextAlign.center),
              if (_reason != null && !_usedCompatibility && !_testing)
                const Text('兼容重试可能让本次会话无法使用 Overwolf 叠加功能。'),
              const SizedBox(height: 12),
              Wrap(alignment: WrapAlignment.center, spacing: 12, runSpacing: 8,
                children: [
                  if (running && !_usedNormal)
                    FilledButton(onPressed: _testing ? null : () => _recover(false),
                        child: const Text('正常重试')),
                  if (!_usedCompatibility)
                    OutlinedButton(onPressed: _testing ? null : () => _recover(true),
                        child: const Text('仅本次兼容重试')),
                  if (running && widget.abandonPlayback != null)
                    TextButton(onPressed: _testing ? null : _returnHome, child: const Text('返回首页')),
                  if (running)
                    TextButton(onPressed: () => unawaited(widget.controller.closeWindow()),
                        child: const Text('关闭 Vela')),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _ready(BuildContext context) {
    final lost = widget.workerLost;
    final shell = widget.readyBuilder(context);
    if (lost == null) return shell;
    return ValueListenableBuilder<bool>(
      valueListenable: lost,
      child: shell,
      builder: (_, failed, child) => Directionality(
        textDirection: TextDirection.ltr,
        child: Stack(fit: StackFit.expand, children: [
          ExcludeFocus(excluding: failed, child: IgnorePointer(ignoring: failed, child: child)),
          if (failed) MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: widget.theme ?? _fallbackTheme,
            home: Builder(builder: (context) => Scaffold(
              body: Center(child: SingleChildScrollView(
                child: _choice(context, running: true))),
            )),
          ),
        ]),
      ),
    );
  }

  Widget _blocked(BuildContext context) {
    final page = StartupErrorPage(
      controller: widget.controller,
      snapshot: _snapshot ?? _fallbackSnapshot,
      onRetry: () async {
        if (!_testing) await _runProbe();
      },
    );
    if (widget.admitPlayback == null || _usedCompatibility && !_testing ||
        _snapshot?.status != StartupStatus.probeFailed) {
      return page;
    }
    return Column(children: [Expanded(child: page), _choice(context, running: false)]);
  }

  @override
  Widget build(BuildContext context) {
    if (_phase == StartupGatePhase.ready) {
      return _ready(context);
    }
    return MaterialApp(
      title: 'Vela',
      debugShowCheckedModeBanner: false,
      theme: widget.theme ?? _fallbackTheme,
      home: _phase == StartupGatePhase.probing
          ? const StartupProbeWaitingPage()
          : Builder(builder: _blocked),
    );
  }

  static final ThemeData _fallbackTheme = ThemeData(
    brightness: Brightness.dark,
    useMaterial3: true,
    fontFamily: 'Microsoft YaHei UI',
    fontFamilyFallback: const <String>[
      'Segoe UI',
      'Microsoft YaHei',
      'Noto Sans CJK SC',
      'sans-serif',
    ],
    colorScheme: ColorScheme.fromSeed(
      seedColor: const Color(0xFFFB7299),
      brightness: Brightness.dark,
    ),
  );

  /// Defensive fallback: `blocked` is only set together with a snapshot, but a
  /// null-safe page beats a red screen during boot.
  static const StartupEnvironmentSnapshot _fallbackSnapshot =
      StartupEnvironmentSnapshot(status: StartupStatus.probeFailed);
}
