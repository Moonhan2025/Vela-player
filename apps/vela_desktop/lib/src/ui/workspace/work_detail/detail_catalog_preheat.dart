import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/widgets.dart';
import 'package:vela_core/vela_core.dart';

import '../../../app/playback_orchestrator/index.dart';
import '../../../app/stream_play/management_index.dart';
import '../../../config/index.dart' show VelaNetworkSettingsStore;
import '../../motion/vela_matched_poster_flight.dart';
import '../stream_source_snapshot_binding.dart';
import '../stream_workspace/playback.dart';
import '../stream_workspace/session.dart' show StreamPane;
import 'models.dart';

/// Builds a normalized episode probe input for [chapter] using [workspace].
StreamEpisodeProbeInput buildDetailEpisodeProbeInput(
  StreamPlaybackState workspace,
  WorkDetailViewModel model,
  WorkChapterViewData chapter,
  List<CompiledStreamRule> rules, {
  void Function(String, List<StreamRuleChapterRoad>)? onRoads,
}) {
  final subject = workspace.activeSubject!;
  final detail = workspace.activeSubjectDetail;
  final pool = workspace.widget.sourceProbePool ?? const StreamSourceProbePool();
  final aliases = expandStreamSearchAliases(
    <String?>[
      subject.nameCn,
      subject.name,
      ...subject.aliases,
      ...?detail?.aliases,
      model.title,
      model.originalTitle,
    ].map(streamWorkTitle),
  );
  final kind = model.isMovie
      ? StreamEpisodeKind.movie
      : switch (chapter.kind) {
          WorkChapterKind.main => StreamEpisodeKind.episode,
          WorkChapterKind.special => StreamEpisodeKind.special,
          WorkChapterKind.recap => StreamEpisodeKind.recap,
        };
  return directoryProbeInput(
    pool: pool,
    rules: rules,
    episode: LogicalEpisodeKey(model.workId, chapter.chapterKey),
    work: workspace.queryForDetail(model, chapter.chapterKey) ??
        StreamEpisodeQuery(
          aliases: aliases,
          year: int.tryParse(chapter.year ?? ''),
          seasonNumber: chapter.seasonNumber ?? streamSubjectSeason(subject, detail),
          kind: kind,
          episodeNumber: model.isMovie ? null : chapter.episodeNumber,
          seasonEpisodeNumber: kind == StreamEpisodeKind.episode &&
                  chapter.seasonEpisodeNumber != chapter.episodeNumber
              ? chapter.seasonEpisodeNumber
              : null,
          episodeTitle: chapter.displayTitle,
        ),
    onRoads: onRoads,
  );
}

/// Debounced background catalog preheat for [WorkDetailView].
///
/// While a matched poster flight is active, the 150 ms debounce timer starts
/// only after [VelaPosterFlightController.whenSettled] fires so background
/// probing never competes with the transition.
final class DetailCatalogPreheat {
  final _preheat = StreamCatalogPreheat();
  final _network = VelaNetworkSettingsStore.instance;
  StreamRequestCancellation? _warmToken;
  VoidCallback? _cancelWarm;
  Object? _scheduledWork;
  Object? _target;
  int _revision = 0;
  Timer? _refreshTimer;
  bool _refresh = true;
  bool _disposed = false;

  void attach() => _network.listenable.addListener(stopWarm);

  void markModelUpdated({required bool modelChanged, required bool hasPlayPhase}) {
    _refresh = !hasPlayPhase && modelChanged;
  }

  void stopWarm() {
    _warmToken?.cancel();
    _warmToken = null;
    _cancelWarm?.call();
    _cancelWarm = null;
  }

  void cancelAll() {
    _revision++;
    _refreshTimer?.cancel();
    _refreshTimer = null;
    stopWarm();
    _preheat.cancel();
    _target = _scheduledWork = null;
  }

  void dispose() {
    _disposed = true;
    _network.listenable.removeListener(stopWarm);
    cancelAll();
  }

