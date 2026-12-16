import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../playback/gpu_compat.dart';
import 'animejanai_quality_engine.dart';

/// Normalizes a user-picked runtime path to the forward-slash form used by
/// `mpv` filter options and by [QualityRuntimeConfig].
String normalizeRuntimePath(String input) =>
    input.trim().replaceAll('\\', '/');

/// Read-only inventory of a user-supplied (BYOR) AnimeJaNai runtime directory.
///
/// The canonical layout parsed here mirrors the official `3.12.5` Windows
/// overlay:
/// ```
/// <root>/animejanai/animejanai.conf
/// <root>/animejanai/inference/aji.dll
/// <root>/animejanai/runtime/**/nvinfer_11.dll
/// <root>/animejanai/onnx/*.onnx
/// <root>/animejanai/rife/rife_v4.26.onnx
/// <root>/animejanai/currentanimejanai.log   (created by aji at runtime)
/// ```
/// Nothing under [rootPath] is ever created, modified or deleted; the scan is
/// strictly read-only and bounded (no full-disk walks).
class EnhancementRuntimeInspection {
  const EnhancementRuntimeInspection({
    required this.rootPath,
    this.error,
    this.confPresent = false,
    this.confReadError,
    this.confContent,
    this.slots = const <QualitySlotSpec>[],
    this.chainOptions = const <EnhancementChainOption>[],
    this.ajiDllPresent = false,
    this.ajiDllPath,
    this.ajiTrtDllPresent = false,
    this.nvinferPresent = false,
    this.nvinferPath,
    this.upscaleModelPresent = false,
    this.verifiedManagedPerformance,
    this.verifiedManagedBalanced,
    this.defaultModelsDamaged = false,
    this.rejectedUpscaleModels = const {},
    this.onnxModelCount = 0,
    this.modelDir,
    this.rifeModelDirPresent = false,
    this.rife426ModelPresent = false,
    this.rejectedManagedRife426 = false,
    this.unavailableRifeSlots = const {},
    this.rife426Path,
    this.statsLogPresent = false,
    this.statsLogPath,
  });

  /// Normalized runtime root as bound by the user.
  final String rootPath;

  /// Non-null when the root itself is missing/unreadable.
  final String? error;

  final bool confPresent;
  final String? confReadError;

  /// Raw `animejanai.conf` text when readable; reused for slot resolution so
  /// the file is only read once per inspection.
  final String? confContent;
  final List<QualitySlotSpec> slots;
  final List<EnhancementChainOption> chainOptions;

  final bool ajiDllPresent;
  final String? ajiDllPath;

  /// `aji_trt.dll` is a diagnostic hint only and never the primary path.
  final bool ajiTrtDllPresent;

  final bool nvinferPresent;
  final String? nvinferPath;

  final bool upscaleModelPresent;
  /// Independent checks for official default profiles. Null leaves model
  /// discovery to releases without pinned file digests.
  final bool? verifiedManagedPerformance;
  final bool? verifiedManagedBalanced;
  final bool defaultModelsDamaged;
  /// Lowercase model stems rejected by the official managed bundle check.
  final Set<String> rejectedUpscaleModels;
  final int onnxModelCount;
  final String? modelDir;

  final bool rifeModelDirPresent;
  final bool rife426ModelPresent;
  /// A damaged official component cannot be rescued by another file with the same selector.
  final bool rejectedManagedRife426;
  /// Source slots using a missing or rejected RIFE model, before explicit bindings.
  final Set<int> unavailableRifeSlots;
  final String? rife426Path;

  final bool statsLogPresent;
  final String? statsLogPath;

  /// Canonical paths (forward slashes) for [QualityRuntimeConfig].
  String get confPath => normalizeRuntimePath(
    p.join(rootPath, 'animejanai', 'animejanai.conf'),
  );

  String get resolvedAjiDllPath =>
      ajiDllPath ??
      normalizeRuntimePath(p.join(rootPath, 'animejanai', 'inference', 'aji.dll'));

  String get resolvedModelDir =>
      modelDir ?? normalizeRuntimePath(p.join(rootPath, 'animejanai', 'onnx'));

  String get resolvedRifeModelDir => normalizeRuntimePath(
    p.join(rootPath, 'animejanai', 'rife'),
  );

  String get resolvedStatsLogPath =>
      statsLogPath ??
      normalizeRuntimePath(
        p.join(rootPath, 'animejanai', 'currentanimejanai.log'),
      );

