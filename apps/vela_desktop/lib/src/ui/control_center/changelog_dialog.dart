// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../../config/index.dart' show kAppVersion;
import '../appearance_tokens_ext.dart';
import 'changelog_data.dart';
import 'control_center_widgets.dart';

class ChangelogDialog extends StatefulWidget {
  const ChangelogDialog({super.key, required this.onOpenGitHub});

  final VoidCallback onOpenGitHub;

  @override
  State<ChangelogDialog> createState() => _ChangelogDialogState();
}

class _ChangelogDialogState extends State<ChangelogDialog> {
  final _scroll = ScrollController();
  final _expanded = <String>{kAppVersion};

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final type = Theme.of(context).textTheme;
    final duration = controlCenterDuration(tokens, const Duration(milliseconds: 180));
    return Dialog(
      backgroundColor: tokens.surfaceColor,
      insetPadding: const EdgeInsets.all(10),
      constraints: const BoxConstraints(maxWidth: 600),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: VelaVisualTokensFlutterX.dialogRadius,
        side: BorderSide(color: tokens.hairlineBorderColor),
      ),
      child: SizedBox(
        width: 600,
        height: MediaQuery.sizeOf(context).height * .75,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 10, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Semantics(
                      header: true,
                      child: Text('更新日志', style: type.titleLarge),
                    ),
                  ),
                  IconButton(
                    key: const ValueKey('changelog-close'),
                    autofocus: true,
                    tooltip: '关闭',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close, size: 19),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: tokens.hairlineBorderColor),
            Expanded(
              child: ScrollConfiguration(
                behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
                child: Scrollbar(
                  controller: _scroll,
                  thumbVisibility: true,
                  interactive: true,
                  child: SingleChildScrollView(
                    controller: _scroll,
                    padding: const EdgeInsets.fromLTRB(16, 12, 20, 12),
                    child: Column(
                      children: [
                        if (changelog.isEmpty) const Text('暂无更新记录'),
                        for (final entry in changelog)
                          _release(entry.version, entry.date, entry.groups, duration),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            Divider(height: 1, color: tokens.hairlineBorderColor),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Flexible(
                    child: TextButton.icon(
                      onPressed: widget.onOpenGitHub,
                      iconAlignment: IconAlignment.end,
                      icon: const Icon(Icons.north_east, size: 15),
                      label: const Text('在 GitHub 查看'),
                    ),
                  ),
                  ControlCenterActionButton(
                    variant: ControlCenterActionVariant.primary,
                    label: '完成',
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _release(
    String version,
    String date,
    Map<String, List<String>> groups,
    Duration duration,
  ) {
    final tokens = VelaAppearanceScope.of(context);
    final type = Theme.of(context).textTheme;
    final current = version == kAppVersion;
    final expanded = _expanded.contains(version);
    final last = version == changelog.last.version;
    final badge = tokens.statusColors(tokens.accentColor);
    final emphasis = tokens.isLight ? badge.fg : tokens.accentColor;
    final line = ColoredBox(color: VelaAppearanceScope.of(context).hairlineBorderColor, child: const SizedBox(width: 1));
    return Stack(
      children: [
        if (!last)
          Positioned(
            left: 9,
            top: version == changelog.first.version ? 26 : 0,
            bottom: 0,
            child: line,
          ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Stack(
              fit: StackFit.passthrough,
              children: [
                if (last && changelog.length > 1)
                  Positioned(
                    left: 9, top: 0, bottom: 0,
                    child: FractionallySizedBox(
                      alignment: Alignment.topCenter,
                      heightFactor: .5,
                      child: line,
                    ),
                  ),
                Semantics(
                  expanded: expanded,
                  button: true,
                  child: InkWell(
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                    onTap: () => setState(() {
                      if (!_expanded.remove(version)) _expanded.add(version);
                    }),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 19,
                            child: Icon(Icons.circle, size: current ? 11 : 7,
                                color: current ? emphasis : tokens.textMutedColor),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Wrap(
                              spacing: 10,
                              runSpacing: 4,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Text('v$version', style: type.titleMedium),
                                Text(date, style: type.bodySmall),
                                if (current)
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: badge.bg,
                                      borderRadius: VelaVisualTokensFlutterX.badgeRadius,
                                    ),
                                    child: Text('当前版本', style: type.labelSmall?.copyWith(
                                      color: badge.fg,
                                    )),
                                  ),
                              ],
                            ),
                          ),
                          if (duration == Duration.zero)
                            Icon(expanded ? Icons.expand_less : Icons.expand_more, size: 18)
                          else
                            AnimatedRotation(
                              turns: expanded ? .5 : 0,
                              duration: duration,
                              child: const Icon(Icons.expand_more, size: 18),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
            _resize(
              duration,
              expanded
                  ? Padding(
                      padding: const EdgeInsets.only(left: 29, bottom: 10),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          for (final group in groups.entries) ...[
                            Text(group.key, style: type.titleSmall?.copyWith(
                              color: emphasis,
                            )),
                            const SizedBox(height: 6),
                            for (final item in group.value)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 12),
                                child: Text(item, style: type.bodyMedium?.copyWith(
                                  color: tokens.textSecondaryColor,
                                  height: 1.65,
                                )),
                              ),
                          ],
                        ],
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
          ],
        ),
      ],
    );
  }

  Widget _resize(Duration duration, Widget child) {
    // A zero-duration AnimatedSize can invalidate its own layout on collapse.
    if (duration == Duration.zero) return child;
    return AnimatedSize(
      duration: duration,
      alignment: Alignment.topCenter,
      curve: controlCenterMotionCurve,
      child: child,
    );
  }
}
