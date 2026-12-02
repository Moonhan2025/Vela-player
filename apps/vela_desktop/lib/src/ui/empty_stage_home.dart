import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../app/vela_player_controller.dart';
import '../media/local_file_media_source_provider.dart';
import 'enhancement_status_capsule.dart';
import 'slot_labels.dart';
import 'vela_brand_mark.dart';

/// Opaque `#0D0D0D` empty home page obeying ADR-001's zero-bleed-through guard.
///
/// Offers file opening, native drag-and-drop guidance, runtime readiness pills,
/// an enhancement-status capsule, a control-centre entry, AnimeJaNai slot
/// previews, and persistent Recent Watch cards.
class EmptyStageHome extends StatelessWidget {
  const EmptyStageHome({
    super.key,
    required this.controller,
    this.enhancementStatus,
    this.onOpenControlCenter,
    this.brandMarkKey,
    this.hideBrandMark = false,
  });

  final VelaPlayerController controller;

  /// Optional external enhancement state. When supplied, only the capsule
  /// subtree refreshes through a `ValueListenableBuilder`; the rest of the
  /// workbench never rebuilds on enhancement changes.
  final ValueListenable<EnhancementStatus>? enhancementStatus;

  /// Opens the centred control centre. Injected by the shell (T4).
  final VoidCallback? onOpenControlCenter;
  final GlobalKey? brandMarkKey;
  final bool hideBrandMark;

