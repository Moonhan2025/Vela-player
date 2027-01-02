import 'dart:async';

import 'package:flutter/foundation.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import '../../config/index.dart' show resolveShortcutUsbHidUsage;
import '../appearance_tokens_ext.dart';
import 'control_center_widgets.dart';

class ShortcutsSettingsPane extends StatelessWidget {
  const ShortcutsSettingsPane({
    super.key,
    required this.configListenable,
    required this.holdBoostRate,
    required this.onRebind,
    required this.onResetAction,
    required this.onResetAll,
    required this.onHoldBoostRateChanged,
    required this.onMouseWheelActionChanged,
    required this.onMouseDoubleClickActionChanged,
    this.onRecordingStateChanged,
    this.onToast,
  });

  final ValueListenable<ShortcutConfig> configListenable;
  final double holdBoostRate;
  final FutureOr<ShortcutRebindResult> Function(
    ShortcutAction action,
    bool isSecondary,
    ShortcutChord? chord,
  ) onRebind;
  final ValueChanged<ShortcutAction> onResetAction;
  final VoidCallback onResetAll;
  final ValueChanged<double> onHoldBoostRateChanged;
  final ValueChanged<MouseWheelAction> onMouseWheelActionChanged;
  final ValueChanged<MouseDoubleClickAction> onMouseDoubleClickActionChanged;
  final ValueChanged<bool>? onRecordingStateChanged;
  final ValueChanged<String>? onToast;

  @override
  Widget build(BuildContext context) => _ShortcutEditor(pane: this);
}

class _ShortcutEditor extends StatefulWidget {
  const _ShortcutEditor({required this.pane});

  final ShortcutsSettingsPane pane;

  @override
  State<_ShortcutEditor> createState() => _ShortcutEditorState();
}

class _ShortcutEditorState extends State<_ShortcutEditor> {
  static const _boostRates = <double>[1.5, 2, 2.5, 3];
  static final _modifiers = {
    PhysicalKeyboardKey.controlLeft,
    PhysicalKeyboardKey.controlRight,
    PhysicalKeyboardKey.shiftLeft,
    PhysicalKeyboardKey.shiftRight,
    PhysicalKeyboardKey.altLeft,
    PhysicalKeyboardKey.altRight,
    PhysicalKeyboardKey.metaLeft,
    PhysicalKeyboardKey.metaRight,
  };

  final _recordingFocus = FocusNode(debugLabel: 'Shortcut recorder');
  ({ShortcutAction action, bool isSecondary})? _recording;

  void _startRecording(ShortcutAction action, bool isSecondary) {
    final wasRecording = _recording != null;
    setState(() => _recording = (action: action, isSecondary: isSecondary));
    _recordingFocus.requestFocus();
    if (!wasRecording) widget.pane.onRecordingStateChanged?.call(true);
  }

  void _finishRecording() {
    if (_recording == null) return;
    setState(() => _recording = null);
    _recordingFocus.unfocus(disposition: UnfocusDisposition.previouslyFocusedChild);
    widget.pane.onRecordingStateChanged?.call(false);
  }

  Future<void> _applyChord(ShortcutChord? chord) async {
    final target = _recording;
    if (target == null) return;
    final onRebind = widget.pane.onRebind;
    _finishRecording();
    final result = await onRebind(target.action, target.isSecondary, chord);
    if (!mounted || result.clearedConflicts.isEmpty) return;
    final labels = {
      for (final conflict in result.clearedConflicts) conflict.action.displayLabel,
    };
    widget.pane.onToast?.call('已覆盖「${labels.join('」「')}」的快捷键');
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (_recording == null) return KeyEventResult.ignored;
    if (event is! KeyDownEvent || event.synthesized) return KeyEventResult.handled;
    final usage = resolveShortcutUsbHidUsage(event);
    if (event.logicalKey == LogicalKeyboardKey.escape || usage == kEscUsbHidUsage) {
      _finishRecording();
    } else if (!_modifiers.contains(event.physicalKey)) {
      final keyboard = HardwareKeyboard.instance;
      unawaited(_applyChord(ShortcutChord(
        usbHidUsage: usage,
        ctrl: keyboard.isControlPressed,
        alt: keyboard.isAltPressed,
        shift: keyboard.isShiftPressed,
        meta: keyboard.isMetaPressed,
      )));
    }
    return KeyEventResult.handled;
  }

  @override
  void dispose() {
    final onRecordingStateChanged = widget.pane.onRecordingStateChanged;
    if (_recording != null && onRecordingStateChanged != null) {
      // The listening overlay may rebuild in response.
      scheduleMicrotask(() => onRecordingStateChanged(false));
    }
    _recordingFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pane = widget.pane;
    final tokens = VelaAppearanceScope.of(context);
    final cardColor = tokens.oledPureBlack
        ? tokens.stageMaskColor
        : tokens.isLight
        ? tokens.surfaceColor
        : tokens.insetSurfaceColor;
    return Focus(
      focusNode: _recordingFocus,
      skipTraversal: true,
      onKeyEvent: _handleKey,
      onFocusChange: (focused) {
        if (!focused) _finishRecording();
      },
      child: ValueListenableBuilder(
        valueListenable: pane.configListenable,
        builder: (context, config, _) => _buildBody(config, tokens, cardColor),
      ),
    );
  }

