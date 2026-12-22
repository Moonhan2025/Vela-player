// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

void main() {
  for (final state in ['正在查找关联系列…','暂无关联系列','关联系列加载失败，请刷新重试']) {
    testWidgets('relation state $state leaves other tabs functional', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200,1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: WorkDetailView(
        model:WorkDetailViewModel(workId:'w',title:'作品',
          relatedLoading:state.startsWith('正在'),relatedFailed:state.contains('失败')))));
      await tester.tap(find.text('关联系列'));
      await tester.pumpAndSettle();
      expect(find.text(state),findsOneWidget);
      await tester.tap(find.text('选集'));
      await tester.pumpAndSettle();
      expect(find.text(state),findsNothing);
    });
  }
  testWidgets('relations preserve chapters and open selected subject', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1200,1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    int? opened;
    final model = WorkDetailViewModel(workId:'a', title:'甲', relatedGroups: const {
      '主线':[BangumiSubjectCandidate(id:2,name:'乙',nameCn:'乙篇')],
    });
    await tester.pumpWidget(MaterialApp(home: WorkDetailView(
      model:model.withSeasons(model.seasons), onOpenRelatedSubject:(s)=>opened=s.id)));
    expect(find.text('乙篇'), findsNothing);
    await tester.tap(find.text('关联系列'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('乙篇'));
    expect(opened, 2);
  });
}
