import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/playback/gpu_compat.dart';
import 'package:vela_desktop/src/quality/animejanai_quality_engine.dart';
import 'package:vela_desktop/src/quality/enhancement_service.dart';
import 'package:vela_desktop/src/quality/managed_runtime_store.dart';
import 'package:vela_desktop/src/quality/vela_enhancement_store.dart';
import 'package:vela_desktop/src/ui/control_center/enhancement_center_pane.dart';
import 'package:vela_desktop/src/ui/slot_labels.dart';

import 'control_center_ui_test.dart'
    show ControlCenterFakePlayerBackend, testEnhancementStatus;

const _profile = '''
[global]
config_version=3
backend=DirectML
native=off
backend_auto_fallback=yes
[slot_1]
profile_name=Default Dual
chain_1_upscale=yes
chain_1_model_1_name=BaseModel
chain_1_rife=yes
chain_1_rife_model=426
[slot_5]
profile_name=Balanced
chain_1_upscale=yes
chain_1_model_1_name=BaseModel
[slot_8]
profile_name=Alternate RIFE
chain_1_rife=yes
chain_1_rife_model=426
chain_7_rife=yes
chain_7_rife_model=425
chain_7_min_resolution=960x540
chain_7_max_fps=31
chain_7_rife_factor_numerator=3
[slot_9]
profile_name=%LOCAL_PROFILE%
chain_1_upscale=yes
chain_1_model_1_name=EngineModel
chain_2_upscale=yes
chain_2_model_1_name=MissingModel
chain_3_upscale=yes
chain_3_model_1_name=EmptyModel
chain_4_upscale=yes
chain_4_model_1_name=BaseModel
chain_4_model_2_name=MissingModel
''';

const _rtx = GpuAdapterInfo(
  description: 'NVIDIA GeForce RTX 4070',
  vendorId: 0x10DE,
  deviceId: 0,
  driverVersion: '1',
  driverDate: '',
  active: true,
);

const _alternateRifeId = 'byor:s8:chain_7';

void _runtimeFixture(String root) {
  void write(String relative, List<int> bytes) {
    final file = File(p.join(root, 'animejanai', relative));
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(bytes);
  }

  final conf = _profile.replaceFirst('%LOCAL_PROFILE%', p.join(root, 'Local preset'));
  write('animejanai.conf', utf8.encode(conf.replaceAll('\n', '\r\n')));
  write('inference/aji.dll', [1]);
  write('runtime/nvinfer_11.dll', [2]);
  write('onnx/BaseModel.onnx', [3]);
  write('onnx/EngineModel.engine', [4]);
  write('onnx/EmptyModel.onnx', []);
  write('rife/rife_v4.26.onnx', [5]);
  write('rife/rife_v4.25.onnx', [6]);
  write('currentanimejanai.log', [7]);
}

Map<String, List<int>> _runtimeBytes(String root) => <String, List<int>>{
  for (final file in Directory(root).listSync(recursive: true).whereType<File>())
    p.relative(file.path, from: root): file.readAsBytesSync(),
};

class _RecordingBackend extends ControlCenterFakePlayerBackend {
  final logs = StreamController<BackendLogEntry>.broadcast();
  final props = <String, String>{};
  final vfWrites = <String>[];
  final commands = <List<String>>[];

  @override
  Stream<BackendLogEntry> get logStream => logs.stream;

  @override
  Future<String?> getEngineProperty(String name) async => props[name];

  @override
  Future<void> setEngineProperty(String name, String value) async {
    props[name] = value;
    if (name == 'vf') vfWrites.add(value);
  }

  @override
  Future<void> sendEngineCommand(List<String> command) async {
    commands.add(command);
  }

  @override
  Future<void> dispose() async {
    await logs.close();
    await super.dispose();
  }
}

