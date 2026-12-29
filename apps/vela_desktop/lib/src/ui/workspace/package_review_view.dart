import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../../media/bangumi/index.dart';
import '../appearance_tokens_ext.dart';

enum PackageReviewChapterKind {
  main('正片'),
  recap('总集篇'),
  special('特典');

  const PackageReviewChapterKind(this.label);
  final String label;
}

enum PackageReviewItemCategory {
  main('正片'),
  special('特典'),
  range('范围'),
  extra('额外'),
  ambiguous('歧义');

  const PackageReviewItemCategory(this.label);
  final String label;
}

enum PackageReviewDecision {
  keep('保留'),
  change('将改变'),
  exclude('排除'),
  locked('已锁定');

  const PackageReviewDecision(this.label);
  final String label;
}

@immutable
final class PackageReviewTarget {
  const PackageReviewTarget({
    required this.workId,
    required this.chapterKey,
    this.chapterTitle = '',
    this.episodeNumber,
    this.partKey = 'main',
  });

  final String workId;
  final String chapterKey;
  final String chapterTitle;
  final int? episodeNumber;
  final String partKey;

  String get label {
    final title = chapterTitle.trim();
    final numberLabel =
        episodeNumber == null ? '' : '第 $episodeNumber 集';
    if (title.isEmpty) return numberLabel.isEmpty ? chapterKey : numberLabel;
    return numberLabel.isEmpty ? title : '$numberLabel · $title';
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'workId': workId,
        'chapterKey': chapterKey,
        if (chapterTitle.isNotEmpty) 'chapterTitle': chapterTitle,
        if (episodeNumber != null) 'episodeNumber': episodeNumber,
        'partKey': partKey,
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PackageReviewTarget &&
          workId == other.workId &&
          chapterKey == other.chapterKey &&
          chapterTitle == other.chapterTitle &&
          episodeNumber == other.episodeNumber &&
          partKey == other.partKey;

  @override
  int get hashCode =>
      Object.hash(workId, chapterKey, chapterTitle, episodeNumber, partKey);
}

@immutable
final class PackageReviewChapter {
  const PackageReviewChapter({
    required this.chapterKey,
    required this.title,
    this.episodeNumber,
    this.kind = PackageReviewChapterKind.main,
  });

  final String chapterKey;
  final String title;
  final int? episodeNumber;
  final PackageReviewChapterKind kind;
}

@immutable
final class PackageReviewFile {
  const PackageReviewFile({
    required this.classification,
    this.existingTarget,
    this.isManualBound = false,
    this.locked = false,
  });

  final LocalClassifiedMedia classification;
  final PackageReviewTarget? existingTarget;
  final bool isManualBound;
  final bool locked;

  String get sourceId => classification.providerItemId;
}

@immutable
final class PackageReviewInput {
  PackageReviewInput({
    required this.packageId,
    required this.workId,
    required this.workTitle,
    required this.revision,
    required List<PackageReviewFile> files,
    List<PackageReviewChapter> chapters = const <PackageReviewChapter>[],
    List<ManualBangumiSeriesBinding> manualBindings =
        const <ManualBangumiSeriesBinding>[],
  })  : files = List<PackageReviewFile>.unmodifiable(files),
        chapters = List<PackageReviewChapter>.unmodifiable(chapters),
        manualBindings =
            List<ManualBangumiSeriesBinding>.unmodifiable(manualBindings);

  factory PackageReviewInput.fromClassified({
    required String packageId,
    required String workId,
    required String workTitle,
    required int revision,
    required Iterable<LocalClassifiedMedia> classified,
    List<PackageReviewChapter> chapters = const <PackageReviewChapter>[],
    List<ManualBangumiSeriesBinding> manualBindings =
        const <ManualBangumiSeriesBinding>[],
    Map<String, PackageReviewTarget> existingTargets =
        const <String, PackageReviewTarget>{},
    Set<String> manualBoundSourceIds = const <String>{},
    Set<String> lockedSourceIds = const <String>{},
  }) =>
      PackageReviewInput(
        packageId: packageId,
        workId: workId,
        workTitle: workTitle,
        revision: revision,
        files: <PackageReviewFile>[
          for (final media in classified)
            PackageReviewFile(
              classification: media,
              existingTarget: existingTargets[media.providerItemId],
              isManualBound: manualBoundSourceIds.contains(media.providerItemId),
              locked: lockedSourceIds.contains(media.providerItemId),
            ),
        ],
        chapters: chapters,
        manualBindings: manualBindings,
      );

  final String packageId;
  final String workId;
  final String workTitle;
  final int revision;
  final List<PackageReviewFile> files;
  final List<PackageReviewChapter> chapters;
  final List<ManualBangumiSeriesBinding> manualBindings;
}

@immutable
final class PackageReviewEdit {
  const PackageReviewEdit({
    this.excluded = false,
    this.locked = false,
    this.overrideTarget,
  });

  final bool excluded;
  final bool locked;
  final PackageReviewTarget? overrideTarget;
}

@immutable
final class PackageReviewOutputItem {
  const PackageReviewOutputItem({
    required this.sourceId,
    required this.classification,
    required this.category,
    required this.decision,
    required this.target,
    required this.existingTarget,
    required this.reasonCode,
    required this.reasonLabel,
    required this.manualProtected,
    required this.locked,
    required this.excluded,
    required this.modified,
    required this.changed,
    required this.isRange,
    required this.isSpecial,
  });

