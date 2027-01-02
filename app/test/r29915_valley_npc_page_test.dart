import 'package:ai_companion_localfirst/core/valley/valley_decision_grant.dart';
import 'package:ai_companion_localfirst/features/valley/valley_link_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'valley_fishing_test.dart' show Device;

// Keep the widget clock deterministic. Real database admission, session
// changes and wire requests are covered in the decision service tests.
class _Grant extends ValleyDecisionGrant {
  _Grant(super.link);
  String? owner;
  bool npc = false;
  int enables = 0;
  int withdrawals = 0;
  bool unreadable = false;
  @override
  Future<String?> token() async => owner;
  @override
  Future<bool> npcEnabled() async {
    if (unreadable) throw StateError('unreadable');
    return npc && owner != null;
  }

  @override
  Future<void> enable(Future<bool> Function() current) async {
    if (await current()) owner = 'owner';
  }

  @override
  Future<void> disable() async {
    owner = null;
    npc = false;
  }

  @override
  Future<void> enableNpc({required Future<bool> Function() current}) async {
    enables++;
    if (await current()) npc = true;
  }

  @override
  Future<void> disableNpc() async {
    npc = false;
    unreadable = false;
    withdrawals++;
  }
}

void main() {
  late Device d;
  late _Grant grant;
  Future<void> open(
    WidgetTester tester, {
    bool allow = true,
    bool unreadable = false,
  }) async {
    tester.view.physicalSize = const Size(320, 660);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    d = Device();
    await d.bind();
    grant = _Grant(d.link)
      ..owner = allow ? 'owner' : null
      ..unreadable = unreadable;
    await tester.pumpWidget(
      MaterialApp(
        home: ValleyLinkPage(link: d.link, decision: grant),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String text) async {
    final found = find.text(text);
    if (found.evaluate().isEmpty) {
      await tester.scrollUntilVisible(
        found,
        145,
        scrollable: find.byType(Scrollable).first,
      );
    }
    await tester.ensureVisible(found);
    await tester.pumpAndSettle();
    await tester.tap(found);
    await tester.pumpAndSettle();
  }

  testWidgets('resident control is not permission to pay for town replies', (
    tester,
  ) async {
    await open(tester, allow: false);
    await tap(tester, '允许游戏决策');
    await tap(tester, '确认允许');
    expect(grant.owner, isNotNull);
    expect(grant.npc, isFalse);
    await tap(tester, '允许镇民 AI 对话');
    expect(find.textContaining('三轮不等于三次请求'), findsOneWidget);
    expect(find.textContaining('私人记忆'), findsOneWidget);
    await tap(tester, '取消');
    expect(grant.enables, 0);
    await tap(tester, '允许镇民 AI 对话');
    await tap(tester, '允许镇民使用 Flash');
    expect(grant.enables, 1);
    expect(grant.npc, isTrue);
    final reads = d.reads;
    d.override = () async => throw StateError('game is offline');
    await tap(tester, '关闭镇民 AI 对话');
    expect(d.reads, reads);
    expect(grant.withdrawals, 1);
    expect(grant.owner, 'owner');
    expect(grant.npc, isFalse);
    expect(tester.takeException(), isNull);
  });
  testWidgets(
    'confirmations cannot cross a resident grant change or a background trip',
    (tester) async {
      await open(tester);
      await tap(tester, '允许镇民 AI 对话');
      grant.owner = 'replacement';
      await tap(tester, '允许镇民使用 Flash');
      expect(grant.enables, 0);
      await tap(tester, '允许镇民 AI 对话');
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      await tap(tester, '允许镇民使用 Flash');
      expect(grant.enables, 0);
      expect(grant.npc, isFalse);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'a damaged local permission can be withdrawn without granting one',
    (tester) async {
      await open(tester, unreadable: true);
      await tap(tester, '关闭镇民 AI 对话');
      expect(grant.withdrawals, 1);
      expect(grant.enables, 0);
      await tap(tester, '允许镇民 AI 对话');
      await tap(tester, '允许镇民使用 Flash');
      await tap(tester, '关闭游戏决策');
      expect(grant.npc, isFalse);
      expect(grant.owner, isNull);
      expect(find.text('关闭镇民 AI 对话'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