  /// Canonical view consumed by [evaluateEnhancementPreflight].
  EnhancementRuntimeFiles get files => EnhancementRuntimeFiles(
    ajiDllPresent: ajiDllPresent,
    nvinferPresent: nvinferPresent,
    confPresent: confPresent,
    upscaleModelPresent: upscaleModelPresent,
    rifeModelDirPresent: rifeModelDirPresent,
    rife426ModelPresent: rife426ModelPresent,
  );

  /// A structurally complete runtime. `byorVerified` is a preflight warning
  /// (never blocking): a partial directory can still be inspected and reported.
  bool get verified =>
      error == null &&
      ajiDllPresent &&
      nvinferPresent &&
      confPresent &&
      upscaleModelPresent &&
      rife426ModelPresent;

  /// Human-readable diagnostics hints (never blocking).
  List<String> get warnings => <String>[
    if (error != null) '运行时目录不可用：$error',
    if (confReadError != null) '无法读取 animejanai.conf：$confReadError',
    if (ajiTrtDllPresent && !ajiDllPresent)
      '检测到 aji_trt.dll：它仅作诊断提示，主运行时仍需要 inference/aji.dll。',
    if (!statsLogPresent)
      '尚未发现 currentanimejanai.log（由 aji 在首次推理时创建）。',
  ];
}

/// Scans [rootPath] for the AnimeJaNai runtime layout. Never throws.
Future<EnhancementRuntimeInspection> inspectEnhancementRuntime(
  String rootPath, {
  EnhancementChainOrigin origin = EnhancementChainOrigin.byor,
  String? overlaySha256,
  String? rifeSha256,
}) => Isolate.run(() => _inspectEnhancementRuntime(rootPath, origin, overlaySha256, rifeSha256));

// Only the verified 3.12.5 overlay has this pair of file digests. Other
// releases and user-provided runtimes may legitimately use other models.
const _pinnedOverlay =
    '3196a71c3cad1821c26adc4d4f6c474c163e6099a6f3b8762522aba6dcbcbfe8';
// The optional RIFE archive can be installed independently of the overlay.
const _pinnedRife =
    '6605c66e25286528854dbaa71b28b60ff67607d717ec10d4f253c90868e16d72';

Future<bool> _verifiedModel(File file, int size, String digest) async {
  try {
    if (await FileSystemEntity.isLink(file.path) || await file.length() != size) {
      return false;
    }
    return (await sha256.bind(file.openRead(0, size)).first).toString() == digest;
  } on FileSystemException {
    return false;
  }
}

