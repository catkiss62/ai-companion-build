import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ai_companion_localfirst/core/presentation/app_theme.dart';
import 'package:ai_companion_localfirst/features/lens/lens_page.dart';

void main() {
  for (final travel in [false, true]) {
    testWidgets('camera lifecycle travel=$travel', (tester) async {
      final binding = tester.binding;
      final messenger = binding.defaultBinaryMessenger;
      const calls = MethodChannel('ai_companion/lens');
      final transcript = Completer<String>();
      var zoomResult = Completer<double>();
      final events = <MethodCall>[];
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
        call,
      ) async {
        if (call.method == 'create') return 1;
        if (call.method == 'resize') return {'width': 320.0, 'height': 240.0};
        return null;
      });
      messenger.setMockMethodCallHandler(calls, (call) async {
        events.add(call);
        if (call.method == 'start' || call.method == 'permission') return true;
        if (call.method == 'zoomInfo')
          return {
            'levels': [0.6, 1.0, 2.0],
            'selected': 1.0,
          };
        if (call.method == 'zoom') return zoomResult.future;
        if (call.method == 'micPermission') return true;
        if (call.method == 'startVoice') return transcript.future;
        if (call.method == 'take')
          return {'frames': 5, 'batches': 0, 'status': '采集中'};
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(calls, null);
        messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
      });
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(MaterialApp(home: LensPage(travel: travel)));
      for (int i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      int count(String name) => events.where((e) => e.method == name).length;
      expect(count('start'), 1);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2200)),
      );
      await tester.pump(const Duration(seconds: 3));
      expect(
        events.any((e) => e.method == 'take' && e.arguments['stats'] != true),
        travel,
      );
      expect(tester.testTextInput.isVisible, isFalse);
      final closedAt = tester.testTextInput.log.length;
      await tester.tap(find.text('2'));
      await tester.pump();
      expect(find.text('1×'), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.text('结束本场镜头？'), findsOneWidget);
      if (travel) {
        zoomResult.complete(2.0);
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('继续'));
      await tester.pumpAndSettle();
      if (!travel) {
        zoomResult.complete(2.0);
        await tester.pumpAndSettle();
      }
      final glance = find.ancestor(of: find.text('看一眼'), matching: find.byWidgetPredicate((w) => w is FilledButton));
      expect(tester.widget<FilledButton>(glance).onPressed, isNotNull);
      expect(find.text('2×'), findsOneWidget);
      expect(tester.testTextInput.isVisible, isFalse);
      expect(tester.testTextInput.log.skip(closedAt).where((e) =>
          e.method == 'TextInput.show'), isEmpty);

      // Changing the lens keeps the same editable client when the keyboard is
      // open, and when Android has hidden it while the field still owns focus.
      await tester.tap(find.byTooltip('打字'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '保留草稿');
      tester.view.viewInsets = const FakeViewPadding(bottom: 150);
      addTearDown(tester.view.resetViewInsets);
      await tester.pumpAndSettle();
      expect(find.text('2×'), findsNothing);
      expect(find.text('保留草稿'), findsOneWidget);
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();
      expect(find.text('2×'), findsOneWidget);
      final editor = tester.widget<TextField>(find.byType(TextField)).focusNode!;
      for (final open in [true, false]) {
        if (!open) await SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
        expect(editor.hasFocus, isTrue);
        expect(tester.testTextInput.isVisible, open);
        final from = tester.testTextInput.log.length;
        zoomResult = Completer<double>();
        await tester.tap(find.text(open ? '1' : '2'));
        await tester.pump();
        expect(editor.hasFocus, isTrue);
        expect(tester.testTextInput.isVisible, open);
        if (open) {
          zoomResult.complete(1);
        } else {
          zoomResult.completeError(PlatformException(code: 'zoom', message: '切换失败'));
        }
        await tester.pumpAndSettle();
        expect(find.text('保留草稿'), findsOneWidget);
        expect(editor.hasFocus, isTrue);
        expect(tester.testTextInput.isVisible, open);
        expect(tester.testTextInput.log.skip(from).where((e) => const {
          'TextInput.show', 'TextInput.hide', 'TextInput.setClient', 'TextInput.clearClient',
        }.contains(e.method)), isEmpty);
      }
      await tester.tap(find.byTooltip('收起键盘'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('语音输入'));
      await tester.pumpAndSettle();
      expect(count('startVoice'), 0);
      final finger = await tester.startGesture(
        tester.getCenter(find.text('按住说话')),
      );
      await tester.pump();
      expect(find.text('松开转文字'), findsOneWidget);
      expect(tester.widget<AnimatedScale>(find.ancestor(of: find.text('松开转文字'),
        matching: find.byType(AnimatedScale))).scale, .94);
      expect(count('startVoice'), 1);
      await finger.up();
      await tester.pump();
      expect(count('endVoice'), 1);
      transcript.complete('先别发送');
      await tester.pumpAndSettle();
      expect(find.text('先别发送'), findsOneWidget);
      expect(
        events.any((e) => e.method == 'take' && e.arguments['user'] == true),
        isFalse,
      );
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('按住说话'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('按住说话'), findsNothing);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('结束本场镜头？'), findsOneWidget);
      await tester.tap(find.text('继续'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('暂停取景'));
      await tester.pump();
      expect(count('pause'), 1);
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        binding.handleAppLifecycleStateChanged(state);
        await tester.pump();
      }
      for (final state in [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        binding.handleAppLifecycleStateChanged(state);
        await tester.pump();
      }
      expect(count('start'), 1);
      await tester.tap(find.byTooltip('继续取景'));
      await tester.pump();
      expect(count('start'), 2);
      final staleZoom = zoomResult = Completer<double>();
      await tester.tap(find.text('2'));
      await tester.pump();
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        binding.handleAppLifecycleStateChanged(state);
        await tester.pump();
      }
      for (final state in [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        binding.handleAppLifecycleStateChanged(state);
        await tester.pump();
      }
      expect(count('start'), 3);
      zoomResult = Completer<double>();
      await tester.tap(find.text('0.6'));
      await tester.pump();
      staleZoom.complete(2.0);
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(glance).onPressed, isNull);
      expect(find.text('2×'), findsNothing);
      zoomResult.complete(0.6);
      await tester.pumpAndSettle();
      expect(find.text('0.6×'), findsOneWidget);
      expect(tester.widget<FilledButton>(glance).onPressed, isNotNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      final atExit = events.length;
      await tester.pump(const Duration(seconds: 40));
      expect(events.length, atExit);
    });
  }

  testWidgets('compact lens keeps its camera and input accessible with a tall keyboard', (tester) async {
    final binding = tester.binding;
    final messenger = binding.defaultBinaryMessenger;
    const calls = MethodChannel('ai_companion/lens');
    var starts = 0;
    var views = 0;
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (call) async {
      if (call.method == 'create') return ++views;
      if (call.method == 'resize') return {'width': 320.0, 'height': 240.0};
      return null;
    });
    messenger.setMockMethodCallHandler(calls, (call) async {
      if (call.method == 'start') starts++;
      if (call.method == 'start' || call.method == 'permission') return true;
      if (call.method == 'zoomInfo') {
        return {'levels': [0.6, 1.0, 2.0], 'selected': 1.0};
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(calls, null);
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
      tester.view.resetViewInsets();
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 480);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(MaterialApp(
      theme: CompanionAppTheme.dark(),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          disableAnimations: true, textScaler: const TextScaler.linear(2),
        ),
        child: child!,
      ),
      home: const LensPage(travel: false),
    ));
    await tester.pumpAndSettle();
    expect(find.text('1×'), findsOneWidget);
    await tester.tap(find.byTooltip('打字'));
    await tester.pumpAndSettle();
    tester.view.viewInsets = const FakeViewPadding(bottom: 296);
    await tester.enterText(find.byType(TextField), '看这边');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('1×'), findsNothing);
    expect(tester.getBottomRight(find.byType(TextField)).dy, lessThanOrEqualTo(184));
    expect(find.byTooltip('发送').hitTestable(), findsOneWidget);
    expect(tester.getSize(find.byType(AndroidView)).height, greaterThan(0));
    tester.view.resetViewInsets();
    await tester.pumpAndSettle();
    expect(find.text('看这边'), findsOneWidget);
    expect(find.text('1×'), findsOneWidget);
    expect(starts, 1);
    expect(views, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });
}
