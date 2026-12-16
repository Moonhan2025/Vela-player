import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import 'animejanai_quality_engine.dart';

/// Result of building the native-first `animejanai.conf` overlay.
class EnhancementConfOverlayResult {
  const EnhancementConfOverlayResult({
    required this.content,
    required this.overlayPath,
    required this.written,
    this.customSlotPhysicalIndices = const {},
  });

  final String content;
  final String overlayPath;

  /// Whether [overlayPath] was actually written (false for
  /// `persistToDisk: false` test setups).
  final bool written;
  final Map<String, int> customSlotPhysicalIndices;
}

/// Field-level `[global]` overlay that enforces the M5a native-first runtime
/// properties without touching the user's BYOR directory.
///
/// Applies the native-first fields and replaces the chains of explicitly
/// configured slots. Other sections keep their original content and order.
abstract final class EnhancementConfOverlay {
  static const Map<String, String> nativeFirstValues = <String, String>{
    'backend': EnhancementNativeFirst.backend,
    'native': EnhancementNativeFirst.native,
    'backend_auto_fallback': EnhancementNativeFirst.backendAutoFallback,
  };

  static const presets = <EnhancementConfigurableSlot, EnhancementPreset>{
    EnhancementConfigurableSlot.upscale: EnhancementPreset.s2AjiBalanced,
    EnhancementConfigurableSlot.interpolate: EnhancementPreset.s3RifeOnly,
    EnhancementConfigurableSlot.dualEngine: EnhancementPreset.s1UpscaleRife,
  };

  /// Resolves target slot numbers before editing any chains. BYOR profiles
  /// can put their default presets at arbitrary physical slot numbers.
  static Map<EnhancementConfigurableSlot, int> resolveTargets(
    String source,
    List<QualitySlotSpec> slots,
  ) {
    final occupied = <int>{0, for (final slot in slots) slot.slotIndex};
    final targets = <EnhancementConfigurableSlot, int>{};
    for (final entry in presets.entries) {
      final target = EnhancementPresetResolver.resolveSlot(
        preset: entry.value,
        slots: slots,
      );
      if (target != null) targets[entry.key] = target;
    }
    final sections = AnimeJaNaiQualityEngine.readConfSections(source);
    for (final section in sections.entries) {
      final match = AnimeJaNaiQualityEngine.slotHeaderPattern.firstMatch(section.key);
      final index = int.tryParse(match?.group(1) ?? '');
      if (index != null && section.value.keys.any(
        AnimeJaNaiQualityEngine.chainKeyPattern.hasMatch,
      )) {
        occupied.add(index);
      }
    }
    const preferred = <EnhancementConfigurableSlot, int>{
      EnhancementConfigurableSlot.upscale: 2,
      EnhancementConfigurableSlot.interpolate: 3,
      EnhancementConfigurableSlot.dualEngine: 1,
    };
    for (final slot in presets.keys) {
      if (targets.containsKey(slot)) continue;
      var index = preferred[slot]!;
      if (occupied.contains(index)) {
        index = 1;
        while (occupied.contains(index)) {
          index++;
        }
      }
      targets[slot] = index;
      occupied.add(index);
    }
    return targets;
  }

  static String applyBindings(
    String source,
    Map<EnhancementConfigurableSlot, EnhancementChainOption> bindings,
    Map<EnhancementConfigurableSlot, int> targets, {
    GlobalEngineOverrides globalEngineOverrides = GlobalEngineOverrides.defaults,
  }) => applyNativeFirst(
    _bindSlots(source, bindings, targets),
    globalEngineOverrides: globalEngineOverrides,
  );

  static String _bindSlots(
    String source,
    Map<EnhancementConfigurableSlot, EnhancementChainOption> bindings,
    Map<EnhancementConfigurableSlot, int> targets, {
    String? bindingSource,
  }) {
    if (bindings.isEmpty) return source;
    // A saved binding points into the original inventory, even after upgrade.
    final sections = AnimeJaNaiQualityEngine.readConfSections(bindingSource ?? source);
    final replacements = <String, List<String>>{};
    for (final entry in bindings.entries) {
      final option = entry.value;
      final sourceFields = sections['slot_${option.sourceSlot}'];
      final prefix = '${option.chainKey}_';
      final selectedFields = <String>[
        for (final field in sourceFields?.entries ??
            const <MapEntry<String, String>>[])
          if (field.key.startsWith(prefix))
            'chain_1_${field.key.substring(prefix.length)}=${field.value}',
      ];
      final target = targets[entry.key];
      if (target == null || selectedFields.isEmpty) {
        throw StateError('Selected AnimeJaNai chain is unavailable.');
      }
      replacements['slot_$target'] = <String>[
        '${AnimeJaNaiQualityEngine.semanticSlotComment}${entry.key.name}',
        'profile_name=${option.label}',
        ...selectedFields,
      ];
    }

    final output = <String>[];
    final written = <String>{};
    var section = '';
    for (final line in source.split(RegExp(r'\r?\n'))) {
      final trimmed = line.trim();
      if (trimmed.startsWith('[') && trimmed.endsWith(']')) {
        section = trimmed.substring(1, trimmed.length - 1).trim();
        output.add(line);
        if (replacements.containsKey(section) && written.add(section)) {
          output.addAll(replacements[section]!);
        }
      } else if (!replacements.containsKey(section) ||
          (!AnimeJaNaiQualityEngine.chainKeyPattern.hasMatch(trimmed) &&
              !trimmed.startsWith(AnimeJaNaiQualityEngine.semanticSlotComment) &&
              trimmed.split('=').first.trim() != 'profile_name')) {
        output.add(line);
      }
    }
    for (final entry in replacements.entries) {
      if (!written.contains(entry.key)) {
        output.addAll(<String>['', '[${entry.key}]', ...entry.value]);
      }
    }
    return output.join('\n');
  }

