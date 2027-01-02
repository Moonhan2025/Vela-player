// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import 'appearance_tokens_ext.dart';
import 'search_shortcut_binding.dart';
import 'shell/shell_command_palette_helper.dart' show PaletteRecentChecks;
import 'vela_overlay_transition.dart';
import 'workspace/search/search_result_projection.dart';

/// Mount as the last child of the shell stack while the palette is open.
class CommandPaletteOverlay extends StatefulWidget {
  const CommandPaletteOverlay({
    super.key,
    required this.entries,
    required ValueChanged<CommandPaletteEntry> this.onSelected,
    required this.onClose,
    this.extraEntries = const <CommandPaletteEntry>[],
    this.hintText,
  }) : _embedded = null;

  /// A real editor in the workspace, without a barrier or overlay transition.
  /// The page owns projection, dispatch and restoration of this editor.
  const CommandPaletteOverlay.embedded({
    super.key,
    required TextEditingController controller,
    required FocusNode focus,
    required Widget Function(Widget input) layout,
    required this.onClose,
    this.hintText,
  }) : _embedded = (controller: controller, focus: focus, layout: layout),
       entries = const [],
       extraEntries = const [],
       onSelected = null;

  final ({
    TextEditingController controller,
    FocusNode focus,
    Widget Function(Widget input) layout,
  })? _embedded;

  final List<CommandPaletteEntry> entries;
  final List<CommandPaletteEntry> extraEntries;
  final String? hintText;
  final ValueChanged<CommandPaletteEntry>? onSelected;
  final VoidCallback onClose;

  @override
  State<CommandPaletteOverlay> createState() => _CommandPaletteOverlayState();
}

class _CommandPaletteOverlayState extends State<CommandPaletteOverlay> {
  final _editor = TextEditingController();
  final _focus = FocusNode();
  final _scroll = ScrollController();
  final _selectionKey = GlobalKey();
  late final _recent = PaletteRecentChecks(() {
    if (mounted && !_finished) setState(() {});
  });
  String _query = '';
  int _selectedIndex = 0;
  bool _finished = false;
  bool _revealPending = false;
  double? _viewportHeight;
  late List<CommandPaletteEntry> _matches = CommandPaletteMatcher.filter(
    _combinedEntries(),
    _query,
  );

  List<CommandPaletteEntry> _combinedEntries() => widget.extraEntries.isEmpty
      ? widget.entries
      : <CommandPaletteEntry>[...widget.entries, ...widget.extraEntries];

  @override
  void initState() {
    super.initState();
    _recent.update(widget.entries);
  }

