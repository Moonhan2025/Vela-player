import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:crypto/crypto.dart';

import '../../media/stream_rule_import.dart';
import '../../media/stream_source_collection.dart';
import 'stream_rule_binding.dart';
import 'stream_source_snapshot_binding.dart';

typedef RuleSnapshotResult = ({
  StreamSourceSnapshotAggregate aggregate,
  StreamRuleBindingSnapshot top,
  String encoded,
  String structureDigest,
});
typedef _Entries = Map<String, StreamRuleImportBatch>;
typedef _Key = ({
  String scope,
  String id,
  String version,
  String digest,
  String bindingSchema,
  String sourceSchema,
  String collectionSchema,
  int revision,
  bool stored,
});
const _parserRevision = 1;
String _digest(String text) => sha256.convert(utf8.encode(text)).toString();

// This zone exists only during synchronous parsing inside the worker.
final class _Compilation {
  _Compilation(this.entries);
  final _Entries entries;
  final used = <String>{};
  int misses = 0;
}

StreamRuleImportBatch importSnapshotRule(
  Map<Object?, Object?> payload, {
  bool persisted = false,
}) {
  final state = Zone.current[#velaSnapshotCompilation] as _Compilation?;
  StreamRuleImportBatch compile() => persisted
      ? const StreamRuleImporter().importPersisted(
          Map<String, Object?>.from(payload),
        )
      : const StreamRuleImporter().importPayload(payload);
  if (state == null) return compile();
  final key = '$_parserRevision:$persisted:${_digest(jsonEncode(payload))}';
  state.used.add(key);
  final hit = state.entries.remove(key);
  if (hit == null) state.misses++;
  final batch = hit ?? compile();
  if (batch.entries.length != 1 ||
      batch.entries.single.compiled == null ||
      batch.entries.single.rule == null) {
    return batch;
  }
  state.entries[key] = batch;
  if (state.entries.length > 128) {
    state.entries.remove(state.entries.keys.first);
  }
  return batch;
}

typedef _Output = ({RuleSnapshotResult result, _Entries entries, int misses});
Future<_Output> _run(
  String? raw,
  Map<String, Object?>? stored,
  _Entries previous,
) => Isolate.run(() => _parse(raw, stored, previous));
_Output _parse(String? raw, Map<String, Object?>? stored, _Entries previous) {
  final state = _Compilation(previous);
  return runZoned(() {
    Object? decoded = stored;
    if (raw != null) {
      try {
        decoded = jsonDecode(raw);
      } on FormatException {
        decoded = null;
      }
    }
    final map = decoded is Map
        ? Map<String, Object?>.from(decoded)
        : <String, Object?>{};
    final aggregate = StreamSourceSnapshotCodec.decodeMap(map);
    // Database reads always regenerate projection after applying current permissions.
    final projected = stored == null
        ? map
        : StreamSourceSnapshotCodec.encodeMap(aggregate);
    final top = stored == null && map['sourceSnapshot'] is! Map
        ? aggregate.ruleBinding
        : StreamRuleBindingSnapshot.parseMap(projected);
    previous.removeWhere((k, v) => !state.used.contains(k));
    return (
      result: (
        aggregate: aggregate,
        top: top,
        structureDigest: ruleStructureDigest(top),
        encoded: raw ?? jsonEncode(projected),
      ),
      entries: previous,
      misses: state.misses,
    );
  }, zoneValues: {#velaSnapshotCompilation: state});
}

final class RuleSnapshotCache {
  final _snapshots = <_Key, RuleSnapshotResult>{};
  final _pending = <_Key, Future<RuleSnapshotResult>>{};
  _Entries _entries = {};
  int _generation = 0;
  int _epoch = 0;
  void clear() {
    _epoch++;
    _entries.clear();
    _snapshots.clear();
    _pending.clear();
  }

  bool _disposed = false;
  int compilations = 0;
  RuleSnapshotResult? lookup(String raw) {
    for (final entry in _snapshots.entries) {
      if (entry.key.scope == kStreamSourceSnapshotScopeKey &&
          entry.value.encoded == raw) {
        return entry.value;
      }
    }
    return null;
  }

  Future<RuleSnapshotResult> load(
    String? raw, {
    bool virtualTime = false,
    Map<String, Object?>? stored,
    String scope = kStreamSourceSnapshotScopeKey,
    String id = '',
    String version = '',
  }) {
    if (_disposed) throw StateError('Snapshot cache disposed');
    final key = (
      scope: scope,
      id: id,
      version: version,
      digest: _digest(raw ?? jsonEncode(stored)),
      bindingSchema: streamRuleBindingSnapshotSchema,
      sourceSchema: kStreamSourceSnapshotSchema,
      collectionSchema: streamSourceCollectionSchema,
      revision: _parserRevision,
      stored: stored != null,
    );
    final hit = _snapshots.remove(key);
    if (hit != null) {
      _snapshots[key] = hit;
      return Future.value(hit);
    }
    return _pending.putIfAbsent(key, () {
      final generation = ++_generation;
      final epoch = _epoch;
      Future<_Output>? job;
      // Fake-time widget pumps cannot service isolate ports. Production always
      // dispatches the exact same parser via Isolate.run.
      assert(() {
        if (virtualTime) {
          job = Future.sync(() => _parse(raw, stored, Map.of(_entries)));
        }
        return true;
      }());
      return (job ?? _run(raw, stored, Map.of(_entries)))
          .then((value) {
            if (!_disposed && epoch == _epoch) {
              compilations += value.misses;
              if (generation == _generation) _entries = value.entries;
              _snapshots[key] = value.result;
              if (_snapshots.length > 2) {
                _snapshots.remove(_snapshots.keys.first);
              }
            }
            return value.result;
          })
          .whenComplete(() {
            if (epoch == _epoch) _pending.remove(key);
          });
    });
  }

  void dispose() {
    _disposed = true;
    clear();
  }
}
