import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_library/local_library.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

void main() {
  test('partial enumeration updates A, preserves B until a complete scan', () async {
    final temp = await Directory.systemTemp.createTemp('vela_partial_scan_');
    addTearDown(() => temp.delete(recursive: true));
    final root = Directory(p.join(temp.path, 'media'))..createSync();
    final repo = await SqliteLibraryRepository.open(
      VelaDataDir.resolve({'LOCALAPPDATA': p.join(temp.path, 'data')}),
    );
    addTearDown(repo.close);
    final scanner = LocalLibraryScanner(repository: repo);
    addTearDown(scanner.dispose);
    final endpoint = MediaSourceEndpoint(
      endpointId: 'partial',
      kind: MediaSourceKind.localFile,
      displayName: 'Local',
      baseUri: Uri.directory(root.path),
      protocol: MediaSourceProtocol.localDirectory,
    );
    final files = [
      for (final title in ['Orchid', 'Willow'])
        File(p.join(root.path, title, '$title - 01.mkv'))
          ..createSync(recursive: true)
          ..writeAsStringSync('old'),
    ];
    final initial = await scanner.scanEndpoint(endpoint);
    expect(initial.completed, isTrue);
    expect(initial.scannedFiles, 2);
    final items = await repo.readCatalogSnapshot((v) => v.sourceItems());
    final keys = {for (final item in items) item.seriesCanonicalId!: item.key};
    expect(keys, hasLength(2));
    final before = await repo.readCatalogSnapshot(
      (v) => v.factsForKeys(keys.values),
    );
    for (final file in files) {
      file.writeAsStringSync('updated');
    }

    // Both children are queued before the first batch. Let its actual order
    // determine A, then take B offline while the worker pauses between batches.
    final slow = LocalLibraryScanner(
      repository: repo,
      batchSize: 1,
      workerBatchDelay: const Duration(milliseconds: 500),
    );
    addTearDown(slow.dispose);
    final first = slow.affectedSeriesStream.first;
    final scan = slow.scanEndpoint(endpoint);
    final a = (await first).single;
    final b = keys.keys.singleWhere((id) => id != a);
    final bFile = files.singleWhere(
      (file) =>
          LocalMediaClassifier.classify(
            filePath: file.path,
            rootPath: root.path,
          ).seriesCanonicalId ==
          b,
    );
    final offline = bFile.parent.renameSync(p.join(temp.path, 'offline'));
    final partial = await scan;
    expect(partial.scannedFiles, 1);
    expect(partial.addedOrUpdatedFiles, 1);
    expect(partial.cancelled, isFalse);
    expect(partial.rootUnavailable, isFalse);
    final after = await repo.readCatalogSnapshot(
      (v) => v.factsForKeys(keys.values),
    );
    expect(after[keys[a]]!.fileSizeBytes, 7);
    expect(after[keys[b]]!.availability, SourceItemAvailability.available);
    expect(after[keys[b]]!.fileSizeBytes, before[keys[b]]!.fileSizeBytes);
    expect(after[keys[b]]!.modifiedAt, before[keys[b]]!.modifiedAt);
    expect(partial.completed, isFalse);
    expect(partial.errorCode, 'subdirectory_unreadable');
    expect(partial.markedMissingFiles, 0);

    offline.renameSync(bFile.parent.path);
    bFile.deleteSync();
    final recovered = await slow.scanEndpoint(endpoint);
    expect(recovered.completed, isTrue);
    expect(recovered.errorCode, isNull);
    expect(recovered.markedMissingFiles, 1);
    final finalFacts = await repo.readCatalogSnapshot(
      (v) => v.factsForKeys(keys.values),
    );
    expect(finalFacts[keys[a]]!.availability, SourceItemAvailability.available);
    expect(finalFacts[keys[b]]!.availability, SourceItemAvailability.missing);
  });
}