  final String sourceId;
  final LocalClassifiedMedia classification;
  final PackageReviewItemCategory category;
  final PackageReviewDecision decision;
  final PackageReviewTarget? target;
  final PackageReviewTarget? existingTarget;
  final String reasonCode;
  final String reasonLabel;
  final bool manualProtected;
  final bool locked;
  final bool excluded;
  final bool modified;
  final bool changed;
  final bool isRange;
  final bool isSpecial;
}

@immutable
final class PackageReviewOutput {
  PackageReviewOutput({
    required this.packageId,
    required this.workId,
    required this.baseRevision,
    required List<PackageReviewOutputItem> items,
    required List<int> missingEpisodeNumbers,
    required List<String> preservedManualScopes,
  })  : items = List<PackageReviewOutputItem>.unmodifiable(items),
        missingEpisodeNumbers =
            List<int>.unmodifiable(missingEpisodeNumbers),
        preservedManualScopes =
            List<String>.unmodifiable(preservedManualScopes);

  final String packageId;
  final String workId;
  final int baseRevision;
  final List<PackageReviewOutputItem> items;
  final List<int> missingEpisodeNumbers;
  final List<String> preservedManualScopes;

  Iterable<PackageReviewOutputItem> get changeItems =>
      items.where((item) => item.decision == PackageReviewDecision.change);

  int get changeCount => changeItems.length;

  int get keepCount => items
      .where((item) => item.decision == PackageReviewDecision.keep)
      .length;

  int get lockedCount => items
      .where((item) => item.decision == PackageReviewDecision.locked)
      .length;

  int get excludedCount => items
      .where((item) => item.decision == PackageReviewDecision.exclude)
      .length;

  /// Kept plus locked entries remain untouched by a commit.
  int get preservedCount => keepCount + lockedCount;

  int get missingCount => missingEpisodeNumbers.length;

  int get extraCount => items
      .where((item) => item.category == PackageReviewItemCategory.extra)
      .length;

  int get ambiguousCount => items
      .where((item) => item.category == PackageReviewItemCategory.ambiguous)
      .length;

  int get rangeCount => items
      .where((item) => item.category == PackageReviewItemCategory.range)
      .length;

  int get specialCount => items
      .where((item) => item.category == PackageReviewItemCategory.special)
      .length;

  int get manualProtectedCount =>
      items.where((item) => item.manualProtected).length;

  bool get hasCommitActions =>
      changeCount > 0 ||
      excludedCount > 0 ||
      items.any(
        (item) =>
            item.locked &&
            !item.manualProtected &&
            item.decision == PackageReviewDecision.locked,
      );
}

@immutable
final class PackageReviewCommitRequest {
  const PackageReviewCommitRequest({
    required this.packageId,
    required this.workId,
    required this.expectedRevision,
    required this.output,
  });

  final String packageId;
  final String workId;
  final int expectedRevision;
  final PackageReviewOutput output;
}

@immutable
final class PackageReviewCommitResult {
  const PackageReviewCommitResult({
    required this.revision,
    this.message,
  });

  final int revision;
  final String? message;
}

@immutable
final class PackageReviewRevisionRequest {
  const PackageReviewRevisionRequest({
    required this.packageId,
    required this.workId,
    required this.revision,
    required this.baseRevision,
  });

