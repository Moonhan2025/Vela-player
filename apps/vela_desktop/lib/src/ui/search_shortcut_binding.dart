import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:vela_core/vela_core.dart';

import '../config/index.dart' show resolveShortcutUsbHidUsage;
import 'appearance_tokens_ext.dart';
import 'vela_micro_widgets.dart' show VelaTooltip;

/// Pass the shell's configuration down to both editors and their prompts.
/// Only the local prompts subscribe. Standalone widgets use the core default.
class SearchShortcutScope extends InheritedWidget {
  SearchShortcutScope({
    super.key,
    required ValueListenable<ShortcutConfig> config,
    required super.child,
  }) : binding = SearchShortcutBinding(config);

  final SearchShortcutBinding binding;

  static SearchShortcutBinding of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<SearchShortcutScope>()
          ?.binding ??
      const SearchShortcutBinding(null);

  static SearchShortcutBinding read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<SearchShortcutScope>()?.binding ??
      const SearchShortcutBinding(null);

  @override
  bool updateShouldNotify(SearchShortcutScope oldWidget) =>
      binding.config != oldWidget.binding.config;
}

/// Read the shell's existing coordinator.configListenable. No second keyboard
/// listener or saved copy of a chord. Opening the page belongs to the shell.
final class SearchShortcutBinding {
  const SearchShortcutBinding(this.config);

  final ValueListenable<ShortcutConfig>? config;
  static const _action = ShortcutAction.openCommandPalette;
  static const _navigationKeys = [
    LogicalKeyboardKey.enter,
    LogicalKeyboardKey.numpadEnter,
    LogicalKeyboardKey.arrowDown,
    LogicalKeyboardKey.arrowUp,
    LogicalKeyboardKey.tab,
  ];

  static List<String> _labels(ShortcutConfig current) {
    final slots = current.bindingFor(_action);
    return {
      for (final chord in [slots.primary, slots.secondary])
        if (chord != null && current.matchAction(chord) == _action)
          chord.displayLabel,
    }.toList(growable: false);
  }

  /// Use in the active search page or standalone palette's local key handler.
  /// A null result leaves the original event handling intact (including Esc,
  /// list movement, activation and key-up). Never invoke a global action here.
  KeyEventResult? handle(
    KeyEvent event, {
    required TextEditingValue editor,
    required bool inputFocused,
    required bool active,
    required VoidCallback focusSearch,
  }) {
    if (event is KeyUpEvent) return null;
    if (editor.composing.isValid && !editor.composing.isCollapsed) {
      return KeyEventResult.skipRemainingHandlers;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape) return null;
    final keyboard = HardwareKeyboard.instance;
    final chord = ShortcutChord(
      usbHidUsage: resolveShortcutUsbHidUsage(event),
      ctrl: keyboard.isControlPressed,
      alt: keyboard.isAltPressed,
      shift: keyboard.isShiftPressed,
      meta: keyboard.isMetaPressed,
    );
    final current = config?.value ?? ShortcutConfig.defaults;
    if (current.matchAction(chord) != _action) return null;
    if (!active || event.synthesized) return KeyEventResult.handled;

    final plain = !chord.ctrl && !chord.alt && !chord.meta;
    if (plain && _navigationKeys.contains(event.logicalKey)) return null;
    // A plain letter bound in settings must still be typeable. Do not send
    // it on to the shell's palette toggle. AltGr can also produce characters.
    if (inputFocused && (plain || chord.ctrl && chord.alt)) {
      return KeyEventResult.skipRemainingHandlers;
    }
    // The results list, unlike the editor, already activates on Space.
    if (plain && event.logicalKey == LogicalKeyboardKey.space) return null;
    if (event is KeyDownEvent && !inputFocused) focusSearch();
    return KeyEventResult.handled;
  }
}

/// Insert inside a labelled button. The host retains its pointer behavior,
/// focus ring and action semantics. [reservedWidth] covers the host's icon,
/// label, padding and gap. Under pressure omit the keycap, never abbreviate
/// a key sequence. Hover and assistive text still expose every binding.
class SearchShortcutHint extends StatelessWidget {
  const SearchShortcutHint({
    super.key,
    required this.binding,
    required this.enabled,
    required this.reservedWidth,
    this.showTooltip = true,
    required this.builder,
  });

  final SearchShortcutBinding binding;
  final bool enabled;
  final double reservedWidth;
  final bool showTooltip;
  final Widget Function(BuildContext context, Widget? keycap) builder;

  @override
  Widget build(BuildContext context) {
    final listenable = binding.config;
    if (listenable == null) {
      return _buildHint(context, ShortcutConfig.defaults, null);
    }
    return ValueListenableBuilder<ShortcutConfig>(
      valueListenable: listenable,
      builder: _buildHint,
    );
  }

  Widget _buildHint(
    BuildContext context,
    ShortcutConfig current,
    Widget? child,
  ) {
    final labels = enabled
        ? SearchShortcutBinding._labels(current)
        : const <String>[];
    final hint = labels.join(' 或 ');
    final content = LayoutBuilder(
      builder: (context, box) => builder(
        context,
        labels.isEmpty ? null : _keycap(context, box, labels.first),
      ),
    );
    return Semantics(
      excludeSemantics: true,
      hint: hint,
      child: showTooltip ? VelaTooltip(message: hint, child: content) : content,
    );
  }

  Widget? _keycap(BuildContext context, BoxConstraints box, String label) {
    final tokens = VelaAppearanceScope.of(context);
    final style = DefaultTextStyle.of(context).style.copyWith(
      color: tokens.textSecondaryColor,
      fontWeight: FontWeight.w500,
      fontSize: 10.5,
    );
    final measure = TextPainter(
      text: TextSpan(text: label, style: style),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    final size = measure.size;
    measure.dispose();
    if (size.width.ceil() + 14 + reservedWidth > box.maxWidth ||
        size.height.ceil() + 6 > box.maxHeight) {
      return null;
    }
    return DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.controlFillColor,
        borderRadius: VelaVisualTokensFlutterX.badgeRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Text(label, style: style, maxLines: 1, softWrap: false),
      ),
    );
  }
}
