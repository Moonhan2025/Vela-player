import 'package:vela_core/vela_core.dart';

/// Keep imported slots first, with machine-local shader paths for matching IDs.
List<Map<String, Object?>> mergeEnhancementSlots(
  List<CustomEnhancementSlot> current,
  List<CustomEnhancementSlot> incoming,
) {
  final local = {for (final slot in current) slot.id: slot};
  final merged = {
    for (final slot in incoming)
      slot.id: slot.copyWith(
        postProcess: slot.postProcess.copyWith(
          glslShaderPaths: local[slot.id]?.postProcess.glslShaderPaths,
        ),
      ),
  };
  for (final slot in current) {
    merged.putIfAbsent(slot.id, () => slot);
  }
  if (merged.length > kMaxCustomEnhancementSlots) {
    throw const FormatException('合并后自定义画质槽超过 $kMaxCustomEnhancementSlots 个上限');
  }
  return [for (final slot in merged.values) slot.toJson()];
}