  final String packageId;
  final String workId;
  final int revision;
  final int baseRevision;
}

typedef PackageReviewCommitCallback = Future<PackageReviewCommitResult>
    Function(PackageReviewCommitRequest request);

typedef PackageReviewRevertCallback = Future<void> Function(
  PackageReviewRevisionRequest request,
);

abstract final class PackageReviewPlanner {
  static PackageReviewOutput build(
    PackageReviewInput input, {
    Map<String, PackageReviewEdit> edits = const <String, PackageReviewEdit>{},
  }) {
    final chaptersByKey = <String, PackageReviewChapter>{
      for (final chapter in input.chapters) chapter.chapterKey: chapter,
    };
    final mainByNumber = <int, PackageReviewChapter>{};
    for (final chapter in input.chapters) {
      if (chapter.kind == PackageReviewChapterKind.main &&
          chapter.episodeNumber != null) {
        mainByNumber.putIfAbsent(chapter.episodeNumber!, () => chapter);
      }
    }
    final preservedScopes = <String>{};
    final working = <_WorkingItem>[];
    for (var index = 0; index < input.files.length; index++) {
      final file = input.files[index];
      final media = file.classification;
      final matchedScopes = _matchedManualScopes(media, input.manualBindings);
      final manualProtected = file.isManualBound || matchedScopes.isNotEmpty;
      preservedScopes.addAll(matchedScopes);
      if (file.isManualBound) {
        preservedScopes.add('series:${media.seriesCanonicalId}');
      }
      final isRange = media.episodeStart != null &&
          media.episodeEnd != null &&
          media.episodeEnd! > media.episodeStart!;
      final isSpecial =
          media.isSpecial || media.specialType != LocalSpecialType.none;
      final edit = edits[media.providerItemId];
      final overrideTarget =
          manualProtected ? null : edit?.overrideTarget;
      final baseLocked =
          manualProtected || (edit?.locked ?? file.locked);
      final excludedEdit =
          !manualProtected && (edit?.excluded ?? false);

      PackageReviewTarget? autoTarget;
      if (!isSpecial &&
          !isRange &&
          media.episodeNumber != null &&
          !media.hasConflict) {
        final chapter = mainByNumber[media.episodeNumber];
        if (chapter != null) {
          autoTarget = _targetForChapter(input.workId, chapter);
        } else if (input.chapters.isEmpty) {
          autoTarget = PackageReviewTarget(
            workId: input.workId,
            chapterKey: media.episodeKey,
            chapterTitle: media.episodeTitle,
            episodeNumber: media.episodeNumber,
          );
        }
      }

      PackageReviewItemCategory category;
      String reasonCode;
      String reasonLabel;
      if (isRange) {
        category = PackageReviewItemCategory.range;
        reasonCode = 'range_not_split';
        reasonLabel = '多集范围未拆分';
      } else if (isSpecial) {
        category = PackageReviewItemCategory.special;
        reasonCode = 'special';
        reasonLabel = '特典（${_specialTypeLabel(media.specialType)}）';
      } else if (media.hasConflict && overrideTarget == null) {
        category = PackageReviewItemCategory.ambiguous;
        reasonCode = 'ambiguous_conflict';
        reasonLabel = '存在冲突证据：${_conflictLabel(media.conflictReasons)}';
      } else if (media.episodeNumber == null && overrideTarget == null) {
        category = PackageReviewItemCategory.ambiguous;
        reasonCode = 'ambiguous_number';
        reasonLabel = '缺少显式集号，不按文件下标补缺';
      } else if (overrideTarget == null && autoTarget == null) {
        category = PackageReviewItemCategory.extra;
        reasonCode = 'extra';
        reasonLabel = '目标作品中没有对应集号';
      } else {
        category = PackageReviewItemCategory.main;
        reasonCode = media.hasConflict ? 'conflict_override' : 'main';
        reasonLabel = media.hasConflict
            ? '已手动指定目标（原证据：${_conflictLabel(media.conflictReasons)}）'
            : '正片';
      }

      final modified = overrideTarget != null &&
          !_sameTarget(overrideTarget, autoTarget);
      PackageReviewDecision decision;
      PackageReviewTarget? target;
      bool excluded = false;
      bool locked = false;

      if (manualProtected) {
        decision = PackageReviewDecision.locked;
        locked = true;
        target = file.existingTarget;
        reasonCode = 'manual_binding_locked';
        reasonLabel = '手动绑定已锁定';
      } else if (excludedEdit) {
        decision = PackageReviewDecision.exclude;
        excluded = true;
        target = overrideTarget ?? file.existingTarget ?? autoTarget;
        reasonCode = 'excluded';
        reasonLabel = '已排除';
      } else if (baseLocked) {
        decision = PackageReviewDecision.locked;
        locked = true;
        target = overrideTarget ?? file.existingTarget ?? autoTarget;
        reasonCode = 'locked';
        reasonLabel = '已锁定';
      } else {
        final PackageReviewTarget? desired;
        if (overrideTarget != null) {
          desired = overrideTarget;
        } else if (category == PackageReviewItemCategory.main) {
          desired = autoTarget;
        } else {
          desired = file.existingTarget;
        }
        target = desired;
        if (desired == null) {
          decision = PackageReviewDecision.exclude;
          excluded = true;
          reasonCode = switch (category) {
            PackageReviewItemCategory.extra => 'extra_unmapped',
            PackageReviewItemCategory.special => 'special_unmapped',
            PackageReviewItemCategory.range => 'range_unmapped',
            PackageReviewItemCategory.ambiguous => reasonCode,
            PackageReviewItemCategory.main => 'unmapped',
          };
          reasonLabel = switch (category) {
            PackageReviewItemCategory.extra => '额外文件，未自动映射',
            PackageReviewItemCategory.special => '特典未自动映射',
            PackageReviewItemCategory.range => '多集范围未自动映射',
            PackageReviewItemCategory.ambiguous => reasonLabel,
            PackageReviewItemCategory.main => reasonLabel,
          };
        } else {
          final same = _sameTarget(file.existingTarget, desired);
          decision =
              same ? PackageReviewDecision.keep : PackageReviewDecision.change;
          if (same) {
            reasonCode = 'keep';
            reasonLabel = '保留现有映射';
          } else if (overrideTarget != null) {
            reasonCode = 'modified_target';
            reasonLabel = '手动修改目标：${desired.chapterKey}';
          } else {
            reasonCode = 'change';
            reasonLabel = '将建立映射';
          }
        }
      }
      working.add(
        _WorkingItem(
          file: file,
          media: media,
          manualProtected: manualProtected,
          isRange: isRange,
          isSpecial: isSpecial,
          category: category,
          decision: decision,
          target: target,
          reasonCode: reasonCode,
          reasonLabel: reasonLabel,
          locked: locked,
          excluded: excluded,
          modified: modified && decision != PackageReviewDecision.locked,
          changed: decision == PackageReviewDecision.change,
        ),
      );
    }

    _markDuplicateTargets(working);

    final covered = <int>{};
    for (final item in working) {
      if (item.decision == PackageReviewDecision.exclude || item.excluded) {
        continue;
      }
      final target = item.target;
      if (target == null) continue;
      final chapter = chaptersByKey[target.chapterKey];
      final isMainTarget = chapter != null
          ? chapter.kind == PackageReviewChapterKind.main
          : item.category == PackageReviewItemCategory.main;
      if (!isMainTarget) continue;
      final number = chapter?.episodeNumber ?? target.episodeNumber;
      if (number != null && number > 0) covered.add(number);
    }
    final expected = <int>{
      for (final chapter in input.chapters)
        if (chapter.kind == PackageReviewChapterKind.main &&
            chapter.episodeNumber != null &&
            chapter.episodeNumber! > 0)
          chapter.episodeNumber!,
    };
    final missing = expected.difference(covered).toList()..sort();
    final preserved = preservedScopes.toList()..sort();
    return PackageReviewOutput(
      packageId: input.packageId,
      workId: input.workId,
      baseRevision: input.revision,
      items: <PackageReviewOutputItem>[
        for (final item in working)
          PackageReviewOutputItem(
            sourceId: item.media.providerItemId,
            classification: item.media,
            category: item.category,
            decision: item.decision,
            target: item.target,
            existingTarget: item.file.existingTarget,
            reasonCode: item.reasonCode,
            reasonLabel: item.reasonLabel,
            manualProtected: item.manualProtected,
            locked: item.locked,
            excluded: item.excluded,
            modified: item.modified,
            changed: item.changed,
            isRange: item.isRange,
            isSpecial: item.isSpecial,
          ),
      ],
      missingEpisodeNumbers: missing,
      preservedManualScopes: preserved,
    );
  }

