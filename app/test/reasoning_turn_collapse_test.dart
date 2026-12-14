import 'package:ai_companion_localfirst/widgets/reasoning_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'accepted message folds every old panel and leaves streaming and other scopes alone',
    (tester) async {
      Future<void> draw(int n) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: Column(
                  children: [
                    for (final name in ['上一轮', '更早一轮', '当前流式', '其他页面'])
                      ReasoningPanel(
                        messageId: name,
                        reasoning: name,
                        streaming: name == '当前流式',
                        collapseOnTurn: name == '其他页面' ? 0 : n,
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await draw(0);
      for (final i in [0, 1, 3]) {
        await tester.tap(find.byType(ExpansionTile).at(i));
        await tester.pumpAndSettle();
      }
      await draw(0);
      for (final name in ['上一轮', '更早一轮', '当前流式', '其他页面']) {
        expect(find.text(name), findsOneWidget);
      }
      await draw(1);
      expect(find.text('上一轮'), findsNothing);
      expect(find.text('更早一轮'), findsNothing);
      expect(find.text('当前流式'), findsOneWidget);
      expect(find.text('其他页面'), findsOneWidget);
      await tester.tap(find.byType(ExpansionTile).first);
      await tester.pumpAndSettle();
      expect(find.text('上一轮'), findsOneWidget);
    },
  );
}
