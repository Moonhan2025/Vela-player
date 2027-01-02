import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'sqlite_library_cursor_queries.dart' show ProgressBatch, SqlRow;
import 'vela_sqlite_schema.dart';

export 'sqlite_library_cursor_queries.dart' show SqlRow;

/// Preserve both codes for recovery without leaking SQL parameters.
final class LibrarySqliteFailure implements Exception {
  LibrarySqliteFailure(SqliteException cause)
      : resultCode = cause.resultCode,
        extendedResultCode = cause.extendedResultCode,
        operation = cause.operation;

  final int resultCode;
  final int extendedResultCode;
  final String? operation;

  @override
  String toString() => 'LibrarySqliteFailure($resultCode, $extendedResultCode, $operation)';
}

typedef _Request = (String, List<Object?>);
typedef _ProgressRequest = ({_Request progress});

// Only a failed SELECT leaves rollback to the repository. A failed BEGIN
// follows the ordinary error path and never enters the transaction body.
final class _ProgressReadFailure implements Exception {
  const _ProgressReadFailure(this.cause);
  final Object cause;
}

final class _WorkerHandshake {
  const _WorkerHandshake(this.commands, this.status);
  final SendPort commands;
  final LibrarySchemaStatus status;
}

/// One mailbox and ordered replies. No native objects or application
/// callbacks cross the isolate boundary.
final class SqliteDatabaseIsolate {
  final _events = ReceivePort();
  final _ready = Completer<SendPort>();
  final _pending = Queue<Completer<List<SqlRow>>>();
  final _exited = Completer<void>();
  late final SendPort _commands;
  int _schemaVersion = 0;
  List<String> _deferredReasons = const <String>[];
  String? _snapshotPath;

  SqliteDatabaseIsolate._();

  int get schemaVersion => _schemaVersion;
  List<String> get deferredUpgradeReasons => List.unmodifiable(_deferredReasons);
  String? get preUpgradeSnapshotPath => _snapshotPath;

  static Future<SqliteDatabaseIsolate> open(
    String path, {
    LibrarySchemaFaultPlan? faults,
  }) async {
    if (!p.isAbsolute(path)) throw ArgumentError('Absolute database path required');
    final worker = SqliteDatabaseIsolate._();
    final port = worker._events.sendPort;
    worker._events.listen(worker._receive);
    try {
      await Isolate.spawn(_serve, (port, path, faults), onExit: port, onError: port,
          debugName: 'Vela SQLite');
    } catch (_) {
      worker._events.close();
      rethrow;
    }
    try {
      worker._commands = await worker._ready.future;
      return worker;
    } catch (_) {
      await worker._exited.future;
      rethrow;
    }
  }

  void _receive(dynamic event) {
    if (event is _WorkerHandshake) {
      _schemaVersion = event.status.version;
      _deferredReasons = List.unmodifiable(event.status.deferredReasons);
      _snapshotPath = event.status.snapshotPath;
      _ready.complete(event.commands);
    } else if (event == null || event is List<dynamic> && event is! List<SqlRow>) {
      final error = StateError('SQLite worker exited unexpectedly');
      if (!_ready.isCompleted) _ready.completeError(error);
      while (_pending.isNotEmpty) {
        _pending.removeFirst().completeError(error);
      }
      if (event == null) {
        _events.close();
        _exited.complete();
      }
    } else if (event case (Object error, StackTrace trace)) {
      final target = _ready.isCompleted ? _pending.removeFirst() : _ready;
      target.completeError(error, trace);
    } else {
      _pending.removeFirst().complete(event as List<SqlRow>);
    }
  }

  Future<List<SqlRow>> query(String sql, [List<Object?> args = const []]) =>
      _send((sql, args));

  // Deliver the SELECT outcome inside the caller's rollback guard, after
  // its observer. Only the SQL and bound values travel to the worker.
  Future<List<SqlRow> Function()> beginProgress(ProgressBatch batch) async {
    try {
      final rows = await _send((batch.sql, batch.args), beginProgress: true);
      return () => rows;
    } on _ProgressReadFailure catch (error, trace) {
      return () => Error.throwWithStackTrace(error.cause, trace);
    }
  }

  Future<List<SqlRow>> _send(_Request request, {bool beginProgress = false}) {
    if (_exited.isCompleted) return Future.error(StateError('Worker closed'));
    final reply = Completer<List<SqlRow>>();
    _pending.add(reply);
    _commands.send(beginProgress ? (progress: request) : request);
    return reply.future;
  }

