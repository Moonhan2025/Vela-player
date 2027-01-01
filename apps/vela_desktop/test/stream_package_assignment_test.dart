import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_package_assignment.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

final DateTime _t0 = DateTime.utc(2026, 12, 17, 12);
final DateTime _t1 = _t0.add(const Duration(minutes: 1));
final DateTime _t2 = _t0.add(const Duration(minutes: 2));
final DateTime _t3 = _t0.add(const Duration(minutes: 3));

StreamPackageAssignmentTarget _target(
  String chapterKey, {
  String workId = 'work-1',
  String partKey = 'main',
}) =>
    StreamPackageAssignmentTarget(
      workId: workId,
      chapterKey: chapterKey,
      partKey: partKey,
    );

StreamPackageAssignmentItem _item(
  SourceItemKey sourceKey,
  StreamPackageAssignmentAction action, {
  StreamPackageAssignmentTarget? target,
  String reasonCode = '',
  bool locked = false,
}) =>
    StreamPackageAssignmentItem(
      sourceKey: sourceKey,
      action: action,
      target: target,
      reasonCode: reasonCode,
      locked: locked,
    );

Future<void> _expectFailure<T>(
  Future<T> Function() action,
  Matcher matcher,
) async {
  await expectLater(
    Future<void>.sync(() async {
      await action();
    }),
    matcher,
  );
}