  static void _markDuplicateTargets(List<_WorkingItem> working) {
    final groups = <String, List<_WorkingItem>>{};
    for (final item in working) {
      if (item.decision == PackageReviewDecision.exclude || item.excluded) {
        continue;
      }
      final target = item.target;
      if (target == null || item.manualProtected) continue;
      final key =
          '${target.workId}\u0000${target.chapterKey}\u0000${target.partKey}';
      (groups[key] ??= <_WorkingItem>[]).add(item);
    }
    for (final group in groups.values) {
      if (group.length < 2) continue;
      for (final item in group) {
        item
          ..category = PackageReviewItemCategory.ambiguous
          ..reasonCode = 'duplicate_target'
          ..changed = false
          ..modified = false;
        if (item.file.existingTarget != null) {
          item
            ..decision = PackageReviewDecision.keep
            ..target = item.file.existingTarget
            ..excluded = false
            ..locked = false
            ..reasonLabel = '目标重复，保留现有映射';
        } else {
          item
            ..decision = PackageReviewDecision.exclude
            ..target = null
            ..excluded = true
            ..locked = false
            ..reasonLabel = '多个文件指向同一目标章节，需人工处理';
        }
      }
    }
  }

  static Set<String> _matchedManualScopes(
    LocalClassifiedMedia media,
    List<ManualBangumiSeriesBinding> bindings,
  ) {
    if (bindings.isEmpty) return const <String>{};
    final normalizedLocator = media.locator.replaceAll('\\', '/');
    final folder = normalizedLocator.contains('/')
        ? p.posix.dirname(normalizedLocator)
        : null;
    final scopes = <String>{
      'series:${media.seriesCanonicalId}',
      media.seriesCanonicalId,
      ...ManualBangumiSeriesBinding.candidateScopeKeys(
        seriesFolderKey: folder,
        normalizedSeriesTitle: media.seriesDisplayTitle,
        fallbackLocatorKey: normalizedLocator,
      ),
    };
    return <String>{
      for (final binding in bindings)
        if (scopes.contains(binding.seriesScopeKey)) binding.seriesScopeKey,
    };
  }

  static PackageReviewTarget _targetForChapter(
    String workId,
    PackageReviewChapter chapter,
  ) =>
      PackageReviewTarget(
        workId: workId,
        chapterKey: chapter.chapterKey,
        chapterTitle: chapter.title,
        episodeNumber: chapter.episodeNumber,
      );

  static bool _sameTarget(
    PackageReviewTarget? first,
    PackageReviewTarget? second,
  ) {
    if (first == null || second == null) return first == second;
    return first == second;
  }

  static String _specialTypeLabel(LocalSpecialType type) => switch (type) {
        LocalSpecialType.none => '常规',
        LocalSpecialType.extra => '额外特典',
        LocalSpecialType.episodeZero => '第 00 集',
        LocalSpecialType.fractionalEpisode => '分数集',
        LocalSpecialType.numberedSpecial => '编号特典',
        LocalSpecialType.prologue => '序章',
      };

  static String _conflictLabel(List<String> reasons) {
    if (reasons.isEmpty) return '未知冲突';
    return reasons.map((reason) {
      if (reason == LocalClassifiedMedia.seasonLabelConflict) return '季标冲突';
      if (reason == LocalClassifiedMedia.numberedSpecialCollision) return '编号冲突';
      return reason;
    }).join('、');
  }
}

final class _WorkingItem {
  _WorkingItem({
    required this.file,
    required this.media,
    required this.manualProtected,
    required this.isRange,
    required this.isSpecial,
    required this.category,
    required this.decision,
    required this.target,
    required this.reasonCode,
    required this.reasonLabel,
    required this.locked,
    required this.excluded,
    required this.modified,
    required this.changed,
  });

  final PackageReviewFile file;
  final LocalClassifiedMedia media;
  final bool manualProtected;
  final bool isRange;
  final bool isSpecial;
  PackageReviewItemCategory category;
  PackageReviewDecision decision;
  PackageReviewTarget? target;
  String reasonCode;
  String reasonLabel;
  bool locked;
  bool excluded;
  bool modified;
  bool changed;
}

class PackageReviewView extends StatefulWidget {
  const PackageReviewView({
    super.key,
    required this.input,
    required this.onCommit,
    this.onRevertRevision,
    this.onOutputChanged,
    this.onCancel,
  });