Future<EnhancementRuntimeInspection> _inspectEnhancementRuntime(
  String rootPath,
  EnhancementChainOrigin origin,
  String? overlaySha256,
  String? rifeSha256,
) async {
  final root = normalizeRuntimePath(rootPath);
  if (root.isEmpty) {
    return const EnhancementRuntimeInspection(
      rootPath: '',
      error: '未选择运行时目录',
    );
  }

  final rootDir = Directory(root);
  bool rootExists;
  try {
    rootExists = await rootDir.exists();
  } catch (error) {
    return EnhancementRuntimeInspection(rootPath: root, error: '$error');
  }
  if (!rootExists) {
    return EnhancementRuntimeInspection(rootPath: root, error: '目录不存在');
  }

  final animejanaiDir = Directory(p.join(root, 'animejanai'));
  final inferenceDir = Directory(p.join(animejanaiDir.path, 'inference'));

  final confFile = File(p.join(animejanaiDir.path, 'animejanai.conf'));
  var confPresent = false;
  String? confReadError;
  String? confContent;
  var slots = const <QualitySlotSpec>[];
  try {
    if (await confFile.exists()) {
      confContent = await confFile.readAsString();
      confPresent = true;
      slots = List.unmodifiable(
        AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(confContent),
      );
    }
  } catch (error) {
    confReadError = '$error';
  }

  final ajiFile = File(p.join(inferenceDir.path, 'aji.dll'));
  var ajiDllPresent = false;
  try {
    ajiDllPresent = await ajiFile.exists();
  } catch (_) {}
  final ajiTrtFile = File(p.join(inferenceDir.path, 'aji_trt.dll'));
  var ajiTrtDllPresent = false;
  try {
    ajiTrtDllPresent = await ajiTrtFile.exists();
  } catch (_) {}

  final nvinfer = await _findFirstFile(
    Directory(p.join(animejanaiDir.path, 'runtime')),
    'nvinfer_11.dll',
    // Official runtime packs nest as
    // runtime/packs/trt-runtime/<version>/nvinfer_11.dll (three hops below
    // `runtime`), so the default depth must be widened here only.
    maxDepth: 4,
  );
  final nvinferFallback = nvinfer ??
      await _findFirstFile(inferenceDir, 'nvinfer_11.dll', maxDepth: 4);

  final modelDir = Directory(p.join(animejanaiDir.path, 'onnx'));
  final modelFiles = await _listFilesBounded(modelDir, maxDepth: 2);
  final onnxCount = modelFiles
      .where((file) => file.path.toLowerCase().endsWith('.onnx'))
      .length;
  bool? verifiedManagedPerformance;
  bool? verifiedManagedBalanced;
  var defaultModelsDamaged = false;
  var selectableModels = modelFiles;
  final rejectedModels = <String>{};
  if (origin == EnhancementChainOrigin.managed &&
      overlaySha256?.toLowerCase() == _pinnedOverlay) {
    const pName = EnhancementDownloadPolicy.performanceModelName;
    const bName = EnhancementDownloadPolicy.balancedModelName;
    final pOk = await _verifiedModel(
      File(p.join(modelDir.path, '$pName.onnx')),
      740318,
      '7b804d87320f37b7269d6e27796046fbd975e95e2aa1f65d5557f52a36282716',
    );
    final bOk = await _verifiedModel(
      File(p.join(modelDir.path, '$bName.onnx')),
      1971970,
      'b308e93c3dda3c4f9f968295b2b7b8d1c0583a711bca53a08d51134d9d1cbd5c',
    );
    if (!pOk) rejectedModels.add(pName.toLowerCase());
    if (!bOk) rejectedModels.add(bName.toLowerCase());
    if (confContent != null &&
        (EnhancementDownloadPolicy.resolveManagedDefaults(confContent, performance: true) != confContent ||
         EnhancementDownloadPolicy.resolveManagedDefaults(confContent, performance: false) != confContent)) {
      defaultModelsDamaged = !pOk && !bOk;
      verifiedManagedPerformance = pOk;
      verifiedManagedBalanced = bOk;
    }
    selectableModels = modelFiles.where((file) =>
        !rejectedModels.contains(p.basenameWithoutExtension(file.path).toLowerCase())).toList();
  }

  final rifeDir = Directory(p.join(animejanaiDir.path, 'rife'));
  var rifeModelDirPresent = false;
  try {
    rifeModelDirPresent = await rifeDir.exists();
  } catch (_) {}
  final rife426File = File(p.join(rifeDir.path, 'rife_v4.26.onnx'));
  final pinnedRife = origin == EnhancementChainOrigin.managed &&
      rifeSha256?.toLowerCase() == _pinnedRife;
  final rife426ModelPresent = pinnedRife
      ? await _verifiedModel(
          rife426File,
          11391702,
          '3a683f91682a46021f715d7fdf3da46e0a37ee933c176efb0175728aafc977d0',
        )
      : await _hasModelBytes(rife426File);
  final rejectedManagedRife426 = pinnedRife && !rife426ModelPresent;
  final unavailableRifeSlots = <int>{};
  final chainOptions = confContent == null
      ? const <EnhancementChainOption>[]
      : await _readChainOptions(
          confContent,
          origin,
          selectableModels,
          await _listFilesBounded(rifeDir, maxDepth: 0),
          rejectedManagedRife426,
          unavailableRifeSlots,
        );

  final statsFile = File(
    p.join(animejanaiDir.path, 'currentanimejanai.log'),
  );
  var statsLogPresent = false;
  try {
    statsLogPresent = await statsFile.exists();
  } catch (_) {}

  return EnhancementRuntimeInspection(
    rootPath: root,
    confPresent: confPresent,
    confReadError: confReadError,
    confContent: confContent,
    slots: slots,
    chainOptions: chainOptions,
    ajiDllPresent: ajiDllPresent,
    ajiDllPath:
        ajiDllPresent ? normalizeRuntimePath(ajiFile.path) : null,
    ajiTrtDllPresent: ajiTrtDllPresent,
    nvinferPresent: nvinferFallback != null,
    nvinferPath:
        nvinferFallback == null ? null : normalizeRuntimePath(nvinferFallback),
    upscaleModelPresent: onnxCount > 0 && !defaultModelsDamaged,
    verifiedManagedPerformance: verifiedManagedPerformance,
    verifiedManagedBalanced: verifiedManagedBalanced,
    defaultModelsDamaged: defaultModelsDamaged,
    rejectedUpscaleModels: Set.unmodifiable(rejectedModels),
    onnxModelCount: onnxCount,
    modelDir: normalizeRuntimePath(modelDir.path),
    rifeModelDirPresent: rifeModelDirPresent,
    rife426ModelPresent: rife426ModelPresent,
    rejectedManagedRife426: rejectedManagedRife426,
    unavailableRifeSlots: Set.unmodifiable(unavailableRifeSlots),
    rife426Path:
        rife426ModelPresent ? normalizeRuntimePath(rife426File.path) : null,
    statsLogPresent: statsLogPresent,
    statsLogPath:
        statsLogPresent ? normalizeRuntimePath(statsFile.path) : null,
  );
}