  @override
  Widget build(BuildContext context) {
    final recent = controller.recentWatch;
    final libmpvReady = controller.runtimeConfig.resolveLibmpvPath() != null;
    final ajiReady = controller.runtimeConfig.ajiDllExists &&
        controller.runtimeConfig.confExists;

    return ColoredBox(
      key: const ValueKey<String>('empty-stage-mask'),
      color: const Color(0xFF0D0D0D),
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          // Subtle ambient glow strictly layered over the opaque #0D0D0D base.
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: RadialGradient(
                center: Alignment(-0.7, -0.75),
                radius: 1.1,
                colors: <Color>[Color(0x22FB7299), Color(0x000D0D0D)],
              ),
            ),
          ),
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: RadialGradient(
                center: Alignment(0.75, 0.7),
                radius: 1.15,
                colors: <Color>[Color(0x1C00AEEC), Color(0x000D0D0D)],
              ),
            ),
          ),
          Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 36, vertical: 28),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 840),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    _HeroDropCard(
                      controller: controller,
                      libmpvReady: libmpvReady,
                      ajiReady: ajiReady,
                      enhancementStatus: enhancementStatus,
                      onOpenControlCenter: onOpenControlCenter,
                      brandMarkKey: brandMarkKey,
                      hideBrandMark: hideBrandMark,
                    ),
                    const SizedBox(height: 22),
                    _SlotPreviewStrip(slots: controller.qualitySlots),
                    const SizedBox(height: 24),
                    _RecentWatchSection(
                      entries: recent,
                      slots: controller.qualitySlots,
                      onOpen: (e) => unawaited(controller.openRecentEntry(e)),
                      onRemove: (e) =>
                          unawaited(controller.removeRecentEntry(e.locator)),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _HeroDropCard extends StatelessWidget {
  const _HeroDropCard({
    required this.controller,
    required this.libmpvReady,
    required this.ajiReady,
    required this.brandMarkKey,
    required this.hideBrandMark,
    this.enhancementStatus,
    this.onOpenControlCenter,
  });

  final VelaPlayerController controller;
  final bool libmpvReady;
  final bool ajiReady;
  final ValueListenable<EnhancementStatus>? enhancementStatus;
  final VoidCallback? onOpenControlCenter;
  final GlobalKey? brandMarkKey;
  final bool hideBrandMark;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(26),
      decoration: BoxDecoration(
        color: const Color(0xFF14161D),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0x1EFFFFFF)),
        boxShadow: const <BoxShadow>[
          BoxShadow(
            color: Color(0x55000000),
            blurRadius: 28,
            offset: Offset(0, 14),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Opacity(
                opacity: hideBrandMark ? 0 : 1,
                child: VelaBrandMark(key: brandMarkKey, showAmbientGlow: true),
              ),
              const SizedBox(width: 14),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      'Vela · 片源无关 × 弹幕永存 × 画质越级',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 19,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    SizedBox(height: 4),
                    Text(
                      '拖拽本地番剧 / 字幕 / 弹幕 XML 到窗口任意位置，或点击下方打开文件',
                      style: TextStyle(color: Colors.white60, fontSize: 13),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 20),
          Wrap(
            spacing: 12,
            runSpacing: 10,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFFFB7299),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 14,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                onPressed: controller.busy
                    ? null
                    : () => unawaited(controller.pickAndOpenLocalVideo()),
                icon: const Icon(Icons.folder_open_rounded, size: 18),
                label: const Text(
                  '打开本地视频',
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                ),
              ),
              if (onOpenControlCenter != null)
                OutlinedButton.icon(
                  key: const ValueKey<String>('empty-open-control-center'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white70,
                    side: const BorderSide(color: Color(0x33FFFFFF)),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 18,
                      vertical: 14,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  onPressed: onOpenControlCenter,
                  icon: const Icon(Icons.tune_rounded, size: 18),
                  label: const Text(
                    '打开控制中心',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              _StatusChip(
                icon: Icons.memory_rounded,
                label: libmpvReady ? 'Plan B Vulkan 就绪' : '缺少 libmpv-2.dll',
                ok: libmpvReady,
              ),
              // With the BYOR enhancement capsule present, the legacy
              // "AnimeJaNai TensorRT 就绪 / 未配置超分运行时" chip is dropped:
              // its static conf-based wording contradicts the live S0–S3 state
              // (e.g. "未配置超分运行时" next to "S1 已启用"). Without the
              // capsule the legacy chip keeps its original behaviour.
              if (enhancementStatus == null)
                _StatusChip(
                  icon: Icons.auto_awesome_rounded,
                  label: ajiReady
                      ? 'AnimeJaNai TensorRT 就绪'
                      : '未配置超分运行时（直通可用）',
                  ok: ajiReady,
                ),
              _StatusChip(
                icon: Icons.subtitles_rounded,
                label: controller.runtimeConfig.danmuApiEndpoint.isNotEmpty
                    ? 'danmu_api 侧车已配置'
                    : '本地弹幕模式',
                ok: true,
              ),
              if (enhancementStatus != null)
                ValueListenableBuilder<EnhancementStatus>(
                  valueListenable: enhancementStatus!,
                  builder: (context, status, _) => EnhancementStatusCapsule(
                    status: status,
                    onTap: onOpenControlCenter,
                  ),
                ),
            ],
          ),
          if (controller.initError != null) ...<Widget>[
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0x33FF5252),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0x66FF5252)),
              ),
              child: Text(
                controller.initError!,
                style: const TextStyle(color: Colors.redAccent, fontSize: 12),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({
    required this.icon,
    required this.label,
    required this.ok,
  });

  final IconData icon;
  final String label;
  final bool ok;

  @override
  Widget build(BuildContext context) {
    final color = ok ? const Color(0xFF00AEEC) : Colors.amberAccent;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(icon, size: 14, color: color),
          const SizedBox(width: 6),
          Text(
            label,
            style: TextStyle(color: color, fontSize: 12),
          ),
        ],
      ),
    );
  }
}

class _SlotPreviewStrip extends StatelessWidget {
  const _SlotPreviewStrip({required this.slots});

