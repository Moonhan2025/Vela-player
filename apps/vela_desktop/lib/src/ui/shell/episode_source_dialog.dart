// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../../app/playback_orchestrator/index.dart';
import '../../app/stream_play/management_index.dart' show StreamSourceProbePool;
import '../appearance_tokens_ext.dart';
import '../workspace/work_source_probe_sheet.dart';

Future<void> chooseEpisodeSource(
  BuildContext context,
  bool Function() isCurrentController,
  VelaPlayerController ctrl,
  StreamPlayIntent intent,
  StreamPlayChapter chapter,
) async {
  final tokens = VelaAppearanceScope.of(context);
  final binding = shellEpisodeNavigation(ctrl);
  final attempt = binding.attempt();
  await showDialog<void>(
    context: context,
    barrierColor: tokens.scrimColor,
    builder: (_) => VelaAppearanceScope(
      tokens: tokens,
      child: WorkSourceProbeSheet(
        workTitle: chapter.seriesTitle,
        target: chapter.query,
        rules: intent.rules,
        keywords: chapter.query.aliases,
        probePool: const StreamSourceProbePool(),
        onPlayItem: (choice) async {
          bool current() =>
              isCurrentController() &&
              binding.attempt() == attempt &&
              identical(binding.lastIntent(), intent);
          if (!current()) return;
          final q = chapter.query;
          bool? useSeason;
          if (q.seasonEpisodeNumber != null &&
              q.seasonEpisodeNumber != q.episodeNumber) {
            useSeason = await showDialog<bool>(
              context: context,
              barrierColor: tokens.scrimColor,
              builder: (ctx) => SimpleDialog(
                backgroundColor: tokens.elevatedSurfaceColor,
                titleTextStyle: Theme.of(ctx).textTheme.titleLarge
                    ?.copyWith(color: tokens.textPrimaryColor),
                title: const Text('确认此来源的集号'),
                children: [
                  for (final relative in [false, true])
                    SimpleDialogOption(
                      onPressed: () => Navigator.pop(ctx, relative),
                      child: Text(
                        '第${relative ? q.seasonEpisodeNumber : q.episodeNumber}集（${relative ? "本季" : "连续"}编号）',
                        style: TextStyle(color: tokens.textPrimaryColor),
                      ),
                    ),
                ],
              ),
            );
            if (useSeason == null || !current()) return;
          }
          await binding.navigate(
            StreamPlayIntent(
              useSeasonNumbering: useSeason,
              workId: intent.workId,
              chapters: intent.chapters,
              selectedEpisode: intent.selectedEpisode,
              rules: intent.rules,
              sourceMode: intent.sourceMode,
              manualRuleId: choice.ruleId,
              manualWorkKeyword: choice.keyword,
              manualWorkIndex: choice.workIndex,
              ruleNetworkRevision: choice.ruleNetworkRevision,
              readEnabledRules:
                  binding.readEnabledRules() ?? intent.readEnabledRules,
              manualWorkItem: choice.item,
              recentResumeGuard: intent.recentResumeGuard,
              onVerifiedPlayback: intent.onVerifiedPlayback,
            ),
          );
        },
      ),
    ),
  );
}