  @override
  void didUpdateWidget(CommandPaletteOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.entries != oldWidget.entries ||
        widget.extraEntries != oldWidget.extraEntries) {
      _recent.update(widget.entries);
      // Playback telemetry may rebuild the host between an arrow and Enter.
      final previous = _matches;
      final id = previous.isEmpty ? null : previous[_selectedIndex].id;
      _matches = CommandPaletteMatcher.filter(_combinedEntries(), _query);
      final index = _matches.indexWhere((entry) => entry.id == id);
      if (_matches.isNotEmpty &&
          (index != _selectedIndex || _rowHeightsChanged(previous, index))) {
        _revealSelection();
      }
      _selectedIndex = index < 0 ? 0 : index;
    }
  }

  @override
  void dispose() {
    _recent.dispose();
    _editor.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _filter(String query) {
    _query = query;
    _matches = CommandPaletteMatcher.filter(_combinedEntries(), query);
    _selectedIndex = 0;
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  void _finish([CommandPaletteEntry? entry]) {
    if (_finished || _composing) return;
    if (entry != null && (!_matches.contains(entry) || _recent.disabledReason(entry) != null)) return;
    _finished = true;
    try {
      if (entry != null) widget.onSelected?.call(entry);
    } finally {
      widget.onClose();
    }
  }

  bool get _composing {
    final range = _editor.value.composing;
    return range.isValid && !range.isCollapsed;
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (_composing) return KeyEventResult.skipRemainingHandlers;
    if (event.synthesized) return KeyEventResult.handled;
    final key = event.logicalKey;
    final shortcut = SearchShortcutScope.read(context).handle(
      event,
      editor: _editor.value,
      inputFocused: _focus.hasFocus,
      active: !_finished,
      focusSearch: _focus.requestFocus,
    );
    if (shortcut != null) return shortcut;
    if (key == LogicalKeyboardKey.escape) {
      if (event is KeyDownEvent) _finish();
    } else if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      if (event is KeyDownEvent && _matches.isNotEmpty) {
        _finish(_matches[_selectedIndex]);
      }
    } else if (key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.arrowDown) {
      if (!_finished && _matches.isNotEmpty) {
        final step = key == LogicalKeyboardKey.arrowUp ? -1 : 1;
        setState(() {
          _selectedIndex = (_selectedIndex + step) % _matches.length;
        });
        _revealSelection();
      }
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final embedded = widget._embedded;
    final input = TextField(
      controller: embedded?.controller ?? _editor,
      focusNode: embedded?.focus ?? _focus,
      autofocus: true,
      cursorColor: tokens.focusRingColor,
      style: TextStyle(
        color: tokens.textPrimaryColor,
        fontSize: VelaTypographyTokens.body,
      ),
      onChanged: embedded == null
          ? (query) => setState(() => _filter(query))
          : null,
      decoration: InputDecoration(
        prefixIcon: embedded == null
            ? null
            : Icon(Icons.search_rounded, color: tokens.iconSecondaryColor),
        hintText:
            widget.hintText ??
            (widget.extraEntries.isEmpty
                ? '搜索最近观看、画质槽或设置'
                : '搜索番剧、片源或命令'),
        hintStyle: TextStyle(
          color: tokens.textSecondaryColor,
        ),
        filled: true,
        fillColor: tokens.insetSurfaceColor,
        enabledBorder: OutlineInputBorder(
          borderRadius:
              VelaVisualTokensFlutterX.controlRadius,
          borderSide: BorderSide(
            color: tokens.hairlineBorderColor,
          ),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius:
              VelaVisualTokensFlutterX.controlRadius,
          borderSide: BorderSide(
            color: tokens.focusRingColor,
          ),
        ),
      ),
    );
    if (embedded != null) return embedded.layout(input);
    return SizedBox.expand(
      child: Stack(
        children: [
          VelaOverlayTransition(
            opacityOnly: true,
            child: ModalBarrier(
              color: tokens.scrimColor,
              dismissible: true,
              semanticsLabel: '关闭快捷命令面板',
              onDismiss: _finish,
            ),
          ),
          Center(
            child: VelaOverlayTransition(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    maxWidth: 560,
                    maxHeight: 420,
                  ),
                  child: FocusScope(
                    onKeyEvent: _handleKey,
                    child: Material(
                      color: tokens.surfaceColor,
                      clipBehavior: Clip.antiAlias,
                      shape: RoundedRectangleBorder(
                        borderRadius: VelaVisualTokensFlutterX.dialogRadius,
                        side: BorderSide(color: tokens.hairlineBorderColor),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            input,
                            const SizedBox(height: 8),
                            Flexible(
                              child: _matches.isEmpty
                                  ? Padding(
                                      padding: const EdgeInsets.all(12),
                                      child: Text(
                                        '没有匹配的命令',
                                        style: TextStyle(
                                          color: tokens.textSecondaryColor,
                                        ),
                                      ),
                                    )
                                  : _results(tokens),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  // A subtitle changes a dense tile from one line to two. Ignore label
  // changes with the same line count and any rows after the selection.
  bool _rowHeightsChanged(List<CommandPaletteEntry> previous, int index) {
    for (var i = 0; i <= index; i++) {
      if (previous[i].subtitle.isEmpty != _matches[i].subtitle.isEmpty) {
        return true;
      }
    }
    return false;
  }

  // Data changes, rapid key repeats and resizes can share one layout.
  // Resolve the current row afterwards, without taking over a manual scroll
  // when an unrelated playback update merely rebuilds equivalent entries.
  void _revealSelection() {
    if (_revealPending) return;
    _revealPending = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _revealPending = false;
      if (!mounted || _finished || !_scroll.hasClients) return;
      final row = _selectionKey.currentContext?.findRenderObject();
      if (row == null || !row.attached) return;
      for (final edge in const [
        ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        ScrollPositionAlignmentPolicy.keepVisibleAtStart,
      ]) {
        _scroll.position.ensureVisible(row, alignmentPolicy: edge);
      }
    });
  }

  Widget _results(VelaVisualTokens tokens) => ExcludeFocus(
    child: LayoutBuilder(
      builder: (context, constraints) {
        if (_viewportHeight != constraints.maxHeight) {
          _viewportHeight = constraints.maxHeight;
          _revealSelection();
        }
        return SingleChildScrollView(
          controller: _scroll,
          child: Column(
            children: [
              for (var i = 0; i < _matches.length; i++) _buildEntry(tokens, i),
            ],
          ),
        );
      },
    ),
  );

  Widget _buildEntry(VelaVisualTokens tokens, int index) {
    final entry = _matches[index];
    final badge = tokens.statusColors(tokens.accentColor);
    final selected = index == _selectedIndex;
    final reason = _recent.disabledReason(entry);
    final recentKey = _recent.rowKey(entry);
    return Semantics(
      key: selected ? _selectionKey : null,
      // A disabled ListTile with no callbacks drops its button role.
      excludeSemantics: reason != null,
      label: reason == null ? null : [
        entry.title, if (entry.subtitle.isNotEmpty) entry.subtitle, reason,
      ].join('\n'),
      button: true,
      enabled: reason == null,
      selected: selected,
      child: ListTile(
        // The selected GlobalKey follows the record. A held pointer must
        // stay bound to both that record and its original result position.
        key: recentKey == null ? null : ValueKey((recentKey, index)),
        enabled: reason == null,
        dense: true,
        selected: selected,
        selectedTileColor: tokens.statusBg(tokens.accentColor),
        selectedColor: reason == null ? tokens.focusRingColor : tokens.textDisabledColor,
        textColor: reason == null ? tokens.textPrimaryColor : tokens.textDisabledColor,
        shape: const RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
        ),
        title: Text(entry.title, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: entry.subtitle.isEmpty
            ? null
            : Text(
                entry.subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
        trailing: reason != null
            ? Text(reason, style: TextStyle(fontSize: 12, color: tokens.textSecondaryColor))
            : entry.badge != null
            ? DecoratedBox(
                decoration: BoxDecoration(
                  color: badge.bg,
                  border: Border.all(color: badge.border),
                  borderRadius: VelaVisualTokensFlutterX.badgeRadius,
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  child: Text(entry.badge!, style: TextStyle(color: badge.fg)),
                ),
              )
            : entry.isActive
            ? Icon(Icons.check, size: 16, color: tokens.focusRingColor)
            : null,
        onTap: reason == null ? () => _finish(entry) : null,
      ),
    );
  }
}


/// The workspace palette is a single keyboard list with a roving selection.
/// Pointer hover never moves that selection. Row identity stays in the page.
class PaletteSearchRow extends StatelessWidget {
  const PaletteSearchRow({
    super.key,
    required this.row,
    required this.selected,
    required this.focused,
    required this.onOpen,
  });

  final SearchResult row;
  final bool selected;
  final bool focused;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final t = VelaAppearanceScope.of(context);
    final badge = row.entry?.badge;
    final active = row.entry?.isActive ?? false;
    final secondary = row.disabledReason ?? row.subtitle;
    final colors = t.statusColors(t.accentColor);
    final icon = switch (row.group) {
      SearchGroup.series => Icons.movie_outlined,
      SearchGroup.online => Icons.travel_explore_rounded,
      SearchGroup.history => Icons.history_rounded,
      SearchGroup.sources => Icons.dns_outlined,
      SearchGroup.settings => Icons.tune_rounded,
      SearchGroup.commands || SearchGroup.all => Icons.bolt_rounded,
    };
    const radius = VelaVisualTokensFlutterX.controlRadius;
    final content = Semantics(
      button: true,
      enabled: onOpen != null,
      selected: selected,
      focused: selected && focused,
      child: Material(
        color: selected ? t.accentSelectedBgColor : Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: radius,
          side: selected && focused
              ? BorderSide(color: t.focusRingColor, width: 2)
              : BorderSide.none,
        ),
        child: InkWell(
          canRequestFocus: false,
          borderRadius: radius,
          hoverColor: t.accentHoverBgColor,
          onTap: onOpen,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(children: [
              Icon(icon, size: 20, semanticLabel: row.group.label,
                  color: selected ? t.accentTextColor : t.iconSecondaryColor),
              const SizedBox(width: 12),
              Expanded(child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(row.title, maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 14, height: 1.3, fontWeight: FontWeight.w600,
                      color: onOpen == null ? t.textDisabledColor : t.textPrimaryColor)),
                  if (secondary.isNotEmpty)
                    Text(secondary, maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, height: 1.3, color: t.textSecondaryColor)),
                ],
              )),
              if (badge != null)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 88),
                  child: Container(
                    margin: const EdgeInsets.only(left: 8),
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(color: colors.bg, border: Border.all(color: colors.border),
                        borderRadius: VelaVisualTokensFlutterX.badgeRadius),
                    child: Text(badge, maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: colors.fg, fontSize: 11)),
                  ),
                ),
              if (active) Icon(Icons.check, size: 16, color: t.accentTextColor),
              if (selected && onOpen != null && !active && badge == null)
                Icon(Icons.keyboard_return_rounded, size: 16, color: t.accentTextColor),
            ]),
          ),
        ),
      ),
    );
    final name = row.originalFileName;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: name != null && name != secondary
          ? Tooltip(message: name, excludeFromSemantics: true, child: content)
          : content,
    );
  }
}
