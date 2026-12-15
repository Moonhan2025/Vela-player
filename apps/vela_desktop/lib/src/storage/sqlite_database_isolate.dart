import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'vela_sqlite_schema.dart';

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

typedef SqlRow = Map<String, Object?>;
typedef _Request = (String, List<Object?>);

/// One mailbox and ordered replies. No native objects or application
/// callbacks cross the isolate boundary.
final class SqliteDatabaseIsolate {
  final _events = ReceivePort();
  final _ready = Completer<SendPort>();
  final _pending = Queue<Completer<List<SqlRow>>>();
  final _exited = Completer<void>();
  late final SendPort _commands;

  SqliteDatabaseIsolate._();

  static Future<SqliteDatabaseIsolate> open(String path) async {
    if (!p.isAbsolute(path)) throw ArgumentError('Absolute database path required');
    final worker = SqliteDatabaseIsolate._();
    final port = worker._events.sendPort;
    worker._events.listen(worker._receive);
    try {
      await Isolate.spawn(_serve, (port, path), onExit: port, onError: port,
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
    if (event == null || event is List<dynamic> && event is! List<SqlRow>) {
      final error = StateError('SQLite worker exited unexpectedly');
      if (!_ready.isCompleted) _ready.completeError(error);
      while (_pending.isNotEmpty) {
        _pending.removeFirst().completeError(error);
      }
      if (event == null) {
        _events.close();
        _exited.complete();
      }
    } else if (event is SendPort) {
      _ready.complete(event);
    } else if (event case (Object error, StackTrace trace)) {
      final target = _ready.isCompleted ? _pending.removeFirst() : _ready;
      target.completeError(error, trace);
    } else {
      _pending.removeFirst().complete(event as List<SqlRow>);
    }
  }

  Future<List<SqlRow>> query(String sql, [List<Object?> args = const []]) {
    if (_exited.isCompleted) return Future.error(StateError('Worker closed'));
    final reply = Completer<List<SqlRow>>();
    _pending.add(reply);
    _commands.send((sql, args));
    return reply.future;
  }

  Future<void> close() async {
    try {
      await query('close');
    } finally {
      await _exited.future;
    }
  }
}

void _serve((SendPort, String) init) {
  final (reply, path) = init;
  final requests = ReceivePort();
  void fail(Object error, StackTrace trace) {
    reply.send((error is SqliteException ? LibrarySqliteFailure(error) : error, trace));
  }

  late final Database db;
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
          initializeLibrarySchema(db);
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
  reply.send(requests.sendPort);
  requests.cast<_Request>().listen((request) {
    final (sql, args) = request;
    try {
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
        default:
          // Some SQLite failures automatically abort a transaction. Never
          // let a queued statement then run as an implicit autocommit.
          if (db.autocommit) throw StateError('No active transaction');
          final rows = db.select(sql, args);
          reply.send([for (final row in rows) Map<String, Object?>.of(row)]);
          return;
      }
      reply.send(const <SqlRow>[]);
    } catch (error, trace) {
      fail(error, trace);
    }
  });
}