  final PackageReviewInput input;
  final PackageReviewCommitCallback onCommit;
  final PackageReviewRevertCallback? onRevertRevision;
  final ValueChanged<PackageReviewOutput>? onOutputChanged;
  final VoidCallback? onCancel;

  @override
  State<PackageReviewView> createState() => _PackageReviewViewState();
}

class _PackageReviewViewState extends State<PackageReviewView> {
  final _edits = <String, PackageReviewEdit>{};
  int _generation = 0;
  bool _dialogOpen = false;
  bool _busy = false;
  String? _errorMessage;
  String? _successMessage;
  int? _appliedRevision;

  @override
  void didUpdateWidget(covariant PackageReviewView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.input.packageId != widget.input.packageId ||
        oldWidget.input.workId != widget.input.workId ||
        oldWidget.input.revision != widget.input.revision) {
      _generation++;
      _edits.clear();
      _busy = false;
      _errorMessage = null;
      _successMessage = null;
      _appliedRevision = null;
    }
  }

  PackageReviewOutput _currentOutput() => PackageReviewPlanner.build(
        widget.input,
        edits: _edits,
      );

  PackageReviewEdit _editFor(PackageReviewOutputItem item) {
    final existing = _edits[item.sourceId];
    if (existing != null) return existing;
    return PackageReviewEdit(
      excluded: false,
      locked: item.manualProtected || item.locked,
      overrideTarget: item.modified ? item.target : null,
    );
  }

  void _updateEdit(String sourceId, PackageReviewEdit edit) {
    setState(() {
      _edits[sourceId] = edit;
      _errorMessage = null;
      _successMessage = null;
    });
    _emitOutput();
  }

  void _emitOutput() {
    final callback = widget.onOutputChanged;
    if (callback == null) return;
    callback(_currentOutput());
  }

  void _setExcluded(PackageReviewOutputItem item, bool value) {
    if (item.manualProtected) return;
    final edit = _editFor(item);
    _updateEdit(
      item.sourceId,
      PackageReviewEdit(
        excluded: value,
        locked: edit.locked,
        overrideTarget: edit.overrideTarget,
      ),
    );
  }

  void _setLocked(PackageReviewOutputItem item, bool value) {
    if (item.manualProtected) return;
    final edit = _editFor(item);
    _updateEdit(
      item.sourceId,
      PackageReviewEdit(
        excluded: value ? false : edit.excluded,
        locked: value,
        overrideTarget: edit.overrideTarget,
      ),
    );
  }

  void _applyModifiedTarget(
    PackageReviewOutputItem item,
    PackageReviewTarget target,
  ) {
    if (item.manualProtected) return;
    final edit = _editFor(item);
    _updateEdit(
      item.sourceId,
      PackageReviewEdit(
        excluded: false,
        locked: edit.locked,
        overrideTarget: target,
      ),
    );
  }

  PackageReviewTarget _resolveTarget(String raw) {
    final text = raw.trim();
    for (final chapter in widget.input.chapters) {
      if (chapter.chapterKey == text || chapter.title.trim() == text) {
        return PackageReviewTarget(
          workId: widget.input.workId,
          chapterKey: chapter.chapterKey,
          chapterTitle: chapter.title,
          episodeNumber: chapter.episodeNumber,
        );
      }
    }
    final number = int.tryParse(text);
    if (number != null) {
      for (final chapter in widget.input.chapters) {
        if (chapter.episodeNumber == number) {
          return PackageReviewTarget(
            workId: widget.input.workId,
            chapterKey: chapter.chapterKey,
            chapterTitle: chapter.title,
            episodeNumber: chapter.episodeNumber,
          );
        }
      }
    }
    return PackageReviewTarget(
      workId: widget.input.workId,
      chapterKey: text,
      chapterTitle: text,
      episodeNumber: number,
    );
  }

  void _finishDialog<T>(BuildContext context, T? result) {
    if (ModalRoute.of(context)?.isCurrent == true) Navigator.of(context).pop(result);
  }

