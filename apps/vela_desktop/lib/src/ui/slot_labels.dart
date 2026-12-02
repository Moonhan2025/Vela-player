import 'package:vela_core/vela_core.dart';

/// Plain-language primary label for a quality slot (single source of truth).
///
/// Maps technical slot capabilities directly to user-facing terms:
/// `'原画'`, `'超分'`, `'补帧'`, or `'超分+补帧'`.
String qualitySlotPrimaryLabel(QualitySlotSpec spec) {
  if (spec.slotIndex == 0 || (!spec.usesUpscale && !spec.usesRife)) {
    return '原画';
  }
  if (spec.usesUpscale && spec.usesRife) return '超分+补帧';
  if (spec.usesRife) return '补帧';
  return '超分';
}

/// Plain-language primary label for an [EnhancementPreset].
String enhancementPresetPrimaryLabel(EnhancementPreset preset) {
  return switch (preset) {
    EnhancementPreset.s0Passthrough => '原画',
    EnhancementPreset.s1UpscaleRife => '超分+补帧',
    EnhancementPreset.s2AjiBalanced => '超分',
    EnhancementPreset.s3RifeOnly => '补帧',
  };
}

/// Resolves a plain-language label for a persisted slot index on home cards.
String qualitySlotLabelForIndex(int slotIndex, List<QualitySlotSpec> slots) {
  for (final slot in slots) {
    if (slot.slotIndex == slotIndex) {
      return qualitySlotPrimaryLabel(slot);
    }
  }
  return slotIndex == 0 ? '原画' : '画质档位 $slotIndex';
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
  if (result == primary || result == '原画' || result == '原画直通' || result == '直通') {
    return null;
  }
  return result;
}

/// Tier suffix derived from the parsed chain flags (never from slot index).
/// Shared by the playback OSD quality pill and other slot surfaces so labels
/// stay consistent.
String slotTierSuffix(QualitySlotSpec spec) => qualitySlotPrimaryLabel(spec);
