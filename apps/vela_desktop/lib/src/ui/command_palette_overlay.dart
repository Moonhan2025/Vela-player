// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import 'appearance_tokens_ext.dart';
import 'vela_overlay_transition.dart';

/// Mount as the last child of the shell stack while the palette is open.
class CommandPaletteOverlay extends StatefulWidget {
  const CommandPaletteOverlay({
    super.key,
    required this.entries,
    required this.onSelected,
    required this.onClose,
    this.extraEntries = const <CommandPaletteEntry>[],
    this.hintText,
  });

  final List<CommandPaletteEntry> entries;
  final List<CommandPaletteEntry> extraEntries;
  final String? hintText;
  final ValueChanged<CommandPaletteEntry> onSelected;
  final VoidCallback onClose;

  @override
  State<CommandPaletteOverlay> createState() => _CommandPaletteOverlayState();
}

class _CommandPaletteOverlayState extends State<CommandPaletteOverlay> {
  final _scroll = ScrollController();
  final _selectionKey = GlobalKey();
  String _query = '';
  int _selectedIndex = 0;
  bool _finished = false;
  late List<CommandPaletteEntry> _matches = CommandPaletteMatcher.filter(
    _combinedEntries(),
    _query,
  );

  List<CommandPaletteEntry> _combinedEntries() => widget.extraEntries.isEmpty
      ? widget.entries
      : <CommandPaletteEntry>[...widget.entries, ...widget.extraEntries];

  @override
  void didUpdateWidget(CommandPaletteOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.entries != oldWidget.entries ||
        widget.extraEntries != oldWidget.extraEntries) {
      _filter(_query);
    }
  }

  @override
  void dispose() {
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
    if (_finished) return;
    _finished = true;
    try {
      if (entry != null) widget.onSelected(entry);
    } finally {
      widget.onClose();
    }
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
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
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final target = _selectionKey.currentContext;
          if (target != null) Scrollable.ensureVisible(target);
        });
      }
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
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
                            TextField(
                              autofocus: true,
                              cursorColor: tokens.focusRingColor,
                              style: TextStyle(
                                color: tokens.textPrimaryColor,
                                fontSize: VelaTypographyTokens.body,
                              ),
                              onChanged: (query) =>
                                  setState(() => _filter(query)),
                              decoration: InputDecoration(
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
                            ),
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
                                  : ExcludeFocus(
                                      child: SingleChildScrollView(
                                        controller: _scroll,
                                        child: Column(
                                          children: [
                                            for (
                                              var i = 0;
                                              i < _matches.length;
                                              i++
                                            )
                                              _buildEntry(tokens, i),
                                          ],
                                        ),
                                      ),
                                    ),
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

  Widget _buildEntry(VelaVisualTokens tokens, int index) {
    final entry = _matches[index];
    final badge = tokens.statusColors(tokens.accentColor);
    final selected = index == _selectedIndex;
    return Semantics(
      key: selected ? _selectionKey : null,
      selected: selected,
      child: ListTile(
        dense: true,
        selected: selected,
        selectedTileColor: tokens.statusBg(tokens.accentColor),
        selectedColor: tokens.focusRingColor,
        textColor: tokens.textPrimaryColor,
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
        trailing: entry.badge != null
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
        onTap: () => _finish(entry),
      ),
    );
  }
}