  Future<void> _openModifyDialog(PackageReviewOutputItem item) async {
    if (_busy || _dialogOpen || item.manualProtected || item.locked) return;
    final generation = _generation;
    _dialogOpen = true;
    final tokens = VelaAppearanceScope.of(context);
    var value = item.target?.chapterKey ?? '';
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: tokens.surfaceColor,
        shape: RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.dialogRadius,
          side: BorderSide(color: tokens.hairlineBorderColor),
        ),
        title: Text(
          '修改映射目标',
          style: TextStyle(
            color: tokens.textPrimaryColor,
            fontSize: VelaTypographyTokens.title,
            fontWeight: FontWeight.w700,
          ),
        ),
        content: TextFormField(
          key: const ValueKey<String>('package-review-modify-field'),
          initialValue: value,
          autofocus: true,
          onChanged: (next) => value = next,
          style: TextStyle(color: tokens.textPrimaryColor),
          decoration: InputDecoration(
            labelText: '目标章节键或集号',
            hintText: '例如 ep3 或 3',
            labelStyle: TextStyle(color: tokens.textSecondaryColor),
            hintStyle: TextStyle(color: tokens.textMutedColor),
            enabledBorder: OutlineInputBorder(
              borderRadius: VelaVisualTokensFlutterX.controlRadius,
              borderSide: BorderSide(color: tokens.hairlineBorderColor),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: VelaVisualTokensFlutterX.controlRadius,
              borderSide: BorderSide(color: tokens.accentColor),
            ),
          ),
        ),
        actions: <Widget>[
          TextButton(
            key: const ValueKey<String>('package-review-modify-cancel'),
            onPressed: () => _finishDialog<String>(dialogContext, null),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey<String>('package-review-modify-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: tokens.actionAccentColor,
              foregroundColor: tokens.onActionAccentColor,
            ),
            onPressed: () => _finishDialog(dialogContext, value.trim()),
            child: const Text('确定'),
          ),
        ],
      ),
    ).whenComplete(() => _dialogOpen = false);
    if (!mounted || generation != _generation || result == null || result.trim().isEmpty) return;
    final current = _currentOutput().items
        .where((entry) => entry.sourceId == item.sourceId)
        .firstOrNull;
    if (current == null || current.manualProtected || current.locked) return;
    _applyModifiedTarget(current, _resolveTarget(result));
  }

  Future<void> _confirmApply(PackageReviewOutput output) async {
    if (_busy || _dialogOpen || _appliedRevision != null) return;
    final generation = _generation;
    _dialogOpen = true;
    final tokens = VelaAppearanceScope.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: tokens.surfaceColor,
        shape: RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.dialogRadius,
          side: BorderSide(color: tokens.hairlineBorderColor),
        ),
        title: Text(
          '确认整包映射变更',
          style: TextStyle(
            color: tokens.textPrimaryColor,
            fontSize: VelaTypographyTokens.title,
            fontWeight: FontWeight.w700,
          ),
        ),
        content: Text(
          '将改变 ${output.changeCount} 项，保留 ${output.preservedCount} 项，'
          '排除 ${output.excludedCount} 项，缺号 ${output.missingCount} 项。\n'
          '手动绑定项保持锁定且不会被覆盖，范围文件不会被拆分。确认应用到整包？',
          style: TextStyle(
            color: tokens.textSecondaryColor,
            fontSize: VelaTypographyTokens.body,
            height: 1.5,
          ),
        ),
        actions: <Widget>[
          TextButton(
            key: const ValueKey<String>('package-review-confirm-cancel'),
            onPressed: () => _finishDialog(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey<String>('package-review-confirm-apply'),
            style: FilledButton.styleFrom(
              backgroundColor: tokens.actionAccentColor,
              foregroundColor: tokens.onActionAccentColor,
              shape: const RoundedRectangleBorder(
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
              ),
            ),
            onPressed: () => _finishDialog(dialogContext, true),
            child: const Text('确认应用'),
          ),
        ],
      ),
    ).whenComplete(() => _dialogOpen = false);
    if (confirmed != true || !mounted || generation != _generation) return;
    await _commit(output);
  }

  Future<void> _commit(PackageReviewOutput output) async {
    final generation = _generation;
    setState(() {
      _busy = true;
      _errorMessage = null;
      _successMessage = null;
    });
    try {
      final result = await widget.onCommit(
        PackageReviewCommitRequest(
          packageId: widget.input.packageId,
          workId: widget.input.workId,
          expectedRevision: widget.input.revision,
          output: output,
        ),
      );
      if (!mounted || generation != _generation) return;
      setState(() {
        _busy = false;
        _appliedRevision = result.revision;
        _successMessage =
            result.message ?? '已应用映射（修订 ${result.revision}）';
      });
    } catch (_) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _busy = false;
        _errorMessage = '提交失败，已保留原状，请重试';
      });
    }
  }

  Future<void> _revert() async {
    final callback = widget.onRevertRevision;
    final revision = _appliedRevision;
    if (_busy || _dialogOpen || callback == null || revision == null) return;
    final generation = _generation;
    setState(() {
      _busy = true;
      _errorMessage = null;
      _successMessage = null;
    });
    try {
      await callback(
        PackageReviewRevisionRequest(
          packageId: widget.input.packageId,
          workId: widget.input.workId,
          revision: revision,
          baseRevision: widget.input.revision,
        ),
      );
      if (!mounted || generation != _generation) return;
      setState(() {
        _busy = false;
        _appliedRevision = null;
        _successMessage = '已撤回上次提交';
      });
    } catch (_) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _busy = false;
        _errorMessage = '撤回失败，已保留当前状态，请重试';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final output = _currentOutput();
    final canApply = !_busy && _appliedRevision == null &&
        (output.hasCommitActions ||
            output.changeCount > 0 ||
            _edits.isNotEmpty);
    return ColoredBox(
      key: const ValueKey<String>('package-review-view'),
      color: tokens.stageMaskColor,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(28, 20, 28, 28),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _buildHeader(tokens, output),
            const SizedBox(height: 14),
            _buildSummary(tokens, output),
            if (output.missingEpisodeNumbers.isNotEmpty) ...<Widget>[
              const SizedBox(height: 10),
              _buildBanner(
                key: const ValueKey<String>('package-review-missing-list'),
                tokens: tokens,
                color: _missing,
                text: '缺号集数：${output.missingEpisodeNumbers.map((n) => '第 $n 集').join('、')}',
              ),
            ],
            if (_errorMessage != null) ...<Widget>[
              const SizedBox(height: 12),
              _buildBanner(
                key: const ValueKey<String>('package-review-error'),
                tokens: tokens,
                color: tokens.dangerColor,
                text: _errorMessage!,
              ),
            ],
            if (_successMessage != null) ...<Widget>[
              const SizedBox(height: 12),
              _buildBanner(
                key: const ValueKey<String>('package-review-success'),
                tokens: tokens,
                color: _change,
                text: _successMessage!,
              ),
            ],
            const SizedBox(height: 14),
            _buildItems(tokens, output),
            const SizedBox(height: 14),
            _buildActions(tokens, output, canApply),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(VelaVisualTokens tokens, PackageReviewOutput output) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Icon(
          Icons.fact_check_outlined,
          size: 20,
          color: tokens.accentColor,
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '整包映射预览',
                style: TextStyle(
                  color: tokens.textPrimaryColor,
                  fontSize: VelaTypographyTokens.display,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '${widget.input.workTitle} · 修订 ${widget.input.revision}',
                style: TextStyle(
                  color: tokens.textMutedColor,
                  fontSize: VelaTypographyTokens.label,
                ),
              ),
            ],
          ),
        ),
        if (_busy)
          const SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
      ],
    );
  }

  Widget _buildSummary(VelaVisualTokens tokens, PackageReviewOutput output) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: tokens.surfaceColor,
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: <Widget>[
          _SummaryTag(
            key: const ValueKey<String>('package-review-count-missing'),
            label: '缺号 ${output.missingCount}',
            color: output.missingCount > 0
                ? _missing
                : tokens.textMutedColor,
          ),
          _SummaryTag(
            key: const ValueKey<String>('package-review-count-extra'),
            label: '额外 ${output.extraCount}',
            color: output.extraCount > 0
                ? _extra
                : tokens.textMutedColor,
          ),
          _SummaryTag(
            key: const ValueKey<String>('package-review-count-ambiguous'),
            label: '歧义 ${output.ambiguousCount}',
            color: output.ambiguousCount > 0
                ? tokens.accentSoftColor
                : tokens.textMutedColor,
          ),
          _SummaryTag(
            key: const ValueKey<String>('package-review-count-range'),
            label: '范围 ${output.rangeCount}',
            color: output.rangeCount > 0
                ? tokens.brandCoolColor
                : tokens.textMutedColor,
          ),
          _SummaryTag(
            key: const ValueKey<String>('package-review-count-special'),
            label: '特典 ${output.specialCount}',
            color: output.specialCount > 0
                ? tokens.brandVioletColor
                : tokens.textMutedColor,
          ),
          _SummaryTag(
            key: const ValueKey<String>('package-review-count-change'),
            label: '将改变 ${output.changeCount}',
            color: output.changeCount > 0
                ? _change
                : tokens.textMutedColor,
          ),
          _SummaryTag(
            key: const ValueKey<String>('package-review-count-keep'),
            label: '保留 ${output.preservedCount}',
            color: tokens.textSecondaryColor,
          ),
        ],
      ),
    );
  }

  static final _missing = Color(VelaAccentPalette.amberGold.primaryArgb);
  static final _extra = Color(VelaAccentPalette.coralOrange.primaryArgb);
  static final _change = Color(VelaAccentPalette.emeraldMint.primaryArgb);

  Widget _buildBanner({
    required Key key,
    required VelaVisualTokens tokens,
    required Color color,
    required String text,
  }) {
    final palette = tokens.statusColors(color);
    return Container(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: palette.bg,
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: palette.border),
      ),
      child: Text(
        text,
        style: TextStyle(
          color: palette.fg,
          fontSize: VelaTypographyTokens.label,
          height: 1.4,
        ),
      ),
    );
  }

  Widget _buildItems(VelaVisualTokens tokens, PackageReviewOutput output) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        for (final item in output.items) ...<Widget>[
          _buildItemRow(tokens, item),
          const SizedBox(height: 8),
        ],
      ],
    );
  }

  Widget _buildItemRow(
    VelaVisualTokens tokens,
    PackageReviewOutputItem item,
  ) {
    final media = item.classification;
    final fileName = p.basename(media.locator.replaceAll('\\', '/')).trim();
    final displayName = fileName.isEmpty
        ? (media.episodeTitle.trim().isEmpty ? item.sourceId : media.episodeTitle)
        : fileName;
    final details = <String>[
      if (media.releaseEpisodeNumber != null &&
          media.releaseEpisodeNumber!.isNotEmpty)
        '发行号 ${media.releaseEpisodeNumber}',
      if (item.isRange &&
          media.episodeStart != null &&
          media.episodeEnd != null)
        '范围 ${media.episodeStart}-${media.episodeEnd} 集（不拆分）',
      if (item.isSpecial)
        _specialTypeLabel(media.specialType),
    ];
    final lockEnabled = !_busy && _appliedRevision == null && !item.manualProtected;
    final excludeEnabled = lockEnabled && !item.locked;
    final modifyEnabled = excludeEnabled;
    return Container(
      key: ValueKey<String>('package-review-item-${item.sourceId}'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: tokens.surfaceColor,
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: tokens.textPrimaryColor,
                        fontSize: VelaTypographyTokens.body,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (details.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 2),
                      Text(
                        details.join(' · '),
                        style: TextStyle(
                          color: tokens.textMutedColor,
                          fontSize: VelaTypographyTokens.caption,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: <Widget>[
                  _SummaryTag(
                    label: item.category.label,
                    color: _categoryColor(item.category, tokens),
                  ),
                  _SummaryTag(
                    label: item.decision.label,
                    color: _decisionColor(item.decision, tokens),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            item.target == null
                ? '目标：未映射'
                : '目标：${item.target!.label}',
            style: TextStyle(
              color: tokens.textSecondaryColor,
              fontSize: VelaTypographyTokens.label,
            ),
          ),
          if (item.existingTarget != null && item.target == item.existingTarget)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                '保留原映射：${item.existingTarget!.label}',
                style: TextStyle(
                  color: tokens.textMutedColor,
                  fontSize: VelaTypographyTokens.caption,
                ),
              ),
            ),
          const SizedBox(height: 4),
          Text(
            item.reasonLabel,
            style: TextStyle(
              color: item.manualProtected
                  ? tokens.statusFg(_missing)
                  : tokens.textSecondaryColor,
              fontSize: VelaTypographyTokens.caption,
              height: 1.35,
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 10,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Switch(
                    key: ValueKey<String>(
                      'package-review-exclude-${item.sourceId}',
                    ),
                    value: item.excluded,
                    onChanged: excludeEnabled
                        ? (value) => _setExcluded(item, value)
                        : null,
                    activeThumbColor: tokens.accentColor,
                    activeTrackColor:
                        tokens.accentColor.withValues(alpha: 0.28),
                    inactiveThumbColor: tokens.textSecondaryColor,
                    inactiveTrackColor: tokens.insetSurfaceColor,
                  ),
                  Text(
                    '排除',
                    style: TextStyle(
                      color: tokens.textSecondaryColor,
                      fontSize: VelaTypographyTokens.caption,
                    ),
                  ),
                ],
              ),
              OutlinedButton(
                key: ValueKey<String>(
                  'package-review-modify-${item.sourceId}',
                ),
                style: OutlinedButton.styleFrom(
                  foregroundColor: tokens.textPrimaryColor,
                  side: BorderSide(color: tokens.hairlineBorderColor),
                  minimumSize: const Size(0, 32),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  shape: const RoundedRectangleBorder(
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                  ),
                ),
                onPressed: modifyEnabled
                    ? () => unawaited(_openModifyDialog(item))
                    : null,
                child: const Text('修改'),
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Switch(
                    key: ValueKey<String>(
                      'package-review-lock-${item.sourceId}',
                    ),
                    value: item.locked,
                    onChanged: lockEnabled
                        ? (value) => _setLocked(item, value)
                        : null,
                    activeThumbColor: tokens.accentColor,
                    activeTrackColor:
                        tokens.accentColor.withValues(alpha: 0.28),
                    inactiveThumbColor: tokens.textSecondaryColor,
                    inactiveTrackColor: tokens.insetSurfaceColor,
                  ),
                  Text(
                    '锁定',
                    style: TextStyle(
                      color: tokens.textSecondaryColor,
                      fontSize: VelaTypographyTokens.caption,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildActions(
    VelaVisualTokens tokens,
    PackageReviewOutput output,
    bool canApply,
  ) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      alignment: WrapAlignment.end,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        if (widget.onCancel != null)
          TextButton(
            key: const ValueKey<String>('package-review-cancel'),
            onPressed: _busy ? null : widget.onCancel,
            child: const Text('取消'),
          ),
        if (_appliedRevision != null && widget.onRevertRevision != null)
          OutlinedButton(
            key: const ValueKey<String>('package-review-revert'),
            style: OutlinedButton.styleFrom(
              foregroundColor: tokens.textPrimaryColor,
              side: BorderSide(color: tokens.hairlineBorderColor),
              shape: const RoundedRectangleBorder(
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
              ),
            ),
            onPressed: _busy ? null : () => unawaited(_revert()),
            child: const Text('撤回上次提交'),
          ),
        FilledButton(
          key: const ValueKey<String>('package-review-apply'),
          style: FilledButton.styleFrom(
            backgroundColor: tokens.actionAccentColor,
            foregroundColor: tokens.onActionAccentColor,
            shape: const RoundedRectangleBorder(
              borderRadius: VelaVisualTokensFlutterX.controlRadius,
            ),
          ),
          onPressed: canApply
              ? () => unawaited(_confirmApply(output))
              : null,
          child: Text(_appliedRevision == null ? '应用映射' : '已应用映射'),
        ),
      ],
    );
  }

  Color _categoryColor(
    PackageReviewItemCategory category,
    VelaVisualTokens tokens,
  ) =>
      switch (category) {
        PackageReviewItemCategory.main => tokens.accentSoftColor,
        PackageReviewItemCategory.special => tokens.brandVioletColor,
        PackageReviewItemCategory.range => tokens.brandCoolColor,
        PackageReviewItemCategory.extra => _extra,
        PackageReviewItemCategory.ambiguous => _missing,
      };

  Color _decisionColor(
    PackageReviewDecision decision,
    VelaVisualTokens tokens,
  ) =>
      switch (decision) {
        PackageReviewDecision.change => _change,
        PackageReviewDecision.keep => tokens.textSecondaryColor,
        PackageReviewDecision.exclude => tokens.textMutedColor,
        PackageReviewDecision.locked => _missing,
      };

  String _specialTypeLabel(LocalSpecialType type) => switch (type) {
        LocalSpecialType.extra => '额外特典',
        LocalSpecialType.episodeZero => '第 00 集',
        LocalSpecialType.fractionalEpisode => '分数集',
        LocalSpecialType.numberedSpecial => '编号特典',
        LocalSpecialType.prologue => '序章',
        LocalSpecialType.none => '常规',
      };
}

class _SummaryTag extends StatelessWidget {
  const _SummaryTag({
    super.key,
    required this.label,
    required this.color,
  });

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final palette = VelaAppearanceScope.of(context).statusColors(color);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: palette.bg,
        borderRadius: VelaVisualTokensFlutterX.badgeRadius,
        border: Border.all(color: palette.border),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Text(
          label,
          style: TextStyle(
            color: palette.fg,
            fontSize: VelaTypographyTokens.caption,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}