  void sync({
    required bool visible,
    required bool Function() isMounted,
    required WorkDetailViewModel model,
    required StreamPlaybackState? workspace,
    required int? enabledOnlineSourceCount,
    required VelaPlayerController? Function() resolveShellController,
    required VelaPosterFlightController? flight,
  }) {
    if (_disposed) return;
    final subject = workspace?.activeSubject;
    final resume = model.chapterByKey(model.resume.chapterKey);
    final chapter = resume != null && !resume.chapterKey.startsWith('local:')
        ? resume
        : model.allChapters
              .where((c) => !c.chapterKey.startsWith('local:') && c.kind == WorkChapterKind.main)
              .firstOrNull;
    if (!visible ||
        workspace == null ||
        workspace.pane != StreamPane.work ||
        workspace.seriesGuideOpen ||
        subject == null ||
        chapter == null ||
        workspace.workModel?.workId != model.workId ||
        model.sourceMode == WorkSourceMode.localOnly) {
      cancelAll();
      return;
    }
    final target = (
      model.workId,
      model.generation,
      subject.id,
      chapter.chapterKey,
      chapter.seasonNumber,
      enabledOnlineSourceCount,
      Object.hashAll(chapter.sources.map((s) => s.sourceId)),
      workspace.workPreferredRuleIds[model.workId],
    );
    if (_target == target && !_refresh) return;
    _refresh = false;
    if (_target != target) {
      stopWarm();
      _preheat.cancel();
      _scheduledWork = null;
      _target = target;
    }
    final store = workspace.widget.workspaceStore;
    final resolver = workspace.widget.repositoryResolver;
    final controller = resolveShellController();
    if (controller != null && (store != null || resolver != null)) {
      final read = store?.readRuleSnapshot ??
          StreamSourceSnapshotBinding(repositoryResolver: resolver!).readRuleSnapshot;
      bindDetailRuleReader(controller, () async {
        final raw = await read();
        if (raw == null) return null;
        return [
          for (final source in workspace.cachedRuleSnapshot(raw).enabledSources) source.compiled,
        ];
      });
    }
    final revision = ++_revision;
    _refreshTimer?.cancel();
    void startDebounce() {
      if (_disposed || !isMounted() || !workspace.mounted || revision != _revision) return;
      _refreshTimer?.cancel();
      _refreshTimer = Timer(const Duration(milliseconds: 150), () {
        if (!_disposed && isMounted() && workspace.mounted && revision == _revision) {
          unawaited(_schedule(workspace, model, chapter, revision, isMounted, resolveShellController));
        }
      });
    }

    if (flight != null && flight.isTransitioning) {
      flight.whenSettled(startDebounce);
    } else {
      startDebounce();
    }
  }

  Future<void> _schedule(
    StreamPlaybackState workspace,
    WorkDetailViewModel model,
    WorkChapterViewData chapter,
    int revision,
    bool Function() isMounted,
    VelaPlayerController? Function() resolveShellController,
  ) async {
    try {
      final raw = await workspace.readRuleSnapshotString();
      if (_disposed || !isMounted() || !workspace.mounted || revision != _revision) return;
      final rules = workspace.stableRules(workspace.cachedRuleSnapshot(raw));
      final input = buildDetailEpisodeProbeInput(workspace, model, chapter, rules);
      final workId = model.workId;
      final saved = workspace.cachedRuleAggregate(raw).workPreferences['workPreferredRule:$workId'];
      final preferred = chapter.resumePreferredRuleId ??
          (saved is String && rules.any((rule) => rule.document.id == saved) ? saved : null);
      final key = (
        _target,
        catalogRulesRevision(rules),
        input.work.seasonNumber,
        input.work.episodeNumber,
        input.work.aliases.join('\u0000'),
        preferred,
        catalogFor(input).winner(catalogWorkKey(input)),
      );
      if (_scheduledWork == key) return;
      _scheduledWork = key;
      final beginWarm = detailPreheat(resolveShellController());
      if (beginWarm == null) {
        _preheat.schedule(() async => input, workId: workId, preferredRule: preferred, debounce: Duration.zero);
        return;
      }
      stopWarm();
      final token = _warmToken = StreamRequestCancellation();
      final warm = beginWarm();
      _cancelWarm = warm.cancel;
      final health = StreamSourceHealthStore.desktop;
      if (health.needsLoad) await health.load();
      if (_disposed || !isMounted() || token.isCancelled || revision != _revision) return;
      final cache = catalogFor(input);
      cache.syncRules(catalogRulesRevision(rules));
      final ranked = prioritizeCatalog(input, cache, health, preferred: preferred)
          .where((r) => !r.requiresWebview)
          .take(4);
      final probes = {for (final rule in ranked) rule: buildDetailEpisodeProbeInput(workspace, model, chapter, [rule])};
      final results = await Future.wait([
        for (final entry in probes.entries)
          discoverCatalog(StreamEpisodeProbe(entry.value, null), entry.key, token, cache),
      ]);
      if (_disposed || !isMounted() || token.isCancelled || revision != _revision) return;
      final match = results.map((r) => r.match).nonNulls.firstOrNull;
      if (match != null) await warm.current(probes[match.rule]!, match);
    } catch (_) {
      // Background failures never affect visible playback.
    }
  }
}
