// ignore: deprecated_member_use
import 'package:flutter/material.dart';

/// Place the controls directly in the card's Wrap so each can wrap independently.
List<Widget> ruleOrderButtons({
  required String prefix,
  required String id,
  required int index,
  required int first,
  required int last,
  required ButtonStyle style,
  required ValueChanged<int>? onMove,
}) {
  final canMoveUp = onMove != null && index > first && index <= last;
  final canMoveDown = onMove != null && index >= first && index < last;
  void moveToTop() => onMove!(first);
  void moveToBottom() => onMove!(last);
  return [
    OutlinedButton(
      key: ValueKey('$prefix-top-$id'),
      style: style,
      onPressed: canMoveUp ? moveToTop : null,
      child: const Text('置顶'),
    ),
    IconButton(
      key: ValueKey('$prefix-up-$id'),
      tooltip: '上移',
      iconSize: 16,
      visualDensity: VisualDensity.compact,
      onPressed: canMoveUp ? () => onMove(index - 1) : null,
      icon: const Icon(Icons.arrow_upward_rounded),
    ),
    IconButton(
      key: ValueKey('$prefix-down-$id'),
      tooltip: '下移',
      iconSize: 16,
      visualDensity: VisualDensity.compact,
      onPressed: canMoveDown ? () => onMove(index + 1) : null,
      icon: const Icon(Icons.arrow_downward_rounded),
    ),
    OutlinedButton(
      key: ValueKey('$prefix-bottom-$id'),
      style: style,
      onPressed: canMoveDown ? moveToBottom : null,
      child: const Text('置底'),
    ),
  ];
}
