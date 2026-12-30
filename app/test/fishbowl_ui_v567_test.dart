import 'dart:async';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/presentation/app_theme.dart';
import 'package:ai_companion_localfirst/core/presentation/whale_motion.dart';
import 'package:ai_companion_localfirst/features/fishbowl/fishbowl_page.dart';
import 'package:ai_companion_localfirst/features/fishbowl/island_conversations_page.dart';
import 'package:ai_companion_localfirst/features/fishbowl/island_photos.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _Rows = List<Map<String, Object?>>;

class _Trip extends Fake implements IslandService {
  final at = DateTime.utc(2026, 12, 12, 10, 41).millisecondsSinceEpoch;
  String binding = 'slot-a';
  int epoch = 1;
  int recordReads = 0;
  Completer<IslandGameRecord>? delayedRecord;
  bool enabled = true;
  bool? here = true;
  bool? open = true;
  bool failed = false;
  String? division;
  String? rules;
  int journalReads = 0;
  @override
  Future<({String text, bool spend, bool promise})> islandRules(
    String nonce, {required Future<bool> Function() cancelled}
  ) async {
    journalReads++;
    if (rules == null) throw const IslandError('unavailable');
    return (text: rules!, spend: true, promise: false);
  }
  int refreshes = 0;
  int dayReads = 0;
  String? action;
  int reads = 0;
  int? savedCents;
  Map<String, int>? savedLimits;
  String? error;
  String detail = '已请岛服安排新的决定回合。';
  String receipt = '在店里喝茶';
  String? stage;
  String assets = '';
  Completer<_Rows>? delayed;
  int count = 1;
  String line = '在家歇着，没在镇上哪个地方';
  @override
  Future<Map<String, dynamic>> current() async => {
    'binding': binding,
    'epoch': epoch,
    'id': binding,
    'name': '丶浅浅',
    'enabled': enabled,
    'autonomous': enabled,
    'synced': at,
    'nowAt': at,
    'now': line,
    'divisionLine': ?division,
    'isleHere': here,
    'isleOpen': open,
    'isleHint': '仍可查看最近的回执',
    if (assets.isNotEmpty) 'isleInfo': assets,
    'state': 'in_town',
    'cents': 100,
    'quotas': {'photo': 5, 'art': 2, 'paint': 2, 'song': 2},
  };

  @override
  Future<IslandGameRecord> recentGameRecord(String nonce) async {
    recordReads++;
    if (nonce != binding) throw StateError('wrong binding');
    if (delayedRecord != null) return delayedRecord!.future;
    return const IslandGameRecord('门后比赛 · 第三名');
  }

  @override
  Future<void> configure(String nonce, int cents, Map<String, int> quotas) async {
    savedCents = cents;
    savedLimits = quotas;
  }

  @override
  Future<void> refresh(String nonce) async {
    refreshes++;
    if (failed) throw const IslandError('这次没有连上岛服');
  }

  @override
  Future<_Rows> day(String nonce, int daysAgo) async {
    dayReads++;
    return [
      {'at': at, 'detail': receipt, 'label': '已完成', 'spent': '0.20',
       'stage': ?stage, 'action': ?action},
    ];
  }

  @override
  Future<_Rows> decisions(String nonce) async {
    reads++;
    if (error != null) throw IslandError(error!);
    if (delayed != null) return delayed!.future;
    return [
      for (var i = 0; i < count; i++)
        {
          'at': at - i * 60000,
          'title': '第${i + 1}条 · 去镜湖',
          if (i == 0) 'travelTime': '岛服预计 5 分钟 · 提交后已过 3 分钟',
          'state': i == 0 ? '已交回合' : '未办成',
          'detail': i == 0 ? detail : '原来的店已经打烊了。',
        },
    ];
  }
}

Widget _page(_Trip service, {double scale = 1}) => MaterialApp(
  theme: CompanionAppTheme.dark(),
  builder: (context, view) => MediaQuery(
    data: MediaQuery.of(
      context,
    ).copyWith(textScaler: TextScaler.linear(scale), disableAnimations: true),
    child: WhaleMotionHost(child: view!),
  ),
  home: FishbowlPage(service: service),
);

Future<void> _show(WidgetTester tester, _Trip trip, {double scale = 1}) async {
  await tester.pumpWidget(_page(trip, scale: scale));
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, String label) async {
  await tester.ensureVisible(find.text(label));
  await tester.pumpAndSettle();
  await tester.tap(find.text(label));
  await tester.pumpAndSettle();
}

