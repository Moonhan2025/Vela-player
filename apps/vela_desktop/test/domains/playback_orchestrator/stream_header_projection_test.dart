import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/media/stream_source_collection.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/watch_commits.dart' as playback;

import '../../stream_k1_v112_test.dart' show rule;

void main() {
  for (final header in ['X-Webview-Version', 'X-WebView-Version', 'X-Client-Webview']) {
    test('direct rule with $header projects through verified playback and SQLite', () async {
      final root = await Directory.systemTemp.createTemp();
      final repo = await SqliteLibraryRepository.open(VelaDataDir.resolve({'LOCALAPPDATA': root.path}));
      final binding = StreamSourceSnapshotBinding(repositoryResolver: () async => repo);
      addTearDown(() async {
        binding.cache.dispose();
        await repo.close();
        await root.delete(recursive: true);
      });
      final empty = StreamSourceSnapshotAggregate.empty();
      final collection = importDirectSourceRule(
        empty.collection,
        ruleJson: jsonEncode({
          ...rule(),
          'useWebview': false,
          'headers': {'X-Client': 'desktop', header: 'v2'},
        }),
        itemId: 'fixture',
      );
      await binding.confirm(binding.previewFrom(null, empty.copyWith(collection: collection)));
      final row = (await binding.read())!.top!.rules.single;
      expect(row.document.payload['headers'], {'X-Client': 'desktop', header: 'v2'});
      final writer = playback.StreamSourceSnapshotBinding(
        repositoryResolver: () async => repo,
        clock: DateTime.now,
      );
      final now = DateTime.utc(2026);
      expect(
        await writer.recordVerifiedPlayback(
          ruleId: row.document.id,
          ruleVersion: row.document.version,
          playedAt: now,
        ),
        isTrue,
      );
      expect((await binding.read())!.top!.recentFor(row.document), now);
    });
  }
}
