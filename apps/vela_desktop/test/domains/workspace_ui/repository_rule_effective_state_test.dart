import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/stream_play/management_index.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/playback.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/view.dart';

Map<String, Object?> _rule(String id) => {
  'id': id,
  'name': 'Same name',
  'baseUrl': 'https://fixture.example.test',
  'enabled': true,
  'useNativePlayer': true,
  'search': {
    'url': 'https://fixture.example.test/search?q={keyword}',
    'list': '//li',
    'name': './/a/text()',
    'result': './/a/@href',
  },
  'detail': {
    'url': 'https://fixture.example.test/detail{detailPath}',
    'name': '//h1/text()',
  },
  'chapter': {
    'url': 'https://fixture.example.test/chapters{detailPath}',
    'list': '//li',
    'name': './/a/text()',
    'result': './/a/@href',
  },
  'play': {
    'url': 'https://fixture.example.test/play{chapterPath}',
    'list': '//source',
    'name': './@label',
    'result': './@src',
  },
};

String _id(String repo, String item) =>
    StreamSourceSnapshotCodec.projectedRepositoryRuleId(
      repositoryId: repo,
      collectionId: 'group',
      itemId: item,
    );

final _a = _id('a', 'one');
final _b = _id('a', 'two');
final _c = _id('b', 'one');
final _direct = StreamSourceSnapshotCodec.projectedDirectRuleId('one');
final _other = StreamSourceSnapshotCodec.projectedDirectRuleId('two');