  final List<QualitySlotSpec> slots;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey<String>('empty-slot-strip'),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: const Color(0xFF12141A),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0x16FFFFFF)),
      ),
      // `Wrap` instead of a horizontal scroll view: opening the diagnostics /
      // settings drawer shrinks the empty stage to roughly half its width, and
      // the old `Expanded(SingleChildScrollView)` row silently clipped the tail
      // chips with no wheel affordance (a mouse wheel cannot scroll sideways).
      // Wrapping keeps every slot chip fully visible at any width and never
      // raises RenderFlex overflow.
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          const Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                Icons.auto_fix_high_rounded,
                size: 16,
                color: Color(0xFFFB7299),
              ),
              SizedBox(width: 8),
              Text(
                '预设画质',
                style: TextStyle(
                  color: Colors.white70,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          for (final slot in slots)
            Builder(
              builder: (context) {
                final primary = qualitySlotPrimaryLabel(slot);
                final subtitle = qualitySlotModelSubtitle(slot);
                final label = subtitle == null ? primary : '$primary · $subtitle';
                return Container(
                  key: ValueKey<String>('empty-slot-chip-${slot.slotIndex}'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFF1B1F29),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: const Color(0x18FFFFFF)),
                  ),
                  child: Text(
                    label,
                    style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 11.5,
                    ),
                  ),
                );
              },
            ),
        ],
      ),
    );
  }
}

class _RecentWatchSection extends StatelessWidget {
  const _RecentWatchSection({
    required this.entries,
    required this.slots,
    required this.onOpen,
    required this.onRemove,
  });

  final List<RecentWatchEntry> entries;
  final List<QualitySlotSpec> slots;
  final ValueChanged<RecentWatchEntry> onOpen;
  final ValueChanged<RecentWatchEntry> onRemove;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            const Icon(Icons.history_rounded, size: 16, color: Color(0xFF00AEEC)),
            const SizedBox(width: 8),
            const Text(
              '最近观看',
              style: TextStyle(
                color: Colors.white,
                fontSize: 14,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '${entries.length}',
              style: const TextStyle(color: Colors.white38, fontSize: 12),
            ),
          ],
        ),
        const SizedBox(height: 10),
        if (entries.isEmpty)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(22),
            decoration: BoxDecoration(
              color: const Color(0xFF111318),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: const Color(0x14FFFFFF)),
            ),
            child: const Text(
              '暂无观看记录。打开一集番剧后，Vela 会自动记忆播放进度、画质槽位与你发送的本地弹幕。',
              style: TextStyle(color: Colors.white38, fontSize: 12.5),
            ),
          )
        else
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: <Widget>[
              for (final entry in entries.take(6))
                _RecentCard(
                  entry: entry,
                  slotLabel: qualitySlotLabelForIndex(entry.lastSlot, slots),
                  onTap: () => onOpen(entry),
                  onDelete: () => onRemove(entry),
                ),
            ],
          ),
      ],
    );
  }
}

class _RecentCard extends StatefulWidget {
  const _RecentCard({
    required this.entry,
    required this.slotLabel,
    required this.onTap,
    required this.onDelete,
  });

  final RecentWatchEntry entry;
  final String slotLabel;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  @override
  State<_RecentCard> createState() => _RecentCardState();
}

class _RecentCardState extends State<_RecentCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final entry = widget.entry;
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          width: 268,
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: _hovered ? const Color(0xFF1B1F2A) : const Color(0xFF14161D),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: _hovered
                  ? const Color(0x8800AEEC)
                  : const Color(0x18FFFFFF),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      entry.displayTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (_hovered)
                    GestureDetector(
                      onTap: widget.onDelete,
                      child: const Icon(
                        Icons.close_rounded,
                        size: 15,
                        color: Colors.white54,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                '${_formatClock(entry.lastPosition)} / ${_formatClock(entry.duration)}'
                ' · ${widget.slotLabel}',
                style: const TextStyle(color: Colors.white54, fontSize: 11.5),
              ),
              const SizedBox(height: 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: entry.progress,
                  minHeight: 3,
                  backgroundColor: Colors.white12,
                  valueColor: const AlwaysStoppedAnimation<Color>(
                    Color(0xFFFB7299),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static String _formatClock(Duration d) {
    if (d <= Duration.zero) return '00:00';
    final totalSec = d.inSeconds;
    final h = totalSec ~/ 3600;
    final m = (totalSec % 3600) ~/ 60;
    final s = totalSec % 60;
    if (h > 0) {
      return '$h:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    }
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }
}
