import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart' show PlaybackStatus;

import '../../app/playback_orchestrator/index.dart';
import '../appearance_tokens_ext.dart';
import '../playback_end_overlay.dart';
import 'episode_source_dialog.dart';

Widget buildEpisodeFeedback(
  VelaPlayerController ctrl, {
  required BuildContext Function() shellContext,
  required bool Function() isCurrentController,
}) {
  final session = ctrl.streamPlaybackSession;
  final binding = shellEpisodeNavigation(ctrl);
  return ListenableBuilder(
    listenable: Listenable.merge([session.streamPlayPhase, binding.navigationResult, binding.challenge]),
    builder: (context, _) {
      final phase = session.streamPlayPhase.value;
      final result = binding.navigationResult.value;
      final intent = binding.lastIntent();
      final failed =
          result?.outcome == StreamSessionOutcome.failed || result?.outcome == StreamSessionOutcome.selectionRequired;
      final detached =
          binding.confirmedIntent() != null &&
          (!ctrl.mediaVisible || ctrl.playbackState.status == PlaybackStatus.error);
      final ended =
          detached && intent?.automatic == true && (failed || result?.outcome == StreamSessionOutcome.cancelled);
      if (intent == null || (!failed && !ended && (phase == null || (!ctrl.mediaVisible && !detached)))) {
        return const SizedBox.shrink();
      }
      final chapter = intent.chapters.where((c) => c.episode == intent.selectedEpisode).firstOrNull;
      if (chapter == null) return const SizedBox.shrink();
      final label =
          phase?.label ??
          result?.message ??
          (result?.outcome == StreamSessionOutcome.cancelled ? '已取消切集' : '切集失败，请重试或换源');
      Widget buildFeedback(BuildContext context) {
        final tokens = VelaAppearanceScope.of(context);
        return tokens.workspaceActions(Align(
          alignment: const Alignment(0, -0.65),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Material(
              key: const ValueKey('stream-episode-feedback'),
              color: tokens.insetSurfaceColor.withValues(alpha: .97),
              borderRadius: BorderRadius.circular(24),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                child: Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  alignment: WrapAlignment.center,
                  children: [
                    if (phase != null)
                      SizedBox.square(
                        dimension: 14,
                        child: CircularProgressIndicator(strokeWidth: 2, color: tokens.focusRingColor),
                      ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Text(
                        '${chapter.displayTitle} · $label',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: tokens.textPrimaryColor),
                      ),
                    ),
                    if (binding.challenge.value != null)
                      TextButton(onPressed: binding.openWebViewChallengeWindow, child: const Text('打开验证')),
                    if (phase != null) TextButton(onPressed: ctrl.cancelPendingStreamPlay, child: const Text('取消')),
                    if (phase == null && (failed || ended)) ...[
                      TextButton(onPressed: () => binding.navigate(intent), child: const Text('重试')),
                      if (intent.sourceMode != StreamSourceMode.localOnly && intent.rules.isNotEmpty)
                        TextButton(
                          onPressed: () => chooseEpisodeSource(
                            shellContext(), isCurrentController, ctrl, intent, chapter,
                          ),
                          child: Text(result?.outcome == StreamSessionOutcome.selectionRequired ? '确认季集 / 换源' : '换源'),
                        ),
                      IconButton(
                        tooltip: '关闭提示',
                        color: tokens.iconPrimaryColor,
                        onPressed: binding.dismissNavigationResult,
                        icon: const Icon(Icons.close, size: 16),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ));
      }

      final feedback = VelaDarkroomOverride(
        active: ctrl.mediaVisible || ended,
        child: Builder(builder: buildFeedback),
      );
      if (!ended) return feedback;
      // The backend stopped. Resolve fresh leases from the last confirmed catalogue.
      final previous = binding.confirmedIntent()!;
      final finished = previous.chapters.firstWhere((c) => c.episode == previous.selectedEpisode);
      return Stack(
        fit: StackFit.expand,
        children: [
          PlaybackEndOverlay(
            currentTitle: finished.displayTitle,
            onReplay: () => binding.openLogicalEpisode(finished.episode),
            onHome: () {
              binding.dismissNavigationResult();
              if (ctrl.mediaVisible) unawaited(ctrl.closeCurrentMedia());
            },
            onOpenQueue: () => showDialog<void>(
              context: context,
              builder: (ctx) => SimpleDialog(
                title: const Text('选集'),
                children: [
                  for (final row in previous.chapters)
                    SimpleDialogOption(
                      onPressed: () {
                        Navigator.pop(ctx);
                        unawaited(binding.openLogicalEpisode(row.episode));
                      },
                      child: Text(row.displayTitle),
                    ),
                ],
              ),
            ),
          ),
          feedback,
        ],
      );
    },
  );
}
