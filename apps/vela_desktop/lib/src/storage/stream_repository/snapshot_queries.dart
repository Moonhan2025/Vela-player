import 'dart:convert';

import '../sqlite_database_isolate.dart';
import 'database.dart';
import 'models.dart';
import 'validation.dart';

final class SnapshotQueries {
  const SnapshotQueries(this._db);

  final StreamDatabase _db;

  Future<StreamRuleSnapshotSaveResult> saveStreamRuleSnapshot(
    StreamRuleSnapshot snapshot,
  ) async {
    return _db.write<StreamRuleSnapshotSaveResult>(
      (tx) => _streamSaveRuleSnapshotTx(tx, snapshot),
    );
  }

  Future<StreamRuleSnapshotSaveResult> compareAndSaveStreamRuleSnapshot(
    StreamRuleSnapshot snapshot, {
    required String? expectedSnapshotId,
    StreamRuleSnapshotFault? fault,
  }) async {
    final expected = expectedSnapshotId == null
        ? null
        : streamToken(expectedSnapshotId, 'expected_snapshot_id');
    return _db.write<StreamRuleSnapshotSaveResult>(
      (tx) => _streamSaveRuleSnapshotTx(
        tx,
        snapshot,
        compareAndSwap: true,
        expectedSnapshotId: expected,
        fault: fault,
      ),
    );
  }

  Future<StreamRuleSnapshot?> readStreamRuleSnapshot(
    String scopeKey,
    String snapshotId,
  ) async {
    final scope = streamToken(scopeKey, 'scope_key');
    final id = streamToken(snapshotId, 'snapshot_id');
    return _db.read<StreamRuleSnapshot?>((view) async {
      final rows = await view.query(
        'SELECT * FROM stream_rule_snapshots WHERE scope_key=? AND '
        'snapshot_id=?',
        <Object?>[scope, id],
      );
      return rows.isEmpty ? null : _streamRuleSnapshotFromRow(rows.single);
    });
  }

  Future<StreamRuleSnapshot?> latestStreamRuleSnapshot(String scopeKey) async {
    final scope = streamToken(scopeKey, 'scope_key');
    return _db.read<StreamRuleSnapshot?>((view) async {
      final rows = await view.query(
        'SELECT * FROM stream_rule_snapshots WHERE scope_key=? '
        'ORDER BY created_at DESC, rowid DESC LIMIT 1',
        <Object?>[scope],
      );
      return rows.isEmpty ? null : _streamRuleSnapshotFromRow(rows.single);
    });
  }

  Future<List<StreamRuleSnapshot>> listStreamRuleSnapshots(
    String scopeKey, {
    int limit = 100,
  }) async {
    final scope = streamToken(scopeKey, 'scope_key');
    if (limit <= 0) throw ArgumentError('Invalid snapshot limit');
    return _db.read<List<StreamRuleSnapshot>>((view) async {
      final rows = await view.query(
        'SELECT * FROM stream_rule_snapshots WHERE scope_key=? '
        'ORDER BY created_at DESC, rowid DESC LIMIT ?',
        <Object?>[scope, limit],
      );
      return rows.map(_streamRuleSnapshotFromRow).toList(growable: false);
    });
  }

  Future<int> rollbackStreamRuleSnapshots(
    String scopeKey, {
    required String toSnapshotId,
  }) async {
    final scope = streamToken(scopeKey, 'scope_key');
    final target = streamToken(toSnapshotId, 'snapshot_id');
    return _db.write<int>((tx) async {
      final rows = await tx.query(
        'SELECT rowid AS rid FROM stream_rule_snapshots WHERE scope_key=? AND '
        'snapshot_id=?',
        <Object?>[scope, target],
      );
      if (rows.isEmpty) {
        throw StateError('Unknown rule snapshot');
      }
      final rid = rows.single['rid'] as int;
      final deleted = await tx.query(
        'DELETE FROM stream_rule_snapshots WHERE scope_key=? AND rowid > ? '
        'RETURNING snapshot_id',
        <Object?>[scope, rid],
      );
      return deleted.length;
    });
  }

  StreamRuleSnapshot _streamRuleSnapshotFromRow(SqlRow row) =>
      StreamRuleSnapshot(
        snapshotId: row['snapshot_id'] as String,
        scopeKey: row['scope_key'] as String,
        ruleVersion: row['rule_version'] as String,
        digest: row['digest'] as String,
        rules: streamJsonMap(jsonDecode(row['rules_json'] as String)),
        sourceLabel: row['source_label'] as String,
        observedAt: _db.time(row['observed_at']),
        createdAt: _db.time(row['created_at']),
      );