void main() {
  const recordButton = '近期战绩';

  testWidgets('game record is an explicit read independent of wallet refresh', (tester) async {
    final trip = _Trip()..failed = true;
    await _show(tester, trip);
    expect(trip.recordReads, 0);
    await tester.scrollUntilVisible(find.text(recordButton), 140);
    await _tap(tester, recordButton);
    expect(find.text('岛上近期战绩'), findsOneWidget);
    expect(find.byWidgetPredicate((w) => w is SelectableText && w.data == '门后比赛 · 第三名'),
        findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(trip.recordReads, 1);
    expect(trip.refreshes, 1);
    await tester.scrollUntilVisible(find.text('这次没有连上岛服'), -140);
    expect(find.text('这次没有连上岛服'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a slow game record cannot cross a new epoch on the same binding', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 710));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final trip = _Trip()..delayedRecord = Completer<IslandGameRecord>();
    await _show(tester, trip);
    await tester.scrollUntilVisible(find.text(recordButton), 140);
    await _tap(tester, recordButton);
    expect(trip.recordReads, 1);
    expect(find.text('查询中…'), findsOneWidget);
    trip.epoch++;
    trip.delayedRecord!.complete(const IslandGameRecord('旧战绩'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text(recordButton), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('R29.5 phone menu is independent of album and returns to the narrow activity page', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 660));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final trip = _Trip();
    await _show(tester, trip, scale: 1.5);
    final phone = find.byTooltip('岛上通信记录');
    final album = find.byTooltip('岛上相册');
    expect(find.descendant(of: find.byType(AppBar), matching: phone), findsOneWidget);
    // R29.7.8 Only the first two actions swap places, including on narrow screens.
    final refresh = find.byTooltip('刷新');
    final settings = find.byTooltip('设置');
    expect(tester.getCenter(phone).dx, lessThan(tester.getCenter(album).dx));
    expect(tester.getCenter(album).dx, lessThan(tester.getCenter(refresh).dx));
    expect(tester.getCenter(refresh).dx, lessThan(tester.getCenter(settings).dx));

    Future<void> openMenu() async {
      await tester.tap(phone);
      await tester.pumpAndSettle();
      expect(find.text('小手机').hitTestable(), findsOneWidget);
      expect(find.text('串门记录').hitTestable(), findsOneWidget);
      expect(find.byType(IslandConversationsPage), findsNothing);
    }

    await openMenu();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('小手机'), findsNothing);
    expect(find.text('串门记录'), findsNothing);
    expect(find.byType(IslandConversationsPage), findsNothing);

    // Only check navigation here. R28 separately exercises real reader content.
    for (final label in ['小手机', '串门记录']) {
      await openMenu();
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
      final page = tester.widget<IslandConversationsPage>(find.byType(IslandConversationsPage));
      expect(page.title, label);
      expect(find.byType(IslandPhotosPage), findsNothing);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(phone.hitTestable(), findsOneWidget);
    }
    await tester.tap(album);
    await tester.pumpAndSettle();
    expect(find.byType(IslandPhotosPage), findsOneWidget);
    expect(find.byType(IslandConversationsPage), findsNothing);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(trip.refreshes, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('pending trip follows local receipt once and stops polling', (tester) async {
    final trip = _Trip()..action = 'walk'..stage = '待核对'..failed = true;
    await _show(tester, trip);
    expect(find.byTooltip('岛上相册'), findsOneWidget);
    expect(find.byTooltip('岛上通信记录').hitTestable(), findsOneWidget);
    expect(find.text('串门记录'), findsNothing);
    expect(find.text('小手机'), findsNothing);
    expect(find.text('待核对　¥0.20'), findsOneWidget);
    final reads = trip.dayReads;
    trip.stage = '已到达';
    await tester.pump(const Duration(seconds: 13));
    await tester.pumpAndSettle();
    expect(find.text('已到达　¥0.20'), findsOneWidget);
    expect(find.text('这次没有连上岛服'), findsOneWidget);
    await tester.pump(const Duration(seconds: 26));
    expect(trip.dayReads, reads + 1);
    expect(trip.refreshes, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('district caption and local rules are independent, lazy and refresh on reopen', (tester) async {
    final trip = _Trip()..division = '南港坊住户 · 在东滩镇串门';
    await _show(tester, trip);
    expect(find.text(trip.division!), findsOneWidget);
    expect(trip.journalReads, 0);
    await _tap(tester, '岛上守则');
    expect(find.text('当前没有记录文字守则'), findsNothing);
    trip.rules = '平常多去环岛看看。';
    await _tap(tester, '暂时读不到守则，点此重试');
    expect(find.text(trip.rules!), findsOneWidget);
    expect(find.textContaining('请客、送礼'), findsOneWidget);
    await _tap(tester, '岛上守则');
    trip.rules = '';
    await _tap(tester, '岛上守则');
    expect(find.text('当前没有记录文字守则'), findsOneWidget);
    expect(find.textContaining('请客、送礼'), findsOneWidget);
    expect(trip.journalReads, 3);
    expect(trip.refreshes, 1);
  });

  for (final lines in [1, 100]) {
    testWidgets('asset card stays selectable across repeated expansion ($lines lines)', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(360, 710));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final trip = _Trip()..assets = List.filled(lines, '住处：湖边的民宿').join('\n');
      await _show(tester, trip);
      const title = '岛上资产与住处';
      await tester.scrollUntilVisible(find.text(title), 180, maxScrolls: 35);
      await tester.pumpAndSettle();
      final before = trip.refreshes;
      for (var i = 0; i < 2; i++) {
        await _tap(tester, title);
        expect(tester.takeException(), isNull);
        expect(
          find.byWidgetPredicate((w) => w is SelectableText && w.data == trip.assets),
          findsOneWidget,
        );
        await _tap(tester, title);
        expect(tester.takeException(), isNull);
        expect(find.text(trip.assets), findsNothing);
      }
      expect(trip.refreshes, before);
    });
  }

  testWidgets('decisions show the latest 30 and preserve the separate receipt timeline', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 645));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final trip = _Trip()..count = 32;
    await _show(tester, trip, scale: 1.5);
    expect(find.text('在鱼缸岛上'), findsOneWidget);
    expect(find.textContaining('在家歇着'), findsNothing);
    expect(trip.reads, 0);
    await _tap(tester, '她的决定');
    expect(find.text('已交回合'), findsOneWidget);
    expect(find.text('12/12 18:41'), findsOneWidget);
    expect(find.text('岛服预计 5 分钟 · 提交后已过 3 分钟'),findsOneWidget);
    expect(find.textContaining('实际到达'), findsOneWidget);
    expect(find.text('在店里喝茶'), findsNothing);
    await tester.scrollUntilVisible(find.text('第30条 · 去镜湖'), 260, maxScrolls: 60);
    await tester.pumpAndSettle();
    expect(find.text('第31条 · 去镜湖'), findsNothing);
    await tester.scrollUntilVisible(find.text('岛上行程'), -320, maxScrolls: 60);
    await _tap(tester, '岛上行程');
    expect(find.text('在店里喝茶'), findsOneWidget);
    expect(find.text('已交回合'), findsNothing);
    expect(trip.refreshes, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'local decisions update on screen only, pause and survive resume without server reads',
    (tester) async {
      final trip = _Trip();
      await _show(tester, trip);
      await _tap(tester, '她的决定');
      expect(trip.reads, 1);
      trip.detail = '服务端已接受行程';
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(find.text(trip.detail), findsOneWidget);
      expect(trip.reads, 2);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump(const Duration(seconds: 11));
      expect(trip.reads, 2);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(trip.reads, 3);
      await _tap(tester, '岛上行程');
      await tester.pump(const Duration(seconds: 11));
      expect(trip.reads, 3);
      expect(trip.refreshes, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('old binding cannot reappear from a slow local decision query', (tester) async {
    final trip = _Trip()..delayed = Completer<_Rows>();
    await _show(tester, trip);
    await tester.tap(find.text('她的决定'));
    await tester.pump();
    expect(trip.reads, 1);
    await tester.pump(const Duration(seconds: 7));
    expect(trip.reads, 1);
    final old = trip.delayed!;
    trip.binding = 'slot-b';
    trip.delayed = null;
    await tester.tap(find.byTooltip('刷新'));
    await tester.pumpAndSettle();
    old.complete([
      {'at': trip.at, 'title': '旧鱼号记录', 'detail': '', 'state': '已完成'},
    ]);
    await tester.pumpAndSettle();
    await _tap(tester, '她的决定');
    expect(find.text('旧鱼号记录'), findsNothing);
    expect(find.text('第1条 · 去镜湖'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'online connection is distinct from island location and paused sync remains historical',
    (tester) async {
      final trip = _Trip()..here = false;
      await _show(tester, trip);
      expect(find.text('暂不在岛上'), findsOneWidget);
      expect(find.textContaining('已在线'), findsOneWidget);
      expect(find.text('仍可查看最近的回执'), findsOneWidget);
      trip.open = false;
      await tester.tap(find.byTooltip('刷新'));
      await tester.pumpAndSettle();
      expect(find.text('岛上暂未开放'), findsOneWidget);
      trip.open = true;
      trip.here = true;
      trip.failed = true;
      await tester.tap(find.byTooltip('刷新'));
      await tester.pumpAndSettle();
      expect(find.textContaining('上次同步时在线'), findsOneWidget);
      expect(find.textContaining('已在线'), findsNothing);
      await _tap(tester, '她的决定');
      expect(find.text(trip.detail), findsOneWidget);
      expect(find.text('这次没有连上岛服'), findsOneWidget);
    },
  );

  testWidgets('disabled sync allows read-only retry without a subscription', (tester) async {
    final trip = _Trip()
      ..enabled = false
      ..error = '无法打开本机记录';
    await _show(tester, trip);
    expect(find.text('串门记录'), findsNothing);
    expect(find.text('小手机'), findsNothing);
    expect(find.byTooltip('岛上通信记录'), findsNothing);
    expect(find.byTooltip('岛上相册'), findsNothing);
    expect(find.text(recordButton), findsNothing);
    expect(trip.recordReads, 0);
    await _tap(tester, '她的决定');
    expect(find.text('无法打开本机记录'), findsOneWidget);
    trip.error = null;
    trip.count = 0;
    await _tap(tester, '重试');
    expect(find.text('还没有决定记录'), findsOneWidget);
    await tester.pump(const Duration(seconds: 11));
    expect(trip.reads, 2);
    expect(trip.refreshes, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('narrow budget editor keeps prices in cents and a disabled photo quota', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 660));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final trip = _Trip();
    await _show(tester, trip, scale: 1.5);
    await tester.tap(find.byTooltip('设置'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('岛上通信记录'), findsNothing);
    expect(find.byTooltip('岛上相册'), findsNothing);
    await tester.scrollUntilVisible(find.text('消费参考与每周次数'), 140);
    await _tap(tester, '消费参考与每周次数');
    expect(find.textContaining('确认退款或拒单后释放'), findsOneWidget);
    expect(find.textContaining('仍可自主消费'), findsOneWidget);
    expect(find.textContaining('点歌同时参考日常金额'), findsOneWidget);
    final label = find.text('每日参考金额（元）');
    final scroll = find.ancestor(
      of: label, matching: find.byType(SingleChildScrollView),
    ).first;
    expect(tester.getTopLeft(label).dy, greaterThanOrEqualTo(tester.getTopLeft(scroll).dy));
    final inputs = find.byType(TextField);
    await tester.enterText(inputs.at(0), '1.50');
    await tester.ensureVisible(inputs.at(1));
    await tester.enterText(inputs.at(1), '0');
    await _tap(tester, '保存');
    expect(trip.savedCents, 150);
    expect(trip.savedLimits, {'photo': 0, 'art': 2, 'paint': 2, 'song': 2});
    expect(tester.takeException(), isNull);
  });

  testWidgets('returning to receipts reflects local events without promoting cached status', (
    tester,
  ) async {
    final trip = _Trip()..failed = true;
    await _show(tester, trip);
    await _tap(tester, '她的决定');
    trip.receipt = '已经走到了镜湖';
    trip.stage = '已到达';
    await _tap(tester, '岛上行程');
    expect(find.text(trip.receipt), findsOneWidget);
    expect(find.text('已到达　¥0.20'), findsOneWidget);
    expect(find.text('这次没有连上岛服'), findsOneWidget);
    expect(find.textContaining('上次同步时在线'), findsOneWidget);
    expect(find.textContaining('已在线'), findsNothing);
    expect(trip.refreshes, 1);
    expect(tester.takeException(), isNull);
  });
}
