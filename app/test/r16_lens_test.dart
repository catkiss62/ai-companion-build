import 'dart:async';
import 'dart:typed_data';

import 'package:ai_companion_localfirst/features/lens/lens_page.dart';
import 'package:ai_companion_localfirst/features/lens/lens_session.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _LensPlatform {
  static const channel = MethodChannel('ai_companion/lens');
  final events = <String>[];
  bool camera = true, mic = false, speech = true;
  final grant = Completer<bool>();
  final words = Completer<String>();
  final frame = Completer<Map<String, Object>>();
  int count(String method) => events.where((e) => e == method).length;

  Future<void> enter(WidgetTester tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (call) async {
      if (call.method == 'create') return 1;
      if (call.method == 'resize') return {'width': 320.0, 'height': 240.0};
      return null;
    });
    messenger.setMockMethodCallHandler(channel, (call) async {
      events.add(call.method);
      switch (call.method) {
        case 'permission':
        case 'start':
          return camera;
        case 'permissionStatus':
          return {'camera': camera, 'mic': mic, 'speech': speech};
        case 'zoomInfo':
          return {'levels': [1.0, 2.0], 'selected': 1.0};
        case 'zoom':
          return call.arguments['level'];
        case 'micPermission':
          if (!speech) {
            throw PlatformException(code: 'speech', message: '系统语音识别不可用，可以使用输入法语音');
          }
          return grant.future;
        case 'startVoice':
          return words.future;
        case 'take':
          if (call.arguments['stats'] == true) return {'status': '采集中'};
          return frame.future;
        default:
          return null;
      }
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
    });
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(MaterialApp(
      home: const Text('已离开'),
      routes: {'/lens': (_) => const LensPage(travel: false)},
      initialRoute: '/lens',
    ));
    for (int i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> lifecycle(WidgetTester tester, AppLifecycleState state) async {
    tester.binding.handleAppLifecycleStateChanged(state);
    await tester.pumpAndSettle();
  }
}

void main() {
  for (final denyBeforeResume in [true, false]) {
    testWidgets('mic denial survives camera resume, callback first $denyBeforeResume', (tester) async {
      final host = _LensPlatform();
      await host.enter(tester);
      await tester.tap(find.byTooltip('语音输入'));
      await tester.pumpAndSettle();
      await host.lifecycle(tester, AppLifecycleState.inactive);
      if (denyBeforeResume) {
        host.grant.complete(false);
        await tester.pump();
      }
      await host.lifecycle(tester, AppLifecycleState.resumed);
      if (!denyBeforeResume) host.grant.complete(false);
      await tester.pumpAndSettle();
      expect(find.textContaining('使用语音输入需要麦克风权限'), findsOneWidget);
      expect(find.text('按住说话'), findsNothing);
      expect(host.count('start'), 2);
      expect(host.count('micPermission'), 1);
      expect(host.count('permissionSettings'), 0);

      await tester.tap(find.text('系统设置'));
      await tester.pump();
      expect(host.count('permissionSettings'), 1);
      await host.lifecycle(tester, AppLifecycleState.inactive);
      host.mic = true;
      await host.lifecycle(tester, AppLifecycleState.resumed);
      expect(host.count('micPermission'), 1);
      expect(host.count('startVoice'), 0);
      expect(find.textContaining('使用语音输入需要麦克风权限'), findsNothing);
      expect(find.text('按住说话'), findsOneWidget);

      final touch = await tester.startGesture(tester.getCenter(find.text('按住说话')));
      await tester.pump();
      await touch.up();
      await tester.pump();
      expect(host.count('startVoice'), 1);
      await host.lifecycle(tester, AppLifecycleState.inactive);
      host.words.complete('迟到的识别结果');
      await host.lifecycle(tester, AppLifecycleState.resumed);
      expect(find.text('迟到的识别结果'), findsNothing);
      expect(host.count('startVoice'), 1);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('camera settings recovery and unavailable recognizer stay separate', (tester) async {
    final host = _LensPlatform()..camera = false;
    await host.enter(tester);
    expect(find.text('重试相机授权'), findsOneWidget);
    expect(host.count('start'), 0);
    await tester.tap(find.text('系统设置'));
    await host.lifecycle(tester, AppLifecycleState.inactive);
    host.camera = true;
    await host.lifecycle(tester, AppLifecycleState.resumed);
    expect(host.count('permission'), 1);
    expect(host.count('start'), 1);
    host.speech = false;
    await tester.tap(find.byTooltip('语音输入'));
    await tester.pumpAndSettle();
    expect(find.textContaining('系统语音识别不可用'), findsOneWidget);
    expect(find.text('重试麦克风授权'), findsNothing);
    expect(find.text('按住说话'), findsNothing);
    await tester.tap(find.byTooltip('打字'));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('discard exits with material and ignores outstanding frame delivery', (tester) async {
    final host = _LensPlatform();
    await host.enter(tester);
    final dynamic state = tester.state(find.byType(LensPage));
    final session = state.session as LensSession;
    session.remember(const LensTurn('路上看到了什么', '一座灯塔', '蓝色的灯塔', keep: true));
    await tester.tap(find.text('看一眼'));
    await tester.pump();
    expect(host.count('take'), greaterThan(0));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('可以保存本场值得记住的文字片段。'), findsOneWidget);
    await tester.tap(find.text('不存记忆'));
    await tester.pumpAndSettle();
    expect(find.text('已离开'), findsOneWidget);
    final calls = host.events.length;
    host.frame.complete({'frame': Uint8List.fromList([1, 2, 3])});
    await tester.pump(const Duration(seconds: 40));
    expect(host.events, hasLength(calls));
    expect(session.turns, hasLength(1));
    expect(tester.takeException(), isNull);
  });
}