  bool _streamRuleSnapshotEquals(
    StreamRuleSnapshot stored,
    StreamRuleSnapshot input,
    String inputRulesJson,
  ) =>
      stored.snapshotId == input.snapshotId &&
      stored.scopeKey == input.scopeKey &&
      stored.ruleVersion == input.ruleVersion &&
      stored.digest == input.digest &&
      stored.rulesJson == inputRulesJson &&
      stored.sourceLabel == input.sourceLabel &&
      stored.observedAt.isAtSameMomentAs(input.observedAt) &&
      stored.createdAt.isAtSameMomentAs(input.createdAt);

  Future<StreamRuleSnapshotSaveResult> _streamSaveRuleSnapshotTx(
    StreamSqlSession tx,
    StreamRuleSnapshot snapshot, {
    bool compareAndSwap = false,
    String? expectedSnapshotId,
    StreamRuleSnapshotFault? fault,
  }) async {
    final rulesJson = snapshot.rulesJson;
    if (compareAndSwap) {
      final latest = await tx.query(
        'SELECT snapshot_id, created_at FROM stream_rule_snapshots WHERE '
        'scope_key=? ORDER BY created_at DESC, rowid DESC LIMIT 1',
        <Object?>[snapshot.scopeKey],
      );
      final latestId = latest.isEmpty
          ? null
          : latest.single['snapshot_id'] as String;
      if (latestId != expectedSnapshotId) {
        return const StreamRuleSnapshotSaveResult(
          StreamRuleSnapshotSaveOutcome.conflict,
        );
      }
      if (latest.isNotEmpty) {
        final latestCreatedAt = _db.time(latest.single['created_at']);
        if (snapshot.createdAt.isBefore(latestCreatedAt)) {
          return const StreamRuleSnapshotSaveResult(
            StreamRuleSnapshotSaveOutcome.conflict,
          );
        }
      }
    }
    final byId = await tx.query(
      'SELECT * FROM stream_rule_snapshots WHERE snapshot_id=?',
      <Object?>[snapshot.snapshotId],
    );
    if (byId.isNotEmpty) {
      final stored = _streamRuleSnapshotFromRow(byId.single);
      if (compareAndSwap && snapshot.snapshotId != expectedSnapshotId) {
        return const StreamRuleSnapshotSaveResult(
          StreamRuleSnapshotSaveOutcome.conflict,
        );
      }
      final same = _streamRuleSnapshotEquals(stored, snapshot, rulesJson);
      return same
          ? StreamRuleSnapshotSaveResult(
              StreamRuleSnapshotSaveOutcome.duplicate,
              snapshot: stored,
            )
          : const StreamRuleSnapshotSaveResult(
              StreamRuleSnapshotSaveOutcome.conflict,
            );
    }
    final byVersion = await tx.query(
      'SELECT * FROM stream_rule_snapshots WHERE scope_key=? AND '
      'rule_version=? ORDER BY created_at, rowid LIMIT 1',
      <Object?>[snapshot.scopeKey, snapshot.ruleVersion],
    );
    if (byVersion.isNotEmpty) {
      final stored = _streamRuleSnapshotFromRow(byVersion.single);
      final same =
          stored.digest == snapshot.digest && stored.rulesJson == rulesJson;
      if (compareAndSwap && stored.snapshotId != expectedSnapshotId) {
        return const StreamRuleSnapshotSaveResult(
          StreamRuleSnapshotSaveOutcome.conflict,
        );
      }
      return same
          ? StreamRuleSnapshotSaveResult(
              StreamRuleSnapshotSaveOutcome.duplicate,
              snapshot: stored,
            )
          : const StreamRuleSnapshotSaveResult(
              StreamRuleSnapshotSaveOutcome.conflict,
            );
    }
    if (compareAndSwap &&
        fault == StreamRuleSnapshotFault.afterComparisonBeforeInsert) {
      throw StateError('Injected stream rule snapshot failure');
    }
    await tx.query(
      'INSERT INTO stream_rule_snapshots(snapshot_id, scope_key, '
      'rule_version, digest, rules_json, source_label, observed_at, '
      'created_at) VALUES (?,?,?,?,?,?,?,?)',
      <Object?>[
        snapshot.snapshotId,
        snapshot.scopeKey,
        snapshot.ruleVersion,
        snapshot.digest,
        rulesJson,
        snapshot.sourceLabel,
        _db.stamp(snapshot.observedAt)!,
        _db.stamp(snapshot.createdAt)!,
      ],
    );
    return StreamRuleSnapshotSaveResult(
      StreamRuleSnapshotSaveOutcome.added,
      snapshot: snapshot,
    );
  }
}
