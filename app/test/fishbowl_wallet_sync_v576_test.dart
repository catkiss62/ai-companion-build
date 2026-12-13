import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/presentation/whale_motion.dart';
import 'package:ai_companion_localfirst/features/fishbowl/fishbowl_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Activity extends Fake implements IslandService {
  final Map<String, dynamic> data = {
    'id': 'fish',
    'binding': 'local',
    'enabled': true,
    'autonomous': false,
    'cents': 200,
    'piggy': '3.25',
    'coinSpent': '0',
    'synced': 1,
  };
  int refreshes = 0;
  @override
  Future<void> refresh(String nonce) async {
    refreshes++;
  }

  @override
  Future<Map<String, dynamic>> current() async => {...data};
  @override
  Future<List<Map<String, Object?>>> day(String nonce, int daysAgo) async => [];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  testWidgets('missing wallet stays visible, resume loads the local snapshot', (
    tester,
  ) async {
    final service = _Activity();
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, view) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: WhaleMotionHost(child: view!),
        ),
        home: FishbowlPage(service: service),
      ),
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('鲸币余额'), 100);
    expect(find.text('已用 待核实'), findsOneWidget);
    expect(find.text('已用 0 鲸币'), findsNothing);
    expect(find.text('¥ 3.25'), findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    service.data.addAll({
      'coinBalance': '0',
      'coinSpent': '4',
      'coinLimit': '200',
      'coinLeft': '196',
      'coinRateEstimated': true,
      'coinRateEstimate': '0.01',
    });
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('0 枚'), findsOneWidget);
    expect(find.text('已用 4 鲸币'), findsOneWidget);
    expect(find.text('剩余 约 196 鲸币'), findsOneWidget);
    expect(service.refreshes, 1);
      service.data['coinBalance'] = '23';
      await tester.pump(const Duration(hours: 24));
      await tester.pumpAndSettle();
      expect(find.text('23 枚'), findsOneWidget);
      expect(service.refreshes, greaterThan(1));
    expect(tester.takeException(), isNull);
  });

  group('wallet snapshot', () {
    late DateTime now;
    late IslandService service;
    late String nonce;
    late Map<String, Object?> mine;
    late List<Object> bill;
    late bool cross;
    late int looks;
    late int bills;
    setUp(() async {
      now = DateTime.utc(2026, 12, 13, 15, 59, 55);
      cross = false;
      looks = 0;
      bills = 0;
      mine = {
        'ok': true,
        'topic': '我的',
        'text': '已查询',
        'balance_coin': 93,
        'yuan_per_coin': 0.02,
      };
      bill = [];
      final db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          singleInstance: false,
          version: 13,
          onCreate: (db, _) => IslandStore.create(db),
        ),
      );
      addTearDown(db.close);
      String? credential;
      service = IslandService(
        store: IslandStore(open: () async => db),
        readCredential: () async => credential,
        writeCredential: (s) async {
          credential = s;
        },
        eraseCredential: () async {
          credential = null;
        },
        clock: () => now,
        decide:
            ({
              required lane,
              required messages,
              required cancelled,
              window,
              fixedHigh = false,
            }) async => {'action': 'none', 'next_wake': 10},
        client: IslandClient(
          open: () => MockClient((request) async {
            final path = request.url.pathSegments.last;
            if (path == 'spending') bills++;
            if (request.url.path.contains('/turns/')) {
              return http.Response('{"ok":true}', 200);
            }
            if (path == 'look') {
              looks++;
              if (cross) now = now.add(const Duration(seconds: 10));
            }
            final data = switch (path) {
              'status' => {
                'fish_id': 'fish_mine',
                'outside_state': 'in_town',
                'piggy_yuan': '3.25',
              },
              'look' => mine,
              'static' => {
                'version': 'abc123',
                'blocks': {'rules': '当前岛规'},
              },
              'turns' => {
                'turns': [
                  {
                    'turn_id': 'ot_${now.millisecondsSinceEpoch}',
                    'kind': 'agency',
                    'deadline': now.millisecondsSinceEpoch / 1000 + 115,
                    'packet': {
                      'messages': [
                        {'role': 'user', 'content': '岛上走走'},
                      ],
                      'reply': {'format': 'json', 'max_chars': 1600},
                      'actions': ['none'],
                      'isle': {'within_s': 120, 'static': 'abc123'},
                    },
                  },
                ],
              },
              'settings' => {
                'settings': {'paused': false},
              },
              'receipts' => {'receipts': []},
              'album' => {'items': [], 'making': [], 'given_back': []},
              'spending' => {
                'fish_id': 'fish_mine',
                'currency': 'CNY',
                'items': bill,
              },
              'bonds' => {'ties': []},
              'social' => {'fish_id': 'fish_mine'},
              'phone' => {'meets': []},
              _ => throw StateError(path),
            };
            return http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
          }),
        ),
      );
      await service.bind('fbo_fixture');
      nonce = (await service.current())!['binding'];
      await service.enable(nonce, true);
    });

    test(
      'pending order cannot block its own statement check or starve a quote retry',
      () async {
        now = DateTime.utc(2026, 12, 13, 7);
        await service.setAutonomous(nonce, true);
        final epoch = (await service.current())!['epoch'];
        final stamp = now.millisecondsSinceEpoch;
        await (await service.store.db).insert('island_coin_orders', {
          'fish': 'fish_mine',
          'turn': 'ot_old',
          'epoch': epoch,
          'day': '2026-12-13',
          'checked': stamp,
          'expires': stamp + 100000,
          'kind': 'act',
          'yuan': 10000000,
          'phase': 'sent',
          'sent_at': stamp,
        });
        expect((await service.current())!['canSpend'], false);
        mine.remove('yuan_per_coin');
        for (final minute in [0, 1, 2, 5, 9, 10]) {
          now = DateTime.utc(2026, 12, 13, 7, minute);
          if (minute == 10) mine['yuan_per_coin'] = 0.05;
          await service.pollOnce(
            awake: () async => true,
            suggestion: () async => '',
          );
        }
        expect(bills, 6);
        expect(looks, 2);
        final result = (await service.current())!;
        expect(result['coinBalance'], '93');
        expect(result['coinRateDay'], '0.05');
        expect(result['coinPending'], 1);
      },
    );

    test(
      'the same private look updates only wallet fields without a second read',
      () async {
        final synced = (await service.current())!['synced'];
        now = now.add(const Duration(seconds: 1));
        await service.queryIsland(nonce, '我的');
        final profile = (await service.current())!;
        expect(looks, 1);
        expect(profile['coinBalance'], '93');
        expect(profile['coinRateDay'], '0.02');
        expect(profile['coinBalanceAt'], now.millisecondsSinceEpoch);
        expect(profile['synced'], synced);
        expect(IslandService.verifiedUsage(profile, now), isEmpty);
        mine['coin_stale'] = true;
        mine['balance_coin'] = 888;
        await service.queryIsland(nonce, '我的');
        expect((await service.current())!['coinBalance'], '93');
        mine['fish_id'] = 'unrelated';
        await expectLater(
          service.queryIsland(nonce, '我的'),
          throwsA(isA<IslandError>()),
        );
        expect((await service.current())!['coinBalance'], '93');
        final diag = (await service.diagnostics())['wallet'] as Map;
        expect(diag['balance'], 'read');
        for (final token in ['93', 'fish_mine', 'fbo_', '已查询', '0.02']) {
          expect(jsonEncode(diag), isNot(contains(token)));
        }
      },
    );

    test(
      'zero requires a fresh attributed statement, unknown entries never imply zero',
      () async {
        await service.refresh(nonce);
        final fresh = (await service.current())!;
        expect(IslandService.verifiedUsage(fresh, now), '0');
        expect(
          IslandService.verifiedUsage({...fresh, 'coinPending': 1}, now),
          isEmpty,
        );
        expect(
          IslandService.verifiedUsage(
            fresh,
            now.add(const Duration(seconds: 10)),
          ),
          isEmpty,
        );
        bill.add({'kind': 'future_kind', 'qty': 20});
        await service.refresh(nonce);
        expect(
          IslandService.verifiedUsage((await service.current())!, now),
          isEmpty,
        );
      },
    );

    test(
      'a refresh crossing Beijing midnight cannot set the new day quote',
      () async {
        cross = true;
        await service.refresh(nonce);
        final previous = (await service.current())!;
        expect(previous['coinWalletStale'], true);
        expect(previous['coinRateDay'], isNull);
        expect(IslandService.verifiedUsage(previous, now), isEmpty);
        cross = false;
        mine['yuan_per_coin'] = 0.03;
        await service.refresh(nonce);
        expect((await service.current())!['coinRateDay'], '0.03');
      },
    );
  });
}
