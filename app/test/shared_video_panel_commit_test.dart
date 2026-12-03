import 'dart:async';

import 'package:ai_companion_localfirst/features/video/bili_source.dart';
import 'package:ai_companion_localfirst/features/video/shared_video_panel.dart';
import 'package:ai_companion_localfirst/features/video/video_reader.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _SharingTask extends SharedVideoTask {
  _SharingTask({this.local = false}) {
    const first = VideoPart(1, 91, '片段', 30);
    listing = VideoListing(local ? '' : 'BV1', '视频标题', [first], 1);
    part = first;
  }

  final bool local;
  VoidCallback? cardCommitted;
  final readingFinished = Completer<void>();

  @override
  bool get isLocal => local;

  @override
  Future<void> initialize() async {}

  @override
  Future<void> read({VoidCallback? onShared}) {
    cardCommitted = onShared;
    return readingFinished.future;
  }
}

Future<void> openPanel(
  WidgetTester tester,
  _SharingTask task,
  FocusNode focus,
) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: Column(
            children: [
              TextField(focusNode: focus),
              TextButton(
                onPressed: () => showSharedVideo(context, task),
                child: const Text('打开分享'),
              ),
            ],
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.byType(TextField));
  await tester.tap(find.text('打开分享'));
  await tester.pumpAndSettle();
}

void main() {
  for (final (source, action) in [
    ('B 站视频', '分享给她'),
    ('本地视频', '分享给她'),
    ('B 站视频', '重新阅读'),
  ]) {
    testWidgets('$source 点「$action」后等新卡片确认才返回聊天，阅读可未完成', (tester) async {
      final task = _SharingTask(local: source == '本地视频');
      if (action == '重新阅读') {
        task.result = const VideoReading('上次的阅读结果', [], '');
      }
      final focus = FocusNode();
      addTearDown(task.dispose);
      addTearDown(focus.dispose);
      await openPanel(tester, task, focus);
      await tester.tap(find.widgetWithText(TextField, '想和她说些什么（选填）'));
      await tester.ensureVisible(find.text(action));
      await tester.tap(find.text(action));
      await tester.pump();
      expect(find.text('分享视频'), findsOneWidget);
      expect(task.cardCommitted, isNotNull);
      task.cardCommitted!();
      await tester.pumpAndSettle();
      expect(task.readingFinished.isCompleted, isFalse);
      expect(find.text('分享视频'), findsNothing);
      expect(find.text('打开分享'), findsOneWidget);
      expect(focus.hasFocus, isFalse);
      expect(tester.testTextInput.isVisible, isFalse);
      task.readingFinished.complete();
    });
  }

  testWidgets('未选分 P 或卡片保存失败时保留面板与错误', (tester) async {
    final task = _SharingTask()..part = null;
    final focus = FocusNode();
    addTearDown(task.dispose);
    addTearDown(focus.dispose);
    await openPanel(tester, task, focus);
    final share = find.widgetWithText(FilledButton, '分享给她');
    expect(tester.widget<FilledButton>(share).onPressed, isNull);
    task.part = task.listing!.parts.single;
    task.notifyListeners();
    await tester.pumpAndSettle();
    await tester.ensureVisible(share);
    await tester.tap(share);
    task.error = '分享卡片保存失败';
    task.notifyListeners();
    task.readingFinished.complete();
    await tester.pumpAndSettle();
    expect(find.text('分享视频'), findsOneWidget);
    expect(find.text('分享卡片保存失败'), findsOneWidget);
  });

  testWidgets('关闭旧面板后迟到的回执不会关闭新面板或聊天页', (tester) async {
    final task = _SharingTask();
    final focus = FocusNode();
    addTearDown(task.dispose);
    addTearDown(focus.dispose);
    await openPanel(tester, task, focus);
    await tester.ensureVisible(find.text('分享给她'));
    await tester.tap(find.text('分享给她'));
    final delayed = task.cardCommitted!;
    await tester.tap(find.byTooltip('返回聊天'));
    delayed();
    await tester.pumpAndSettle();
    expect(find.text('打开分享'), findsOneWidget);
    await tester.tap(find.text('打开分享'));
    await tester.pumpAndSettle();
    delayed();
    task.readingFinished.complete();
    await tester.pumpAndSettle();
    expect(find.text('分享视频'), findsOneWidget);
  });
}