  Widget _buildBody(
    ShortcutConfig config,
    VelaVisualTokens tokens,
    Color cardColor,
  ) {
    final pane = widget.pane;
    const rowPadding = EdgeInsets.symmetric(horizontal: 16, vertical: 10);
    return ControlCenterPanelBody(
      children: [
        const ControlCenterSectionTitle(title: '操控偏好'),
        ControlCenterGroupedCard(
          color: cardColor,
          borderColor: tokens.hairlineBorderColor,
          rowPadding: rowPadding,
          children: [
            _choice(
              label: '长按临时倍速',
              value: pane.holdBoostRate,
              values: _boostRates,
              displayLabel: (rate) => '${rate}x',
              onChanged: pane.onHoldBoostRateChanged,
            ),
            _choice(
              label: '鼠标滚轮动作',
              value: config.mouseWheelAction,
              values: MouseWheelAction.values,
              displayLabel: (action) => action.displayLabel,
              onChanged: pane.onMouseWheelActionChanged,
            ),
            _choice(
              label: '画面双击动作',
              value: config.mouseDoubleClickAction,
              values: MouseDoubleClickAction.values,
              displayLabel: (action) => action.displayLabel,
              onChanged: pane.onMouseDoubleClickActionChanged,
            ),
          ],
        ),
        const SizedBox(height: 28),
        ControlCenterSectionTitle(
          title: '快捷键绑定',
          trailing: ControlCenterActionButton(
            variant: ControlCenterActionVariant.danger,
            label: '全部恢复默认',
            onPressed: () {
              _finishRecording();
              pane.onResetAll();
            },
          ),
        ),
        for (final category in ShortcutCategory.values) ...[
          ControlCenterSectionTitle(title: category.displayLabel),
          ControlCenterGroupedCard(
            color: cardColor,
            borderColor: tokens.hairlineBorderColor,
            rowPadding: rowPadding,
            children: [
              for (final action in ShortcutAction.values)
                if (action.category == category)
                  _bindingRow(action, config.bindingFor(action), tokens),
            ],
          ),
          const SizedBox(height: 10),
        ],
      ],
    );
  }

  Widget _bindingRow(
    ShortcutAction action,
    ShortcutBinding binding,
    VelaVisualTokens tokens,
  ) => Wrap(
    alignment: WrapAlignment.spaceBetween,
    crossAxisAlignment: WrapCrossAlignment.center,
    spacing: 8,
    runSpacing: 6,
    children: [
      Text(
        action.displayLabel,
        style: controlCenterTextTheme(context).titleSmall,
      ),
      Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        runSpacing: 6,
        children: [
          _slotButton(action, false, binding.primary, tokens),
          _slotButton(action, true, binding.secondary, tokens),
          if (_recording?.action == action)
            ControlCenterActionButton(
              variant: ControlCenterActionVariant.warning,
              label: '清除绑定',
              onPressed: () => unawaited(_applyChord(null)),
            ),
          IconButton(
            icon: const Icon(Icons.restart_alt, size: 18),
            tooltip: '${action.displayLabel} · 恢复默认',
            style: IconButton.styleFrom(
              shape: const RoundedRectangleBorder(
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
              ),
            ),
            onPressed: () {
              _finishRecording();
              widget.pane.onResetAction(action);
            },
          ),
        ],
      ),
    ],
  );

  Widget _slotButton(
    ShortcutAction action,
    bool isSecondary,
    ShortcutChord? chord,
    VelaVisualTokens tokens,
  ) {
    final label = isSecondary ? '备键' : '主键';
    final active = _recording == (action: action, isSecondary: isSecondary);
    final value = active ? '请按键（Esc 取消）' : chord?.displayLabel ?? '未绑定';
    return OutlinedButton(
      key: ValueKey((action, isSecondary)),
      style: OutlinedButton.styleFrom(
        foregroundColor: active ? tokens.focusRingColor : tokens.textSecondaryColor,
        backgroundColor: active
            ? tokens.controlActiveFillColor
            : tokens.controlFillColor,
        shape: const RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
        ),
      ).copyWith(
        side: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.focused)) {
            return BorderSide(color: tokens.focusRingColor, width: 2);
          }
          return BorderSide(
            color: active ? tokens.focusRingColor : tokens.hairlineBorderColor,
          );
        }),
      ),
      onPressed: () => _startRecording(action, isSecondary),
      child: Text('$label · $value'),
    );
  }

  Widget _choice<T extends Object>({
    required String label,
    required T value,
    required List<T> values,
    required String Function(T) displayLabel,
    required ValueChanged<T> onChanged,
  }) => VelaSettingRow(
    label: label,
    control: ControlCenterDropdown<T>(
      label: label,
      value: values.contains(value) ? value : null,
      hint: displayLabel(value),
      items: [for (final option in values) ControlCenterOption(option, displayLabel(option))],
      onChanged: onChanged,
    ),
  );
}
