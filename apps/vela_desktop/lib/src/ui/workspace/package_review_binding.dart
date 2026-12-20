import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../../app/stream_package_assignment.dart';
import '../../app/workspace_library_coordinator.dart';
import '../../media/local_library/local_library_path_utils.dart';
import '../../media/local_library/local_media_classifier.dart';
import '../../storage/sqlite_library_repository.dart';
import '../appearance_tokens_ext.dart';
import 'package_review_view.dart';

final class PackageReviewBindingRejected implements Exception {
  const PackageReviewBindingRejected(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'PackageReviewBindingRejected($code): $message';
}

@immutable
final class PackageReviewPackageSelection {
  PackageReviewPackageSelection({
    required String packageId,
    required String workId,
    required String workTitle,
    required String endpointId,
    required String packageDirectory,
    List<PackageReviewChapter> chapters = const <PackageReviewChapter>[],
    Set<String> seriesCanonicalIds = const <String>{},
  })  : packageId = packageId.trim(),
        workId = workId.trim(),
        workTitle = workTitle.trim(),
        endpointId = endpointId.trim(),
        packageDirectory = _normalizePackageDirectory(packageDirectory),
        chapters = List<PackageReviewChapter>.unmodifiable(chapters),
        seriesCanonicalIds = Set<String>.unmodifiable(seriesCanonicalIds);

  factory PackageReviewPackageSelection.fromWorkspace({
    String? packageId,
    required String workId,
    required String workTitle,
    required String endpointId,
    required String packageDirectory,
    List<PackageReviewChapter> chapters = const <PackageReviewChapter>[],
    Set<String> seriesCanonicalIds = const <String>{},
  }) {
    final directory = _normalizePackageDirectory(packageDirectory);
    final resolvedId = packageId?.trim().isNotEmpty == true
        ? packageId!.trim()
        : 'pkg_${deriveThumbnailCacheKey('$workId\u0000$endpointId\u0000${localPathKey(directory)}')}';
    return PackageReviewPackageSelection(
      packageId: resolvedId,
      workId: workId,
      workTitle: workTitle,
      endpointId: endpointId,
      packageDirectory: directory,
      chapters: chapters,
      seriesCanonicalIds: seriesCanonicalIds,
    );
  }

  factory PackageReviewPackageSelection.forWorkspaceSeries({
    String? packageId,
    required LibrarySeriesRecord series,
    required MediaSourceEndpoint endpoint,
    required String packageDirectory,
    List<PackageReviewChapter> chapters = const <PackageReviewChapter>[],
    Set<String> seriesCanonicalIds = const <String>{},
  }) =>
      PackageReviewPackageSelection.fromWorkspace(
        packageId: packageId,
        workId: series.canonicalId,
        workTitle: series.displayTitle,
        endpointId: endpoint.endpointId,
        packageDirectory: packageDirectory,
        chapters: chapters,
        seriesCanonicalIds: seriesCanonicalIds,
      );

  final String packageId;
  final String workId;
  final String workTitle;
  final String endpointId;
  final String packageDirectory;
  final List<PackageReviewChapter> chapters;
  final Set<String> seriesCanonicalIds;
}

@immutable
final class PackageReviewPackagePreview {
  PackageReviewPackagePreview({
    required this.selection,
    required this.input,
    required this.output,
    required List<SourceItemRef> sourceItems,
    this.assignmentState,
  }) : sourceItems = List<SourceItemRef>.unmodifiable(sourceItems);

  final PackageReviewPackageSelection selection;
  final PackageReviewInput input;
  final PackageReviewOutput output;
  final List<SourceItemRef> sourceItems;
  final StreamPackageAssignmentState? assignmentState;

  int get revision => assignmentState?.revision ?? 0;
}

@immutable
final class PackageReviewAssignmentPlan {
  PackageReviewAssignmentPlan({
    required this.packageId,
    required this.workId,
    required this.expectedRevision,
    required List<StreamPackageAssignmentItem> items,
  }) : items = List<StreamPackageAssignmentItem>.unmodifiable(items);

