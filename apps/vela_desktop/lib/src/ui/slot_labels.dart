import 'package:vela_core/vela_core.dart';

/// Plain-language primary label for a quality slot (single source of truth).
///
/// A Vela slot keeps its semantic label when the user replaces its chain.
/// Custom slots always prefer the user's real custom name when present.
String qualitySlotPrimaryLabel(QualitySlotSpec spec) {
  final customName = spec.name.trim();
  if (spec.customSlotId != null && customName.isNotEmpty) {
    return customName;
  }
  if (spec.slotIndex == 0 || (!spec.usesUpscale && !spec.usesRife)) {
    return QualityTierLabels.passthrough;
  }
  return switch (spec.tier) {
    QualityTier.flagship => QualityTierLabels.dualEngine,
    QualityTier.upscaleOnly => QualityTierLabels.upscale,
    QualityTier.interpolationOnly => QualityTierLabels.interpolate,
    _ when spec.usesUpscale && spec.usesRife => QualityTierLabels.dualEngine,
    _ when spec.usesRife => QualityTierLabels.interpolate,
    _ => QualityTierLabels.upscale,
  };
}

/// Plain-language primary label for an [EnhancementPreset].
String enhancementPresetPrimaryLabel(EnhancementPreset preset) =>
    preset.displayName;

String enhancementStatusLabel(EnhancementStatus status) =>
    switch (status.activation) {
      EnhancementActivation.active =>
        '${enhancementPresetPrimaryLabel(status.effectivePreset)} 已启用',
      EnhancementActivation.ready => '${QualityTierLabels.passthrough}直通',
      _ => status.headline,
    };

String qualitySlotLabelWithModel(QualitySlotSpec spec) {
  final primary = qualitySlotPrimaryLabel(spec);
  final model = qualitySlotModelSubtitle(spec);
  return model == null ? primary : '$primary · $model';
}

/// Resolves a plain-language label for a persisted slot index on home cards.
String qualitySlotLabelForIndex(int slotIndex, List<QualitySlotSpec> slots) {
  for (final slot in slots) {
    if (slot.slotIndex == slotIndex) {
      return qualitySlotPrimaryLabel(slot);
    }
  }
  return slotIndex == 0 ? QualityTierLabels.passthrough : '画质档位 $slotIndex';
}

final RegExp _slotNumberTokenPattern = RegExp(
  r'(?<![A-Za-z0-9])(?:Vela\s*)?S\d+(?![A-Za-z0-9])',
  caseSensitive: false,
);
final RegExp _chineseSlotTokenPattern = RegExp(r'槽位\s*\d+');
final RegExp _jargonAssignmentPattern = RegExp(
  r'\b(?:video-sync|tscale|interpolation|hwdec|gpu-api|vo)\s*=\s*[^\s·•|,;/()]+',
  caseSensitive: false,
);
final RegExp _jargonKeywordPattern = RegExp(
  r'\b(?:display-resample|oversample|video-sync|tscale|interpolation)\b',
  caseSensitive: false,
);
final RegExp _emptyParensPattern = RegExp(r'[（(]\s*[)）]');
final RegExp _edgeTrimPattern = RegExp(r'^[\s\-–:,/]+|[\s\-–:,/]+$');

/// Concise, human-readable model/chain subtitle for non-passthrough slots.
///
/// Returns `null` for S0/原画, when the cleaned text would be empty, or when it
/// merely duplicates [qualitySlotPrimaryLabel]. Strips redundant `S3 · Vela S2`
/// dual numbering and engineering jargon (`display-resample`, `video-sync`,
/// `tscale=oversample`).
String? qualitySlotModelSubtitle(QualitySlotSpec spec) {
  if (spec.slotIndex == 0 || (!spec.usesUpscale && !spec.usesRife)) {
    return null;
  }

  var cleaned = spec.name.trim();
  if (cleaned.isEmpty) return null;

  cleaned = cleaned
      .replaceAll(RegExp(r'超分\s*\+\s*补帧'), QualityTierLabels.dualEngine)
      .replaceAll(_jargonAssignmentPattern, ' ')
      .replaceAll(_jargonKeywordPattern, ' ')
      .replaceAll(_slotNumberTokenPattern, ' ')
      .replaceAll(_chineseSlotTokenPattern, ' ')
      .replaceAll(_emptyParensPattern, ' ');

  final parts = <String>[];
  for (final rawPart in cleaned.split(RegExp(r'[·•|]+'))) {
    final normalized = rawPart
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceAll(_edgeTrimPattern, '')
        .trim();
    if (normalized.isNotEmpty) {
      parts.add(normalized);
    }
  }

  if (parts.isEmpty) return null;
  final result = parts.join(' · ');
  final primary = qualitySlotPrimaryLabel(spec);
  if (result == primary || result == QualityTierLabels.passthrough ||
      result == '${QualityTierLabels.passthrough}直通' || result == '直通') {
    return null;
  }
  return result;
}

/// Shared by the playback OSD quality pill and other slot surfaces.
String slotTierSuffix(QualitySlotSpec spec) => qualitySlotPrimaryLabel(spec);
