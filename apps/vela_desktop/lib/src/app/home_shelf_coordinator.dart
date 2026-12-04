import 'package:vela_core/vela_core.dart';

import '../media/local_file_media_source_provider.dart';

/// Exposes the existing local history and resume path to the home landing view.
class LocalHomeShelfCoordinator
    implements HomeShelfCoordinator<RecentWatchEntry> {
  const LocalHomeShelfCoordinator({
    required this._historyStore,
    required this._openEntry,
    required this._onChanged,
  });

  final LocalWatchHistoryStore _historyStore;
  final Future<void> Function(RecentWatchEntry) _openEntry;
  final void Function() _onChanged;

  @override
  List<RecentWatchEntry> get entries => _historyStore.seriesEntries;

  @override
  Future<void> open(RecentWatchEntry entry) => _openEntry(entry);

  @override
  Future<void> remove(String locator) async {
    await _historyStore.remove(locator);
    _onChanged();
  }
}
