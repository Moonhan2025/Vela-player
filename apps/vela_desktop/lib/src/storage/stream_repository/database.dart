import 'package:vela_core/vela_core.dart';

import '../sqlite_database_isolate.dart';

// Stream storage stays in the existing v4 library database. Every write goes
// through the host repository queue and transaction wrapper so the shared
// writer lock and rollback semantics stay single-sourced.

typedef StreamSqlSession = ({
  Future<List<SqlRow>> Function(String sql, [List<Object?> args]) query,
  Future<
    ({IdentityResolutionEngine engine, Set<String> manual, Set<String> titles})
  >
  Function()
  matchGuard,
});

typedef RunStreamSql = Future<T> Function<T>(
  Future<T> Function(StreamSqlSession session) action,
);

final class StreamDatabase {
  const StreamDatabase({
    required this.read,
    required this.write,
    required this.stamp,
    required this.time,
  });

  final RunStreamSql read;
  final RunStreamSql write;
  final String? Function(DateTime?) stamp;
  final DateTime Function(Object?) time;
}
