// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';
import 'control_center_widgets.dart';

class CustomSlotRiskDialog extends StatelessWidget {
  const CustomSlotRiskDialog({super.key, required this.feature});

  final EnhancementHighRiskFeature feature;

  static Future<bool> confirm(
    BuildContext context,
    EnhancementHighRiskFeature feature,
  ) async {
    final tokens = VelaAppearanceScope.of(context);
    return await showDialog<bool>(
      context: context,
      builder: (_) => VelaAppearanceScope(
        tokens: tokens,
        child: CustomSlotRiskDialog(feature: feature),
      ),
    ) ?? false;
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final (title, risk, reset) = switch (feature) {
      EnhancementHighRiskFeature.unlockRangeEnvelope => (
        '解除画质范围保护',
        '解除引擎的分辨率和帧率保护，改按本方案的条件链运行。高分辨率或高帧率可能耗尽显存、掉帧或使滤镜失效。',
        '关闭「解除 1080p / 31 fps 保护」即可恢复。',
      ),
      EnhancementHighRiskFeature.preUpscaleResize => (
        '输入前预缩放',
        '超分前改变输入尺寸可能损失细节、增加显存占用，或使模型无法处理输入。',
        '关闭该条件链的「输入前预缩放」即可恢复。',
      ),
      EnhancementHighRiskFeature.tripleModelCascade => (
        '启用第 3 级模型',
        '串联三个模型会增加显存占用和处理延时，连续锐化还可能放大画面伪影。',
        '移除第 3 级模型即可恢复。',
      ),
      EnhancementHighRiskFeature.globalEngineOverrides => (
        '覆盖全局引擎参数',
        '参数保存后会重建增强滤镜链，可能短暂中断增强，并影响所有 AI 方案。',
        '点击「还原引擎默认」并保存即可恢复。',
      ),
      EnhancementHighRiskFeature.rawSlotIni => (
        '启用单槽 Raw INI',
        '额外参数可能与模型或当前运行时不兼容，导致滤镜加载失败。',
        '关闭「单槽 Raw INI」即可移除本槽额外参数。',
      ),
    };
    return AlertDialog(
      backgroundColor: tokens.surfaceColor,
      shape: const RoundedRectangleBorder(
        borderRadius: VelaVisualTokensFlutterX.dialogRadius,
      ),
      title: Text(title, style: const TextStyle(
        color: kControlCenterWarning,
        fontSize: VelaTypographyTokens.title,
      )),
      content: Text(
        '$risk\n\n$reset 触发 R4 保护时会自动回退到原画（S0）。',
        style: const TextStyle(fontSize: VelaTypographyTokens.body),
      ),
      actions: [
        TextButton(
          style: TextButton.styleFrom(foregroundColor: tokens.accentColor),
          onPressed: () => Navigator.pop(context, false),
          child: const Text('取消'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: tokens.accentColor,
            foregroundColor: tokens.surfaceColor,
          ),
          onPressed: () => Navigator.pop(context, true),
          child: const Text('确认开启'),
        ),
      ],
    );
  }
}
