import 'dart:async';
import 'package:flutter/material.dart';
import 'package:ai_companion_localfirst/widgets/companion_bottom_navigation.dart';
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

  testWidgets(
    'WAV save uses the selected recording, supports cancel and retry, and ignores a late UI callback',
    (tester) async {
      const player = MethodChannel('ai_companion/singing_playback');
      const singing = MethodChannel('com.aicompanion.localfirst/singing');
      const system = MethodChannel('ai_companion/system');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      final covers = <String>[];
      var pending = Completer<bool>();
      messenger.setMockMethodCallHandler(
        player,
        (call) async => call.method == 'close'
            ? null
            : {'playing': false, 'duration': 12000, 'position': 0},
      );
      messenger.setMockMethodCallHandler(singing, (call) async {
        calls.add(call);
        return pending.future;
      });
      messenger.setMockMethodCallHandler(system, (call) async {
        covers.add(call.method);
        return true;
      });
      addTearDown(() {
        for (final channel in [player, singing, system]) {
          messenger.setMockMethodCallHandler(channel, null);
        }
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            navigationBarTheme: const NavigationBarThemeData(height: 72),
          ),
          home: Scaffold(
            bottomNavigationBar: CompanionBottomNavigation(
              selectedIndex: 1,
              onDestinationSelected: (_) {},
            ),
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () =>
                    playSingingRecord(context, '月亮代表我的心', '/saved/job.wav'),
                child: const Text('听歌'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('听歌'));
      await tester.pumpAndSettle();
      final playerBounds = tester.getRect(find.byType(SingleChildScrollView));
      final bar = tester.getRect(
        find.byType(NavigationBar, skipOffstage: false),
      );
      expect(bar.top - playerBounds.bottom, 16);
      final save = find.text('保存 WAV');
      expect(
        tester.getCenter(save).dx,
        lessThan(tester.getCenter(find.text('关闭')).dx),
      );
      await tester.tap(save);
      await tester.pump();
      await tester.tap(find.text('保存中…'));
      await tester.pump();
      expect(calls, hasLength(1));
      expect(calls.single.method, 'saveRecording');
      expect(calls.single.arguments, {
        'title': '月亮代表我的心',
        'path': '/saved/job.wav',
      });
      pending.complete(false);
      await tester.pumpAndSettle();
      expect(save, findsOneWidget);
      expect(find.text('WAV 已保存'), findsNothing);
      pending = Completer<bool>();
      await tester.tap(save);
      await tester.pump();
      pending.completeError(PlatformException(code: 'save', message: '空间不足'));
      await tester.pumpAndSettle();
      expect(find.text('空间不足'), findsOneWidget);
      pending = Completer<bool>();
      await tester.tap(save);
      await tester.pump();
      pending.complete(true);
      await tester.pumpAndSettle();
      expect(find.text('WAV 已保存'), findsOneWidget);
      pending = Completer<bool>();
      await tester.tap(save);
      await tester.pump();
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      pending.complete(true);
      await tester.pump();
      expect(calls, hasLength(4));
      expect(covers, [
        for (var i = 0; i < 4; i++) ...[
          'beginSystemPickerOverlayGuard',
          'endSystemPickerOverlayGuard',
        ],
      ]);
      expect(find.text('WAV 已保存'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('暂停和播完停止轮询，迟到的位置回包不能恢复已暂停的播放器', (tester) async {
    const channel = MethodChannel('ai_companion/singing_playback');
    final latePoll = Completer<Map<String, dynamic>>();
    final commands = <String>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      commands.add(call.method);
      if (call.method == 'close') return null;
      if (call.method == 'state' && !latePoll.isCompleted) return latePoll.future;
      return {
        'playing': call.method == 'open' || call.method == 'play',
        'position': call.method == 'state' ? 12000 : 500,
        'duration': 12000,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => playSingingRecord(context, '播放计时', '/song.wav'),
            child: const Text('听歌'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('听歌'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 500));
    expect(commands, ['open', 'state']);
    await tester.tap(find.byTooltip('暂停'));
    await tester.pump();
    latePoll.complete({'playing': true, 'duration': 12000, 'position': 800});
    await tester.pump();
    await tester.pump(const Duration(seconds: 10));
    expect(commands, ['open', 'state', 'pause']);
    await tester.tap(find.byTooltip('播放'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(seconds: 10));
    expect(commands, ['open', 'state', 'pause', 'play', 'state']);
    expect(find.byTooltip('播放'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(commands.last, 'close');
  });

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
