import 'package:ai_companion_localfirst/core/valley/valley_fishing.dart';
import 'package:ai_companion_localfirst/core/valley/valley_sharing.dart';
import 'package:ai_companion_localfirst/features/valley/valley_link_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'valley_fishing_test.dart' show Device;

class _Sharing extends ValleySharing {
  _Sharing(Device d) : super.inject(d.link, () async => throw StateError('unexpected I/O'));
  ValleyShareMode selected = ValleyShareMode.results;
  bool replay = true;
  bool granted = false;
  int checks = 0;

  @override
  Future<ValleyShareMode> mode() async => selected;

  @override
  Future<bool> hasPictureConsent() async => granted;

  @override
  Future<void> enablePictures({required Future<bool> Function() current}) async {
    expect(await current(), isTrue);
    checks++;
    if (!replay) throw const FishingFailure('replay_off');
    granted = true;
  }

  @override
  Future<void> disablePictures() async {
    granted = false;
  }
}

void main() {
  Future<_Sharing> open(WidgetTester tester, Device d, {
    ValleyShareMode mode = ValleyShareMode.results,
    bool stale = false,
  }) async {
    tester.view.physicalSize = const Size(340, 660);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    if (!stale) await d.bind();
    final sharing = _Sharing(d)
      ..selected = mode
      ..granted = stale;
    await tester.pumpWidget(MaterialApp(home: ValleyLinkPage(link: d.link, sharing: sharing)));
    await tester.pumpAndSettle();
    return sharing;
  }

  Future<void> tap(WidgetTester tester, String label) async {
    final target = find.text(label);
    if (target.evaluate().isEmpty) {
      await tester.scrollUntilVisible(target, 160, scrollable: find.byType(Scrollable).first);
    }
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  testWidgets('picture consent is separate, cancellable and checks permissions only on opt-in',
      (tester) async {
    final sharing = await open(tester, Device());
    await tap(tester, '允许主动配图');
    expect(find.textContaining('对应的回放重绘图'), findsOneWidget);
    expect(find.textContaining('可能产生费用'), findsOneWidget);
    expect(find.textContaining('聊天附件'), findsOneWidget);
    expect(sharing.checks, 0);
    await tap(tester, '取消');
    expect(sharing.granted, isFalse);
    sharing.replay = false;
    await tap(tester, '允许主动配图');
    await tap(tester, '确认允许配图');
    expect(sharing.granted, isFalse);
    expect(find.textContaining('请先在山谷允许保留经历'), findsOneWidget);
    sharing.replay = true;
    await tap(tester, '允许主动配图');
    await tap(tester, '确认允许配图');
    expect(sharing.granted, isTrue);
    sharing.replay = false;
    await tap(tester, '关闭主动配图');
    expect(sharing.granted, isFalse);
    expect(sharing.selected, ValleyShareMode.results);
    expect(sharing.checks, 2);
  });

  testWidgets('consent cannot follow a same-resident rebind or backgrounded dialog',
      (tester) async {
    final d = Device();
    final sharing = await open(tester, d);
    await tap(tester, '允许主动配图');
    await d.link.disconnect();
    await d.bind();
    await tap(tester, '确认允许配图');
    expect(sharing.checks, 0);
    expect(sharing.granted, isFalse);
    expect(find.text('授权、居民或保存点已变更，请重新核对。'), findsOneWidget);
    await tap(tester, '允许主动配图');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    await tap(tester, '确认允许配图');
    expect(sharing.checks, 0);
    expect(sharing.granted, isFalse);
  });

  testWidgets('fishing-only mode offers no picture permission', (tester) async {
    final sharing = await open(tester, Device(), mode: ValleyShareMode.fishing);
    await tester.scrollUntilVisible(find.text('关闭主动分享'), 160);
    expect(find.text('允许主动配图'), findsNothing);
    expect(sharing.checks, 0);
  });

  testWidgets('a stale picture switch can be cleared without a bound resident', (tester) async {
    final sharing = await open(tester, Device(), mode: ValleyShareMode.off, stale: true);
    await tap(tester, '关闭主动配图');
    expect(sharing.granted, isFalse);
    expect(sharing.checks, 0);
    expect(find.text('关闭主动配图'), findsNothing);
  });
}