  Future<({int version, List<String> deferredReasons, String? snapshotPath})>
      upgradeSchema() async {
    final rows = await query('upgrade');
    final row = rows.single;
    final version = row['version'] as int;
    final reasons = (jsonDecode(row['deferred_reasons'] as String) as List)
        .cast<String>();
    final snapshotPath = row['snapshot_path'] as String?;
    _schemaVersion = version;
    _deferredReasons = List.unmodifiable(reasons);
    _snapshotPath = snapshotPath ?? _snapshotPath;
    return (
      version: version,
      deferredReasons: _deferredReasons,
      snapshotPath: _snapshotPath,
    );
  }

  Future<void> close() async {
    try {
      await query('close');
    } finally {
      await _exited.future;
    }
  }
}

void _serve((SendPort, String, LibrarySchemaFaultPlan?) init) {
  final (reply, path, faults) = init;
  final requests = ReceivePort();
  void fail(Object error, StackTrace trace, {bool progressRead = false}) {
    final cause = error is SqliteException ? LibrarySqliteFailure(error) : error;
    reply.send((progressRead ? _ProgressReadFailure(cause) : cause, trace));
  }

  late final Database db;
  late final LibrarySchemaStatus status;
  try {
    File(path).parent.createSync(recursive: true);
    db = sqlite3.open(path);
    try {
      // SQLite skips some CHECK constraints on read-only connections. Use
      // the live handle but preserve the WAL if verification aborts opening.
      const noCheckpointOnClose = 1006; // SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE
      db.config.setIntConfig(noCheckpointOnClose, 1);
      // Install the handler before the first schema read. WAL negotiation
      // and SQLITE_LOCKED can bypass it. Retry only a rolled-back startup,
      // on this worker, without scheduling a late open after failure.
      db.execute('PRAGMA busy_timeout = 150');
      for (var attempt = 0; ; attempt++) {
        try {
          verifyLibrary(db);
          status = initializeLibrarySchema(db, faults: faults);
          break;
        } on SqliteException catch (error) {
          if ((error.resultCode != 5 && error.resultCode != 6) ||
              !db.autocommit || attempt >= 3) {
            rethrow;
          }
          sleep(Duration(milliseconds: 20 << attempt));
        }
      }
      db.execute('PRAGMA busy_timeout = 5000');
      db.config.setIntConfig(noCheckpointOnClose, 0);
    } catch (_) {
      db.close();
      rethrow;
    }
  } catch (error, trace) {
    requests.close();
    fail(error, trace);
    return;
  }
  void select(String sql, List<Object?> args) {
    // Some SQLite failures automatically abort a transaction. Never
    // let a queued statement then run as an implicit autocommit.
    if (db.autocommit) throw StateError('No active transaction');
    final rows = db.select(sql, args);
    reply.send([for (final row in rows) Map<String, Object?>.of(row)]);
  }

  reply.send(_WorkerHandshake(requests.sendPort, status));
  requests.listen((Object? request) {
    final (sql, args) = request is _ProgressRequest ? request.progress : request as _Request;
    try {
      if (request is _ProgressRequest) {
        db.execute('BEGIN IMMEDIATE');
        try {
          select(sql, args);
        } catch (error, trace) {
          fail(error, trace, progressRead: true);
        }
        return;
      }
      switch (sql) {
        case 'close':
          requests.close();
          db.close();
        case 'flush':
          db.select('PRAGMA wal_checkpoint(PASSIVE)');
        case 'read':
          db.execute('BEGIN');
          // Establish the WAL snapshot before entering the callback.
          try {
            db.select('SELECT count(*) FROM sqlite_schema');
          } catch (_) {
            if (!db.autocommit) db.execute('ROLLBACK');
            rethrow;
          }
        case 'write':
          db.execute('BEGIN IMMEDIATE');
        case 'rollback':
          if (!db.autocommit) db.execute('ROLLBACK');
        case 'upgrade':
          final updated = initializeLibrarySchema(db);
          reply.send([
            {
              'version': updated.version,
              'deferred_reasons': jsonEncode(updated.deferredReasons),
              'snapshot_path': updated.snapshotPath,
            },
          ]);
          return;
        default:
          select(sql, args);
          return;
      }
      reply.send(const <SqlRow>[]);
    } catch (error, trace) {
      fail(error, trace);
    }
  });
}