  /// An unbound, externally configured runtime owns its backend policy.
  static bool _legacyTensorRt(String source) {
    final sections = AnimeJaNaiQualityEngine.readConfSections(source);
    for (final section in sections.entries) {
      if (section.key.toLowerCase() != 'global') continue;
      for (final field in section.value.entries) {
        if (field.key.toLowerCase() == 'backend' &&
            field.value.isNotEmpty &&
            field.value.toLowerCase() != 'tensorrt') {
          return false;
        }
      }
    }
    return true;
  }

  static bool shouldProtectLegacy(
    String source,
    List<CustomEnhancementSlot> customSlots,
  ) => _legacyTensorRt(source) &&
      hasMixedPlaybackSlots(_appendCustomSlots(source, const {}, customSlots).content);

  /// Check each selectable chain, including resolution-dependent alternatives
  /// and workshop slots. A dual chain alone is not a pure upscale chain.
  static bool hasMixedPlaybackSlots(String source) {
    bool enabled(String? value) => switch (value?.toLowerCase()) {
      'true' || 'yes' => true,
      _ => false,
    };
    var hasRife = false;
    var hasPureUpscale = false;
    final sections = AnimeJaNaiQualityEngine.readConfSections(source);
    for (final section in sections.entries) {
      final match = AnimeJaNaiQualityEngine.slotHeaderPattern.firstMatch(section.key);
      if (match == null || int.tryParse(match.group(1)!) == 0) continue;
      final fields = section.value;
      final chains = fields.keys
          .map(AnimeJaNaiQualityEngine.chainKeyPattern.firstMatch)
          .whereType<RegExpMatch>()
          .map((match) => match.group(1)!)
          .toSet();
      for (final chain in chains) {
        if (enabled(fields['${chain}_rife'])) {
          hasRife = true;
        } else if (enabled(fields['${chain}_upscale'])) {
          hasPureUpscale = true;
        }
        if (hasRife && hasPureUpscale) return true;
      }
    }
    return false;
  }

  /// Applies the native-first fields to [source] and returns the overlay text.
  static String applyNativeFirst(
    String source, {
    GlobalEngineOverrides globalEngineOverrides = GlobalEngineOverrides.defaults,
  }) => _applyGlobals(source, globalEngineOverrides, nativeFirst: true);

  static String _applyGlobals(
    String source,
    GlobalEngineOverrides globalEngineOverrides, {
    required bool nativeFirst,
  }) {
    final values = {
      if (globalEngineOverrides.reuseHeldFrames == null &&
          (nativeFirst || _legacyTensorRt(source)) &&
          hasMixedPlaybackSlots(source))
        'reuse_held_frames': 'no',
      ...globalEngineOverrides.toGlobalIniEntries(),
      if (nativeFirst) ...nativeFirstValues,
    };
    if (values.isEmpty) return source;
    final lines = source.split(RegExp(r'\r?\n'));
    final output = <String>[];
    final seen = <String>{};
    var inGlobal = false;
    var globalSeen = false;

    void insertMissing() {
      for (final entry in values.entries) {
        if (!seen.contains(entry.key)) {
          output.add('${entry.key}=${entry.value}');
        }
      }
    }

    for (final rawLine in lines) {
      final trimmed = rawLine.trim();
      if (trimmed.startsWith('[') && trimmed.endsWith(']')) {
        if (inGlobal) {
          insertMissing();
        }
        final section = trimmed.substring(1, trimmed.length - 1).trim();
        inGlobal = section.toLowerCase() == 'global';
        if (inGlobal) {
          globalSeen = true;
          seen.clear();
        }
        output.add(rawLine);
        continue;
      }

      if (!inGlobal) {
        output.add(rawLine);
        continue;
      }

      final isComment =
          trimmed.startsWith('#') || trimmed.startsWith(';');
      final equals = isComment ? -1 : trimmed.indexOf('=');
      if (equals > 0) {
        final key = trimmed.substring(0, equals).trim();
        final normalizedKey = key.toLowerCase();
        final canonicalValue = values[normalizedKey];
        if (canonicalValue != null) {
          // Rewrite every occurrence inside [global] to the canonical value:
          // a duplicated key must not silently re-enable auto fallback.
          output.add('$normalizedKey=$canonicalValue');
          seen.add(normalizedKey);
          continue;
        }
      }
      output.add(rawLine);
    }

    if (inGlobal) {
      insertMissing();
    }

    if (!globalSeen) {
      output.insertAll(0, <String>[
        '[global]',
        for (final entry in values.entries)
          '${entry.key}=${entry.value}',
        '',
      ]);
    }

    return output.join('\n');
  }

