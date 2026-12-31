import 'package:ai_companion_localfirst/core/valley/valley_fishing.dart';
import 'package:ai_companion_localfirst/core/valley/valley_vision.dart';
import 'package:ai_companion_localfirst/features/valley/valley_link_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'valley_fishing_test.dart' show Device, original;

class _Session implements ValleyVisionSession {
  _Session(this.guard);
  final ViewCheck guard;

  @override
  Future<bool> current({bool inTransaction = false}) => guard();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Sight implements ValleyVision {
  bool allowed = false;
  bool unavailable = false;
  int checks = 0;
  int grants = 0;
  int revoked = 0;
  int stages = 0;
  final row = <String, Object?>{
    ...original,
    'version': 4,
    'grant': 'd1234567-1234-1234-1234-123456789abc',
  };

  @override
  Future<bool> hasPermission() async => allowed;

  @override
  Future<ValleyViewScope> access() async {
    checks++;
    if (unavailable) throw const FishingFailure('views_disabled');
    return ValleyViewScope.parse(row);
  }

  @override
  Future<void> enable(ValleyViewScope seen, ViewCheck current) async {
    if (!await current() || (await access()).stamp != seen.stamp) {
      throw const FishingFailure('changed');
    }
    allowed = true;
    grants++;
  }

  @override
  Future<void> disable() async {
    revoked++;
    allowed = false;
  }

  @override
  Future<ValleyVisionSession> session(ViewCheck current) async {
    if (!allowed || !await current()) throw const FishingFailure('vision_off');
    await access();
    return _Session(current);
  }

  @override
  Future<String?> lastStage() async {
    stages++;
    return '已识别';
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  Future<Device> open(WidgetTester tester, _Sight sight, {bool narrow = false}) async {
    tester.view.physicalSize = narrow ? const Size(340, 660) : const Size(420, 1500);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final device = Device();
    await device.bind();
    await tester.pumpWidget(MaterialApp(home: ValleyLinkPage(link: device.link, vision: sight)));
    await tester.pumpAndSettle();
    return device;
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

  testWidgets('R29.9.6 consent is explicit, checks metadata only, and can be revoked offline',
      (tester) async {
    final sight = _Sight();
    final device = await open(tester, sight, narrow: true);
    expect(sight.checks, 0);
    await tap(tester, '允许山谷识图');
    expect(sight.checks, 1);
    expect(sight.grants, 0);
    expect(find.textContaining('俯视图、3D 风景和本人外观'), findsOneWidget);
    expect(find.textContaining('DeepSeek 官方接口'), findsOneWidget);
    expect(find.textContaining('识别摘要'), findsOneWidget);
    expect(find.textContaining('不会自动分享图片'), findsOneWidget);
    expect(find.textContaining('test-resident-001'), findsNothing);
    expect(find.textContaining((await device.link.binding())!), findsNothing);
    await tap(tester, '取消');
    expect(sight.allowed, isFalse);
    await tap(tester, '允许山谷识图');
    await tap(tester, '确认授权识图');
    expect(sight.grants, 1);
    expect(sight.stages, 0);
    await tap(tester, '核对识图状态');
    expect(find.text('最近一次识图进度 · 已识别'), findsOneWidget);
    expect(sight.stages, 1);
    sight.unavailable = true;
    final before = sight.checks;
    await tap(tester, '关闭山谷识图');
    expect(sight.checks, before);
    expect(sight.allowed, isFalse);
    expect(find.text('最近一次识图进度 · 已识别'), findsNothing);
    expect(device.factReads, isEmpty);
  });

  testWidgets('R29.9.6 background, same-identity rebind and changed save invalidate consent',
      (tester) async {
    final sight = _Sight();
    final device = await open(tester, sight);
    await tap(tester, '允许山谷识图');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    await tap(tester, '确认授权识图');
    expect(sight.grants, 0);

    await tap(tester, '允许山谷识图');
    await device.link.disconnect();
    await device.bind();
    await tap(tester, '确认授权识图');
    expect(sight.grants, 0);
    expect(find.text('授权、居民或保存点已变更，请重新核对。'), findsOneWidget);

    await tap(tester, '允许山谷识图');
    sight.row['revision'] = 'e1234567-1234-1234-1234-123456789abc';
    await tap(tester, '确认授权识图');
    expect(sight.grants, 0);
    sight.row['residentId'] = 'other-resident';
    await tap(tester, '允许山谷识图');
    expect(find.text('确认授权识图'), findsNothing);
    expect(find.text('授权、居民或保存点已变更，请重新核对。'), findsOneWidget);
    expect(sight.grants, 0);
  });

  testWidgets('R29.9.6 stale permission allows reauthorization and is cleared on rebind',
      (tester) async {
    final sight = _Sight()
      ..allowed = true
      ..unavailable = true;
    final device = await open(tester, sight);
    expect(sight.checks, 0);
    await tap(tester, '核对识图状态');
    expect(find.textContaining('山谷未开放保存点画面'), findsOneWidget);
    expect(sight.stages, 0);
    sight.unavailable = false;
    await tap(tester, '重新授权识图');
    await tap(tester, '确认授权识图');
    expect(sight.grants, 1);

    final identity = await device.link.binding();
    final before = sight.checks;
    device.row = {...original, 'residentId': 'other-resident'};
    await tap(tester, '核对最近一竿');
    await tap(tester, '取消');
    expect(sight.revoked, 0);
    expect(await device.link.binding(), identity);
    await tap(tester, '核对最近一竿');
    await tap(tester, '确认绑定');
    expect(await device.link.binding(), isNotNull);
    expect(await device.link.binding(), isNot(identity));
    expect(sight.revoked, 1);
    expect(sight.checks, before);
    expect(find.text('允许山谷识图'), findsOneWidget);
  });

  testWidgets('R29.9.6 disconnect clears local vision permission without game access',
      (tester) async {
    final sight = _Sight()
      ..allowed = true
      ..unavailable = true;
    final device = await open(tester, sight);
    await tap(tester, '解除本机绑定');
    expect(device.token, isNull);
    expect(sight.revoked, 1);
    expect(sight.checks, 0);
    expect(find.text('山谷识图'), findsNothing);
  });
}
