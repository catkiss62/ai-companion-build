import 'support/dsh_events.dart';
import 'dart:async';
import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_model.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/features/fishbowl/fishbowl_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  late Database db;
  late IslandService service;
  late IslandStore store;
  final calls = <String>[];
  final facts = <Map<String, Object?>>[];
  String? credential;
  var now = DateTime.utc(2026, 12, 13, 16, 1);
  var offline = false;
  var mismatched = false;
  var hidden = false;
  var billingMissing = false;
  var bondsDown=false,emptyBonds=false,oldData=false;
  var eventPage=<String,dynamic>{'items':[], 'next':null};
  final after=<String?>[];
  Completer<void>? receiptsGate;
  Completer<void>? entered;
  Future<http.Response> mock(http.Request req) async {
    expect(req.method, {'look','settings'}.contains(req.url.pathSegments.last) ? 'POST' : 'GET');
    expect(req.followRedirects, isFalse);
    expect(req.url.host, anyOf('api.fishbowltown.com', 'fishbowltown.com'));
    final kind = req.url.pathSegments.last;
    calls.add(kind);
    if (offline) throw http.ClientException('offline');
    final token = req.headers['Authorization'];
    if (token == 'Bearer fbo_bad') return http.Response('fbo_bad', 401);
    final id = mismatched
        ? 'other'
        : token == 'Bearer fbo_test2'
        ? 'f2'
        : 'f1';
    final ts = now.millisecondsSinceEpoch / 1000;
    Object data;
    switch (kind) {
      case 'events': after.add(req.url.queryParameters['after']);data=eventPage;break;
      case 'settings':
        expect(jsonDecode(req.body), isEmpty);
        data={'settings':{'paused':true,'day_cap_cents':150}};
        break;
      case 'status':
        data = {
          'fish_id': id,
          'town_name': '丶浅浅',
          'outside_state': 'paused',
          'piggy_yuan': '1.00',
          'today_town_spend_yuan': '0.0004',
        };
        break;
      case 'receipts':
        entered?.complete();
        await receiptsGate?.future;
        data = {
          'receipts': hidden
              ? []
              : [
                  for (final state in ['done', 'refused', 'queued'])
                    {
                      'receipt_id': state,
                      'ts': ts,
                      'state': state,
                      'ok': state != 'refused',
                      'action': 'goto',
                      'reason': '岛服 $state fbo_private',
                      'spent_yuan': '0.0040',
                    },
                ],
        };
        break;
      case 'album':
        data = {'fish_id': id, 'items': [], 'making': [], 'given_back': []};
        break;
      case 'social':
        data = {'今天的社交预算': '0.50', '今天还能花': '0.38'};
        break;
      case 'look':
        expect(jsonDecode(req.body), {
          'read': {'topic': '我的'},
        });
        data = {'ok': true, 'text': '鲸币 37，住在民宿'};
        break;
      case 'spending':
        if (billingMissing) return http.Response('{}', 404);
        data = {'fish_id': id, 'today': '0.0040'};
        break;
      case 'phone':
        data={'meets':[]}; break;
      case 'bonds':
        if(bondsDown) return http.Response('{}',503);
        if(emptyBonds){data={'ties':[]};break;}
        data = {
          'ties': [
            {
              'kind': 'promise',
              'who_name': '阿鱼',
              'what': '吃饭',
              'due': ts + 3600,
            },
            {'kind': 'crush', 'who_name': '其他'},
          ],
        };
        break;
      default:
        fail('unexpected endpoint $kind');
    }
    return http.Response.bytes(utf8.encode(jsonEncode(data)), 200,headers:{if(oldData) 'X-Town-Stale':'1'});
  }

  setUp(() async {
    offline = false;
    mismatched = false;
    hidden = false;
    billingMissing = false;
    after.clear();eventPage={'items':[], 'next':null};bondsDown=false;emptyBonds=false;oldData=false;
    receiptsGate = null;
    entered = null;
    calls.clear();
    facts.clear();
    credential = null;
    now = DateTime.utc(2026, 12, 13, 16, 1);
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 1,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    store = IslandStore(open: () async => db);
    service = IslandService(
      client: IslandClient(open: () => MockClient(mock)),
      store: store,
      clock: () => now,
      readCredential: () async => credential,
      writeCredential: (v) async {
        credential = v;
      },
      eraseCredential: () async {
        credential = null;
      },
      recap: (rows, stop) async {
        facts.addAll(rows);
        return '在岛上散步。';
      },
    );
  });
  tearDown(() => db.close());

  test('stale transport and an unavailable relation source preserve confirmed appointments until a real cancellation',()async{
    await service.bind('fbo_test');final nonce=(await service.current())!['binding'] as String;
    await service.enable(nonce,true);await service.refresh(nonce);
    final first=(await service.current())!;
    expect(first['promises'],isNotEmpty);
    bondsDown=true;await service.refresh(nonce);final missing=(await service.current())!;
    expect(missing['promises'],first['promises']);expect(missing['bondsAt'],first['bondsAt']);
    bondsDown=false;oldData=true;emptyBonds=true;
    await service.refresh(nonce);expect((await service.current())!['stale'],true);
    expect((await service.current())!['promises'],first['promises']);
    oldData=false;await service.refresh(nonce);expect((await service.current())!['promises'],isEmpty);
  });
  test('event cursor and confirmed facts survive restart with sync alone; a repeated visit becomes one story',()async{
    await service.bind('fbo_test');
    final nonce=(await service.current())!['binding'] as String;
    await service.syncEventsOnce(); expect(after,isEmpty);
    await service.enable(nonce,true);
    final ts=now.millisecondsSinceEpoch~/1000;
    final visit={'id':1,'kind':'visit','ts':ts,'data':{'visit_id':'visit88','with_name':'阿雨','summary':'在书店聊到了推理小说'}};
    eventPage={'items':[visit,{'id':2,'kind':'decided','ts':ts,'data':{'source':'auto','facts':'补兑了鲸币'}}],'next':2};
    await service.syncEventsOnce();
    expect(after,[null]);expect((await service.current())!['autonomous'],false);
    expect((await db.query('island_stories')).length,1);
    expect(await db.query('receipts',where:'label=?',whereArgs:['自动兑换']),hasLength(1));
    now=now.add(const Duration(minutes:2));eventPage={'items':[{...visit,'id':3}],'next':3};
    await service.syncEventsOnce();expect(after,[null,'2']);expect(await db.query('island_stories'),hasLength(1));
    await service.enable(nonce,false);now=now.add(const Duration(minutes:2));await service.syncEventsOnce();expect(after,hasLength(2));
  });
  test('server deadline and monotonic time bound first-channel thinking', () {
    var elapsed = Duration.zero;
    final start = now.millisecondsSinceEpoch ~/ 1000;
    final quick = IslandModelWindow.fromPacket(
      {'deadline': start + 25},
      now,
      elapsed: () => elapsed,
    );
    final long = IslandModelWindow.fromPacket(
      {
        'deadline': start + 180,
        'packet': {
          'isle': {'within_s': 120},
        },
      },
      now,
      elapsed: () => elapsed,
    );
    expect(quick.modelTime.inSeconds, 23);
    expect(long.modelTime.inSeconds, 118);
    elapsed = const Duration(seconds: 12);
    expect(quick.effort(), ReasoningEffort.low);
    expect(quick.effort(fixedHigh: true), ReasoningEffort.high);
    expect(long.effort(), ReasoningEffort.high);
    elapsed = const Duration(seconds: 24);
    expect(quick.modelTime, Duration.zero);
    expect(
      IslandModelWindow.fromPacket({'deadline': start - 2}, now).modelTime,
      Duration.zero,
    );
  });

  test(
    'cross-week pending orders keep the original week; multiple images and gifts do not consume extra slots',
    () async {
      now = DateTime.utc(2026, 12, 13, 15, 59);
      final fish = <String, dynamic>{'id': 'f1'};
      final item = {
        'order_id': 'sm_1',
        'kind': 'photo',
        'what': '艺术照',
        'paid_by': {'fish_id': 'f1'},
        'created': now.millisecondsSinceEpoch ~/ 1000,
      };
      await store.save(
        'f1',
        fish,
        now,
        album: {
          'making': [
            {...item, 'state': 'making'},
          ],
        },
      );
      now = now.add(const Duration(minutes: 4));
      expect((await store.orderCounts('f1', now)).single['week'], '2026-12-07');
      final done = {
        ...item,
        'state': 'done',
        'created': now.millisecondsSinceEpoch ~/ 1000,
      };
      await store.save(
        'f1',
        fish,
        now,
        album: {
          'items': [
            done,
            {...done, 'n': 1},
            {
              ...done,
              'order_id': 'sm_2',
              'paid_by': {'fish_id': 'friend'},
            },
          ],
        },
      );
      expect(await store.orderCounts('f1', now), isEmpty);
      final lastWeek = await store.orderCounts(
        'f1',
        now.subtract(const Duration(days: 1)),
      );
      expect(lastWeek.single['n'], 1);
      expect(lastWeek.single['category'], 'art');
      await store.save(
        'f1',
        fish,
        now,
        album: {
          'making': [
            {...item, 'state': 'making'},
          ],
        },
      );
      expect(await store.orderCounts('f1', now), isEmpty);
    },
  );

  test(
    'two network failures use official fallback temporarily; redirects never disclose code',
    () async {
      final hosts = <String>[];
      final client = IslandClient(
        clock: () => now,
        open: () => MockClient((r) async {
          expect(r.followRedirects, false);
          hosts.add(r.url.host);
          if (hosts.length <= 2) throw http.ClientException('offline');
          return http.Response(
            '',
            302,
            headers: {'location': 'https://example.invalid/'},
          );
        }),
      );
      for (var i = 0; i < 3; i++) {
        await expectLater(
          client.read(IslandRead.status, 'fbo_mock'),
          throwsA(isA<IslandError>()),
        );
      }
      now = now.add(const Duration(minutes: 11));
      await expectLater(
        client.read(IslandRead.status, 'fbo_mock'),
        throwsA(isA<IslandError>()),
      );
      expect(hosts, [
        'api.fishbowltown.com',
        'api.fishbowltown.com',
        'fishbowltown.com',
        'api.fishbowltown.com',
      ]);
    },
  );

  test(
    'platform ghostwriting is never recounted as her own and foreign receipts are omitted',
    () {
      final row = {
        'receipt_id': 7,
        'fish_id': 'self',
        'state': 'done',
        'ok': true,
        'ts': 1794012345.2,
        'action': 'ghost:activity',
        'fee_line': '岛服代写 ¥0.01',
      };
      expect(islandReceipt(row, 'self')?['label'], '平台代写');
      expect(islandReceipt(row, 'self')?['detail'], '岛服代写 ¥0.01');
      expect(islandReceipt(row, 'another'), isNull);
      expect(
        islandReceipt({
          ...row,
          'state': 'knocking',
          'action': 'visit',
        }, 'self')?['label'],
        '进行中',
      );
    },
  );

  testWidgets(
    'unbound activity opens the shared settings and masks credentials',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          home: FishbowlPage(service: service),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('鱼缸岛活动窗'), findsOneWidget);
      await tester.tap(find.text('前往设置'));
      await tester.pumpAndSettle();
      expect(find.text('鱼缸岛设置'), findsOneWidget);
      await tester.tap(find.text('绑定'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byType(TextField)).obscureText,
        isTrue,
      );
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(calls, isEmpty);
    },
  );

  test(
    'island nickname appears on relevant private turns only while enabled',
    () async {
      await service.bind('fbo_test1');
      final nonce = (await service.current())!['binding'] as String;
      expect(await service.chatIdentity('浅浅'), isEmpty);
      await service.enable(nonce, true);
      expect(await service.chatIdentity('今天吃什么？'), isEmpty);
      final fact = await service.chatIdentity('浅浅在岛上叫什么？');
      expect(fact, contains('丶浅浅'));
      expect(fact, contains('"简称":"浅浅"'));
      expect(fact, isNot(contains('本鲸')));
      expect(calls, ['status']);
      await service.enable(nonce, false);
      expect(await service.chatIdentity('鱼缸岛'), isEmpty);
    },
  );

  Future<String> active() async {
    await service.bind('fbo_test1');
    final nonce = (await service.current())!['binding'] as String;
    await service.enable(nonce, true);
    return nonce;
  }

  test(
    'binding reads only identity and starts disabled; failed rebind preserves current fish',
    () async {
      await service.bind('fbo_test1');
      final original = (await service.current())!;
      expect(original['name'], '丶浅浅');
      expect(original['enabled'], false);
      expect(original['cents'], 100);
      expect(original['quotas'], islandQuotas);
      expect(calls, ['status']);
      await expectLater(service.bind('fbo_bad'), throwsA(isA<IslandError>()));
      expect((await service.current())!['binding'], original['binding']);
      expect(jsonEncode(original), isNot(contains('fbo_')));
      await expectLater(
        service.refresh(original['binding'] as String),
        throwsA(isA<IslandError>()),
      );
      expect(calls, ['status', 'status']);
    },
  );

  test(
    'refresh merges receipts, preserves fractional settlement and filters model inputs',
    () async {
      final nonce = await active();
      await service.refresh(nonce);
      final f = (await service.current())!;
      expect(f['spent'], '0.0040');
      expect((f['promises'] as List).length, 1);
      expect(f['state'], 'paused');
      expect(f['socialCap'], '0.50');
      expect(f['isleInfo'], contains('鲸币 37'));
      final rows = await service.day(nonce, 0);
      expect(
        rows.map((r) => r['label']),
        unorderedEquals(['已完成', '没办成', '已受理']),
      );
      expect(await service.reviewDay(nonce, 0), '在岛上散步。');
      expect(facts.length, 1);
      expect(jsonEncode(facts), isNot(contains('fbo_')));
      hidden = true;
      billingMissing = true;
      await service.refresh(nonce);
      expect((await service.day(nonce, 0)).length, 3);
      expect((await service.current())!['missing'], ['账单']);
      offline = true;
      await expectLater(service.refresh(nonce), throwsA(isA<IslandError>()));
      expect((await service.day(nonce, 0)).length, 3);
    },
  );

  test(
    'rotated identity cannot poll or display another fish’s account',
    () async {
      final nonce = await active();
      await service.refresh(nonce);
      mismatched = true;
      await expectLater(service.refresh(nonce), throwsA(isA<IslandError>()));
      mismatched = false;
      await service.configure(nonce, 150, {...islandQuotas, 'paint': 0});
      await service.unbind(nonce);
      await service.bind('fbo_test2');
      final fresh = (await service.current())!;
      expect(fresh['cents'], 100);
      expect(await service.day(fresh['binding'] as String, 0), isEmpty);
      await expectLater(
        service.configure(nonce, 0, islandQuotas),
        throwsA(isA<IslandError>()),
      );
      await service.bind('fbo_test1');
      expect((await service.current())!['cents'], 150);
      expect((await service.current())!['quotas']['paint'], 0);
    },
  );

  test(
    'pausing while receipts are in flight discards the late response',
    () async {
      final nonce = await active();
      receiptsGate = Completer<void>();
      entered = Completer<void>();
      final refresh = service.refresh(nonce);
      await entered!.future;
      await service.enable(nonce, false);
      receiptsGate!.complete();
      await expectLater(refresh, throwsA(isA<IslandError>()));
      expect(await service.day(nonce, 0), isEmpty);
    },
  );

  test(
    'decimal budget validation, Monday accounting and six am activity turnover are distinct',
    () async {
      expect(
        [
          for (final s in ['0', '1', '1.5', '1.50', '0.01'])
            islandBudgetCents(s),
        ],
        [0, 100, 150, 150, 1],
      );
      for (final s in ['-1', '1.001', '1e2', 'NaN', '']) {
        expect(islandBudgetCents(s), isNull);
      }
      final before = DateTime.utc(2026, 12, 13, 15, 59);
      expect(islandWeek(before), '2026-12-07');
      expect(islandWeek(now), '2026-12-14');
      expect(islandActivityDay(before), islandActivityDay(now));
      final nonce = await active();
      await service.refresh(nonce);
      now = DateTime.utc(2026, 12, 13, 22);
      expect(await service.day(nonce, 0), isEmpty);
      expect((await service.day(nonce, 1)).length, 3);
    },
  );
}
