import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/config/vela_profile_backup_service.dart';
import 'package:vela_desktop/src/ui/control_center/general_update_pane.dart';

void main() {
  testWidgets('import requires confirmation and reports when reload is needed', (
    tester,
  ) async {
    var imports = 0;
    final pending = Completer<VelaProfileTransferResult>();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: GeneralUpdatePane(
        onExportProfile: () async => null,
        onImportProfile: () {
          imports++;
          return pending.future;
        },
      )),
    ));
    final importButton = find.text('导入配置');
    await tester.tap(importButton);
    await tester.pumpAndSettle();
    expect(imports, 0);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(imports, 0);

    await tester.tap(importButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认导入'));
    await tester.pumpAndSettle();
    expect(imports, 1);
    expect(tester.widget<OutlinedButton>(
      find.widgetWithText(OutlinedButton, '导入配置'),
    ).onPressed, isNull);

    pending.complete(const VelaProfileTransferResult(
      success: true,
      message: '已恢复配置',
      needsReload: true,
    ));
    await tester.pumpAndSettle();
    expect(find.textContaining('已恢复配置'), findsOneWidget);
    expect(find.textContaining('重启'), findsOneWidget);
  });
}
