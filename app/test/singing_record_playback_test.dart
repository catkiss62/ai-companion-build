import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ai_companion_localfirst/features/singing/singing_playback.dart';

void main() {
  testWidgets(
    'dismissing a preparing recording closes it before the dialog fade completes',
    (tester) async {
      const channel = MethodChannel('ai_companion/singing_playback');
      final preparing = Completer<Map<String, dynamic>?>();
      final commands = <MethodCall>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        commands.add(call);
        if (call.method == 'open') return preparing.future;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () =>
                  playSingingRecord(context, '正在准备的录音', '/test.wav'),
              child: const Text('听歌'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('听歌'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(commands.map((c) => c.method), ['open']);
      await tester.tap(find.text('关闭'));
      await tester.pump();
      expect(commands.map((c) => c.method), ['open', 'close']);
      expect(
        commands.first.arguments['session'],
        commands.last.arguments['session'],
      );
      preparing.complete(null);
      await tester.pumpAndSettle();
      expect(commands, hasLength(2));
      expect(find.text('无法播放录音'), findsNothing);
    },
  );

  testWidgets('a saved song plays inside the app and releases its own player', (
    tester,
  ) async {
    const audio = MethodChannel('ai_companion/singing_playback');
    final calls = <MethodCall>[];
    var playing = false;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(audio, (call) async {
      calls.add(call);
      if (call.method == 'open' || call.method == 'play') playing = true;
      if (call.method == 'pause') playing = false;
      if (call.method == 'close') return null;
      return {'playing': playing, 'position': 500, 'duration': 12000};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(audio, null));
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () =>
                  playSingingRecord(context, '月亮代表我的心', '/test.wav'),
              child: const Text('听歌'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('听歌'));
    await tester.pumpAndSettle();
    expect(find.text('月亮代表我的心'), findsOneWidget);
    expect(find.text('0:00 / 0:12'), findsOneWidget);
    await tester.tap(find.byTooltip('暂停'));
    await tester.pump();
    expect(find.byTooltip('播放'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(
      calls.map((c) => c.method),
      containsAllInOrder(['open', 'pause', 'close']),
    );
    expect(calls.map((c) => c.arguments['session']).toSet(), hasLength(1));
  });
}
