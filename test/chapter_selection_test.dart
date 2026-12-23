import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/pages/comic_details_page/chapter_selection.dart';

void main() {
  testWidgets(
    'other folders require explicit selection, current folder stays locked',
    (tester) async {
      final calls = <List<int>>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChapterSelection(
              titles: const ['saved', 'other', 'new'],
              downloaded: const {0},
              elsewhere: const {1},
              destination: 'Books',
              labels: const {0: '本目录已入库', 1: '其他目录已有'},
              onConfirm: calls.add,
            ),
          ),
        ),
      );
      expect(find.text('本目录已入库'), findsOneWidget);
      await tester.tap(find.text('全选'));
      await tester.pump();
      await tester.tap(find.text('下载选中（1）'));
      expect(calls.single, [2]);
      await tester.tap(find.text('other'));
      await tester.pump();
      await tester.tap(find.text('下载选中（2）'));
      expect(calls.last, [1, 2]);
    },
  );
  testWidgets(
    'select all stays open, excludes locked chapters and allows deselection',
    (tester) async {
      final calls = <List<int>>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChapterSelection(
              titles: const ['01', '02', '03', '04'],
              downloaded: const {1},
              onConfirm: calls.add,
            ),
          ),
        ),
      );
      expect(
        tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull,
      );
      await tester.tap(find.text('04'));
      await tester.pump();
      await tester.tap(find.text('全选'));
      await tester.pump();
      expect(calls, isEmpty);
      expect(find.text('下载选中（3）'), findsOneWidget);
      expect(find.text('已下载'), findsOneWidget);
      await tester.tap(find.text('取消全选'));
      await tester.pump();
      expect(find.text('下载选中（0）'), findsOneWidget);
      await tester.tap(find.text('全选'));
      await tester.pump();
      await tester.tap(find.text('03'));
      await tester.pump();
      expect(calls, isEmpty);
      await tester.tap(find.text('下载选中（2）'));
      await tester.pump();
      expect(calls, [
        [0, 3],
      ]);
    },
  );
}
