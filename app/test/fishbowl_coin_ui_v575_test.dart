import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/presentation/app_theme.dart';
import 'package:ai_companion_localfirst/core/presentation/whale_motion.dart';
import 'package:ai_companion_localfirst/features/fishbowl/fishbowl_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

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

class _Profile extends Fake implements IslandStore {
  _Profile(this.data);
  final Map<String, dynamic> data;
  DateTime? observed;
  @override
  Future<Map<String, dynamic>> profile(
    String id, {
    DateTime? at,
    bool withBudget = true,
  }) async {
    if (at != null) observed = at;
    return data;
  }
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
    'shared balance, actual debits and local allowance differ on narrow screens',
    (tester) async {
      final service = await _show(tester, _wallet());
      expect(find.text('37 枚'), findsOneWidget);
      expect(find.text('¥ 9.50'), findsOneWidget);
      expect(find.textContaining('¥2.00 · 100 鲸币'), findsOneWidget);
      expect(find.text('已用 12 鲸币'), findsOneWidget);
      expect(find.text('剩余 72.5 鲸币'), findsOneWidget);
      expect(find.text('1 笔待核对'), findsOneWidget);
      await _expand(tester);
      expect(find.textContaining('1 鲸币折 ¥0.02\n'), findsOneWidget);
      expect(find.textContaining('1 鲸币折 ¥0.021'), findsOneWidget);
      expect(find.textContaining('最后一笔可能超出日限'), findsOneWidget);
      expect(find.textContaining('¥1.62'), findsOneWidget);
      expect(find.textContaining('可能包括手动兑换'), findsOneWidget);
      expect(find.textContaining('官网每日上限  ¥5.00'), findsOneWidget);
      expect(find.textContaining('本机剩余额度  ¥1.45'), findsOneWidget);
      expect(find.textContaining('4 鲸币   其中补兑 ¥0.03'), findsOneWidget);
      expect(find.text('75 鲸币   ¥1.50'), findsOneWidget);
      expect(find.text('2 鲸币'), findsOneWidget);
      expect(find.textContaining('internal_'), findsNothing);
      expect(service.refreshes, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'unavailable quotes stay unknown and cached wallet records are labelled',
    (tester) async {
      final profile = _wallet()
        ..remove('coinRate')
        ..remove('coinRateDay')
        ..remove('coinLimit')
        ..remove('coinLeft')
        ..remove('localLeftMicros')
        ..remove('piggy')
        ..remove('spent')
        ..['coinWalletStale'] = true
        ..['coinHistoryStale'] = true
        ..['canSpend'] = false;
      await _show(tester, profile);
      expect(find.text('鲸币余额（旧记录）'), findsOneWidget);
      expect(find.text('剩余 待核实'), findsOneWidget);
      expect(find.text('本机暂缓新的付费活动'), findsOneWidget);
      await _expand(tester);
      expect(find.text('最近交易（旧记录）'), findsOneWidget);
      expect(find.textContaining('今日换算价待核实'), findsOneWidget);
      expect(find.textContaining('¥ 0.00'), findsNothing);
      expect(find.textContaining('null'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  test(
    'one status read, cached coin data and no raw transaction history',
    () async {
      final profile = _Profile(_wallet());
      var calls = 0;
      final raw = <String, dynamic>{
        'fish_id': 'f1',
        'piggy_yuan': '8.50',
        'today_town_spend_yuan': '1.97',
      };
      final api = IslandService(
        store: profile,
        clock: () => _now,
        readCredential: () async => jsonEncode({
          'id': 'f1',
          'nonce': 'binding-a',
          'token': 'fbo_local_only',
        }),
        writeCredential: (_) async {},
        eraseCredential: () async {},
        client: IslandClient(
          open: () => MockClient((request) async {
            expect(request.url.path.endsWith('/status'), isTrue);
            calls++;
            return http.Response.bytes(utf8.encode(jsonEncode(raw)), 200);
          }),
        ),
      );
      Future<String> balance() =>
          api.privateIslandRead('binding-a', 7, '余额', {});
      final reply = await balance();
      expect(calls, 1);
      expect(profile.observed, _now);
      expect(reply, contains('8.50'));
      expect(reply, isNot(contains('9.50')));
      expect(reply, contains('1.97'));
      expect(reply, contains('上次同步'));
      expect(reply, contains('37'));
      expect(reply, contains('72.5'));
      expect(reply, contains('0.021'));
      expect(reply, contains('不重复计费'));
      expect(reply, isNot(contains('internal_')));
      expect(reply, isNot(contains('fbo_')));
      expect(reply, isNot(contains('座位费')));
      raw['currency'] = 'USD';
      await expectLater(balance(), throwsA(isA<IslandError>()));
      raw.remove('currency');
      raw['fish_id'] = 'f2';
      await expectLater(balance(), throwsA(isA<IslandError>()));
      raw['fish_id'] = 'f1';
      raw['piggy_stale'] = true;
      await expectLater(balance(), throwsA(isA<IslandError>()));
    },
  );
}
