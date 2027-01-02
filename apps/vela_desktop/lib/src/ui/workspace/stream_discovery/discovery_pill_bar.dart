import 'dart:math' as math;
import 'dart:ui' show PointerDeviceKind;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../motion/vela_smooth_wheel_scroll.dart';
import '../../motion/vela_spring_motion.dart';
import '../../vela_micro_widgets.dart';
import '../workspace_transition.dart';
import 'models.dart';

/// The sections can scroll on narrow windows. The source action stays reachable.
class DiscoveryPillBar extends StatefulWidget {
  const DiscoveryPillBar({
    super.key,
    required this.active,
    required this.onSelected,
    required this.onManageSources,
    this.showManageSources = true,
  });

  final StreamDiscoverySection active;
  final ValueChanged<StreamDiscoverySection> onSelected;
  final VoidCallback onManageSources;
  final bool showManageSources;

  @override
  State<DiscoveryPillBar> createState() => _DiscoveryPillBarState();
}

class _DiscoveryPillBarState extends State<DiscoveryPillBar> {
  final _scroll = ScrollController();
  final _tabs = {
    for (final section in StreamDiscoverySection.values) section: GlobalKey(),
  };

  void _revealSelection() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final tab = _tabs[widget.active]!.currentContext?.findRenderObject();
      if (tab == null || !tab.attached) return;
      _scroll.position.ensureVisible(tab, alignment: .5);
    });
  }

  @override
  void initState() {
    super.initState();
    _revealSelection();
  }

  @override
  void didUpdateWidget(DiscoveryPillBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) _revealSelection();
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    const sections = StreamDiscoverySection.values;
    final typeSize = MediaQuery.textScalerOf(context)
        .scale(VelaTypographyTokens.label);
    final width = math.max(102.0, 44 + 4 * typeSize);
    final height = math.max(34.0, 16 + typeSize);
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: Container(
        padding: const EdgeInsets.all(5),
        decoration: tokens.glassRimDecoration(BorderRadius.circular(99)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: VelaSmoothWheelScroll(
                controller: _scroll,
                scrollDirection: Axis.horizontal,
                child: SingleChildScrollView(
                  controller: _scroll,
                  scrollDirection: Axis.horizontal,
                  child: SizedBox(
                    width: width * sections.length,
                    height: height,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        WorkspacePill(
                          index: widget.active.index,
                          count: sections.length,
                          vertical: false,
                          decoration: BoxDecoration(
                            color: tokens.accentColor,
                            borderRadius: BorderRadius.circular(99),
                          ),
                        ),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (final section in sections)
                              Expanded(
                                key: _tabs[section],
                                child: _tab(section, tokens),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (widget.showManageSources) ...[
              Container(
                width: 1,
                height: 18,
                margin: const EdgeInsets.symmetric(horizontal: 8),
                color: tokens.subtleDividerColor,
              ),
              _AddSourceButton(onOpen: widget.onManageSources),
            ],
          ],
        ),
      ),
    );
  }

  Widget _tab(StreamDiscoverySection section, VelaVisualTokens tokens) {
    final selected = section == widget.active;
    final foreground = selected
        ? tokens.onAccentColor
        : tokens.textSecondaryColor;
    void select() => widget.onSelected(section);
    return VelaFocusableButton(
      key: ValueKey('stream-discovery-tab-${section.name}'),
      label: section.label,
      selected: selected,
      onActivate: select,
      child: ExcludeSemantics(
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: select,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(_sectionIcon(section), size: 15, color: foreground),
                const SizedBox(width: 6),
                Text(
                  section.label,
                  style: TextStyle(
                    color: foreground,
                    fontSize: VelaTypographyTokens.label,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _AddSourceButton extends StatefulWidget {
  const _AddSourceButton({required this.onOpen});

  final VoidCallback onOpen;

  @override
  State<_AddSourceButton> createState() => _AddSourceButtonState();
}

class _AddSourceButtonState extends State<_AddSourceButton>
    with SingleTickerProviderStateMixin {
  late final _reveal = AnimationController.unbounded(vsync: this);

  void _expand(bool expanded) {
    final policy = VelaMotionPolicy.of(context);
    final target = expanded ? 1.0 : 0.0;
    if (policy.reduced) {
      _reveal.animateTo(
        target,
        duration: const Duration(
          milliseconds: VelaMotionTokens.reduceMotionFadeMs,
        ),
        curve: Curves.easeOut,
      );
    } else {
      animateWithVelaSpring(_reveal, target: target, spec: policy.microSpring);
    }
  }

  void _activate(InputModality mode) {
    _expand(mode == InputModality.pointer);
    widget.onOpen();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!TickerMode.valuesOf(context).enabled) _reveal.value = 0;
  }

  @override
  void dispose() {
    _reveal.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return VelaFocusableButton(
      key: const ValueKey('stream-discovery-manage-sources'),
      label: '添加播放来源',
      onActivate: () => _activate(InputModality.focusNav),
      child: ExcludeSemantics(
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (event) {
            if (event.kind != PointerDeviceKind.touch) _expand(true);
          },
          onExit: (_) => _expand(false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (details) => _activate(
              details.kind == PointerDeviceKind.touch
                  ? InputModality.touch
                  : InputModality.pointer,
            ),
            child: VelaTactilePress(
              enableHoverLift: false,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: tokens.accentColor,
                  borderRadius: BorderRadius.circular(99),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox.square(
                      dimension: 34,
                      child: Icon(
                        Icons.add_rounded,
                        size: 20,
                        color: tokens.onAccentColor,
                      ),
                    ),
                    ClipRect(
                      child: AnimatedBuilder(
                        animation: _reveal,
                        builder: (_, child) => Align(
                          alignment: AlignmentDirectional.centerStart,
                          widthFactor: math.max(0.0, _reveal.value),
                          child: child,
                        ),
                        child: Padding(
                          padding: const EdgeInsetsDirectional.only(end: 13),
                          child: Text(
                            '添加播放来源',
                            maxLines: 1,
                            softWrap: false,
                            style: TextStyle(
                              color: tokens.onAccentColor,
                              fontSize: VelaTypographyTokens.label,
                              fontWeight: FontWeight.w600,
                            ),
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
    );
  }
}

IconData _sectionIcon(StreamDiscoverySection section) => switch (section) {
  StreamDiscoverySection.currentSeason => Icons.auto_awesome_rounded,
  StreamDiscoverySection.calendar => Icons.calendar_month_rounded,
  StreamDiscoverySection.popular => Icons.local_fire_department_rounded,
  StreamDiscoverySection.favorites => Icons.bookmark_rounded,
  StreamDiscoverySection.search => Icons.search_rounded,
};
