import 'package:vela_core/vela_core.dart';

/// Tier suffix derived from the parsed chain flags (never from slot index).
/// Shared by the playback OSD quality pill and the empty-stage slot preview
/// strip so both surfaces always label a slot identically.
String slotTierSuffix(QualitySlotSpec spec) {
  if (spec.usesUpscale && spec.usesRife) return '超分+RIFE';
  if (spec.usesRife) return 'RIFE 补帧';
  return '超分';
}