void main() {
  late Directory temp;
  late VelaDataDir data;
  late String byor;
  late String managedRoot;
  late VelaEnhancementStore preferences;
  late ManagedRuntimeStore managed;
  late _RecordingBackend backend;
  late AnimeJaNaiQualityEngine engine;
  late VelaEnhancementService service;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('vela_w2a_');
    addTearDown(() => temp.delete(recursive: true));
    data = VelaDataDir.resolve({'LOCALAPPDATA': p.join(temp.path, '数据')});
    byor = p.join(temp.path, 'PrivateName', 'BYOR');
    _runtimeFixture(byor);
    managed = ManagedRuntimeStore(
      rootDir: data.child('enhancement_runtime'),
      persistToDisk: false,
    );
    const releaseId = 'test-release';
    managedRoot = managed.releaseDirFor(releaseId);
    _runtimeFixture(managedRoot);
    await managed.save(const ManagedRuntimeIndex(
      activeInstallId: releaseId,
      releases: [
        ManagedRuntimeReleaseRecord(
          installId: releaseId,
          bundleVersion: 'test',
          componentIds: [],
          componentSha256s: {},
          installedAtIso: '',
        ),
      ],
    ));
    preferences = VelaEnhancementStore(
      filePath: data.child('vela_enhancement.json'),
    );
    backend = _RecordingBackend();
    engine = AnimeJaNaiQualityEngine(backend: backend);
    addTearDown(backend.dispose);
    addTearDown(engine.dispose);
    service = VelaEnhancementService(
      qualityEngine: engine,
      store: preferences,
      managedStore: managed,
      overlayPath: data.child('vela_enhancement.conf'),
      statsLogPath: data.child('vela_aji_stats.log'),
    );
  });

  Future<void> activateByorUpscale() async {
    await backend.open(const MediaOpenRequest(uri: 'test.mkv'));
    await service.importRuntime(byor);
    service.updateGpuAdapters([_rtx]);
    await service.setPreset(EnhancementPreset.s2AjiBalanced);
    await service.setEnabled(true);
    expect(service.status.isActive, isTrue);
    expect(engine.activeSlot, 5);
  }

  test('inventories both origins and rewrites only the selected BYOR slot', () async {
    final originalByor = _runtimeBytes(byor);
    final originalManaged = _runtimeBytes(managedRoot);
    await activateByorUpscale();
    final options = service.availableChainOptionsNotifier.value;
    final ids = options.map((option) => option.id).toList();
    expect(ids.toSet(), hasLength(ids.length));
    expect(ids, containsAll([
      'managed:s5:chain_1',
      'byor:s5:chain_1',
      'byor:s1:chain_1',
      _alternateRifeId,
      'byor:s9:chain_1',
    ]));
    expect(ids, isNot(contains('byor:s9:chain_2')));
    expect(ids, isNot(contains('byor:s9:chain_3')));
    expect(ids, isNot(contains('byor:s9:chain_4')));
    for (final option in options) {
      expect('${option.id} ${option.label} ${option.modelSummary}', isNot(contains('PrivateName')));
    }

    final attachCount = backend.vfWrites.length;
    await service.setSlotBinding(
      EnhancementConfigurableSlot.upscale,
      _alternateRifeId,
    );
    expect(engine.activeSlot, 5);
    expect(qualitySlotPrimaryLabel(engine.slotByIndex(5)!), QualityTierLabels.upscale);
    expect(engine.slotByIndex(5)!.rifeFactor, 3);
    expect(backend.vfWrites.skip(attachCount), ['', startsWith('@aji:animejanai')]);
    expect(backend.props['video-sync'], 'audio');
    expect(backend.props['interpolation'], 'no');
    expect(backend.props['vf'], contains(
      'conf=${MpvOptionCodec.escapeLengthPrefixedPath(service.overlayConfPath)}',
    ));
    expect(backend.props['vf'], contains(
      'stats=${MpvOptionCodec.escapeLengthPrefixedPath(data.child('vela_aji_stats.log'))}',
    ));

    final overlay = File(service.overlayConfPath);
    final contents = AnimeJaNaiQualityEngine.readConfSections(overlay.readAsStringSync());
    expect(contents['global'], containsPair('backend', 'TensorRT'));
    expect(contents['global'], containsPair('native', 'on'));
    expect(contents['global'], containsPair('backend_auto_fallback', 'no'));
    expect(contents['slot_5'], containsPair('chain_1_rife_model', '425'));
    expect(contents['slot_5'], containsPair('chain_1_min_resolution', '960x540'));
    expect(contents['slot_5'], containsPair('chain_1_max_fps', '31'));
    expect(contents['slot_5'], isNot(contains('chain_1_model_1_name')));
    expect(contents['slot_8'], containsPair('chain_7_rife_model', '425'));
    expect(_runtimeBytes(byor), originalByor);
    expect(_runtimeBytes(managedRoot), originalManaged);
    final reloaded = VelaEnhancementStore(filePath: preferences.filePath);
    await reloaded.load();
    expect(reloaded.preferences.slotBindings.upscaleOptionId, _alternateRifeId);
    expect(File('${preferences.filePath}.tmp').existsSync(), isFalse);
    expect(File('${overlay.path}.tmp').existsSync(), isFalse);

    final unchangedAttachCount = backend.vfWrites.length;
    await service.setPreset(EnhancementPreset.s3RifeOnly);
    expect(backend.commands.last, ['vf-command', 'aji', 'slot', '8']);
    expect(backend.vfWrites, hasLength(unchangedAttachCount));
    await service.setPreset(EnhancementPreset.s2AjiBalanced);
    await service.setSlotBinding(EnhancementConfigurableSlot.upscale, null);
    expect(service.slotBindingsNotifier.value.upscaleOptionId, isNull);
    expect(engine.slotByIndex(5)!.usesRife, isFalse);
    expect(backend.props['video-sync'], 'display-resample');
    expect(backend.props['interpolation'], 'yes');
    expect(backend.props['tscale'], 'oversample');
    expect(_runtimeBytes(byor), originalByor);
  });

  test('missing model and inactive origin converge to original with a finding', () async {
    await activateByorUpscale();
    await service.setSlotBinding(
      EnhancementConfigurableSlot.upscale,
      _alternateRifeId,
    );
    File(p.join(byor, 'animejanai', 'rife', 'rife_v4.25.onnx'))
        .writeAsBytesSync([]);
    final before = _runtimeBytes(byor);
    final preflight = await service.refreshPreflight();
    expect(preflight.blockingItems.map((item) => item.id),
        contains(EnhancementCheckId.presetSlotMissing));
    expect(service.status.activation, EnhancementActivation.blocked);
    expect(service.status.effectivePreset, EnhancementPreset.s0Passthrough);
    expect(service.status.lastError, contains(QualityTierLabels.passthrough));
    expect(engine.activeSlot, 0);
    expect(backend.props['video-sync'], 'display-resample');
    expect(_runtimeBytes(byor), before);

    await service.setSlotBinding(
      EnhancementConfigurableSlot.upscale,
      'managed:s5:chain_1',
    );
    expect(engine.activeSlot, 0);
    expect(service.status.preflight.ready, isFalse);
    await service.switchRuntimeSource(EnhancementRuntimeSource.managed);
    expect(service.status.isActive, isTrue);
    expect(engine.activeSlot, 5);
    expect(backend.props['vf'], contains('releases/test-release'));
  });

  test('increments the mount identity when only the conf path changes', () async {
    await activateByorUpscale();
    final first = service.activeRuntimeConfig!;
    final other = File(data.child('alternate.conf'));
    await File(first.animejanaiConfPath).copy(other.path);
    final count = backend.vfWrites.length;
    await engine.loadProfile(QualityRuntimeConfig(
      ajiDllPath: first.ajiDllPath,
      animejanaiConfPath: other.path,
      modelDir: first.modelDir,
      rifeModelDir: first.rifeModelDir,
      statsLogPath: first.statsLogPath,
    ));
    final result = await engine.switchSlot(5);
    expect(result.rebuiltFilterChain, isTrue);
    expect(backend.vfWrites.skip(count), ['', contains('alternate.conf')]);
  });

  test('overlapping binding writes leave the latest chain on disk and mounted', () async {
    await activateByorUpscale();
    const lastId = 'byor:s9:chain_1';
    await Future.wait([
      service.setSlotBinding(EnhancementConfigurableSlot.upscale, _alternateRifeId),
      service.setSlotBinding(EnhancementConfigurableSlot.upscale, lastId),
    ]);
    final reloaded = VelaEnhancementStore(filePath: preferences.filePath);
    await reloaded.load();
    expect(reloaded.preferences.slotBindings.upscaleOptionId, lastId);
    expect(engine.activeSlot, 5);
    expect(engine.slotByIndex(5)!.usesRife, isFalse);
    expect(backend.props['video-sync'], 'display-resample');
    final overlay = await File(service.overlayConfPath).readAsString();
    final sections = AnimeJaNaiQualityEngine.readConfSections(overlay);
    expect(sections['slot_5'], containsPair('chain_1_model_1_name', 'EngineModel'));
  });

  test('filter disable returns to original sync and the next activation heals', () async {
    await activateByorUpscale();
    await service.setSlotBinding(
      EnhancementConfigurableSlot.upscale,
      _alternateRifeId,
    );
    final fellBack = engine.activeSlotStream.firstWhere((slot) => slot == 0);
    backend.logs.add(BackendLogEntry(
      level: BackendLogLevel.error,
      prefix: 'vf',
      message: 'Disabling filter aji because it has failed',
      timestamp: DateTime.now(),
    ));
    await fellBack;
    expect(engine.isFilterFailed, isTrue);
    expect(backend.props['vf'], isEmpty);
    expect(backend.props['video-sync'], 'display-resample');
    expect(backend.props['interpolation'], 'yes');

    await service.refreshPreflight();
    expect(engine.activeSlot, 5);
    expect(engine.isFilterFailed, isFalse);
    expect(backend.props['video-sync'], 'audio');
  });

  for (final width in [900.0, 600.0]) {
    testWidgets('three semantic cards bind and reset at ${width.toInt()} px', (tester) async {
      await tester.binding.setSurfaceSize(Size(width, 600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var bindings = EnhancementSlotBindings.defaults;
      final actions = <(EnhancementConfigurableSlot, String?)>[];
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => EnhancementCenterPane(
              status: testEnhancementStatus(),
              onImportRuntime: () async {},
              onRemoveRuntime: () async {},
              onSetEnabled: (_) async {},
              onSelectPreset: (_) async {},
              onRefreshPreflight: () async {},
              slotBindings: bindings,
              availableChainOptions: const [
                EnhancementChainOption(
                  id: _alternateRifeId,
                  sourceSlot: 8,
                  chainKey: 'chain_7',
                  label: '备用补帧链',
                  slotCategory: EnhancementConfigurableSlot.interpolate,
                  origin: EnhancementChainOrigin.byor,
                  usesRife: true,
                  modelSummary: 'RIFE 4.25',
                ),
              ],
              onBindSlot: (slot, optionId) async {
                actions.add((slot, optionId));
                setState(() => bindings = bindings.withBinding(slot, optionId));
              },
            ),
          ),
        ),
      ));

      for (final slot in EnhancementConfigurableSlot.values) {
        expect(find.byKey(ValueKey('enhancement-chain-${slot.name}')), findsOneWidget);
      }
      final dropdown = find.byKey(const ValueKey('enhancement-chain-upscale'));
      await tester.ensureVisible(dropdown);
      await tester.tap(dropdown);
      await tester.pumpAndSettle();
      await tester.tap(find.text('备用补帧链 · BYOR').last);
      await tester.pumpAndSettle();
      expect(actions.single, (EnhancementConfigurableSlot.upscale, _alternateRifeId));
      expect(find.text('RIFE 4.25'), findsOneWidget);
      expect(find.text('RIFE 已启用'), findsWidgets);
      await tester.tap(dropdown);
      await tester.pumpAndSettle();
      await tester.tap(find.text('恢复默认').last);
      await tester.pumpAndSettle();
      expect(actions.last, (EnhancementConfigurableSlot.upscale, null));
      expect(tester.takeException(), isNull);
    });
  }
}
