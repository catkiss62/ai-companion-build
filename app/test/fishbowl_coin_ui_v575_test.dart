import "package:ai_companion_localfirst/core/fishbowl/island_store.dart";
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/presentation/app_theme.dart';
import 'package:ai_companion_localfirst/core/presentation/whale_motion.dart';
import 'package:ai_companion_localfirst/features/fishbowl/fishbowl_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

final _now = DateTime.utc(2026, 12, 13, 3);

Map<String, dynamic> _wallet() => {
  'id': 'f1',
  'name': '鲸鱼',
  'binding': 'binding-a',
  'epoch': 7,
  'enabled': true,
  'autonomous': false,
  'synced': _now.millisecondsSinceEpoch,
  'state': 'in_town',
  'cents': 200,
  'quotas': islandQuotas,
  'spent': '1.62',
  'piggy': '9.50',
  'websiteDayCents': 500,
  'coinBalance': '37',
  'coinRate': '0.021',
  'coinRateDay': '0.02',
  'coinLimit': '100',
  'coinLeft': '72.5',
  'coinReferenceLeft': '88',
  'coinSpent': '12',
  'coinPending': 1,
  'localLeftMicros': 1450000,
  'canSpend': true,
  'coinHistory': [
    {
      'kind': 'purchase',
      'at': _now.millisecondsSinceEpoch,
      'coins': '4',
      'yuan': '0.03',
      'label': '座位费',
      'turn': 'internal_turn_do_not_send',
      'receipt': 'internal_receipt_do_not_send',
    },
    {'kind': 'exchange', 'at': 0, 'coins': '75', 'yuan': '1.50', 'label': '换币'},
    {'kind': 'refund', 'at': 0, 'coins': '2', 'label': '退款'},
  ],
};

class _PageService extends Fake implements IslandService {
  _PageService(this.data);
  final Map<String, dynamic> data;
  int refreshes = 0;
  @override
  Future<Map<String, dynamic>?> current() async => data;
  @override
  Future<void> refresh(String nonce) async {
    refreshes++;
  }

  @override
  Future<List<Map<String, Object?>>> day(String nonce, int daysAgo) async => [];
}

Future<_PageService> _show(
  WidgetTester tester,
  Map<String, dynamic> profile,
) async {
  final service = _PageService(profile);
  await tester.binding.setSurfaceSize(const Size(320, 700));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      theme: CompanionAppTheme.dark(),
      builder: (context, view) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: const TextScaler.linear(1.5),
          disableAnimations: true,
        ),
        child: WhaleMotionHost(child: view!),
      ),
      home: FishbowlPage(service: service),
    ),
  );
  await tester.pumpAndSettle();
  await tester.scrollUntilVisible(find.text('饭票余额'), 100);
  await tester.pumpAndSettle();
  return service;
}

Future<void> _expand(WidgetTester tester) async {
  await tester.ensureVisible(find.text('饭票余额'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('饭票余额'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'vehicle, property and auction holds are distinct from daily spending',
    (tester) async {
      await _show(tester, {
        ..._wallet(),
        'assetSpent': '610',
        'assetRefunded': '16',
        'assetFrozen': '1500',
        'coinHistory': [
          {
            'kind': 'purchase',
            'auctionPhase': 'frozen',
            'coins': '1500',
            'label': '拍卖',
          },
          {
            'kind': 'refund',
            'auctionPhase': 'released',
            'coins': '1500',
            'label': '拍卖',
          },
        ],
      });
      expect(find.textContaining('今日支出 610 鲸币'), findsOneWidget);
      expect(find.textContaining('今日退款 16 鲸币'), findsOneWidget);
      expect(find.textContaining('冻结中 1500 鲸币'), findsOneWidget);
      expect(find.text('已用 12 鲸币'), findsOneWidget);
      await _expand(tester);
      expect(find.textContaining('竞拍冻结'), findsOneWidget);
      expect(find.textContaining('竞拍解冻'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'shared balance, actual debits and local allowance differ on narrow screens',
    (tester) async {
      final service = await _show(tester, _wallet());
      expect(find.text('37 枚'), findsOneWidget);
      expect(find.text('¥ 9.50'), findsOneWidget);
      expect(find.textContaining('¥2.00 · 100 鲸币'), findsOneWidget);
      expect(find.text('已用 12 鲸币'), findsOneWidget);
      expect(find.text('参考余量 88 鲸币'), findsOneWidget);
      expect(find.text('1 笔待核对'), findsOneWidget);
      await _expand(tester);
      expect(find.textContaining('1 鲸币折 ¥0.02\n'), findsOneWidget);
      expect(find.textContaining('1 鲸币折 ¥0.021'), findsOneWidget);
      expect(find.textContaining('最后一笔可能超出日限'), findsNothing);
      expect(find.textContaining('¥1.62'), findsOneWidget);
      expect(find.textContaining('可能包括手动兑换'), findsOneWidget);
      expect(find.textContaining('官网每日上限  ¥5.00'), findsOneWidget);
      expect(find.textContaining('超出参考也能继续消费'), findsOneWidget);
      expect(find.textContaining('4 鲸币   其中补兑 ¥0.03'), findsOneWidget);
      expect(find.text('75 鲸币   ¥1.50'), findsOneWidget);
      expect(find.text('2 鲸币'), findsOneWidget);
      expect(find.textContaining('internal_'), findsNothing);
      expect(service.refreshes, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('over-reference spending remains visible without a device veto', (
    tester,
  ) async {
    final profile = _wallet()
      ..remove('coinReferenceLeft')
      ..['coinReferenceOver'] = '17'
      ..['coinSpent'] = '117'
      ..['canSpend'] = false;
    await _show(tester, profile);
    expect(find.text('已用 117 鲸币'), findsOneWidget);
    expect(find.text('超出参考 17 鲸币'), findsOneWidget);
    expect(find.textContaining('暂缓'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'unavailable quotes stay unknown and cached wallet records are labelled',
    (tester) async {
      final profile = _wallet()
        ..remove('coinRate')
        ..remove('coinRateDay')
        ..remove('coinLimit')
        ..remove('coinLeft')
        ..remove('coinReferenceLeft')
        ..remove('localLeftMicros')
        ..remove('piggy')
        ..remove('spent')
        ..['coinWalletStale'] = true
        ..['coinHistoryStale'] = true
        ..['canSpend'] = false;
      await _show(tester, profile);
      expect(find.text('鲸币余额（旧记录）'), findsOneWidget);
      expect(find.text('参考余量 待核实'), findsOneWidget);
      expect(find.text('本机暂缓新的付费活动'), findsNothing);
      await _expand(tester);
      expect(find.text('最近交易（旧记录）'), findsOneWidget);
      expect(find.textContaining('今日换算价待核实'), findsOneWidget);
      expect(find.textContaining('¥ 0.00'), findsNothing);
      expect(find.textContaining('null'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