Future<List<EnhancementChainOption>> _readChainOptions(
  String content,
  EnhancementChainOrigin origin,
  List<File> modelFiles,
  List<File> rifeFiles,
  bool rejectedManagedRife426,
  Set<int> unavailableRifeSlots,
) async {
  final models = _indexModels(modelFiles);
  final rifeModels = _indexModels(rifeFiles);
  final availability = <String, bool>{};

  Future<bool> hasModel(Map<String, List<File>> inventory, String name) async {
    for (final file in inventory[name.toLowerCase()] ?? const <File>[]) {
      final cached = availability[file.path];
      if (cached ?? await _hasModelBytes(file)) {
        availability[file.path] = true;
        return true;
      }
      availability[file.path] = false;
    }
    return false;
  }

  // Match AnimeJaNaiQualityEngine's chain flags, including mixed case.
  bool enabled(String? raw) => switch (raw?.trim().toLowerCase()) {
    'yes' || 'true' => true,
    _ => false,
  };

  final options = <EnhancementChainOption>[];
  final sections = AnimeJaNaiQualityEngine.readConfSections(content);
  for (final section in sections.entries) {
    final match = AnimeJaNaiQualityEngine.slotHeaderPattern.firstMatch(section.key);
    final slot = int.tryParse(match?.group(1) ?? '');
    if (slot == null || slot == 0 || section.key != 'slot_$slot') continue;

    final chains = <String, Map<String, String>>{};
    for (final entry in section.value.entries) {
      final match = AnimeJaNaiQualityEngine.chainKeyPattern.firstMatch(entry.key);
      if (match == null) continue;
      final chain = chains.putIfAbsent(match.group(1)!, () => <String, String>{});
      chain[entry.key.substring(match.end)] = entry.value;
    }
    for (final entry in chains.entries) {
      final chain = entry.value;
      final usesUpscale = enabled(chain['upscale']);
      final usesRife = enabled(chain['rife']);
      if (!usesUpscale && !usesRife) continue;
      final rifeVersion = _rifeVersion(chain['rife_model']);
      if (usesRife &&
          (rifeVersion == null ||
              (rifeVersion == '4.26' && rejectedManagedRife426) ||
              !await hasModel(rifeModels, 'rife_v$rifeVersion'))) {
        unavailableRifeSlots.add(slot);
        continue;
      }

      final modelNames = <String>[
        if (usesUpscale)
          for (final field in chain.entries)
            if (RegExp(r'^model_\d+_name$').hasMatch(field.key) &&
                field.value.isNotEmpty)
              field.value,
      ];
      if (usesUpscale &&
          (chain['model_1_name']?.isNotEmpty != true ||
              !(await Future.wait(modelNames.map((name) => hasModel(models, name))))
                  .every((available) => available))) {
        continue;
      }
      final summary = <String>[
        for (final model in modelNames)
          if (_safeDisplayName(model) case final String name) name,
        if (usesRife) 'RIFE $rifeVersion',
      ].join(' · ');
      final profileName = _safeDisplayName(section.value['profile_name']);
      options.add(EnhancementChainOption(
        id: '${origin.name}:s$slot:${entry.key}',
        sourceSlot: slot,
        chainKey: entry.key,
        label: profileName == null || chains.length == 1
            ? profileName ?? '槽位 $slot · 链 ${entry.key.substring(6)}'
            : '$profileName · 链 ${entry.key.substring(6)}',
        slotCategory: switch ((usesUpscale, usesRife)) {
          (true, true) => EnhancementConfigurableSlot.dualEngine,
          (true, false) => EnhancementConfigurableSlot.upscale,
          _ => EnhancementConfigurableSlot.interpolate,
        },
        origin: origin,
        usesRife: usesRife,
        modelSummary: summary,
      ));
    }
  }
  options.sort((a, b) {
    final bySlot = a.sourceSlot.compareTo(b.sourceSlot);
    return bySlot == 0 ? a.chainKey.compareTo(b.chainKey) : bySlot;
  });
  return List<EnhancementChainOption>.unmodifiable(options);
}