StreamSourceSnapshotAggregate _fixture({
  List<String> native = const [],
  List<String> repositories = const [],
  bool direct = false,
  bool paused = false,
  bool disabled = false,
  bool revoked = false,
}) {
  StreamSourceItem item(String id) => importDirectSourceRule(
    StreamSourceCollectionSnapshot.empty(),
    itemId: id,
    ruleJson: jsonEncode(_rule(id)),
  ).directItems.single;
  return StreamSourceSnapshotAggregate(
    ruleBinding: StreamRuleBindingSnapshot.parseMap({
      'rules': [
        for (final id in native)
          {
            'document': {'rule': _rule(id)},
          },
      ],
    }),
    collection: StreamSourceCollectionSnapshot(
      directItems: direct ? [item('one'), item('two')] : [],
      repositories: [
        for (final repo in repositories)
          StreamSourceRepository(
            repositoryId: repo,
            name: 'Same repo',
            kind: StreamSourceRepositoryKind.k1Index,
            enabled: !disabled,
            detached: false,
            updatesStopped: false,
            collections: [
              StreamSourceCollection(
                collectionId: 'group',
                name: 'Same group',
                paused: paused,
                items: [
                  if (revoked)
                    item('one').copyWith(safety: StreamSourceItemSafety.revoked)
                  else
                    item('one'),
                  if (repo == 'a') item('two'),
                ],
              ),
            ],
          ),
      ],
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SqliteLibraryRepository repo;
  late VelaDataDir profile;
  late StreamPlaybackState state;
  late StreamSourceSnapshotBinding binding;
  void rebuildWorkspace() {
    state =
        StreamWorkspace(repositoryResolver: () async => repo)
                .createElement()
                .state
            as StreamPlaybackState;
    binding = state.snapshotBinding!;
  }

  late StreamRuleBindingController editor;
  late List<List<String>> notices;

  Future<void> load() async {
    editor = await StreamRuleBindingController.load(
      readSnapshot: state.readRuleSnapshotString,
      writeSnapshot: state.writeRuleSnapshotString,
      onEnabledSourcesChanged: (sources) =>
          notices.add(sources.map((s) => s.ruleId).toList()),
    );
    expect(editor.errorMessage, isNull);
  }

  Future<void> install(StreamSourceSnapshotAggregate input) async {
    final root = await Directory.systemTemp.createTemp('rule-owner-');
    profile = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    repo = await SqliteLibraryRepository.open(profile);
    rebuildWorkspace();
    notices = [];
    addTearDown(() async {
      binding.cache.dispose();
      await repo.close();
      await root.delete(recursive: true);
    });
    final saved = await binding.confirm(binding.previewFrom(null, input));
    expect(saved.outcome, StreamRuleSnapshotSaveOutcome.added);
    await load();
    addTearDown(() => editor.dispose());
  }

  void selected(List<String> expected) {
    expect(
      state.stableRules(editor.snapshot).map((r) => r.document.id),
      expected,
    );
  }

  Future<void> verify(List<String> expected) async {
    selected(expected);
    editor.dispose();
    await load();
    selected(expected);
    editor.dispose();
    binding.cache.dispose();
    await repo.close();
    repo = await SqliteLibraryRepository.open(profile);
    rebuildWorkspace();
    await load();
    selected(expected);
  }

  test(
    'local enable, order and delete survive reconstruction and reopen',
    () async {
      await install(_fixture(native: ['local', 'second']));
      selected(['local', 'second']);
      expect(await editor.moveRule(1, 0), isTrue);
      expect(await editor.setRuleEnabled('local', false), isTrue);
      await verify(['second']);
      expect(await editor.setRuleEnabled('local', true), isTrue);
      await verify(['second', 'local']);
      expect(await editor.deleteRule('second'), isTrue);
      await verify(['local']);
    },
  );

  test(
    'native document shaped like a projection remains a native document',
    () async {
      const id = 'srcp_0123456789abcdef01234567';
      await install(_fixture(native: [id]));
      selected([id]);
      expect(await editor.setRuleEnabled(id, false), isTrue);
      await verify([]);
      expect(editor.snapshot.rules.single.ruleId, id);
    },
  );

  test(
    'repository order and toggle persist to the exact installed item',
    () async {
      await install(_fixture(repositories: ['a']));
      selected([_a, _b]);
      expect(await editor.moveRule(1, 0), isTrue);
      await verify([_b, _a]);
      expect(await editor.setRuleEnabled(_b, false), isTrue);
      expect(notices, [
        [_b, _a],
        [_a],
      ]);
      await verify([_a]);
      final snapshot = (await binding.read())!.aggregate.collection;
      expect(
        snapshot.collectionOrNull('a', 'group')!.itemOrNull('two')!.enabled,
        isFalse,
      );
      expect(await editor.setRuleEnabled(_b, true), isTrue);
      await verify([_b, _a]);
    },
  );

  test(
    'same names and repeated item ids do not cross owner boundaries',
    () async {
      await install(
        _fixture(native: ['one'], repositories: ['a', 'b'], direct: true),
      );
      selected(['one', _a, _b, _c, _direct, _other]);
      expect(await editor.moveRule(0, 1), isFalse);
      expect(await editor.moveRule(2, 3), isFalse);
      expect(await editor.moveRule(3, 4), isFalse);
      expect(await editor.setRuleEnabled(_c, false), isTrue);
      await verify(['one', _a, _b, _direct, _other]);
      expect(await editor.setRuleEnabled(_direct, false), isTrue);
      await verify(['one', _a, _b, _other]);
    },
  );

  test(
    'repository delete directs to owner without writing or notifying',
    () async {
      await install(_fixture(repositories: ['a']));
      final before = (await binding.read())!.snapshotId;
      expect(await editor.deleteRule(_a), isFalse);
      expect(editor.errorMessage, contains('仓库'));
      expect((await binding.read())!.snapshotId, before);
      expect(notices, isEmpty);
      await verify([_a, _b]);
    },
  );

  test(
    'direct items persist toggle, priority and explicit single removal',
    () async {
      await install(_fixture(direct: true));
      selected([_direct, _other]);
      expect(await editor.moveRule(1, 0), isTrue);
      await verify([_other, _direct]);
      expect(await editor.setRuleEnabled(_direct, false), isTrue);
      await verify([_other]);
      expect(await editor.setRuleEnabled(_direct, true), isTrue);
      await verify([_other, _direct]);
      expect(await editor.deleteRule(_other), isTrue);
      await verify([_direct]);
      expect(
        (await binding.read())!.aggregate.collection.directItems.single.itemId,
        'one',
      );
    },
  );

  for (final reason in ['paused', 'disabled', 'revoked']) {
    test('$reason owner cannot be enabled from its projection', () async {
      await install(
        _fixture(
          repositories: ['b'],
          paused: reason == 'paused',
          disabled: reason == 'disabled',
          revoked: reason == 'revoked',
        ),
      );
      selected([]);
      final before = (await binding.read())!.snapshotId;
      expect(await editor.setRuleEnabled(_c, true), isFalse);
      expect(editor.errorMessage, contains('仓库'));
      expect((await binding.read())!.snapshotId, before);
      expect(notices, isEmpty);
      await verify([]);
    });
  }

  test(
    'failed delete and late editor request preserve the durable winner',
    () async {
      await install(_fixture(native: ['local'], repositories: ['a']));
      final before = (await binding.read())!.snapshotId;
      final gate = Completer<void>();
      final stale = await StreamRuleBindingController.load(
        readSnapshot: binding.readRuleSnapshot,
        writeSnapshot: (raw) async {
          await gate.future;
          return binding.writeRuleSnapshot(raw);
        },
      );
      addTearDown(stale.dispose);
      final delete = stale.deleteRule('local');
      expect(stale.isSaving, isTrue);
      expect(await editor.setRuleEnabled(_a, false), isTrue);
      final after = (await binding.read())!.snapshotId;
      expect(after, isNot(before));
      gate.complete();
      expect(await delete, isFalse);
      expect(stale.errorMessage, isNotNull);
      expect(stale.isSaving, isFalse);
      expect(stale.snapshot.rules.first.ruleId, 'local');
      expect((await binding.read())!.snapshotId, after);
      await verify(['local', _b]);
    },
  );
}
