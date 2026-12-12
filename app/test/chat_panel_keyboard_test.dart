import 'package:ai_companion_localfirst/core/presentation/app_theme.dart';
import 'package:ai_companion_localfirst/features/chat/chat_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'short panel keeps the editor and all stacked notices reachable',
    (tester) async {
      final controller = TextEditingController(text: '一\n二\n三\n四\n五');
      addTearDown(controller.dispose);
      int lines = 0;
      bool sent = false;
      bool dismissed = false;
      final focus = FocusNode();
      addTearDown(focus.dispose);
      Widget layout(double height, int count) => MaterialApp(
        theme: CompanionAppTheme.dark(),
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomLeft,
            child: SizedBox(
              width: 320,
              height: height,
              child: ChatPanelBody(
                panelHeight: height,
                showGrip: true,
                timeline: const SizedBox.expand(key: Key('timeline')),
                notices: [
                  for (int i = 0; i < count; i++)
                    Row(
                      children: [
                        Expanded(
                          child: Text('提示 $i 这里是一条比较长的提示，可能会换行，也可以和其他消息一起出现。'),
                        ),
                        IconButton(
                          key: ValueKey('close$i'),
                          onPressed: () => dismissed = true,
                          icon: const Icon(Icons.close),
                        ),
                      ],
                    ),
                ],
                composer: (_, maxLines) {
                  lines = maxLines;
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: controller,
                            focusNode: focus,
                            minLines: 1,
                            maxLines: maxLines,
                          ),
                        ),
                        IconButton(
                          onPressed: () => sent = true,
                          icon: const Icon(Icons.send),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpWidget(layout(400, 0));
      expect(lines, 5);
      focus.requestFocus();
      await tester.pump();
      final timeline = tester.element(find.byKey(const Key('timeline')));
      for (final height in [175.0, 145.0]) {
        await tester.pumpWidget(layout(height, 4));
        await tester.pump();
        expect(lines, 1);
        expect(tester.takeException(), isNull);
        expect(focus.hasFocus, isTrue);
        expect(
          tester.element(find.byKey(const Key('timeline'))),
          same(timeline),
        );
        expect(
          tester.getBottomRight(find.byIcon(Icons.send)).dy,
          lessThanOrEqualTo(600),
        );
        await tester.ensureVisible(find.byKey(const ValueKey('close3')));
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('close3')));
        expect(dismissed, isTrue);
        dismissed = false;
        await tester.tap(find.byIcon(Icons.send));
        expect(sent, isTrue);
        sent = false;
      }
      await tester.pumpWidget(layout(400, 0));
      expect(lines, 5);
      expect(controller.text, '一\n二\n三\n四\n五');
      expect(tester.takeException(), isNull);
    },
  );
}
