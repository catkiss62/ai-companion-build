import 'dart:convert';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  late Database db;
  late String nonce;
  late IslandService service;
  late DateTime now;
  final calls = <String>[];
  final receipts = <Map>[];
  final events = <Map>[];
  int limit = 0;
  bool firstOffline = false;
  bool lost = false;
  int count(String key) => calls.where((s) => s == key).length;
  void advance(int seconds) => now = now.add(Duration(seconds: seconds));
  Future<String> ask({
    String aim = '走回 B-0348 门口等',
    String to = 'B-0348',
    String id = 'm1',
    String kind = 'go',
  }) => service.moveIsland(
    nonce,
    kind,
    aim,
    to,
    messageId: id,
    cancelled: () async => false,
  );
  Future<Map<String, Object?>> latest() async =>
      (await db.query('island_wishes', orderBy: 'rowid DESC', limit: 1)).single;
  Map plan(String dest) => {
    'plan': {
      'stops': [
        {'go': '镜湖', 'do': 'look', 'stay': 8},
        {'go': dest, 'do': 'look', 'stay': 20},
      ],
    },
  };
  Map receipt({
    String turn = 'ot_1',
    String place = 'B-0348',
    String id = 'r1',
  }) => {
    'fish_id': 'f1',
    'turn_id': turn,
    'receipt_id': id,
    'action': 'isle:walk',
    'ts': now.millisecondsSinceEpoch / 1000,
    'state': 'done',
    'ok': true,
    'where': {'spot_name': place, 'private_message': 'not a public field'},
  };
  Future<void> stage({String id = 'ot_1'}) async {
    final h = await service.islandIntention(nonce);
    expect(
      await service.prepareIslandWishTurn(
        nonce,
        id,
        plan('B-0348'),
        hint: h,
        packet: {'ref': 'a123'},
      ),
      isTrue,
    );
  }

  setUp(() async {
    now = DateTime.utc(2026, 12, 12, 12);
    limit = 0;
    lost = false;
    firstOffline = false;
    calls.clear();
    receipts.clear();
    events.clear();
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 7,
        onCreate: (d, _) => IslandStore.create(d),
      ),
    );
    String? token;
    service = IslandService(
      clock: () => now,
      store: IslandStore(open: () async => db),
      readCredential: () async => token,
      writeCredential: (s) async {
        token = s;
      },
      eraseCredential: () async {
        token = null;
      },
      decide:
          ({
            required messages,
            required lane,
            required cancelled,
            window,
            fixedHigh = false,
          }) async {
            fail('These checks must never invoke a model.');
          },
      client: IslandClient(
        open: () => MockClient((r) async {
          final path = r.url.pathSegments.last;
          calls.add(path);
          if (path == 'agency' && limit > 0) {
            return http.Response(
              jsonEncode({'error': 'TOWN_RATE_LIMITED', 'retry_after': limit}),
              429,
            );
          }
          if (path == 'agency' && firstOffline && count('agency') == 1) {
            return http.Response('{"error":"TOWN_OUTSIDE_NOT_CONNECTED"}', 409);
          }
          if (path == 'receipts' && lost) {
            return http.Response(
              '{"error":"TOWN_RATE_LIMITED","retry_after":75}',
              429,
            );
          }
          final body = switch (path) {
            'status' => {
              'fish_id': 'f1',
              'outside_state': 'ready',
              'town_name': '小鲸鱼',
              'isle': {'open': true, 'here': true},
            },
            'static' => {
              'version': 'abc123',
              'blocks': {
                'rules': ['规矩'],
                'verbs': '散步',
              },
            },
            'agency' => {'ok': true},
            'receipts' => {'receipts': receipts},
            'events' => {'items': events, 'next': 'tick'},
            'act' => {
              'ok': true,
              'do': 'walk',
              'ref': jsonDecode(r.body)['ref'],
              'receipt': {'receipt_id': 'walk1', 'state': 'queued'},
            },
            _ => {},
          };
          return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
        }),
      ),
    );
    await service.bind('fbo_example');
    nonce = (await service.current())!['binding'] as String;
    await service.enable(nonce, true);
    await service.setAutonomous(nonce, true);
  });
  tearDown(() async => db.close());

  test(
    'only an actual arrival at the target settles a multi-stop wish',
    () async {
      await ask();
      await stage();
      final anonymous = receipt()..remove('where');
      final planReceipt = {...receipt(), 'action': 'isle:plan'};
      for (final r in [
        anonymous,
        {...anonymous, 'reason': '已到达镜湖'},
        {...planReceipt, 'reason': '新计划交给岛上了'},
        {...planReceipt, 'reason': '尚未抵达 B-0348'},
        {...receipt(), 'reason': '还没到达 B-0348'},
      ]) {
        await db.transaction((txn) => reconcileIslandWish(txn, 'f1', r));
        expect(
          (await latest())['phase'],
          isNot('closed'),
          reason: r.toString(),
        );
        expect((await latest())['report'], '');
      }
      await db.transaction(
        (txn) => reconcileIslandWish(txn, 'f1', {
          ...planReceipt,
          'reason': '已抵达 B-0348',
        }),
      );
      expect((await latest())['phase'], 'closed');
      expect((await latest())['report'], 'pending');
    },
  );

  test(
    'platform and no-op decisions are never recorded as her completed action',
    () async {
      for (final (id, payload, expected) in [
        ('ot_none', {'reason': '鱼这次什么也没做（none）'}, '待核对'),
        ('ot_platform', {'source': 'default'}, '平台代走'),
        ('ot_ghost', {'source': 'platform_ghost'}, '平台代写'),
      ]) {
        await service.store.decision(
          'f1',
          'turn:$id',
          now,
          '行程',
          '待确认',
          state: '已受理',
        );
        await reconcileIslandTurn(db, 'f1', {...receipt(turn: id), ...payload});
        final row = (await db.query(
          'island_decisions',
          where: 'key=?',
          whereArgs: ['turn:$id'],
        )).single;
        expect(row['state'], expected);
      }
    },
  );

  test(
    'startup 409 while connection propagates retries once after 5 seconds',
    () async {
      firstOffline = true;
      final timer = Stopwatch()..start();
      await service.requestIslandStartup(nonce);
      expect(timer.elapsedMilliseconds, greaterThanOrEqualTo(4900));
      expect(count('agency'), 2);
    },
  );
  test(
    'cancelling a staged action blocks retransmission even on the same turn',
    () async {
      await ask();
      await stage();
      expect(await service.islandTurnStillWanted(nonce, 'ot_1'), isTrue);
      await ask(kind: 'cancel', id: 'cancel');
      expect(await service.islandTurnStillWanted(nonce, 'ot_1'), isFalse);
      expect(await service.islandTurnStillWanted(nonce, 'unrelated'), isTrue);
    },
  );
  test(
    'DSH follow-0924: server says 49s, keep building number and retry at 49+2s, not next wake',
    () async {
      await service.islandDecision(nonce, {'next_wake': 120}, {'ok': true});
      limit = 49;
      expect(await ask(), contains('49 秒'));
      expect(await service.islandIntention(nonce), contains('B-0348'));
      limit = 0;
      advance(50);
      await service.retryIslandWish();
      expect(count('agency'), 1);
      advance(1);
      await Future.wait([service.retryIslandWish(), service.retryIslandWish()]);
      expect(count('agency'), 2);
      expect(count('act'), 0);
      expect((await latest())['phase'], 'asked');
    },
  );

  test(
    'accepted agency with no turn is pulled once at 60s, no extra at 20 minutes',
    () async {
      await ask();
      advance(59);
      await service.retryIslandWish();
      expect(count('agency'), 1);
      advance(1);
      await service.retryIslandWish(mayPull: false);
      expect(count('agency'), 1);
      await Future.wait([
        service.retryIslandWish(),
        service.retryIslandWish(),
        service.requestIslandStartup(nonce),
      ]);
      expect(count('agency'), 2);
      expect(
        calls.lastIndexOf('receipts'),
        lessThan(calls.lastIndexOf('agency')),
      );
      advance(1200);
      await service.retryIslandWish();
      expect(count('agency'), 2);
      expect(await service.islandIntention(nonce), contains('B-0348'));
    },
  );

  test(
    'startup/reconnect and private wish share a cooldown, replacing a goal does not reissue an old action',
    () async {
      await Future.wait([
        service.requestIslandStartup(nonce),
        service.requestIslandStartup(nonce),
      ]);
      await ask();
      expect(count('agency'), 1);
      await ask(id: 'm2', to: '镜湖', aim: '去镜湖看看');
      advance(60);
      await service.retryIslandWish();
      expect(count('agency'), 2);
      expect(await service.islandIntention(nonce), isNot(contains('B-0348')));
      advance(60);
      await service.requestIslandStartup(nonce);
      expect(count('agency'), 2);
    },
  );

  test('normal waiting respects wake, cancellation and rebind', () async {
    await ask();
    await service.islandDecision(
      nonce,
      {'next_wake': 5},
      {'ok': true},
      hint: await service.islandIntention(nonce),
    );
    advance(60);
    await service.retryIslandWish();
    expect(count('agency'), 1);
    await ask(kind: 'cancel', id: 'stop');
    advance(300);
    await service.retryIslandWish();
    expect(count('agency'), 1);
    await service.unbind(nonce);
    await service.requestIslandStartup(nonce);
    expect(count('agency'), 1);
  });

  test(
    'receipt check honors throttling before retrying an accepted wish',
    () async {
      await ask();
      advance(60);
      lost = true;
      await expectLater(service.retryIslandWish(), throwsA(isA<IslandError>()));
      lost = false;
      advance(74);
      await service.retryIslandWish();
      expect(count('receipts'), 1);
      expect(count('agency'), 1);
      advance(1);
      await service.retryIslandWish();
      expect(count('agency'), 2);
    },
  );

  test(
    'even a pending wish is reconciled before requesting another turn',
    () async {
      await ask();
      receipts.add({...receipt(), 'ref': (await latest())['ref']});
      advance(60);
      await service.retryIslandWish();
      expect((await latest())['phase'], 'closed');
      expect((await latest())['report'], 'pending');
      expect(count('agency'), 1);
    },
  );

  test(
    'DSH keep and unrelated stop preserve intent, including P/F IDs and negatives',
    () async {
      await ask();
      final h = await service.islandIntention(nonce);
      for (final p in [
        plan('B-1101'),
        {
          'wake': {'choice': 'keep'},
        },
        {
          'world': {'do': 'door_step'},
        },
      ]) {
        await service.islandDecision(nonce, p, {'ok': true}, hint: h);
        expect(await service.islandIntention(nonce), h);
      }
      final packet = {
        'packet': {
          'isle': {
            'ask': {'type': 'plan'},
          },
        },
      };
      for (final name in ['P-13', 'F-15_10', 'O-02']) {
        final hint = jsonEncode({'自己决定': '去$name', '待执行': true});
        final grounded = groundIslandPlan({}, hint, packet);
        expect(
          grounded,
          isEmpty,
          reason: 'Only a public field ID, not a walk destination',
        );
        expect(
          groundIslandPlan(
            {},
            jsonEncode({'自己决定': '不要去$name', '待执行': true}),
            packet,
          ),
          isEmpty,
        );
      }
    },
  );

  test(
    'DSH ground: preserve free stop action, normalize numbers, defer to guest and door',
    () async {
      await ask();
      final hint = await service.islandIntention(nonce);
      Map turn(List<String> reasons) => {
        'packet': {
          'reasons': reasons,
          'isle': {
            'ask': {'type': 'wake'},
          },
        },
      };
      final wrong = {
        'wake': {
          'choice': 'plan',
          'plan': {
            'stops': [
              {'go': 'B-0176', 'do': 'look', 'stay': 10},
            ],
          },
        },
      };
      final fixed = groundIslandPlan(wrong, hint, turn([]));
      expect(fixed['wake']['plan']['stops'].single, {
        'go': 'B-0348',
        'do': 'look',
        'stay': 10,
      });
      final visiting = {
        'wake': {'choice': 'keep', 'say': '等我'},
      };
      for (final priority in ['guest', 'door']) {
        expect(
          groundIslandPlan(visiting, hint, turn([priority])),
          same(visiting),
        );
      }
      final kept = groundIslandPlan(visiting, hint, turn([]));
      expect(kept['wake']['plan']['stops'].single['do'], 'rest');
      expect(kept['wake']['say'], '等我');
      await service.islandDecision(nonce, plan('b-348'), {
        'ok': true,
      }, hint: hint);
      expect((await latest())['phase'], 'chosen');
    },
  );

  test(
    'replayed ack for same turn links delayed structured where only receipt; wrong stop cannot finish it',
    () async {
      await ask();
      await stage();
      await service.islandDecision(nonce, plan('B-0348'), {
        'ok': true,
        'receipt': {'state': 'queued', 'receipt_id': 'q'},
      }, turnId: 'ot_1');
      expect((await latest())['phase'], 'chosen');
      receipts.addAll([
        receipt(place: '镜湖'),
        receipt(turn: 'ot_other', id: 'r2'),
        {...receipt(id: 'r3'), 'fish_id': 'other'},
      ]);
      advance(60);
      await service.retryIslandWish();
      expect((await latest())['phase'], 'chosen');
      receipts.add(receipt(id: 'r4'));
      advance(300);
      await service.retryIslandWish();
      expect(count('agency'), 1);
      expect((await latest())['phase'], 'closed');
      expect((await latest())['result'], contains('B-0348'));
      expect((await latest())['result'], isNot(contains('not a public field')));
      expect((await latest())['receipt'], 'r4');
      receipts.add(receipt(place: '海边', id: 'r5'));
      await service.syncEventsOnce();
      expect(
        await db.query(
          'island_stories',
          where: "shared=0 AND rid='confirmed:r5'",
        ),
        hasLength(1),
      );
      final known = await service.islandPrivateStatus(
        nonce,
        includeResult: true,
      );
      expect(known, startsWith('回执标识：'));
      await service.reportConsumed(nonce, (await latest())['ref'] as String);
      expect((await latest())['report'], 'sent');
      expect(
        (await db.query(
          'island_stories',
          where: "rid='confirmed:r4' AND shared=0",
        )),
        isEmpty,
      );
    },
  );

  test(
    'an event beating POST via packet ref is final and ghost work is never attributed',
    () async {
      await ask();
      await stage();
      final r = receipt()..remove('turn_id');
      for (final (kind, data) in [
        ('outside_turn', {'what': 'timeout', 'ref': 'a123'}),
        ('outside_line', {'rule_zh': '过长', 'text': 'private body'}),
        ('outside_ghost', {'fee_line': '平台代写', 'price_yuan': '0.02'}),
        (
          'outside_receipt',
          {
            'receipt': {...r, 'receipt_id': 'default'},
            'source': 'default',
            'ref': 'a123',
          },
        ),
        ('outside_receipt', {'receipt': r, 'ref': 'a123'}),
      ]) {
        events.add({
          'kind': kind,
          'id': 'x${events.length}',
          'ts': now.millisecondsSinceEpoch / 1000,
          'data': data,
        });
      }
      await service.syncEventsOnce();
      expect((await latest())['receipt'], 'r1');
      await service.islandDecision(nonce, plan('B-0348'), {
        'ok': true,
      }, turnId: 'ot_1');
      expect((await latest())['phase'], 'closed');
      expect((await latest())['report'], 'pending');
      final history = await db.query('receipts');
      expect(
        history.map((r) => r['label']),
        containsAll(['回合超时', '未送达', '平台代写', '平台代走', '已完成']),
      );
      expect(history.toString(), isNot(contains('private body')));
      final factual = (await db.query('island_stories')).single;
      expect(factual['rid'], 'confirmed:r1');
      expect(factual['shared'], -1);
      expect(factual['memory'], 0);
    },
  );

  test(
    'DSH refusal despite ok closes with reason, never claims purchase or arrival',
    () async {
      await ask();
      await stage();
      await service.islandDecision(nonce, plan('B-0348'), {
        'ok': true,
        'receipt': {'ok': true, 'reason': '计划一站也没收下：B-0348 去不了'},
      }, turnId: 'ot_1');
      expect((await latest())['result'], contains('去不了'));
      expect((await latest())['report'], 'pending');
      expect((await latest())['phase'], 'closed');
    },
  );

  test(
    'direct walk waits for receipt without any second purchase, walk or agency call',
    () async {
      await ask(kind: 'walk');
      receipts.add(receipt(id: 'walk1'));
      advance(60);
      await service.retryIslandWish();
      expect(count('agency'), 0);
      expect(count('act'), 1);
      expect((await latest())['phase'], 'closed');
      expect((await latest())['report'], 'pending');
    },
  );

  test(
    'ambiguous POST and late receipt after restore never trigger user feedback',
    () async {
      await service.synchronizeLineage('before');
      await ask();
      await stage();
      await service.islandDecision(nonce, plan('B-0348'), {
        'closed': true,
      }, turnId: 'ot_1');
      expect((await latest())['phase'], 'uncertain');
      await service.synchronizeLineage('after');
      receipts.add(receipt());
      advance(65);
      await service.syncEventsOnce();
      await service.retryIslandWish();
      expect((await latest())['report'], isNot('pending'));
      expect(await db.query('island_stories', where: 'shared=0'), isEmpty);
      expect(
        await service.islandPrivateStatus(nonce, includeResult: true),
        isEmpty,
      );
      expect(count('agency'), 1);
    },
  );
}
