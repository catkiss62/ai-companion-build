import 'package:ai_companion_localfirst/features/chat/chat_composer_tools.dart';
import 'package:ai_companion_localfirst/widgets/microphone_icon.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final height in [300.0, 105.0]) {
    testWidgets('加号菜单和工具子菜单在高度 $height 时都能触达', (tester) async {
      final selected = <ComposerAction>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomLeft,
              child: ChatComposerTools(
                availableHeight: height,
                deepThinking: false,
                onSelected: selected.add,
              ),
            ),
          ),
        ),
      );
      Future<void> tap(String label) async {
        final button = find.byTooltip(label);
        await tester.ensureVisible(button);
        await tester.pumpAndSettle();
        await tester.tap(button);
        await tester.pumpAndSettle();
      }

      expect(find.byTooltip('唱歌'), findsNothing);
      for (final label in ['表情包', '发送图片', '工具']) {
        await tap(label);
      }
      expect(
        find.descendant(
          of: find.byTooltip('唱歌'),
          matching: find.byType(MicrophoneIcon),
        ),
        findsOneWidget,
      );
      for (final label in ['唱歌', '分享视频', '开启深度思考', '返回加号菜单']) {
        await tap(label);
      }
      expect(find.byTooltip('工具'), findsOneWidget);
      expect(selected, ComposerAction.values);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('子菜单沿用深度思考开关状态', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ChatComposerTools(
            availableHeight: 300,
            deepThinking: true,
            onSelected: (_) {},
          ),
        ),
      ),
    );
    await tester.tap(find.byTooltip('工具'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('关闭深度思考'), findsOneWidget);
  });
}