Map<String, List<File>> _indexModels(List<File> files) {
  final models = <String, List<File>>{};
  for (final file in files) {
    final ext = p.extension(file.path).toLowerCase();
    if (!const <String>{'.onnx', '.engine', '.trt'}.contains(ext)) continue;
    final basename = p.basename(file.path).toLowerCase();
    for (final key in <String>[basename, p.basenameWithoutExtension(basename)]) {
      models.putIfAbsent(key, () => <File>[]).add(file);
    }
  }
  return models;
}

Future<bool> _hasModelBytes(File file) async {
  try {
    return !await FileSystemEntity.isLink(file.path) && await file.length() > 0;
  } on FileSystemException {
    return false;
  }
}

String? _rifeVersion(String? model) {
  // The config v3 selector uses values such as 426 for rife_v4.26.onnx.
  final selector = model == null || model.isEmpty ? '426' : model;
  if (RegExp(r'^\d{2,3}$').hasMatch(selector)) {
    return '${selector[0]}.${selector.substring(1)}';
  }
  final version = RegExp(r'^(?:rife_v)?(\d+\.\d+)(?:\.onnx)?$')
      .firstMatch(selector.toLowerCase());
  return version?.group(1);
}

String? _safeDisplayName(String? raw) {
  if (raw == null || raw.isEmpty || RegExp(r'[:/\\\x00-\x1f]').hasMatch(raw)) {
    return null;
  }
  return raw.length > 120 ? '${raw.substring(0, 120)}…' : raw;
}

/// Picks the adapter that represents the enhancement device: an active NVIDIA
/// adapter wins, otherwise the first NVIDIA adapter, otherwise the active
/// adapter, otherwise the first one. Returns `null` for an empty list.
GpuAdapterInfo? selectEnhancementAdapter(List<GpuAdapterInfo> adapters) {
  if (adapters.isEmpty) return null;
  final nvidia = adapters.where((adapter) => adapter.isNvidia).toList();
  if (nvidia.isNotEmpty) {
    return nvidia.firstWhere(
      (adapter) => adapter.active,
      orElse: () => nvidia.first,
    );
  }
  return adapters.firstWhere(
    (adapter) => adapter.active,
    orElse: () => adapters.first,
  );
}

/// Converts a native adapter record into the pure preflight model.
EnhancementGpuInfo toEnhancementGpuInfo(GpuAdapterInfo adapter) {
  final name = adapter.description.trim().isEmpty
      ? adapter.deviceIdString.trim()
      : adapter.description.trim();
  return EnhancementGpuInfo(
    vendorId: adapter.vendorId,
    name: name,
    driverVersion: adapter.driverVersion,
  );
}

/// Fallback GPU record when the native runner reported no adapters at all.
EnhancementGpuInfo get unknownEnhancementGpu =>
    const EnhancementGpuInfo(vendorId: 0, name: '', driverVersion: '');

Future<String?> _findFirstFile(
  Directory dir,
  String fileName, {
  int maxDepth = 2,
}) async {
  final files = await _listFilesBounded(dir, maxDepth: maxDepth);
  final normalized = fileName.toLowerCase();
  for (final file in files) {
    if (p.basename(file.path).toLowerCase() == normalized) {
      return file.path;
    }
  }
  return null;
}

/// Bounded breadth-first file listing used by the read-only inspector.
///
/// [maxDepth] counts directory hops below [dir]; [maxEntries] and
/// [_maxDirectories] cap pathological trees so a wrongly bound drive root can
/// never stall startup.
Future<List<File>> _listFilesBounded(
  Directory dir, {
  required int maxDepth,
  int maxEntries = 4000,
}) async {
  final results = <File>[];
  var directoryBudget = 512;
  final queue = <({Directory dir, int depth})>[(dir: dir, depth: 0)];
  while (queue.isNotEmpty && results.length < maxEntries) {
    final current = queue.removeAt(0);
    if (directoryBudget-- <= 0) break;
    try {
      await for (final entity in current.dir.list(followLinks: false)) {
        if (entity is File) {
          results.add(entity);
          if (results.length >= maxEntries) break;
        } else if (entity is Directory && current.depth < maxDepth) {
          queue.add((dir: entity, depth: current.depth + 1));
        }
      }
    } catch (_) {
      // Unreadable subdirectory: skip it, keep the rest of the scan alive.
    }
  }
  return results;
}
