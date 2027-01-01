import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/quality/disk_space_probe.dart';
import 'package:vela_desktop/src/quality/enhancement_downloader.dart';
import 'package:vela_desktop/src/quality/enhancement_installer_service.dart';
import 'package:vela_desktop/src/quality/managed_runtime_store.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';
import 'package:vela_desktop/src/quality/seven_zip_extractor.dart';
import 'package:vela_desktop/src/quality/windows_proxy_resolver.dart';

class _Probes extends Fake
    implements DiskSpaceProbe, ArchiveExtractor, WindowsProxyResolver {
  @override
  Future<int?> queryAvailableBytes(String directoryPath) async => 1 << 36;

  @override
  Future<ArchiveExtractorProbe> probe() async =>
      const ArchiveExtractorProbe(available: true);

  @override
  Future<ResolvedProxy> resolveFromSettings([
    VelaNetworkSettings? settings,
  ]) async => ResolvedProxy.direct;
}

class _Transfer extends EnhancementDownloader {
  _Transfer(String path) : super(cacheDir: path);

  final attempts = <String>[];
  void Function()? lateProgress;
  bool interrupt = false;
  bool routes = false;
  final attemptsPrefs = <DownloadSourcePreferences?>[];
  final candidates = <List<Uri>>[];
  final choices = <int>[];
  final tokens = <DownloadCancelToken>[];
  void Function()? stale;

  @override
  Future<String> downloadComponent(
    EnhancementComponent component, {
    required ResolvedProxy proxy,
    required DownloadCancelToken cancelToken,
    required ComponentDownloadProgressCallback onProgress,
    List<Uri> candidateUris = const [],
    void Function(DownloadHitSource)? onSourceResolved,
    void Function()? onVerifying,
  }) async {
    attempts.add(component.id);
    void progress(int value) => onProgress(
      receivedBytes: value,
      totalBytes: component.sizeBytes!,
      speedBytesPerSec: 16384,
      resumed: false,
    );
    final count = candidateUris.length;
    var index = 0;
    if (routes) {
      final announce = cancelToken.onRoute!;
      tokens.add(cancelToken);
      attemptsPrefs.add(cancelToken.routePreferences);
      candidates.add(candidateUris);
      stale?.call();
      lateProgress?.call();
      // A pre-existing entry failed verification before transfer.
      onVerifying!();
      progress(999);
      if (count > 1) {
        announce(
          DownloadRouteNotice(
            index: -1,
            count: count,
            offset: 0,
            reason: DownloadRouteReason.sampling,
          ),
        );
      }
      bool select(int target) {
        if (target == index ||
            cancelToken.isInterrupted ||
            !identical(cancelToken.onRoute, announce)) {
          return false;
        }
        choices.add(target);
        index = target;
        return true;
      }

      announce(
        DownloadRouteNotice(
          index: index,
          count: count,
          offset: 0,
          reason: DownloadRouteReason.initial,
          select: count > 1 ? select : null,
        ),
      );
      if (index != 0) {
        announce(
          DownloadRouteNotice(
            index: index,
            count: count,
            offset: 64,
            reason: DownloadRouteReason.manual,
          ),
        );
      }
      stale = () => announce(
        DownloadRouteNotice(
          index: 0,
          count: count,
          offset: 999,
          reason: DownloadRouteReason.restart,
        ),
      );
    }
    progress(128);
    if (interrupt || component.id == EnhancementComponentIds.rife) {
      throw const EnhancementInstallerException(
        EnhancementDownloadErrorCode.cancelled,
        'pause',
        isPause: true,
      );
    }
    onVerifying!();
    lateProgress = () => progress(999);
    lateProgress!();
    onSourceResolved!(
      index == count - 1
          ? DownloadHitSource.officialDirect
          : DownloadHitSource.mirror,
    );
    return component.fileName;
  }
}

