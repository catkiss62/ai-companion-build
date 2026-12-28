import 'dart:async';

import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/features/fishbowl/island_conversations_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _show(
  WidgetTester tester,
  String title,
  Future<IslandConversationList> Function() load,
) async {
  await tester.pumpWidget(MaterialApp(
    home: IslandConversationsPage(title: title, load: load),
  ));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('R28 failed detail after a switch hides stale name and retry', (tester) async {
    var current = true;
    final pending = Completer<IslandTranscript>();
    await _show(tester, '串门记录', () async => IslandConversationList(
      isCurrent: () async => current,
      items: [
        IslandConversation(
          title: '小青梅',
          subtitle: '在海边',
          open: () => pending.future,
        ),
      ],
    ));
    await tester.tap(find.text('小青梅'));
    await tester.pump();
    current = false;
    pending.completeError(StateError('raw-private-response'));
    await tester.pumpAndSettle();
    expect(find.textContaining('小青梅'), findsNothing);
    expect(find.textContaining('重试'), findsNothing);
    expect(find.textContaining('raw-private-response'), findsNothing);
    expect(find.textContaining('重新打开'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.textContaining('小青梅'), findsNothing);
  });

  testWidgets('R28 visits load earlier and open details only on request', (tester) async {
    var lists = 0, pages = 0;
    final opened = <String>[];
    IslandConversation visit(String name) => IslandConversation(
      title: name,
      subtitle: '书铺',
      open: () async {
        opened.add(name);
        return IslandTranscript(lines: [
          IslandChatLine(speaker: name, text: '这张书签是叶子做的'),
          IslandChatLine(speaker: '我', text: '我来挑一片', mine: true),
        ]);
      },
    );
    final latest = visit('蓝贝壳');
    final earlier = visit('小松果');
    final next = Completer<IslandConversationList>();
    await _show(tester, '串门记录', () async {
      lists++;
      return IslandConversationList(
        items: [latest],
        isCurrent: () async => true,
        loadEarlier: () {
          pages++;
          return next.future;
        },
      );
    });
    expect(lists, 1);
    expect(pages, 0);
    expect(opened, isEmpty);
    expect(find.textContaining('蓝贝壳'), findsOneWidget);
    await tester.tap(find.textContaining('查看更早'));
    await tester.pump();
    expect(pages, 1);
    next.complete(IslandConversationList(items: [latest, earlier], isCurrent: () async => true));
    await tester.pumpAndSettle();
    expect(find.textContaining('查看更早'), findsNothing);
    expect(opened, isEmpty);
    await tester.tap(find.textContaining('小松果'));
    await tester.pumpAndSettle();
    expect(opened, ['小松果']);
    expect(find.textContaining('书签是叶子', findRichText: true), findsWidgets);
    expect(find.textContaining('挑一片', findRichText: true), findsWidgets);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.textContaining('蓝贝壳'), findsOneWidget);
    expect(find.textContaining('小松果'), findsOneWidget);
    expect(lists, 1);
    expect(pages, 1);
    await tester.tap(find.byTooltip('刷新'));
    await tester.pumpAndSettle();
    expect(lists, 2);
    expect(opened, ['小松果']);
    expect(find.textContaining('小松果'), findsNothing);
  });

  testWidgets('R28 phone fits long names and messages on a narrow screen', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final name = '小灯塔${'海岸边的蓝色贝壳' * 12}';
    final body = '风从北边来${'看看我捡到的漂亮石头。' * 40}';
    await _show(tester, '小手机', () async => IslandConversationList(
      isCurrent: () async => true,
      items: [
        IslandConversation(
          title: name,
          subtitle: '回信' * 80,
          unread: 12,
          at: 1798000000000,
          open: () async => IslandTranscript(lines: [
            IslandChatLine(speaker: name, text: body, at: 1798000000000),
          ]),
        ),
      ],
    ));
    expect(tester.takeException(), isNull);
    await tester.tap(find.textContaining('小灯塔').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('风从北边', findRichText: true), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('R28 list errors hide raw details and support an explicit retry', (tester) async {
    var attempts = 0;
    await _show(tester, '小手机', () async {
      if (++attempts == 1) throw StateError('raw-private-response');
      return IslandConversationList(
        isCurrent: () async => true,
        items: [
          IslandConversation(
            title: '小风铃',
            subtitle: '约好出门',
            open: () async => const IslandTranscript(lines: []),
          ),
        ],
      );
    });
    expect(attempts, 1);
    expect(find.textContaining('raw-private-response', findRichText: true), findsNothing);
    await tester.tap(find.textContaining('重试'));
    await tester.pumpAndSettle();
    expect(attempts, 2);
    expect(find.textContaining('小风铃'), findsOneWidget);
  });

  testWidgets('R28 leaving and returning with another binding hides the old conversation', (tester) async {
    var current = true;
    await _show(tester, '小手机', () async => IslandConversationList(
      isCurrent: () async => current,
      items: [
        IslandConversation(
          title: '小海星',
          subtitle: '刚下过雨',
          open: () async => IslandTranscript(lines: [
            IslandChatLine(speaker: '小海星', text: '彩虹出来了'),
          ]),
        ),
      ],
    ));
    await tester.tap(find.textContaining('小海星'));
    await tester.pumpAndSettle();
    expect(find.textContaining('彩虹出来了', findRichText: true), findsWidgets);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    current = false;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.textContaining('彩虹出来了', findRichText: true), findsNothing);
    expect(find.textContaining('小海星'), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.textContaining('刚下过雨', findRichText: true), findsNothing);
    expect(find.textContaining('小海星'), findsNothing);
  });

  testWidgets('R28 a delayed visit response cannot cross a binding change', (tester) async {
    final reply = Completer<IslandTranscript>();
    var current = true;
    var opened = false;
    await _show(tester, '串门记录', () async => IslandConversationList(
      isCurrent: () async => current,
      items: [
        IslandConversation(
          title: '北松林',
          subtitle: '桥旁',
          open: () {
            opened = true;
            return reply.future;
          },
        ),
      ],
    ));
    await tester.tap(find.textContaining('北松林'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(opened, isTrue);
    current = false;
    reply.complete(const IslandTranscript(lines: [
      IslandChatLine(speaker: '北松林', text: '这是上个账号的对话'),
    ]));
    await tester.pumpAndSettle();
    expect(find.textContaining('上个账号', findRichText: true), findsNothing);
    expect(find.textContaining('北松林'), findsNothing);
  });
}
