// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import 'appearance_tokens_ext.dart';

/// A view of the existing list. Never renumber queue entries or rewrite IDs.
class EpisodeGroups extends StatefulWidget {
  const EpisodeGroups({super.key, required this.labels, required this.current,
    required this.builder});

  final List<String> labels;
  final int current;
  final Widget Function(List<int> indices) builder;

  /// Catalog imports may use a complete release filename as the episode title.
  /// Keep authored titles and avoid guessing individual episode names.
  static String? episodeName(String title, String? original, int? number, {String? series}) {
    final value = title.trim();
    if (value.isEmpty || value == series?.trim()) return null;
    if (number == null) return value;
    final stem = (original ?? '').replaceFirst(RegExp(r'\.[a-z0-9]{2,5}$', caseSensitive: false), '');
    if (value == original || value == stem ||
        RegExp(r'^\s*[\[【].+[\]】].*\d|^(?:第\s*\d+\s*[集话話]|(?:s\d+)?(?:ep?)?\s*\d+)$',
          caseSensitive: false).hasMatch(value)) {
      return null;
    }
    return value;
  }

  static String label(String name, {int? season, bool special = false}) {
    if (RegExp(r'小剧场|小劇場|mini[ _-]?theater', caseSensitive: false).hasMatch(name)) {
      return '小剧场';
    }
    if (RegExp(r'(?<![A-Za-z0-9])(?:OVA|OAD)(?![A-Za-z])', caseSensitive: false).hasMatch(name)) {
      return 'OVA / OAD';
    }
    if (RegExp(
      r'(?<![A-Za-z0-9])(?:NCOP|NCED|PV|CM|MENU|TRAILER)(?![A-Za-z])|预告|菜单|花絮',
      caseSensitive: false,
    ).hasMatch(name)) {
      return '其他';
    }
    if (special || season == 0) return '特典';
    if (RegExp(r'剧场版|劇場版|gekijouban', caseSensitive: false).hasMatch(name)) return '剧场版';
    season ??= MediaTitleSanitizer.extractSeasonHint(name);
    if (season == null || season < 1) return '正片';
    const numbers = ['零','一','二','三','四','五','六','七','八','九','十'];
    return '第${season <= 10 ? numbers[season] : season}季';
  }

  @override
  State<EpisodeGroups> createState() => _EpisodeGroupsState();
}

class _EpisodeGroupsState extends State<EpisodeGroups> {
  String? _chosen;
  String? _visible;
  final _selectedKey = GlobalKey();

  @override
  void didUpdateWidget(EpisodeGroups oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.current != oldWidget.current) _chosen = null;
  }

  @override
  Widget build(BuildContext context) {
    final groups = <String, List<int>>{};
    for (final (i, label) in widget.labels.indexed) {
      (groups[label] ??= []).add(i);
    }
    if (groups.length < 2) return widget.builder(groups.values.firstOrNull ?? const []);
    final current = widget.current;
    final selected = groups.containsKey(_chosen) ? _chosen! :
        current >= 0 && current < widget.labels.length ? widget.labels[current] : groups.keys.first;
    final tokens = VelaAppearanceScope.of(context);
    final accent = tokens.accentColor;
    final badge = tokens.statusColors(accent);
    if (_visible != selected) {
      _visible = selected;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final target = _selectedKey.currentContext;
        if (target != null) Scrollable.ensureVisible(target, alignment: .5);
      });
    }
    final labels = groups.keys.toList();
    int rank(String label) {
      const tail = ['剧场版','OVA / OAD','特典','小剧场','其他'];
      final index = tail.indexOf(label);
      if (index >= 0) return 10000 + index;
      return MediaTitleSanitizer.extractSeasonHint(label) ?? 0;
    }
    labels.sort((a,b) => rank(a).compareTo(rank(b)));
    void select(String label) => setState(() => _chosen = label);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Padding(padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
        child: LayoutBuilder(builder: (context, constraints) {
          final overflow = labels.length * MediaQuery.textScalerOf(context).scale(58) > constraints.maxWidth;
          return Row(children: [
            Expanded(child: SingleChildScrollView(scrollDirection: Axis.horizontal,
              child: Row(children: [
                for (final label in labels)
                  Semantics(key: label == selected ? _selectedKey : null, selected: selected == label, button: true,
                    child: TextButton(
                      key: ValueKey('episode-group-$label'),
                      onPressed: () => select(label),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(54, 32), padding: const EdgeInsets.symmetric(horizontal: 8),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        foregroundColor: label == selected ? badge.fg : tokens.textSecondaryColor,
                        backgroundColor: label == selected ? (tokens.isLight ? badge.bg : accent.withValues(alpha: .14)) : null,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(7))),
                      child: Text(label, style: const TextStyle(fontSize: VelaTypographyTokens.label)))),
              ]))),
            if (overflow)
              PopupMenuButton<String>(
                tooltip: '全部分组', initialValue: selected, onSelected: select,
                color: tokens.cardSurfaceColor,
                icon: Icon(Icons.expand_more_rounded, color: tokens.iconSecondaryColor),
                itemBuilder: (_) => [
                  for (final label in labels)
                    PopupMenuItem(value: label, child: Text('$label · ${groups[label]!.length}', style: TextStyle(color: tokens.textPrimaryColor))),
                ]),
          ]);
        })),
      Expanded(child: KeyedSubtree(key: ValueKey(selected), child: widget.builder(groups[selected]!))),
    ]);
  }
}