void main() {
  late DownloadSourcePreferences preferences;
  late _Transfer transfer;
  late EnhancementInstallerService service;
  late List<EnhancementDownloadTaskState> events;

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('route_installer_');
    addTearDown(() => root.delete(recursive: true));
    final store = ManagedRuntimeStore(rootDir: root.path);
    transfer = _Transfer(store.cacheDir);
    final probes = _Probes();
    preferences = DownloadSourcePreferences.defaults;
    service = EnhancementInstallerService(
      store: store,
      downloader: transfer,
      proxyResolver: probes,
      extractor: probes,
      diskSpaceProbe: probes,
      readDownloadSource: () => preferences,
      managedRootDisplayOverride: 'isolated',
    );
    addTearDown(service.dispose);
    events = [];
    service.downloadState.addListener(
      () => events.add(service.downloadState.value),
    );
  });

  test('pause followed immediately by cancel stays cancelled', () async {
    transfer.interrupt = true;
    service.downloadState.addListener(() {
      if (service.downloadState.value.canPause) {
        unawaited(service.pause());
        unawaited(service.cancel());
      }
    });
    await service.startInstall(includeRife: true);
    expect(transfer.attempts, [EnhancementComponentIds.overlay]);
    expect(
      service.downloadState.value.phase,
      EnhancementDownloadPhase.cancelled,
    );
    expect(service.downloadState.value.canResume, isFalse);
  });

  test(
    'verification and terminal states reject late transfer progress',
    () async {
      await service.startInstall(includeRife: true);
      expect(transfer.attempts, [
        EnhancementComponentIds.overlay,
        EnhancementComponentIds.trtRuntime,
        EnhancementComponentIds.rife,
      ]);
      final paused = service.downloadState.value;
      expect(paused.phase, EnhancementDownloadPhase.paused);
      transfer.lateProgress!();
      expect(service.downloadState.value, same(paused));
      final samples = events.where((e) => e.speedBytesPerSec == 16384);
      expect(samples.map((e) => e.activeComponentId), transfer.attempts);
      expect(paused.speedBytesPerSec, 0);
    },
  );

  test(
    'overlay, runtime and RIFE receive separate live route notices',
    () async {
      transfer.routes = true;
      final accepted = <bool>[];
      service.downloadState.addListener(() {
        final value = service.downloadState.value;
        if (value.activeComponentId == EnhancementComponentIds.trtRuntime &&
            value.route?.select != null) {
          accepted.add(value.route!.select!(value.route!.count - 1));
        }
      });
      await service.startInstall(includeRife: true);
      expect(transfer.attempts, [
        EnhancementComponentIds.overlay,
        EnhancementComponentIds.trtRuntime,
        EnhancementComponentIds.rife,
      ]);
      expect(accepted, [true]);
      expect(transfer.choices, [transfer.candidates[1].length - 1]);
      expect(transfer.attemptsPrefs, everyElement(same(preferences)));
      expect(transfer.tokens.toSet(), hasLength(1));
      expect(transfer.tokens.last.onRoute, isNull);
      for (final (i, id) in transfer.attempts.indexed) {
        final item = EnhancementManifest.official.componentById(id)!;
        expect(
          transfer.candidates[i],
          DownloadMirrorRouter.buildCandidateUris(
            Uri.parse(item.downloadUrl),
            preferences,
          ),
        );
        final active = events.where((e) => e.activeComponentId == id);
        final first = active.firstWhere((e) => e.route != null);
        expect(first.route!.reason, DownloadRouteReason.sampling);
        expect(first.speedBytesPerSec, 0);
        expect(first.components[i].source, isNull);
        final bytes = active.singleWhere((e) => e.speedBytesPerSec > 0);
        expect(bytes.speedBytesPerSec, 16384);
        expect(bytes.components[i].receivedBytes, 128);
        expect(
          bytes.components[i].source,
          i == 1 ? DownloadHitSource.officialDirect : DownloadHitSource.mirror,
        );
        expect(
          bytes.route!.reason,
          i == 1 ? DownloadRouteReason.manual : DownloadRouteReason.initial,
        );
      }
      expect(
        events.where((e) => !e.canPause).every((e) => e.route == null),
        isTrue,
      );
      expect(events.any((e) => e.route?.offset == 999), isFalse);
      final last = service.downloadState.value;
      transfer.stale!();
      expect(service.downloadState.value, same(last));
    },
  );

  test(
    'resume refreshes preferences and ignores old route notifications',
    () async {
      transfer.routes = true;
      transfer.interrupt = true;
      await service.startInstall(includeRife: false);
      expect(service.downloadState.value.canResume, isTrue);
      final initial = events.firstWhere((e) => e.route?.select != null).route!;
      expect(initial.select!(initial.count - 1), isFalse);
      preferences = DownloadSourcePreferences(
        mode: DownloadSourceMode.officialDirect,
      );
      events.clear();
      await service.resume();
      expect(transfer.tokens.last, isNot(same(transfer.tokens.first)));
      expect(transfer.attemptsPrefs.last, same(preferences));
      expect(transfer.candidates.last, hasLength(1));
      expect(events.where((e) => e.route != null), isNotEmpty);
      for (final value in events.where((e) => e.route != null)) {
        expect(value.route!.select, isNull);
        expect(value.route!.count, 1);
        expect(value.route!.offset, 0);
        expect(value.components.first.source, DownloadHitSource.officialDirect);
      }
      expect(service.downloadState.value.canResume, isTrue);
      await service.cancel();
      expect(
        service.downloadState.value.phase,
        EnhancementDownloadPhase.cancelled,
      );
      expect(service.downloadState.value.route, isNull);
    },
  );
}