  final String packageId;
  final String workId;
  final int expectedRevision;
  final List<StreamPackageAssignmentItem> items;

  StreamPackageAssignmentInput toInput({DateTime? at}) =>
      StreamPackageAssignmentInput(
        packageId: packageId,
        workId: workId,
        expectedRevision: expectedRevision,
        items: items,
        at: at,
      );
}

class PackageReviewBinding {
  PackageReviewBinding({
    required this.repositoryResolver,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  factory PackageReviewBinding.repository(SqliteLibraryRepository repository) =>
      PackageReviewBinding(repositoryResolver: () async => repository);

  factory PackageReviewBinding.workspace(
    WorkspaceLibraryCoordinator workspaceLibrary, {
    DateTime Function()? clock,
  }) =>
      PackageReviewBinding(
        repositoryResolver: () async {
          final repository = await workspaceLibrary.ensureRepository();
          return repository is SqliteLibraryRepository ? repository : null;
        },
        clock: clock,
      );

  final Future<SqliteLibraryRepository?> Function() repositoryResolver;
  final DateTime Function() _clock;

  Future<SqliteLibraryRepository> _requireRepository() async {
    final repository = await repositoryResolver();
    if (repository == null) {
      throw StateError('整包映射仓储不可用');
    }
    return repository;
  }

  Future<PackageReviewPackagePreview> loadPreview(
    PackageReviewPackageSelection selection,
  ) async {
    final repository = await _requireRepository();
    final data = await _readScannedPackage(repository, selection);
    final state = await _readAssignmentState(repository, selection);
    final activeBindings = await _activeBindingsBySource(repository, state);
    final stateItems = <SourceItemKey, StreamPackageStoredItem>{
      for (final item in state?.items ?? const <StreamPackageStoredItem>[])
        item.sourceKey: item,
    };
    final chaptersByKey = <String, PackageReviewChapter>{
      for (final chapter in data.chapters) chapter.chapterKey: chapter,
    };
    final chaptersByNumber = <int, PackageReviewChapter>{};
    for (final chapter in data.chapters) {
      if (chapter.kind == PackageReviewChapterKind.main &&
          chapter.episodeNumber != null) {
        chaptersByNumber.putIfAbsent(
          chapter.episodeNumber!,
          () => chapter,
        );
      }
    }
    final manualKeys = <String>{
      for (final binding in data.manualBindings) binding.seriesScopeKey,
    };
    final sorts = _resolveChapterSorts(selection, data);
    final files = <PackageReviewFile>[];
    for (final source in data.sources) {
      var media = data.mediaBySource[source.key]!;
      final sort = sorts[source.key];
      if (sort != null &&
          !media.isSpecial &&
          !media.isMultiEpisodeRange &&
          media.episodeNumber != sort) {
        media = _copyMediaWithEpisodeNumber(media, sort);
      }
      final active = activeBindings[source.key];
      PackageReviewTarget? existingTarget;
      if (active != null) {
        existingTarget = _targetFromBinding(active, chaptersByKey);
      } else {
        final storedItem = stateItems[source.key];
        if (storedItem != null &&
            (storedItem.action == StreamPackageAssignmentAction.keep ||
                storedItem.action == StreamPackageAssignmentAction.locked) &&
            storedItem.target != null) {
          existingTarget = _targetFromStored(
            storedItem.target!,
            chaptersByKey,
          );
        }
      }
      final storedItem = stateItems[source.key];
      final stateLocked = storedItem != null &&
          (storedItem.locked ||
              storedItem.action == StreamPackageAssignmentAction.locked);
      final segmentTarget = _segmentTargetFor(
        media,
        selection,
        chaptersByNumber,
      );
      final manualProtected =
          _isManualProtected(media, selection, manualKeys);
      PackageReviewTarget? fileExistingTarget;
      var fileLocked = stateLocked;
      if (segmentTarget != null) {
        fileExistingTarget = active != null
            ? _targetFromBinding(active, chaptersByKey)
            : segmentTarget;
        if (fileExistingTarget.partKey == 'main') {
          fileExistingTarget = segmentTarget;
        }
        fileLocked = true;
      } else {
        fileExistingTarget = existingTarget;
      }
      files.add(
        PackageReviewFile(
          classification: media,
          existingTarget: fileExistingTarget,
          isManualBound: manualProtected,
          locked: fileLocked,
        ),
      );
    }
    final input = PackageReviewInput(
      packageId: selection.packageId,
      workId: selection.workId,
      workTitle: selection.workTitle,
      revision: state?.revision ?? 0,
      files: files,
      chapters: data.chapters,
      manualBindings: data.manualBindings,
    );
    return PackageReviewPackagePreview(
      selection: selection,
      input: input,
      output: PackageReviewPlanner.build(input),
      sourceItems: data.sources,
      assignmentState: state,
    );
  }

  PackageReviewAssignmentPlan buildAssignmentPlan(
    PackageReviewCommitRequest request, {
    required String endpointId,
    Map<SourceItemKey, PackageReviewTarget> activeTargets =
        const <SourceItemKey, PackageReviewTarget>{},
  }) {
    final items = <StreamPackageAssignmentItem>[];
    for (final item in request.output.items) {
      final sourceKey = (
        endpointId: endpointId,
        providerItemId: item.sourceId,
      );
      final target = item.target;
      StreamPackageAssignmentAction action;
      StreamPackageAssignmentTarget? assignmentTarget;
      var locked = false;
      var reasonCode = item.reasonCode;
      if (item.classification.segmentIndex != null &&
          item.decision == PackageReviewDecision.locked &&
          !item.manualProtected &&
          target != null) {
        final active = activeTargets[sourceKey];
        final same = active != null &&
            active.workId == target.workId &&
            active.chapterKey == target.chapterKey &&
            active.partKey == target.partKey;
        action = same
            ? StreamPackageAssignmentAction.keep
            : StreamPackageAssignmentAction.assign;
        assignmentTarget = _toAssignmentTarget(target);
        reasonCode = item.reasonCode.isEmpty ? 'segment_part' : item.reasonCode;
      } else {
        switch (item.decision) {
          case PackageReviewDecision.keep:
            action = StreamPackageAssignmentAction.keep;
            assignmentTarget = _maybeAssignmentTarget(target);
          case PackageReviewDecision.change:
            if (target == null) {
              throw StateError('Missing package review target');
            }
            action = StreamPackageAssignmentAction.assign;
            assignmentTarget = _toAssignmentTarget(target);
            reasonCode = item.reasonCode.isEmpty ? 'assign' : item.reasonCode;
          case PackageReviewDecision.locked:
            action = StreamPackageAssignmentAction.locked;
            locked = true;
            assignmentTarget = _maybeAssignmentTarget(target);
            reasonCode = item.manualProtected
                ? 'manual_lock'
                : (item.reasonCode.isEmpty ? 'locked' : item.reasonCode);
          case PackageReviewDecision.exclude:
            final explicit = item.reasonCode == 'excluded';
            action = explicit
                ? StreamPackageAssignmentAction.exclude
                : StreamPackageAssignmentAction.unknown;
            assignmentTarget = _maybeAssignmentTarget(target);
            reasonCode = item.reasonCode.isEmpty
                ? (explicit ? 'excluded' : 'unknown')
                : item.reasonCode;
        }
      }
      items.add(
        StreamPackageAssignmentItem(
          sourceKey: sourceKey,
          action: action,
          target: assignmentTarget,
          reasonCode: reasonCode,
          locked: locked,
        ),
      );
    }
    return PackageReviewAssignmentPlan(
      packageId: request.packageId,
      workId: request.workId,
      expectedRevision: request.expectedRevision,
      items: items,
    );
  }

  Future<PackageReviewCommitResult> commit(
    PackageReviewCommitRequest request, {
    required String endpointId,
  }) async {
    final repository = await _requireRepository();
    final state = await _readAssignmentStateFromIds(
      repository,
      request.packageId,
      request.workId,
    );
    final activeBindings = await _activeBindingsBySource(repository, state);
    final activeTargets = <SourceItemKey, PackageReviewTarget>{
      for (final entry in activeBindings.entries)
        entry.key: PackageReviewTarget(
          workId: entry.value.workId,
          chapterKey: entry.value.chapterKey,
          partKey: entry.value.partKey,
        ),
    };
    final plan = buildAssignmentPlan(
      request,
      endpointId: endpointId,
      activeTargets: activeTargets,
    );
    final assignment = StreamPackageAssignment(
      repositoryResolver: () async => repository,
    );
    final result = await assignment.commit(
      StreamPackageAssignmentInput(
        packageId: plan.packageId,
        workId: plan.workId,
        expectedRevision: plan.expectedRevision,
        items: plan.items,
        at: _clock().toUtc(),
      ),
    );
    if (!result.succeeded) {
      throw PackageReviewBindingRejected(
        result.outcome.name,
        result.message ?? '整包映射提交失败',
      );
    }
    return PackageReviewCommitResult(
      revision: result.revision,
      message: result.message,
    );
  }

  Future<PackageReviewCommitResult> commitForSelection(
    PackageReviewPackageSelection selection,
    PackageReviewCommitRequest request,
  ) =>
      commit(request, endpointId: selection.endpointId);

  PackageReviewCommitCallback commitCallbackFor(
    PackageReviewPackageSelection selection,
  ) =>
      (request) => commit(request, endpointId: selection.endpointId);

  Future<StreamPackageRevertResult> revertRevision(
    PackageReviewRevisionRequest request,
  ) async {
    final repository = await _requireRepository();
    final assignment = StreamPackageAssignment(
      repositoryResolver: () async => repository,
    );
    return assignment.revert(
      StreamPackageAssignmentRevertInput(
        packageId: request.packageId,
        workId: request.workId,
        revision: request.revision,
        baseRevision: request.baseRevision,
        at: _clock().toUtc(),
      ),
    );
  }

  Future<void> revert(PackageReviewRevisionRequest request) async {
    final result = await revertRevision(request);
    if (!result.succeeded) {
      throw PackageReviewBindingRejected(
        result.outcome.name,
        result.message ?? '整包映射撤回失败',
      );
    }
  }

  PackageReviewRevertCallback get revertCallback => revert;

  Future<void> showDialog(
    BuildContext context, {
    required PackageReviewPackageSelection selection,
    PackageReviewPackagePreview? preview,
    ValueChanged<PackageReviewCommitResult>? onCommitted,
    VoidCallback? onClosed,
  }) =>
      showPackageReviewDialog(
        context,
        binding: this,
        selection: selection,
        preview: preview,
        onCommitted: onCommitted,
        onClosed: onClosed,
      );

  Future<_ScannedPackageData> _readScannedPackage(
    SqliteLibraryRepository repository,
    PackageReviewPackageSelection selection,
  ) {
    return repository.readCatalogSnapshot((view) async {
      final endpoints = await view.endpoints();
      MediaSourceEndpoint? endpoint;
      for (final candidate in endpoints) {
        if (candidate.endpointId == selection.endpointId) {
          endpoint = candidate;
          break;
        }
      }
      final rootPath = endpoint == null ? null : endpointRootPath(endpoint);
      final overrides = await view.overrides();
      final engine = IdentityResolutionEngine(overrides);
      final manualMap = await view.manualBangumiBindings();
      final manualBindings = manualMap.values.toList()
        ..sort((a, b) => a.seriesScopeKey.compareTo(b.seriesScopeKey));
      var chapters = selection.chapters;
      if (chapters.isEmpty) {
        final records = List<LibraryEpisodeRecord>.of(
          await view.episodes(selection.workId),
        )..sort((a, b) => a.episodeKey.compareTo(b.episodeKey));
        chapters = <PackageReviewChapter>[
          for (final record in records)
            PackageReviewChapter(
              chapterKey: record.episodeKey,
              title: record.title,
              episodeNumber: record.episodeNumber,
              kind: record.episodeKey.startsWith('sp_')
                  ? PackageReviewChapterKind.special
                  : (RegExp(r'总集篇|總集篇|recap', caseSensitive: false)
                          .hasMatch(record.title)
                      ? PackageReviewChapterKind.recap
                      : PackageReviewChapterKind.main),
            ),
        ];
      }
      final packageKey = localPathKey(selection.packageDirectory);
      final sourceItems = <SourceItemRef>[];
      final allSources = await view.sourceItems();
      for (final source in allSources) {
        final locator = source.locator;
        if (source.endpointId != selection.endpointId ||
            source.kind != MediaSourceKind.localFile ||
            locator == null ||
            locator.trim().isEmpty) {
          continue;
        }
        if (packageKey.isEmpty ||
            !isSameOrSubPathKey(localPathKey(locator), packageKey)) {
          continue;
        }
        if (selection.seriesCanonicalIds.isNotEmpty) {
          final raw = source.seriesCanonicalId;
          final resolved = raw == null ? null : engine.resolveSeries(raw);
          if (!(selection.seriesCanonicalIds.contains(raw) ||
              (resolved != null &&
                  selection.seriesCanonicalIds.contains(resolved)))) {
            continue;
          }
        }
        sourceItems.add(source);
      }
      final classifierRoot = rootPath != null && rootPath.isNotEmpty
          ? rootPath
          : (selection.packageDirectory.isNotEmpty
              ? p.dirname(selection.packageDirectory)
              : selection.packageDirectory);
      final classifier = LocalMediaClassifier.forRoot(classifierRoot);
      final mediaBySource = <SourceItemKey, LocalClassifiedMedia>{};
      for (final source in sourceItems) {
        mediaBySource[source.key] = classifier.classifyFile(source.locator!);
      }
      sourceItems.sort((a, b) {
        final left = mediaBySource[a.key]!;
        final right = mediaBySource[b.key]!;
        final leftOrder = left.packageOrder ?? 1 << 30;
        final rightOrder = right.packageOrder ?? 1 << 30;
        final order = leftOrder.compareTo(rightOrder);
        if (order != 0) return order;
        final locator = (a.locator ?? '').compareTo(b.locator ?? '');
        return locator != 0 ? locator : a.providerItemId.compareTo(b.providerItemId);
      });
      return _ScannedPackageData(
        sources: sourceItems,
        mediaBySource: mediaBySource,
        chapters: chapters,
        manualBindings: manualBindings,
      );
    });
  }

  Future<StreamPackageAssignmentState?> _readAssignmentState(
    SqliteLibraryRepository repository,
    PackageReviewPackageSelection selection,
  ) =>
      _readAssignmentStateFromIds(
        repository,
        selection.packageId,
        selection.workId,
      );

  Future<StreamPackageAssignmentState?> _readAssignmentStateFromIds(
    SqliteLibraryRepository repository,
    String packageId,
    String workId,
  ) async {
    try {
      return await repository.readStreamPackageAssignment(packageId, workId);
    } catch (_) {
      return null;
    }
  }

  Future<Map<SourceItemKey, StreamBinding>> _activeBindingsBySource(
    SqliteLibraryRepository repository,
    StreamPackageAssignmentState? state,
  ) async {
    final result = <SourceItemKey, StreamBinding>{};
    if (state == null) return result;
    for (final item in state.items) {
      for (final bindingId in item.bindingIds) {
        StreamBinding? binding;
        try {
          binding = await repository.readStreamBinding(bindingId);
        } catch (_) {
          binding = null;
        }
        if (binding != null && binding.active) {
          final key = _sourceKeyFromBinding(binding) ?? item.sourceKey;
          result[key] = binding;
          break;
        }
      }
    }
    for (final binding in state.activeBindings) {
      final key = _sourceKeyFromBinding(binding);
      if (key != null && binding.active) {
        result.putIfAbsent(key, () => binding);
      }
    }
    return result;
  }

  Map<SourceItemKey, int> _resolveChapterSorts(
    PackageReviewPackageSelection selection,
    _ScannedPackageData data,
  ) {
    if (data.chapters.isEmpty || data.sources.isEmpty) {
      return const <SourceItemKey, int>{};
    }
    final episodesByNumber = <int, String>{};
    for (final chapter in data.chapters) {
      if (chapter.episodeNumber != null && chapter.episodeNumber! > 0) {
        episodesByNumber.putIfAbsent(
          chapter.episodeNumber!,
          () => chapter.title,
        );
      }
    }
    if (episodesByNumber.isEmpty) return const <SourceItemKey, int>{};
    final arcs = <String, List<SourceItemRef>>{};
    for (final source in data.sources) {
      final media = data.mediaBySource[source.key]!;
      final key = _arcKeyFor(selection, source, media);
      if (key.isEmpty) continue;
      (arcs[key] ??= <SourceItemRef>[]).add(source);
    }
    if (arcs.isEmpty) return const <SourceItemKey, int>{};
    final moves = LocalMediaClassifier.mapChapters(arcs, episodesByNumber);
    if (moves == null) return const <SourceItemKey, int>{};
    return <SourceItemKey, int>{
      for (final move in moves)
        if (move.sort != null) move.source.key: move.sort!,
    };
  }

  PackageReviewTarget? _segmentTargetFor(
    LocalClassifiedMedia media,
    PackageReviewPackageSelection selection,
    Map<int, PackageReviewChapter> chaptersByNumber,
  ) {
    final segment = media.segmentIndex;
    final number = media.episodeNumber;
    if (segment == null ||
        media.isSpecial ||
        media.isMultiEpisodeRange ||
        number == null) {
      return null;
    }
    final chapter = chaptersByNumber[number];
    if (chapter == null) return null;
    final part = media.discNumber == null
        ? 'part$segment'
        : 'disc${media.discNumber}_part$segment';
    return PackageReviewTarget(
      workId: selection.workId,
      chapterKey: chapter.chapterKey,
      chapterTitle: chapter.title,
      episodeNumber: chapter.episodeNumber,
      partKey: part,
    );
  }
}

String _normalizePackageDirectory(String raw) {
  final normalized = raw.trim().replaceAll('\\', '/');
  if (normalized.isEmpty) return '';
  return p.posix.normalize(normalized);
}

final class _ScannedPackageData {
  _ScannedPackageData({
    required this.sources,
    required this.mediaBySource,
    required this.chapters,
    required this.manualBindings,
  });

  final List<SourceItemRef> sources;
  final Map<SourceItemKey, LocalClassifiedMedia> mediaBySource;
  final List<PackageReviewChapter> chapters;
  final List<ManualBangumiSeriesBinding> manualBindings;
}

String _arcKeyFor(
  PackageReviewPackageSelection selection,
  SourceItemRef source,
  LocalClassifiedMedia media,
) {
  final locator = source.locator;
  if (locator == null) return '';
  final normalized = locator.replaceAll('\\', '/');
  final parent = p.posix.dirname(normalized);
  if (localPathKey(parent) == localPathKey(selection.packageDirectory)) {
    final title = media.seriesDisplayTitle.trim();
    return title.isNotEmpty ? title : selection.workTitle;
  }
  final folder = p.posix.basename(parent).trim();
  final parts = folder.split('.');
  if (parts.length == 2 &&
      parts[0].trim().isNotEmpty &&
      parts[1].trim().isNotEmpty) {
    return parts[1].trim();
  }
  return folder;
}

LocalClassifiedMedia _copyMediaWithEpisodeNumber(
  LocalClassifiedMedia media,
  int episodeNumber,
) =>
    LocalClassifiedMedia(
      providerItemId: media.providerItemId,
      locator: media.locator,
      seriesCanonicalId: media.seriesCanonicalId,
      seriesDisplayTitle: media.seriesDisplayTitle,
      episodeKey: media.episodeKey,
      episodeTitle: media.episodeTitle,
      isSpecial: media.isSpecial,
      seasonNumber: media.seasonNumber,
      episodeNumber: episodeNumber,
      resolutionHint: media.resolutionHint,
      container: media.container,
      releaseEpisodeNumber: media.releaseEpisodeNumber,
      specialType: media.specialType,
      episodeStart: media.episodeStart,
      episodeEnd: media.episodeEnd,
      fractionalEpisodeNumber: media.fractionalEpisodeNumber,
      segmentIndex: media.segmentIndex,
      segmentCount: media.segmentCount,
      discNumber: media.discNumber,
      packageOrder: media.packageOrder,
      conflictReasons: media.conflictReasons,
    );

PackageReviewTarget _targetFromBinding(
  StreamBinding binding,
  Map<String, PackageReviewChapter> chaptersByKey,
) {
  final chapter = chaptersByKey[binding.chapterKey];
  return PackageReviewTarget(
    workId: binding.workId,
    chapterKey: binding.chapterKey,
    chapterTitle: chapter?.title ?? '',
    episodeNumber: chapter?.episodeNumber,
    partKey: binding.partKey,
  );
}

PackageReviewTarget _targetFromStored(
  StreamPackageAssignmentTarget target,
  Map<String, PackageReviewChapter> chaptersByKey,
) {
  final chapter = chaptersByKey[target.chapterKey];
  return PackageReviewTarget(
    workId: target.workId,
    chapterKey: target.chapterKey,
    chapterTitle: chapter?.title ?? '',
    episodeNumber: chapter?.episodeNumber,
    partKey: target.partKey,
  );
}

StreamPackageAssignmentTarget? _maybeAssignmentTarget(
  PackageReviewTarget? target,
) =>
    target == null ? null : _toAssignmentTarget(target);

StreamPackageAssignmentTarget _toAssignmentTarget(
  PackageReviewTarget target,
) =>
    StreamPackageAssignmentTarget(
      workId: target.workId,
      chapterKey: target.chapterKey,
      partKey: target.partKey,
    );

SourceItemKey? _sourceKeyFromBinding(StreamBinding binding) {
  final endpointId = binding.evidence['sourceEndpointId'];
  final providerItemId = binding.evidence['sourceProviderItemId'];
  if (endpointId is String &&
      providerItemId is String &&
      endpointId.isNotEmpty &&
      providerItemId.isNotEmpty) {
    return (endpointId: endpointId, providerItemId: providerItemId);
  }
  return null;
}

bool _isManualProtected(
  LocalClassifiedMedia media,
  PackageReviewPackageSelection selection,
  Set<String> manualKeys,
) {
  if (manualKeys.isEmpty) return false;
  final normalized = media.locator.replaceAll('\\', '/');
  final folder = normalized.contains('/') ? p.posix.dirname(normalized) : null;
  final scopes = <String>{
    'series:${media.seriesCanonicalId}',
    media.seriesCanonicalId,
    ...ManualBangumiSeriesBinding.candidateScopeKeys(
      seriesFolderKey: folder,
      normalizedSeriesTitle: media.seriesDisplayTitle,
      fallbackLocatorKey: normalized,
    ),
    'series:${selection.workId}',
    selection.workId,
    ...ManualBangumiSeriesBinding.candidateScopeKeys(
      seriesFolderKey: selection.packageDirectory,
      normalizedSeriesTitle: selection.workTitle,
    ),
  };
  return scopes.any(manualKeys.contains);
}

Future<void> showPackageReviewDialog(
  BuildContext context, {
  required PackageReviewBinding binding,
  required PackageReviewPackageSelection selection,
  PackageReviewPackagePreview? preview,
  ValueChanged<PackageReviewCommitResult>? onCommitted,
  VoidCallback? onClosed,
}) async {
  final tokens = VelaAppearanceScope.of(context);
  final loaded = preview ?? await binding.loadPreview(selection);
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) => Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 960, maxHeight: 860),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(18),
          child: VelaAppearanceScope(
            tokens: tokens,
            child: PackageReviewView(
              input: loaded.input,
              onCommit: (request) async {
                final result = await binding.commit(
                  request,
                  endpointId: selection.endpointId,
                );
                onCommitted?.call(result);
                return result;
              },
              onRevertRevision: binding.revertCallback,
              onCancel: () => Navigator.of(dialogContext).pop(),
            ),
          ),
        ),
      ),
    ),
  );
  onClosed?.call();
}