  static ({String content, Map<String, int> indices}) _appendCustomSlots(
    String bindingsContent,
    Map<EnhancementConfigurableSlot, int> targets,
    List<CustomEnhancementSlot> customSlots,
  ) {
    if (customSlots.isEmpty) return (content: bindingsContent, indices: const {});
    final occupied = <int>{
      0,
      ...targets.values,
      ...AnimeJaNaiQualityEngine.readConfSections(bindingsContent).keys
          .map((section) => AnimeJaNaiQualityEngine.slotHeaderPattern.firstMatch(section))
          .whereType<RegExpMatch>()
          .map((match) => int.parse(match.group(1)!)),
    };
    final indices = <String, int>{};
    final output = StringBuffer(bindingsContent);
    var index = 1;
    for (final slot in customSlots) {
      if (!slot.requiresAiRuntime || indices.containsKey(slot.id)) continue;
      while (occupied.contains(index)) {
        index++;
      }
      indices[slot.id] = index;
      output
        ..writeln()
        ..writeln('[slot_${index++}]')
        ..writeln('${AnimeJaNaiQualityEngine.experimentalSlotComment}${slot.isExperimental}')
        ..writeln('${AnimeJaNaiQualityEngine.speedPolicyComment}${slot.speedPolicy.name}')
        ..writeln(slot.toSlotIniLines().join('\n'));
    }
    return (content: output.toString(), indices: Map.unmodifiable(indices));
  }

  /// Reads [sourceConfPath], builds the overlay and (when [persistToDisk])
  /// atomically writes it to [overlayPath] through a `.tmp` sibling.
  ///
  /// The source file is only read, never written.
  static Future<EnhancementConfOverlayResult> build({
    required String sourceConfPath,
    required String overlayPath,
    String? sourceContent,
    String? managedModelDir,
    bool? verifiedManagedPerformance,
    bool? verifiedManagedBalanced,
    Map<EnhancementConfigurableSlot, EnhancementChainOption> bindings = const {},
    Map<EnhancementConfigurableSlot, int> targets = const {},
    List<CustomEnhancementSlot> customSlots = const [],
    GlobalEngineOverrides globalEngineOverrides = GlobalEngineOverrides.defaults,
    bool nativeFirst = true,
    bool persistToDisk = true,
  }) async {
    final source = sourceContent ?? await File(sourceConfPath).readAsString();
    var defaults = source;
    if (managedModelDir != null && managedModelDir.isNotEmpty) {
      Future<bool> available(String stem) async {
        final model = await File(p.join(managedModelDir, '$stem.onnx')).stat();
        return model.type == FileSystemEntityType.file && model.size > 0;
      }
      // A failed digest cannot be overridden by a non-empty file on disk.
      final pinned = verifiedManagedPerformance != null || verifiedManagedBalanced != null;
      defaults = EnhancementDownloadPolicy.resolveManagedDefaults(
        source,
        performance: pinned
            ? verifiedManagedPerformance == true
            : await available(EnhancementDownloadPolicy.performanceModelName),
        balanced: pinned
            ? verifiedManagedBalanced == true
            : await available(EnhancementDownloadPolicy.balancedModelName),
      );
    }
    final slots = _appendCustomSlots(
      _bindSlots(defaults, bindings, targets, bindingSource: source),
      targets,
      customSlots,
    );
    final content = _applyGlobals(
      slots.content, globalEngineOverrides, nativeFirst: nativeFirst,
    );
    if (persistToDisk) {
      if (p.equals(p.absolute(sourceConfPath), p.absolute(overlayPath))) {
        throw ArgumentError('The AnimeJaNai overlay needs a separate path.');
      }
      final overlay = File(overlayPath);
      await overlay.parent.create(recursive: true);
      final temp = File('$overlayPath.tmp');
      if (await FileSystemEntity.isLink(temp.path)) {
        throw FileSystemException('The overlay temporary file is a link.');
      }
      await temp.writeAsString(content);
      await temp.rename(overlayPath);
    }
    return EnhancementConfOverlayResult(
      content: content,
      overlayPath: overlayPath,
      written: persistToDisk,
      customSlotPhysicalIndices: slots.indices,
    );
  }
}