void main() {
  late Directory root;
  late VelaDataDir dataDir;
  SqliteLibraryRepository? current;
  late StreamPackageAssignment assignment;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('vela-package-assignment-');
    dataDir = VelaDataDir.resolve(<String, String>{
      'LOCALAPPDATA': root.path,
    });
    current = await SqliteLibraryRepository.open(dataDir);
    assignment = StreamPackageAssignment(
      repositoryResolver: () async => current,
    );
    addTearDown(() async {
      final repo = current;
      current = null;
      if (repo != null) await repo.close();
      if (await root.exists()) await root.delete(recursive: true);
    });
  });

  Future<void> seedSource(
    SourceItemKey key, {
    String seriesId = 'local-a',
    String episodeKey = 's01e01',
    String? locator,
    MediaSourceKind kind = MediaSourceKind.localFile,
  }) async {
    await current!.catalogTransaction((tx) async {
      await tx.putEndpoint(
        MediaSourceEndpoint(
          endpointId: key.endpointId,
          kind: kind,
          protocol: kind == MediaSourceKind.localFile
              ? MediaSourceProtocol.localDirectory
              : null,
          displayName: key.endpointId,
          baseUri: kind == MediaSourceKind.localFile
              ? Uri.directory(root.path)
              : Uri.parse('https://example.test'),
        ),
      );
      await tx.putSourceItem(
        SourceItemRef(
          endpointId: key.endpointId,
          providerItemId: key.providerItemId,
          kind: kind,
          locator: locator ?? 'media/${key.providerItemId}.mkv',
          seriesCanonicalId: seriesId,
          episodeKey: episodeKey,
        ),
      );
    });
  }

  Future<void> seedManualBinding(String seriesId) async {
    await current!.catalogTransaction((tx) async {
      await tx.setManualBangumiBinding(
        'series:$seriesId',
        ManualBangumiSeriesBinding(
          seriesScopeKey: 'series:$seriesId',
          bangumiSubjectId: 88,
          bangumiChineseTitle: 'Manual',
          updatedAtUtcIso: _t0.toIso8601String(),
        ),
      );
    });
  }

  test('commits whole package batch in one transaction and reads persisted state', () async {
    const sourceA = (endpointId: 'disk', providerItemId: 'a');
    const sourceB = (endpointId: 'disk', providerItemId: 'b');
    final result = await assignment.commit(
      StreamPackageAssignmentInput(
        packageId: 'pkg-1',
        workId: 'work-1',
        expectedRevision: 0,
        at: _t0,
        items: <StreamPackageAssignmentItem>[
          _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep1')),
          _item(sourceB, StreamPackageAssignmentAction.assign, target: _target('ep2')),
        ],
      ),
    );
    expect(result.outcome, StreamPackageCommitOutcome.committed);
    expect(result.succeeded, isTrue);
    expect(result.revision, 1);
    expect(result.previousRevision, 0);
    expect(result.assignedCount, 2);
    expect(result.lockedCount, 0);
    expect(result.items, hasLength(2));

    final state = await current!.readStreamPackageAssignment('pkg-1', 'work-1');
    expect(state, isNotNull);
    expect(state!.revision, 1);
    expect(state.baseRevision, 0);
    expect(state.activeBindings, hasLength(2));
    final bySource = <SourceItemKey, StreamBinding>{
      for (final binding in state.activeBindings)
        (
          endpointId: binding.evidence['sourceEndpointId'] as String,
          providerItemId: binding.evidence['sourceProviderItemId'] as String,
        ): binding,
    };
    final bindingA = bySource[sourceA]!;
    expect(bindingA.workId, 'work-1');
    expect(bindingA.chapterKey, 'ep1');
    expect(bindingA.partKey, 'main');
    expect(bindingA.bindingRevision, 1);
    expect(bindingA.evidenceKind, 'package_assignment');
    expect(bindingA.retiredAt, isNull);
    expect(bindingA.resourceId, startsWith('src:'));
    expect(bindingA.resourceRevision, 'package-assignment');
    expect(bySource[sourceB]!.chapterKey, 'ep2');

    final activeEp1 =
        await current!.readStreamBindingsForChapter('work-1', 'ep1');
    expect(activeEp1, hasLength(1));
    expect(activeEp1.single.bindingId, bindingA.bindingId);
    expect(
      activeEp1.single.evidence['packageId'],
      'pkg-1',
    );

    final single = await current!.correctStreamPackageItem(
      packageId: 'pkg-1',
      workId: 'work-1',
      expectedRevision: 1,
      item: _item(
        sourceB,
        StreamPackageAssignmentAction.assign,
        target: _target('ep3'),
      ),
      at: _t1,
    );
    expect(single.succeeded, isTrue);
    expect(single.revision, 2);
    expect(single.assignedCount, 1);
    final afterSingle = await current!.readStreamPackageAssignment('pkg-1', 'work-1');
    expect(afterSingle!.activeBindings, hasLength(1));
    expect(afterSingle.activeBindings.single.chapterKey, 'ep3');
    expect(afterSingle.activeBindings.single.bindingRevision, 2);
    final bindingARows = await current!.readStreamBindingsForResource(
      bindingA.resourceId,
      bindingA.resourceRevision,
      includeRetired: true,
    );
    expect(bindingARows, hasLength(1));
    expect(bindingARows.single.active, isTrue);
    expect(bindingARows.single.updatedAt, _t0);
  });

  test('reassignment preserves old binding evidence and keeps unknown items', () async {
    const sourceA = (endpointId: 'disk', providerItemId: 'a');
    const sourceB = (endpointId: 'disk', providerItemId: 'b');
    const sourceC = (endpointId: 'disk', providerItemId: 'c');
    const sourceD = (endpointId: 'disk', providerItemId: 'd');
    await assignment.commit(
      StreamPackageAssignmentInput(
        packageId: 'pkg-evidence',
        workId: 'work-1',
        expectedRevision: 0,
        at: _t0,
        items: <StreamPackageAssignmentItem>[
          _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep1')),
          _item(sourceB, StreamPackageAssignmentAction.assign, target: _target('ep2')),
          _item(sourceD, StreamPackageAssignmentAction.assign, target: _target('ep4')),
        ],
      ),
    );
    final before = await current!.readStreamPackageAssignment('pkg-evidence', 'work-1');
    final oldA = before!.activeBindings.firstWhere(
      (binding) => binding.chapterKey == 'ep1',
    );
    final oldEvidence = Map<String, Object?>.of(oldA.evidence);
    final oldB = before.activeBindings.firstWhere(
      (binding) => binding.chapterKey == 'ep2',
    );
    final oldD = before.activeBindings.firstWhere(
      (binding) => binding.chapterKey == 'ep4',
    );

    final next = await assignment.commit(
      StreamPackageAssignmentInput(
        packageId: 'pkg-evidence',
        workId: 'work-1',
        expectedRevision: 1,
        at: _t1,
        items: <StreamPackageAssignmentItem>[
          _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep5')),
          _item(sourceB, StreamPackageAssignmentAction.keep, target: _target('ep2')),
          _item(
            sourceC,
            StreamPackageAssignmentAction.unknown,
            reasonCode: 'ambiguous_number',
          ),
          _item(
            sourceD,
            StreamPackageAssignmentAction.exclude,
            target: _target('ep4'),
            reasonCode: 'excluded',
          ),
        ],
      ),
    );
    expect(next.succeeded, isTrue);
    expect(next.revision, 2);
    expect(next.assignedCount, 1);
    expect(next.keptCount, 1);
    expect(next.excludedCount, 1);
    expect(next.unknownCount, 1);
    final storedBySource = <SourceItemKey, StreamPackageStoredItem>{
      for (final item in next.items) item.sourceKey: item,
    };
    expect(storedBySource[sourceA]!.action, StreamPackageAssignmentAction.assign);
    expect(storedBySource[sourceB]!.action, StreamPackageAssignmentAction.keep);
    expect(storedBySource[sourceC]!.action, StreamPackageAssignmentAction.unknown);
    expect(storedBySource[sourceC]!.reasonCode, 'ambiguous_number');
    expect(storedBySource[sourceD]!.action, StreamPackageAssignmentAction.exclude);

    final aRows = await current!.readStreamBindingsForResource(
      oldA.resourceId,
      oldA.resourceRevision,
      includeRetired: true,
    );
    expect(aRows, hasLength(2));
    final retiredA = aRows.singleWhere((binding) => binding.bindingId == oldA.bindingId);
    expect(retiredA.retiredAt, _t1);
    expect(retiredA.evidence, oldEvidence);
    final activeA = aRows.singleWhere((binding) => binding.active);
    expect(activeA.chapterKey, 'ep5');
    expect(activeA.bindingRevision, 2);

    final bRows = await current!.readStreamBindingsForResource(
      oldB.resourceId,
      oldB.resourceRevision,
      includeRetired: true,
    );
    expect(bRows, hasLength(1));
    expect(bRows.single.active, isTrue);
    expect(bRows.single.bindingId, oldB.bindingId);
    expect(bRows.single.updatedAt, _t0);

    final dRows = await current!.readStreamBindingsForResource(
      oldD.resourceId,
      oldD.resourceRevision,
      includeRetired: true,
    );
    expect(dRows, hasLength(1));
    expect(dRows.single.retiredAt, _t1);
    expect(dRows.single.evidence, oldD.evidence);

    final cRows = await current!.readStreamBindingsForResource(
      'src:${base64Url.encode(utf8.encode(jsonEncode(<String>[sourceC.endpointId, sourceC.providerItemId]))).replaceAll('=', '')}',
      'package-assignment',
      includeRetired: true,
    );
    expect(cRows, isEmpty);

    final state = await current!.readStreamPackageAssignment('pkg-evidence', 'work-1');
    expect(
      state!.items.singleWhere((item) => item.sourceKey == sourceC).reasonCode,
      'ambiguous_number',
    );
    expect(
      state.items.singleWhere((item) => item.sourceKey == sourceB).action,
      StreamPackageAssignmentAction.keep,
    );
  });

  test('existing manual locks are never overwritten and keep old evidence', () async {
    const sourceA = (endpointId: 'disk', providerItemId: 'a');
    const sourceB = (endpointId: 'disk', providerItemId: 'b');
    const sourceC = (endpointId: 'disk', providerItemId: 'c');
    await seedSource(sourceA, seriesId: 'local-a');
    await assignment.commit(
      StreamPackageAssignmentInput(
        packageId: 'pkg-lock',
        workId: 'work-1',
        expectedRevision: 0,
        at: _t0,
        items: <StreamPackageAssignmentItem>[
          _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep1')),
        ],
      ),
    );
    final before = await current!.readStreamPackageAssignment('pkg-lock', 'work-1');
    final oldA = before!.activeBindings.single;
    await seedManualBinding('local-a');

    final result = await assignment.commit(
      StreamPackageAssignmentInput(
        packageId: 'pkg-lock',
        workId: 'work-1',
        expectedRevision: 1,
        at: _t1,
        items: <StreamPackageAssignmentItem>[
          _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep9')),
          _item(sourceB, StreamPackageAssignmentAction.assign, target: _target('ep2')),
          _item(
            sourceC,
            StreamPackageAssignmentAction.assign,
            target: _target('ep3'),
            locked: true,
          ),
        ],
      ),
    );
    expect(result.succeeded, isTrue);
    expect(result.revision, 2);
    expect(result.assignedCount, 1);
    expect(result.lockedCount, 2);
    final times = <SourceItemKey, StreamPackageStoredItem>{
      for (final item in result.items) item.sourceKey: item,
    };
    expect(times[sourceA]!.action, StreamPackageAssignmentAction.locked);
    expect(times[sourceA]!.reasonCode, 'manual_lock');
    expect(times[sourceC]!.action, StreamPackageAssignmentAction.locked);

    final aRows = await current!.readStreamBindingsForResource(
      oldA.resourceId,
      oldA.resourceRevision,
      includeRetired: true,
    );
    expect(aRows, hasLength(1));
    expect(aRows.single.active, isTrue);
    expect(aRows.single.bindingId, oldA.bindingId);
    expect(aRows.single.evidence, oldA.evidence);
    expect(
      await current!.readStreamBindingsForChapter('work-1', 'ep9'),
      isEmpty,
    );
    final ep2 = await current!.readStreamBindingsForChapter('work-1', 'ep2');
    expect(ep2, hasLength(1));
    expect(ep2.single.bindingRevision, 2);
    final ep3 = await current!.readStreamBindingsForChapter('work-1', 'ep3');
    expect(ep3, isEmpty);
  });

  test('CAS rejects stale and concurrent commits without partial writes', () async {
    const sourceA = (endpointId: 'disk', providerItemId: 'a');
    final first = await assignment.commit(
      StreamPackageAssignmentInput(
        packageId: 'pkg-cas',
        workId: 'work-1',
        expectedRevision: 0,
        at: _t0,
        items: <StreamPackageAssignmentItem>[
          _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep1')),
        ],
      ),
    );
    expect(first.succeeded, isTrue);
    expect(first.revision, 1);

    final stale = await assignment.commit(
      StreamPackageAssignmentInput(
        packageId: 'pkg-cas',
        workId: 'work-1',
        expectedRevision: 0,
        at: _t1,
        items: <StreamPackageAssignmentItem>[
          _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep2')),
        ],
      ),
    );
    expect(stale.outcome, StreamPackageCommitOutcome.staleRevision);
    expect(stale.succeeded, isFalse);
    expect(stale.revision, 1);

    final results = await Future.wait(<Future<StreamPackageCommitResult>>[
      assignment.commit(
        StreamPackageAssignmentInput(
          packageId: 'pkg-cas',
          workId: 'work-1',
          expectedRevision: 1,
          at: _t1,
          items: <StreamPackageAssignmentItem>[
            _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep2')),
          ],
        ),
      ),
      assignment.commit(
        StreamPackageAssignmentInput(
          packageId: 'pkg-cas',
          workId: 'work-1',
          expectedRevision: 1,
          at: _t2,
          items: <StreamPackageAssignmentItem>[
            _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep3')),
          ],
        ),
      ),
    ]);
    expect(results.where((result) => result.succeeded), hasLength(1));
    expect(
      results.where((result) => result.outcome == StreamPackageCommitOutcome.staleRevision),
      hasLength(1),
    );
    expect(results.map((result) => result.revision), everyElement(2));
    final state = await current!.readStreamPackageAssignment('pkg-cas', 'work-1');
    expect(state!.revision, 2);
    expect(state.activeBindings, hasLength(1));
    final activeTarget = state.activeBindings.single.chapterKey;
    expect(activeTarget == 'ep2' || activeTarget == 'ep3', isTrue);
    final other = activeTarget == 'ep2' ? 'ep3' : 'ep2';
    expect(
      await current!.readStreamBindingsForChapter('work-1', other),
      isEmpty,
    );
    final staleAgain = await assignment.commit(
      StreamPackageAssignmentInput(
        packageId: 'pkg-cas',
        workId: 'work-1',
        expectedRevision: 1,
        at: _t3,
        items: <StreamPackageAssignmentItem>[
          _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep4')),
        ],
      ),
    );
    expect(staleAgain.outcome, StreamPackageCommitOutcome.staleRevision);
    expect((await current!.readStreamPackageAssignment('pkg-cas', 'work-1'))!.revision, 2);
  });

  test('mid-transaction failure rolls back and restart keeps committed revision', () async {
    const sourceA = (endpointId: 'disk', providerItemId: 'a');
    const sourceB = (endpointId: 'disk', providerItemId: 'b');
    await seedSource(sourceA);
    await seedSource(sourceB);
    final initial = await assignment.commit(
      StreamPackageAssignmentInput(
        packageId: 'pkg-fault',
        workId: 'work-1',
        expectedRevision: 0,
        at: _t0,
        items: <StreamPackageAssignmentItem>[
          _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep1')),
        ],
      ),
    );
    expect(initial.succeeded, isTrue);
    final before = await current!.readStreamPackageAssignment('pkg-fault', 'work-1');
    final oldA = before!.activeBindings.single;

    await _expectFailure(
      () => assignment.commit(
        StreamPackageAssignmentInput(
          packageId: 'pkg-fault',
          workId: 'work-1',
          expectedRevision: 1,
          at: _t1,
          fault: StreamPackageAssignmentFault.afterBindingsBeforeManifest,
          items: <StreamPackageAssignmentItem>[
            _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep2')),
            _item(sourceB, StreamPackageAssignmentAction.assign, target: _target('ep1')),
          ],
        ),
      ),
      throwsStateError,
    );
    final afterBindingsFault =
        await current!.readStreamPackageAssignment('pkg-fault', 'work-1');
    expect(afterBindingsFault!.revision, 1);
    expect(afterBindingsFault.activeBindings.single.bindingId, oldA.bindingId);
    expect(
      await current!.readStreamBindingsForChapter('work-1', 'ep2'),
      isEmpty,
    );
    final oldRowsAfterFault = await current!.readStreamBindingsForResource(
      oldA.resourceId,
      oldA.resourceRevision,
      includeRetired: true,
    );
    expect(oldRowsAfterFault, hasLength(1));
    expect(oldRowsAfterFault.single.active, isTrue);

    await _expectFailure(
      () => assignment.commit(
        StreamPackageAssignmentInput(
          packageId: 'pkg-fault',
          workId: 'work-1',
          expectedRevision: 1,
          at: _t2,
          fault: StreamPackageAssignmentFault.afterManifestBeforeCommit,
          items: <StreamPackageAssignmentItem>[
            _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep3')),
          ],
        ),
      ),
      throwsStateError,
    );
    final afterManifestFault =
        await current!.readStreamPackageAssignment('pkg-fault', 'work-1');
    expect(afterManifestFault!.revision, 1);
    expect(afterManifestFault.activeBindings.single.bindingId, oldA.bindingId);

    await current!.close();
    current = null;
    current = await SqliteLibraryRepository.open(dataDir);
    final restarted = await assignment.read(
      packageId: 'pkg-fault',
      workId: 'work-1',
    );
    expect(restarted!.revision, 1);
    expect(restarted.activeBindings.single.bindingId, oldA.bindingId);

    final retry = await assignment.commit(
      StreamPackageAssignmentInput(
        packageId: 'pkg-fault',
        workId: 'work-1',
        expectedRevision: 1,
        at: _t3,
        items: <StreamPackageAssignmentItem>[
          _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep3')),
          _item(sourceB, StreamPackageAssignmentAction.assign, target: _target('ep1')),
        ],
      ),
    );
    expect(retry.succeeded, isTrue);
    expect(retry.revision, 2);
    await current!.close();
    current = null;
    current = await SqliteLibraryRepository.open(dataDir);
    final persisted = await assignment.read(
      packageId: 'pkg-fault',
      workId: 'work-1',
    );
    expect(persisted!.revision, 2);
    expect(persisted.activeBindings, hasLength(2));
  });

  test('rollback restores prior revision exactly once and allows re-commit', () async {
    const sourceA = (endpointId: 'disk', providerItemId: 'a');
    const sourceB = (endpointId: 'disk', providerItemId: 'b');
    await assignment.commit(
      StreamPackageAssignmentInput(
        packageId: 'pkg-revert',
        workId: 'work-1',
        expectedRevision: 0,
        at: _t0,
        items: <StreamPackageAssignmentItem>[
          _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep1')),
          _item(sourceB, StreamPackageAssignmentAction.assign, target: _target('ep2')),
        ],
      ),
    );
    final rev1 = await current!.readStreamPackageAssignment('pkg-revert', 'work-1');
    final rev1A = rev1!.activeBindings.firstWhere(
      (binding) => binding.chapterKey == 'ep1',
    );
    final second = await assignment.commit(
      StreamPackageAssignmentInput(
        packageId: 'pkg-revert',
        workId: 'work-1',
        expectedRevision: 1,
        at: _t1,
        items: <StreamPackageAssignmentItem>[
          _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep3')),
        ],
      ),
    );
    expect(second.revision, 2);
    final rev2 = await current!.readStreamPackageAssignment('pkg-revert', 'work-1');
    final rev2A = rev2!.activeBindings.single;

    final reverted = await assignment.revert(
      StreamPackageAssignmentRevertInput(
        packageId: 'pkg-revert',
        workId: 'work-1',
        revision: 2,
        baseRevision: 1,
        at: _t2,
      ),
    );
    expect(reverted.outcome, StreamPackageRevertOutcome.reverted);
    expect(reverted.succeeded, isTrue);
    expect(reverted.revision, 1);
    expect(reverted.retiredBindingCount, 1);
    expect(reverted.restoredBindingCount, 1);
    final restored = await current!.readStreamPackageAssignment('pkg-revert', 'work-1');
    expect(restored!.revision, 1);
    expect(restored.activeBindings, hasLength(2));
    expect(
      restored.activeBindings.any((binding) => binding.bindingId == rev1A.bindingId),
      isTrue,
    );
    expect(
      restored.activeBindings.any((binding) => binding.chapterKey == 'ep3'),
      isFalse,
    );
    final rev2Rows = await current!.readStreamBindingsForResource(
      rev2A.resourceId,
      rev2A.resourceRevision,
      includeRetired: true,
    );
    expect(rev2Rows.where((binding) => binding.bindingId == rev2A.bindingId).single.retiredAt, _t2);

    final snapshotBeforeSecondRevert = await current!.readSnapshot((view) async {
      await view.series();
      return 1;
    });
    final again = await assignment.revert(
      StreamPackageAssignmentRevertInput(
        packageId: 'pkg-revert',
        workId: 'work-1',
        revision: 2,
        baseRevision: 1,
        at: _t3,
      ),
    );
    expect(again.outcome, StreamPackageRevertOutcome.alreadyReverted);
    expect(again.succeeded, isFalse);
    expect(again.revision, 1);
    expect(
      await current!.readStreamPackageAssignment('pkg-revert', 'work-1'),
      isNotNull,
    );

    final revertRev1 = await assignment.revert(
      StreamPackageAssignmentRevertInput(
        packageId: 'pkg-revert',
        workId: 'work-1',
        revision: 1,
        baseRevision: 0,
        at: _t2.add(const Duration(minutes: 1)),
      ),
    );
    expect(revertRev1.outcome, StreamPackageRevertOutcome.reverted);
    expect(revertRev1.revision, 0);
    expect(
      await current!.readStreamPackageAssignment('pkg-revert', 'work-1'),
      isNull,
    );
    final againRev1 = await assignment.revert(
      StreamPackageAssignmentRevertInput(
        packageId: 'pkg-revert',
        workId: 'work-1',
        revision: 1,
        baseRevision: 0,
        at: _t3,
      ),
    );
    expect(againRev1.outcome, StreamPackageRevertOutcome.alreadyReverted);
    expect(
      await current!.readStreamBinding(rev1A.bindingId),
      isNotNull,
    );

    final recommit = await assignment.commit(
      StreamPackageAssignmentInput(
        packageId: 'pkg-revert',
        workId: 'work-1',
        expectedRevision: 0,
        at: _t3,
        items: <StreamPackageAssignmentItem>[
          _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep1')),
        ],
      ),
    );
    expect(recommit.succeeded, isTrue);
    expect(recommit.revision, 3);
    final recommitted = await current!.readStreamPackageAssignment('pkg-revert', 'work-1');
    expect(recommitted!.revision, 3);
    expect(recommitted.activeBindings.single.resourceId, rev1A.resourceId);
    expect(recommitted.activeBindings.single.bindingRevision, 3);
    expect(recommitted.activeBindings.single.bindingId, isNot(rev1A.bindingId));
    expect(snapshotBeforeSecondRevert, isNotNull);
  });

  test('changed binding revision cannot continue old progress and rollback restores it', () async {
    const sourceA = (endpointId: 'disk', providerItemId: 'a');
    await assignment.commit(
      StreamPackageAssignmentInput(
        packageId: 'pkg-inherit',
        workId: 'work-1',
        expectedRevision: 0,
        at: _t0,
        items: <StreamPackageAssignmentItem>[
          _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep1')),
        ],
      ),
    );
    final state1 = await current!.readStreamPackageAssignment('pkg-inherit', 'work-1');
    final binding1 = state1!.activeBindings.single;
    final oldIdentity = StreamIdentity(
      episode: LogicalEpisodeKey('work-1', 'ep1'),
      sourceKey: sourceA,
      assetRevision: 'package-asset',
      bindingRevision: '${binding1.bindingRevision}',
      part: binding1.partKey,
    );
    expect(
      await current!.writeStreamProgress(
        identity: oldIdentity,
        positionMs: 5000,
        durationMs: 1440000,
        watchedMs: 5000,
        completed: false,
        revision: 1,
        expectedRevision: 0,
        updatedAt: _t0,
      ),
      isTrue,
    );
    expect((await current!.readStreamProgress(oldIdentity))!.positionMs, 5000);

    final changed = await assignment.commit(
      StreamPackageAssignmentInput(
        packageId: 'pkg-inherit',
        workId: 'work-1',
        expectedRevision: 1,
        at: _t1,
        items: <StreamPackageAssignmentItem>[
          _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep1')),
        ],
      ),
    );
    expect(changed.succeeded, isTrue);
    final state2 = await current!.readStreamPackageAssignment('pkg-inherit', 'work-1');
    final binding2 = state2!.activeBindings.single;
    expect(binding2.bindingRevision, isNot(binding1.bindingRevision));
    final newIdentity = StreamIdentity(
      episode: LogicalEpisodeKey('work-1', 'ep1'),
      sourceKey: sourceA,
      assetRevision: 'package-asset',
      bindingRevision: '${binding2.bindingRevision}',
      part: binding2.partKey,
    );
    expect(await current!.readStreamProgress(newIdentity), isNull);
    expect(
      StreamAdmissionPolicy().mayInherit(target: newIdentity, reference: oldIdentity),
      isFalse,
    );

    final reverted = await assignment.revert(
      StreamPackageAssignmentRevertInput(
        packageId: 'pkg-inherit',
        workId: 'work-1',
        revision: 2,
        baseRevision: 1,
        at: _t2,
      ),
    );
    expect(reverted.succeeded, isTrue);
    expect(reverted.revision, 1);
    expect((await current!.readStreamProgress(oldIdentity))!.positionMs, 5000);
    final stateRestored = await current!.readStreamPackageAssignment('pkg-inherit', 'work-1');
    expect(stateRestored!.activeBindings.single.bindingRevision, 1);

    final third = await assignment.commit(
      StreamPackageAssignmentInput(
        packageId: 'pkg-inherit',
        workId: 'work-1',
        expectedRevision: 1,
        at: _t3,
        items: <StreamPackageAssignmentItem>[
          _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep1')),
        ],
      ),
    );
    expect(third.revision, 3);
    final binding3 = (await current!.readStreamPackageAssignment('pkg-inherit', 'work-1'))!
        .activeBindings
        .single;
    final thirdIdentity = StreamIdentity(
      episode: LogicalEpisodeKey('work-1', 'ep1'),
      sourceKey: sourceA,
      assetRevision: 'package-asset',
      bindingRevision: '${binding3.bindingRevision}',
      part: binding3.partKey,
    );
    expect(await current!.readStreamProgress(thirdIdentity), isNull);
  });

  test('persisted keys stay stable across rescans and never contain paths or URLs', () async {
    const sourceA = (endpointId: 'disk', providerItemId: 'a');
    await seedSource(
      sourceA,
      kind: MediaSourceKind.privateCloud,
      locator: 'https://cdn.example.test/private/Show%20-%2001.mkv',
    );
    final first = await assignment.commit(
      StreamPackageAssignmentInput(
        packageId: 'pkg-key',
        workId: 'work-1',
        expectedRevision: 0,
        at: _t0,
        items: <StreamPackageAssignmentItem>[
          _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep1')),
        ],
      ),
    );
    expect(first.succeeded, isTrue);
    final firstBinding = (await current!.readStreamPackageAssignment('pkg-key', 'work-1'))!
        .activeBindings
        .single;
    for (final value in <String>[
      firstBinding.bindingId,
      firstBinding.resourceId,
      firstBinding.resourceRevision,
      firstBinding.evidenceJson,
    ]) {
      expect(value.contains('cdn.example.test'), isFalse);
      expect(value.contains('Show%20'), isFalse);
      expect(value.contains('/'), isFalse);
      expect(value.contains('\\'), isFalse);
    }
    expect(firstBinding.resourceId, startsWith('src:'));
    expect(firstBinding.bindingId, startsWith('pkgbind:'));

    await seedSource(
      sourceA,
      kind: MediaSourceKind.privateCloud,
      locator: 'https://cdn.example.test/other/renamed.mkv',
    );
    final rescan = await assignment.commit(
      StreamPackageAssignmentInput(
        packageId: 'pkg-key',
        workId: 'work-1',
        expectedRevision: 1,
        at: _t1,
        items: <StreamPackageAssignmentItem>[
          _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep1')),
        ],
      ),
    );
    expect(rescan.succeeded, isTrue);
    final rescanBinding = (await current!.readStreamPackageAssignment('pkg-key', 'work-1'))!
        .activeBindings
        .single;
    expect(rescanBinding.resourceId, firstBinding.resourceId);
    expect(rescanBinding.resourceRevision, firstBinding.resourceRevision);
    expect(rescanBinding.workId, 'work-1');
    expect(rescanBinding.chapterKey, 'ep1');
    expect(rescanBinding.evidenceJson.contains('renamed.mkv'), isFalse);
    expect(rescanBinding.evidenceJson.contains('cdn.example.test'), isFalse);
  });

  test('app service maps pure inputs and handles resolver or closed repository failure', () async {
    const sourceA = (endpointId: 'disk', providerItemId: 'a');
    final committed = await assignment.commit(
      StreamPackageAssignmentInput(
        packageId: 'pkg-service',
        workId: 'work-1',
        expectedRevision: 0,
        at: _t0,
        items: <StreamPackageAssignmentItem>[
          _item(sourceA, StreamPackageAssignmentAction.assign, target: _target('ep1')),
        ],
      ),
    );
    expect(committed.succeeded, isTrue);
    final state = await assignment.read(packageId: 'pkg-service', workId: 'work-1');
    expect(state!.revision, 1);
    final corrected = await assignment.correctItem(
      packageId: 'pkg-service',
      workId: 'work-1',
      expectedRevision: 1,
      item: _item(
        sourceA,
        StreamPackageAssignmentAction.assign,
        target: _target('ep2'),
      ),
      at: _t1,
    );
    expect(corrected.succeeded, isTrue);
    expect(corrected.revision, 2);
    final reverted = await assignment.revert(
      StreamPackageAssignmentRevertInput(
        packageId: 'pkg-service',
        workId: 'work-1',
        revision: 2,
        baseRevision: 1,
        at: _t2,
      ),
    );
    expect(reverted.succeeded, isTrue);
    expect(reverted.revision, 1);

    final nullService = StreamPackageAssignment(
      repositoryResolver: () async => null,
    );
    await _expectFailure(
      () => nullService.commit(
        StreamPackageAssignmentInput(
          packageId: 'pkg-service',
          workId: 'work-1',
          expectedRevision: 0,
          items: const <StreamPackageAssignmentItem>[],
        ),
      ),
      throwsStateError,
    );
    await _expectFailure(
      () => nullService.revert(
        StreamPackageAssignmentRevertInput(
          packageId: 'pkg-service',
          workId: 'work-1',
          revision: 1,
          baseRevision: 0,
        ),
      ),
      throwsStateError,
    );
    expect(
      await nullService.read(packageId: 'pkg-service', workId: 'work-1'),
      isNull,
    );

    final failingService = StreamPackageAssignment(
      repositoryResolver: () async => throw StateError('resolver failed'),
    );
    await _expectFailure(
      () => failingService.commit(
        StreamPackageAssignmentInput(
          packageId: 'pkg-service',
          workId: 'work-1',
          expectedRevision: 1,
          items: const <StreamPackageAssignmentItem>[],
        ),
      ),
      throwsStateError,
    );
    expect(
      await failingService.read(packageId: 'pkg-service', workId: 'work-1'),
      isNull,
    );

    final closedRepo = current!;
    await closedRepo.close();
    current = null;
    final closedService = StreamPackageAssignment(
      repositoryResolver: () async => closedRepo,
    );
    await _expectFailure(
      () => closedService.commit(
        StreamPackageAssignmentInput(
          packageId: 'pkg-service',
          workId: 'work-1',
          expectedRevision: 1,
          items: const <StreamPackageAssignmentItem>[],
        ),
      ),
      throwsStateError,
    );
    expect(
      await closedService.read(packageId: 'pkg-service', workId: 'work-1'),
      isNull,
    );
  });
}
