import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/index.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/control_center_widgets.dart';
import 'package:vela_desktop/src/ui/control_center/network_settings_pane.dart';

// Exercise the real cache's lock failure path without touching the user cache.
class _CacheDirectory extends Fake implements Directory {
  int statsReads = 0;
  late final lock = Completer<Directory>();

  @override
  String get path => 'test-discovery-cache';
  @override
  Directory get absolute => this;
  @override
  Future<bool> exists() async {
    statsReads++;
    return false;
  }

  @override
  Future<Directory> create({bool recursive = false}) => lock.future;
}

void main() {
  const actions = {
    'network-clear-cache': '发现页本地缓存未完全清除，请重试',
    'custom-proxy-apply': '自定义代理已生效',
    'bangumi-custom-url-apply': 'Bangumi 数据源已更新',
    'bangumi-custom-url-reset': '已恢复 Bangumi 官方源',
    'bangumi-source-official': '已恢复 Bangumi 官方源',
    '保存访问加速设置': '访问加速设置已保存',
  };
  for (final entry in actions.entries) {
    for (final leave in [true, false]) {
      testWidgets('${entry.key} leaves=$leave', (tester) async {
        final directory = _CacheDirectory();
        final cache = BangumiDiscoveryCache(directory: directory);
        final store = VelaNetworkSettingsStore(
          persistToDisk: false,
          initial: VelaNetworkSettings.defaults.copyWith(
            proxyMode: VelaProxyMode.custom,
            customProxyUrl: 'http://example.invalid:8080',
            bangumiBaseUrl: 'https://example.org',
            bangumiAutoFallback: false,
          ),
        );
        addTearDown(store.dispose);
        final toasts = <String>[];
        await tester.pumpWidget(
          MaterialApp(
            home: VelaAppearanceScope(
              tokens: VelaVisualTokens.fromPreferences(
                AppearancePreferences.defaults,
              ),
              child: Scaffold(
                body: NetworkSettingsPane(
                  settingsStore: store,
                  discoveryCache: cache,
                  onToast: toasts.add,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(directory.statsReads, 1);
        final target = find.byKey(ValueKey(entry.key));
        final action = switch (entry.key) {
          '保存访问加速设置' =>
            tester
                .widget<FilledButton>(
                  find.widgetWithText(FilledButton, entry.key),
                )
                .onPressed!,
          'bangumi-source-official' => tester.widget<InkWell>(target).onTap!,
          _ => tester.widget<ControlCenterActionButton>(target).onPressed!,
        };

        // Hold continuations of the in-memory store's asynchronous save until
        // after the old pane is gone. The binding pumps in its normal zone.
        final pending = <VoidCallback>[];
        final errors = <Object>[];
        var paused = true;
        final clearing = entry.key == 'network-clear-cache';
        runZonedGuarded(
          () => IOOverrides.runZoned(action, createDirectory: (_) => directory),
          (error, stack) => errors.add(error),
          zoneSpecification: ZoneSpecification(
            scheduleMicrotask: (self, parent, zone, callback) {
              if (paused) {
                pending.add(() => parent.scheduleMicrotask(zone, callback));
              } else {
                parent.scheduleMicrotask(zone, callback);
              }
            },
          ),
        );
        expect(pending, isNotEmpty);
        expect(toasts, isEmpty);
        if (leave) {
          final state = tester.state(find.byType(NetworkSettingsPane));
          await tester.pumpWidget(const SizedBox.shrink());
          expect(state.mounted, isFalse);
          expect(toasts, isEmpty);
        }
        paused = false;
        for (final resume in pending) {
          resume();
        }
        await tester.pump();
        if (clearing) {
          directory.lock.completeError(
            const FileSystemException('lock failed'),
          );
          await tester.pump();
          expect(cache.clearFailures, 1);
        }
        expect(errors, isEmpty);
        expect(tester.takeException(), isNull);
        expect(toasts, leave ? isEmpty : equals([entry.value]));
        expect(directory.statsReads, clearing && !leave ? 2 : 1);
      });
    }
  }
}
