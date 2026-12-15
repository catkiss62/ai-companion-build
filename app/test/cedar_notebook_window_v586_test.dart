import 'package:ai_companion_localfirst/core/mcp/cedar_game_arrangements.dart';
import 'package:ai_companion_localfirst/features/cedar/game_notebook.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

CedarGameNote sample(
  String body, {
  String game = 'arcade',
  String title = '街机厅',
  String state = 'ongoing',
  String kind = 'arrangement',
  bool global = false,
}) => CedarGameNote({
  'id': body,
  'state': state,
  'text': body,
  'lifetime': global ? 'persistent' : 'once',
  'metadata': {
    'scope_id': global ? 'cedar_hall_preference_v1' : 'save-$game',
    'scope': {'title': title, 'game': game, 'slot': '1'},
    'kind': kind,
    'formed_at': 100,
  },
});

class NotebookFixture extends Fake implements CedarGameArrangementStore {
  int reads = 0, isolated = 0;
  bool fail = false, allowDelete = true;
  final rows = <CedarGameNote>[];
  @override
  Future<({List<CedarGameNote> notes, int isolatedCount})> notebookSnapshot({
    bool includeArchived = false,
  }) async {
    reads++;
    if (fail) throw StateError('unavailable');
    return (
      notes: rows
          .where((n) => includeArchived || n.factState == 'ongoing')
          .toList(),
      isolatedCount: isolated,
    );
  }

  @override
  Future<bool> deleteSnapshot(CedarGameNote item) async =>
      allowDelete && rows.remove(item);
}

void main() {
  Future<void> show(
    WidgetTester tester,
    NotebookFixture store, {
    bool sheet = false,
    String viewing = 'arcade',
  }) async {
    final panel = GameNotebook(
      store: store,
      inSheet: sheet,
      viewingGame: viewing,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 270,
              height: 540,
              child: sheet ? panel : SingleChildScrollView(child: panel),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'compact window groups hall, viewed game and other games, independently from archive',
    (tester) async {
      final data = NotebookFixture()
        ..rows.addAll([
          sample('继续探底', game: 'fish', title: '钓鱼', kind: 'impression'),
          sample('查额度'),
          sample('经常试试别的游戏', global: true),
          sample('净赢才计入兑奖', kind: 'experience'),
          sample('已查余额', state: 'completed'),
        ]);
      await show(tester, data);
      expect(find.text('游戏记事本（4）'), findsOneWidget);
      expect(find.text('查额度'), findsNothing);
      await tester.tap(find.text('游戏记事本（4）'));
      await tester.pumpAndSettle();
      expect(find.text('长期偏好'), findsOneWidget);
      expect(find.text('待办'), findsOneWidget);
      expect(find.text('经验'), findsOneWidget);
      expect(find.text('继续探底'), findsNothing);
      expect(
        tester.getTopLeft(find.text('游戏厅通用（1）')).dy,
        lessThan(tester.getTopLeft(find.text('街机厅（2）')).dy),
      );
      final count = data.reads;
      await show(tester, data);
      expect(data.reads, count);
      await tester.ensureVisible(find.text('钓鱼（1）'));
      await tester.tap(find.text('钓鱼（1）'));
      await tester.pumpAndSettle();
      expect(find.text('印象'), findsOneWidget);
      await tester.ensureVisible(find.text('查看已归档（1）'));
      await tester.tap(find.text('查看已归档（1）'));
      await tester.pumpAndSettle();
      expect(find.text('已查余额'), findsOneWidget);
      expect(find.text('已完成'), findsOneWidget);
      expect(find.text('查额度'), findsNothing);
      await tester.ensureVisible(find.text('返回当前笔记'));
      await tester.tap(find.text('返回当前笔记'));
      await tester.pumpAndSettle();
      expect(find.text('查额度'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('deleting requires confirmation and respects changed snapshot', (
    tester,
  ) async {
    final data = NotebookFixture()..rows.add(sample('保留当前进度'));
    await show(tester, data, sheet: true);
    Future<void> dialog(String label) async {
      await tester.tap(find.byTooltip('删除笔记'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }

    await dialog('取消');
    expect(data.rows, hasLength(1));
    data.allowDelete = false;
    await dialog('删除');
    expect(find.textContaining('笔记已变化'), findsOneWidget);
    expect(data.rows, hasLength(1));
    data.allowDelete = true;
    await dialog('删除');
    expect(data.rows, isEmpty);
    expect(find.textContaining('还没有笔记'), findsOneWidget);
    expect(find.text('游戏记事本（0）'), findsOneWidget);
  });

  testWidgets(
    'unavailable, isolated, and genuinely empty have distinct states',
    (tester) async {
      final data = NotebookFixture()..fail = true;
      await show(tester, data, sheet: true);
      data
        ..fail = false
        ..isolated = 2;
      await tester.tap(find.textContaining('点此重试'));
      await tester.pumpAndSettle();
      expect(find.textContaining('2 条旧笔记暂未采用'), findsOneWidget);
      expect(find.textContaining('还没有笔记'), findsNothing);
      expect(find.byTooltip('删除笔记'), findsNothing);
    },
  );
}
