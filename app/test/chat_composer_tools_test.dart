import 'package:ai_companion_localfirst/features/chat/chat_composer_tools.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final height in [300.0, 105.0]) {
    testWidgets('聊天加号菜单从上到下排列，在高度 $height 时每项仍可触达', (tester) async {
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
      final labels = ['表情包', '发送图片', '分享视频', '开启深度思考'];
      final positions = labels
          .map((label) => tester.getCenter(find.byTooltip(label)).dy)
          .toList();
      expect(positions, orderedEquals(positions.toList()..sort()));
      for (final label in labels) {
        final button = find.byTooltip(label);
        await tester.ensureVisible(button);
        await tester.pumpAndSettle();
        await tester.tap(button);
      }
      expect(selected, ComposerAction.values);
      expect(tester.takeException(), isNull);
    });
  }
}
