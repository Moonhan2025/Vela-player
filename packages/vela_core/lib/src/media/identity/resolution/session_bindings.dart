import '../../manual_bangumi_series_binding.dart';

import '../model.dart';
import '../retrieval/retrieval.dart' show titleKey;

typedef _Choice = ({Subject subject, String? ruleId});

// Only the engine's immutable snapshot may bypass another content comparison.
void refreshSnapshot(SessionBindings memory, List<Subject> snapshot) {
  if (identical(memory._snapshot, snapshot)) return;
  memory.refresh(snapshot);
  memory._snapshot = snapshot;
}

bool _sameMap<K, V>(Map<K, V> a, Map<K, V> b) =>
    a.length == b.length && a.entries.every((e) => b[e.key] == e.value);

// A provider may correct a chapter or revoke trust without bumping version.
bool _same(Subject? a, Subject b) {
  if (identical(a, b)) return true;
  if (a == null ||
      a.id != b.id ||
      a.version != b.version ||
      a.series != b.series ||
      a.franchise != b.franchise ||
      a.title != b.title ||
      a.edition != b.edition ||
      a.season != b.season ||
      a.cour != b.cour ||
      a.kind != b.kind ||
      a.year != b.year ||
      a.endYear != b.endYear ||
      a.finalSeason != b.finalSeason ||
      a.sequel != b.sequel ||
      a.count != b.count ||
      a.complete != b.complete ||
      a.trusted != b.trusted ||
      a.stale != b.stale ||
      !_sameMap(a.ids, b.ids) ||
      !_sameMap(a.anchors, b.anchors) ||
      a.aliases.length != b.aliases.length ||
      a.chapters.length != b.chapters.length) {
    return false;
  }
  for (final (i, name) in a.aliases.indexed) {
    if (name != b.aliases[i]) return false;
  }
  for (final (i, c) in a.chapters.indexed) {
    final d = b.chapters[i];
    if (c.id != d.id ||
        c.number != d.number ||
        c.absolute != d.absolute ||
        c.order != d.order ||
        c.durationSeconds != d.durationSeconds ||
        !_sameMap(c.ids, d.ids) ||
        !_sameMap(c.numbers, d.numbers)) {
      return false;
    }
  }
  return true;
}

String sessionScope(Query query, Parsed parsed) {
  final folder = ManualBangumiSeriesBinding.buildScopeKey(
    seriesFolderKey: query.folder,
  );
  // The core store removes punctuation from title scopes. Use the same
  // title distinctions as retrieval here, including C# versus C.
  final title = titleKey(parsed.title);
  final item = title.isEmpty
      ? ManualBangumiSeriesBinding.buildScopeKey(
          fallbackLocatorKey: query.input,
        )
      : 'title:$title';
  return item.isEmpty || folder.isEmpty ? item : '$folder/$item';
}

/// Ephemeral projection of user choices. Never writes the library journal.
/// A scope includes BOTH folder and title, so a mixed download folder does
/// not become a series. Without a title, only the individual item is in scope.
final class SessionBindings {
  final _choices = <String, List<_Choice>>{};
  Map<String, Subject>? _versions;
  List<Subject>? _snapshot;
  int _revision = 0;

  /// Include this in any decision cache key alongside the complete query
  /// and catalogue version. One-shot overrides bypass shared cache reads/writes.
  int get revision => _revision;

  void bind(String scope, Subject subject, {String? ruleId}) {
    if (scope.trim().isEmpty) throw ArgumentError('A binding needs a scope');
    _checkCurrent(subject);
    (_choices[scope] ??= []).add((subject: subject, ruleId: ruleId));
    _revision++;
  }

  /// Pass the result as Query.manualId so all structural checks still run.
  /// The override lives in this call only, even if resolution later fails.
  String? lookup(String scope, {Subject? once}) {
    if (once != null) {
      _checkCurrent(once);
      return once.id;
    }
    return _choices[scope]?.last.subject.id;
  }

  void undo(String scope) {
    final history = _choices[scope];
    if (history == null) return;
    history.removeLast();
    if (history.isEmpty) _choices.remove(scope);
    _revision++;
  }

  void removeRule(String ruleId) {
    _prune((choice) => choice.ruleId == ruleId);
    _revision++;
  }

  /// Feed a complete snapshot whenever the catalogue changes. Retire obsolete
  /// choices even below the active one so undo cannot resurrect old versions.
  void refresh(Iterable<Subject> subjects) {
    final versions = <String, Subject>{};
    for (final subject in subjects) {
      if (versions.containsKey(subject.id)) {
        throw ArgumentError('Duplicate subject id');
      }
      versions[subject.id] = subject;
    }
    _snapshot = null;
    final previous = _versions;
    if (previous != null &&
        previous.length == versions.length &&
        versions.entries.every(
          (item) => _same(previous[item.key], item.value),
        )) {
      return;
    }
    _versions = versions;
    _prune((choice) => !_same(versions[choice.subject.id], choice.subject));
    _revision++;
  }

  void _checkCurrent(Subject subject) {
    if (subject.stale ||
        (_versions != null && !_same(_versions![subject.id], subject))) {
      throw StateError('Retired subject version');
    }
  }

  void _prune(bool Function(_Choice) retired) {
    _choices.removeWhere((_, history) {
      history.removeWhere(retired);
      return history.isEmpty;
    });
  }
}
