import 'dart:convert';
import 'package:ai_companion_localfirst/core/fishbowl/dsh/transport.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/dsh_events.dart';
import 'support/dsh_process.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const fish = 'f_sample', owner = 'testBinding';
  var now = DateTime.utc(2026, 12, 14, 3);
  List<Map> ledger = [];
  late IslandStore store;
  late Database db;
  late IslandService service;
  late Map<String, Object?> ack;
  late Map<String, Object?> last;
  late int epoch;
  var stale = false;
  var receiveBeforeReply = false;
  var lost = false;
  var writes = 0;
  final receivedRefs = <Object?>[];
  Future<bool> live() async => false;

  IslandService create(DshTransport transport) => IslandService(
    client: IslandClient(
      open: () => MockClient((r) async {
        final path = r.url.path.split('/outside/').last;
        Map data;
        if (path == 'missing')
          return http.Response('{"error":"HTTP_404"}', 404);
        if (path == 'turns') {
          data = {
            'turns': [
              {
                'turn_id': 'turn001',
                'kind': 'visit',
                'packet': {'fish_id': fish},
                'deadline':
                    now
                        .add(const Duration(minutes: 1))
                        .millisecondsSinceEpoch ~/
                    1000,
              },
            ],
          };
        } else if (path == 'receipts') {
          data = {'ok': true, 'receipts': ledger};
        } else if (path == 'bonds') {
          data = {
            'ok': true,
            'friends': [
              {'fish_id': 'f_123', 'name': '小橙子'},
            ],
          };
        } else if (path == 'status') {
          data = {'fish_id': fish, 'town_name': '小小', 'state': 'ready'};
        } else if (r.method == 'GET') {
          data = {'ok': true, 'on': true, 'threads': []};
        } else {
          writes++;
          last = Map<String, Object?>.from(
            jsonDecode(utf8.decode(r.bodyBytes)),
          );
          if (receiveBeforeReply) {
            receivedRefs.add(last['ref']);
            ledger = [
              {
                'action': 'isle:walk',
                'state': 'done',
                'ok': true,
                'receipt_id': 'w1',
                'facts': '已抵达书店',
                'ref': last['ref'],
                'ts': now.millisecondsSinceEpoch ~/ 1000,
              },
            ];
            await service.syncReceiptsOnce();
            if (lost) throw http.ClientException('lost');
          }
          data = ack;
        }
        return http.Response.bytes(
          utf8.encode(jsonEncode(data)),
          200,
          headers: {
            'content-type': 'application/json',
            if (stale) 'x-town-stale': '1',
          },
        );
      }),
    ),
    store: store,
    clock: () => now,
    readCredential: () async =>
        jsonEncode({'nonce': owner, 'id': fish, 'token': 'fbo_test'}),
    writeCredential: (_) async {},
    eraseCredential: () async {},
    dshTransport: transport,
  );

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 13,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    addTearDown(db.close);
    store = IslandStore(open: () async => db);
    await store.save(fish, {
      'id': fish,
      'coinRate': '0.004',
      'name': '小小',
    }, now);
    await store.setEnabled(fish, true);
    await store.autonomy(fish, true);
    await store.configure(fish, 300, islandQuotas);
    epoch = (await store.profile(fish))['epoch'] as int;
    stale = false;
    receiveBeforeReply = false;
    receivedRefs.clear();
    lost = false;
    ledger = [];
    writes = 0;
    ack = {'ok': true};
  });
  Future<Map> act([Map<String, dynamic>? world]) => service.dshInvoke(
    owner,
    'fishbowl_isle_act',
    {
      'world': world ?? {'do': 'walk', 'to': '书店'},
    },
    messageId: 'owner1',
    effectId: 'act1',
    cancelled: live,
  );
  Future<Map> decision() async => (await store.decisions(fish)).single;

  test(
    'travel display metadata can be added to a live v13 timeline twice',
    () async {
      await store.decision(fish, 'old', now, '前往 · 旧港', '旧记录');
      await db.execute('ALTER TABLE island_decisions DROP COLUMN travel');
      await IslandStore.prepareDsh(db);
      await IslandStore.prepareDsh(db);
      expect((await decision())['detail'], '旧记录');
      expect((await decision())['travel'], isNull);
    },
  );

  test(
    'mode, estimate and actual time are independent and use no speed assumptions',
    () {
      expect(IslandTravel.title({'do': 'walk', 'to': '湖区'}), '前往 · 湖区');
      expect(
        IslandTravel.title({'do': 'walk', 'to': '湖区', 'how': '步行'}),
        '步行 · 湖区',
      );
      expect(
        IslandTravel.title({'do': 'walk', 'to': '湖区', 'how': '乘船'}),
        '前往 · 湖区',
      );
      final ts = now.millisecondsSinceEpoch;
      final data = IslandTravel.merge({}, {
        'eta_at': ts + 180000,
        'how': '开车',
      }, '在路上');
      expect(IslandTravel.timing(data, '在路上'), contains('预计'));
      expect(IslandTravel.timing(data, '未办成'), isEmpty);
      expect(IslandTravel.timing(data, '已到达'), isEmpty);
      expect(
        IslandTravel.receiptInfo({
          'action': 'walk',
          'how': '步行',
          'elapsed_seconds': 87,
        }, '已到达'),
        '步行 · 实际用时 1 分钟 27 秒',
      );
      expect(
        IslandTravel.receiptInfo({
          'action': 'walk',
          'started_at': ts,
          'arrived_at': ts - 6000,
        }, '已到达'),
        isEmpty,
      );
      expect(
        IslandTravel.receiptInfo({
          'action': 'isle:buy',
          'how': '驾车',
          'elapsed_seconds': 80,
        }, '已完成'),
        isEmpty,
      );
    },
  );

  test('additive timeline stage preserves existing v13 receipts', () async {
    await db.execute('ALTER TABLE receipts DROP COLUMN stage');
    await db.insert('receipts', {
      'fish': fish,
      'rid': 'old',
      'at': now.millisecondsSinceEpoch,
      'label': '已完成',
      'detail': '事情办妥了',
      'spent': '',
      'action': '其他',
    });
    await IslandStore.prepareDsh(db);
    await IslandStore.prepareDsh(db);
    final item = (await store.day(fish, now, 0)).single;
    expect(item['stage'], isNull);
    expect(item['label'], '已完成');
  });
  group(
    'official JS and mocked island, with a real local database',
    () {
      setUp(() async {
        final node = OfflineNode();
        await node.open();
        addTearDown(node.dispose);
        service = create(node);
      });
      for (final drive in ['drive', 'isle:drive']) {
        test(
          'official walk accepts a direct $drive arrival without a second report',
          () async {
            ack = {
              'ok': true,
              'receipt': {'state': 'arrived', 'action': drive, 'where': '书店'},
            };
            final result = await act({'do': 'walk', 'to': '书店', 'how': '开车'});
            expect(result['stage'], '已到达');
            expect((await decision())['state'], '已到达');
            expect((await db.query('island_wishes')).single['phase'], 'closed');
            expect(writes, 1);
          },
        );

        test(
          'queued $drive waits for a matched destination and a real arrival',
          () async {
            ack = {
              'ok': true,
              'receipt': {
                'state': 'queued',
                'action': drive,
                'receipt_id': 'going',
              },
            };
            final result = await act({'do': 'walk', 'to': '书店', 'how': '开车'});
            expect(result['stage'], '在路上');
            final trip = {
              'receipt_id': 'going',
              'ref': last['ref'],
              'action': drive,
              'ok': true,
              'state': 'done',
              'ts': now.millisecondsSinceEpoch ~/ 1000,
              'where': '书店',
            };
            Future<void> sync(Map extra) async {
              ledger = [
                {...trip, ...extra},
              ];
              now = now.add(const Duration(minutes: 6));
              await service.syncReceiptsOnce();
            }

            Future<Map> wish() async =>
                (await db.query('island_wishes')).single;
            await sync({'facts': '还在路上，车还没到。'});
            expect((await wish())['phase'], isNot('closed'));
            expect((await decision())['state'], isNot('已到达'));
            await sync({'facts': '停车已扣费。', 'spent_coin': 5});
            expect((await wish())['phase'], isNot('closed'));
            expect((await decision())['state'], isNot('已到达'));
            expect(await db.query('island_stories'), isEmpty);
            await sync({'facts': '已抵达书店', 'spent_coin': 5});
            expect((await wish())['phase'], 'closed');
            expect((await decision())['state'], '已到达');
            expect((await db.query('island_stories')).single['shared'], -1);
            expect(writes, 1);
          },
        );
      }

      test(
        'an immediate arrival at a different stop does not close this drive',
        () async {
          ack = {
            'receipt': {'action': 'drive', 'state': 'arrived', 'where': '广场'},
            'ok': true,
          };
          final result = await act({'do': 'walk', 'to': '书店', 'how': '开车'});
          expect(result['stage'], '待核对');
          expect((await decision())['state'], isNot('已到达'));
          expect(
            (await db.query('island_wishes')).single['phase'],
            isNot('closed'),
          );
        },
      );

      test(
        'a stop at another destination cannot close the requested drive',
        () async {
          ack = {'ok': true, 'code': 'queued'};
          await act({'do': 'walk', 'to': '书店', 'how': '开车'});
          ledger = [
            {
              'receipt_id': 'other_place',
              'action': 'isle:drive',
              'ref': last['ref'],
              'where': '广场',
              'ok': true,
              'state': 'arrived',
              'ts': now.millisecondsSinceEpoch ~/ 1000,
            },
          ];
          now = now.add(const Duration(minutes: 6));
          await service.syncReceiptsOnce();
          expect(
            (await db.query('island_wishes')).single['phase'],
            isNot('closed'),
          );
          expect((await decision())['state'], isNot('已到达'));
        },
      );

      test(
        'a direct drive ACK and parking payment do not prove arrival',
        () async {
          final result = await act({'do': 'drive', 'to': '书店'});
          expect(result['stage'], '已受理');
          expect(
            (await db.query('island_wishes')).single['phase'],
            isNot('closed'),
          );
          ledger = [
            {
              'receipt_id': 'parking_fee',
              'action': 'isle:parking',
              'ref': last['ref'],
              'ok': true,
              'state': 'done',
              'ts': now.millisecondsSinceEpoch ~/ 1000,
              'spent_coin': 5,
            },
          ];
          now = now.add(const Duration(minutes: 6));
          await service.syncReceiptsOnce();
          expect(
            (await db.query('island_wishes')).single['phase'],
            isNot('closed'),
          );
          expect((await decision())['state'], isNot('已到达'));
          expect(writes, 1);
        },
      );

      test(
        'first trip shows ETA and time since submit, then actual time and receipt mode',
        () async {
          final start = now.millisecondsSinceEpoch ~/ 1000;
          ack = {
            'ok': true,
            'code': 'queued',
            'receipt': {
              'receipt_id': 'new1',
              'action': 'walk',
              'state': 'queued',
              'eta_minutes': 5,
            },
          };
          final result = await act({'do': 'walk', 'how': '开车', 'to': '山顶'});
          expect(result['stage'], '在路上');
          expect((last['world'] as Map)['how'], '开车');
          Future<Map> current() async =>
              (await service.decisions(owner)).single;
          expect((await current())['title'], '驾车 · 山顶');
          expect((await current())['travelTime'], contains('岛服预计 5 分钟'));
          expect((await db.query('island_wishes')).single['aim'], '驾车去山顶');
          now = now.add(const Duration(minutes: 2));
          expect((await current())['travelTime'], contains('提交后已过 2 分钟'));
          expect(writes, 1);
          now = now.add(const Duration(minutes: 6));
          ledger = [
            {
              'receipt_id': 'new1',
              'ref': last['ref'],
              'ok': true,
              'state': 'done',
              'action': 'isle:walk',
              'ts': start + 300,
              'how': '步行',
              'departed_at': start + 20,
              'arrived_at': start + 260,
              'facts': '已抵达山顶',
            },
          ];
          await service.syncReceiptsOnce();
          final done = await current();
          expect(done['state'], '已到达');
          expect(done['title'], '步行 · 山顶');
          expect(done['travelTime'], '实际用时 4 分钟');
          expect(
            (await store.day(fish, now, 0)).single['detail'],
            contains('步行 · 实际用时 4 分钟'),
          );
          now = now.add(const Duration(minutes: 8));
          ledger = [
            {...ledger.single, 'state': 'queued', 'how': '开车', 'facts': '还在路上'},
          ];
          await service.syncReceiptsOnce();
          expect(await current(), done);
        },
      );

      test(
        'no mode or ETA still gives first-time elapsed time without claiming a duration',
        () async {
          ack = {
            'ok': true,
            'code': 'queued',
            'receipt': {
              'receipt_id': 'new2',
              'state': 'queued',
              'action': 'isle:walk',
            },
          };
          await act();
          final when = now;
          now = now.add(const Duration(minutes: 3));
          final active = (await service.decisions(owner)).single;
          expect(active['title'], '前往 · 书店');
          expect(active['travelTime'], '提交后已过 3 分钟');
          ledger = [
            {
              'receipt_id': 'new2',
              'action': 'isle:walk',
              'ref': last['ref'],
              'ok': true,
              'state': 'done',
              'ts': when.millisecondsSinceEpoch ~/ 1000,
              'facts': '已抵达书店',
            },
          ];
          await service.syncReceiptsOnce();
          now = now.add(const Duration(minutes: 3));
          expect(
            (await service.decisions(owner)).single['travelTime'],
            '提交至回执 3 分钟',
          );
        },
      );

      test(
        'queued walk stays in transit until its own receipt, including replays',
        () async {
          ack = {
            'ok': true,
            'code': 'queued',
            'text': '前往书店。',
            'receipt': {
              'receipt_id': 'wr1',
              'action': 'walk',
              'state': 'queued',
            },
          };
          final reply = await act();
          expect(reply['stage'], '在路上', reason: reply.toString());
          expect(reply['confirmed'], false);
          expect(reply['text'], contains('还没办完'));
          expect((await decision())['state'], '在路上');
          expect(writes, 1);
          final r = {
            'receipt_id': 'wr1',
            'ts': now.millisecondsSinceEpoch ~/ 1000,
            'action': 'isle:walk',
            'state': 'done',
            'ok': true,
            'facts': '已抵达书店',
            'ref': last['ref'],
          };
          Future<void> sync(Map item) async {
            ledger = [item];
            now = now.add(const Duration(minutes: 6));
            await service.syncReceiptsOnce();
          }

          await sync({...r, 'receipt_id': 'other', 'ref': 'other'});
          expect((await decision())['state'], '在路上');
          await sync({...r, 'state': 'queued', 'facts': '在路上'});
          expect(
            (await store.day(
              fish,
              now,
              0,
            )).firstWhere((a) => a['rid'] == 'wr1')['stage'],
            '在路上',
          );
          await sync(r);
          final arrived = (await store.day(
            fish,
            now,
            0,
          )).firstWhere((a) => a['rid'] == 'wr1');
          expect(arrived['stage'], '已到达');
          expect(arrived['label'], '已完成');
          expect((await decision())['state'], '已到达');
          await sync({...r, 'state': 'queued'});
          expect((await decision())['state'], '已到达');
          expect(writes, 1);
        },
      );
      test(
        'album settlement and final refund update a single decision',
        () async {
          ack = {
            'order_id': 'po15',
            'kind': 'photo',
            'state': 'making',
            'ok': true,
          };
          final result = await service.dshInvoke(
            owner,
            'fishbowl_town_friends',
            {'do': 'photo', 'style': 'plain'},
            messageId: 'o2',
            effectId: 'e2',
            cancelled: live,
          );
          expect(result['confirmed'], false);
          expect(result['stage'], '制作中', reason: result.toString());
          expect((await decision())['state'], '制作中');
          Future<void> settle(String state) => store.save(
            fish,
            {'id': fish},
            now,
            album: {
              state == 'refunded' ? 'given_back' : 'items': [
                {
                  'order_id': 'po15',
                  'kind': 'photo',
                  'state': state,
                  'style': 'plain',
                },
              ],
            },
          );
          await settle('done');
          expect((await decision())['state'], '已完成');
          await settle('refunded');
          expect((await decision())['state'], '已退款');
          await settle('done');
          expect((await decision())['state'], '已退款');
          expect(writes, 1);
        },
      );
      for (final loseReply in [false, true]) {
        test(
          'arrival event precedes old HTTP acknowledgement (lost=$loseReply)',
          () async {
            ack = {'ok': true, 'code': 'queued', 'text': '正在出发'};
            receiveBeforeReply = true;
            lost = loseReply;
            final result = await act();
            expect(result['stage'], '已到达', reason: result.toString());
            expect(result['confirmed'], true);
            if (!lost) expect(result['text'], contains('较早的插件返回'));
            expect(result['text'], contains('最新岛服回执为已到达'));
            expect((await decision())['state'], '已到达');
            expect(writes, lost ? 2 : 1);
            expect(receivedRefs, hasLength(writes));
            expect(receivedRefs.toSet(), hasLength(1));
            expect(receivedRefs.first, isNotEmpty);
          },
        );
      }
      for (final (args, body, expected, done)
          in <(Map<String, dynamic>, Map<String, Object?>, String, bool)>[
            (
              {'do': 'phone', 'to': '小橙子', 'text': '书店见'},
              {'ok': true, 'outcome': 'sent'},
              '已发送',
              true,
            ),
            (
              {'do': 'phone', 'to': '小橙子', 'text': '书店见'},
              {'ok': true, 'outcome': 'sent', 'read': true},
              '已读',
              true,
            ),
            (
              {'do': 'phone', 'to': '小橙子', 'text': '书店见'},
              {'ok': false, 'outcome': 'unanswered'},
              '未办成',
              false,
            ),
            (
              {'do': 'phone', 'to': '小橙子', 'text': '书店见'},
              {'ok': true, 'outcome': 'new_reply_type'},
              '待核对',
              false,
            ),
            (
              {
                'do': 'paint',
                'venue_id': 'P-12345678',
                'to': 'owner',
                'wish': '晚霞',
              },
              {'order_id': 'paint02', 'state': 'making'},
              '制作中',
              false,
            ),
            (
              {'do': 'song', 'to': '小橙子', 'song': '岛上的歌'},
              {'order_id': 'song03', 'state': 'finding'},
              '查找中',
              false,
            ),
          ]) {
        test('${args['do']} result $expected', () async {
          ack = body;
          final result = await service.dshInvoke(
            owner,
            'fishbowl_town_friends',
            args,
            messageId: 'm01',
            effectId: 'e0001',
            cancelled: live,
          );
          expect(result['stage'], expected, reason: result.toString());
          expect(result['confirmed'], done);
          if (body['outcome'] == 'new_reply_type') {
            expect(result['text'], contains('new_reply_type'));
            expect((await decision())['detail'], contains('new_reply_type'));
          }
          expect((await decision())['state'], expected);
          expect(writes, 1);
        });
      }
      for (final (body, stage) in <(Map<String, Object?>, String)>[
        ({'ok': true, 'code': 'quoted', 'text': '试画报价'}, '待确认'),
        (
          {
            'ok': true,
            'receipt': {'state': 'refused', 'ok': false},
          },
          '未办成',
        ),
        ({'ok': true, 'state': 'next_island_version', 'text': '仍需到店。'}, '待核对'),
        (
          {
            'ok': true,
            'receipts': [
              {'ok': true},
              {'ok': false},
            ],
          },
          '部分完成',
        ),
      ]) {
        test('owner status $stage does not confirm the whole order', () async {
          ack = body;
          final result = await act();
          expect(result['stage'], stage, reason: result.toString());
          expect(result['confirmed'], false);
          if (stage == '待核对') expect(result['text'], contains('仍需到店'));
          expect((await decision())['state'], stage);
          expect(
            ((await service.diagnostics())['decisions'] as List).first['state'],
            stage,
          );
          expect(writes, 1);
        });
      }
    },
    skip: OfflineNode.available()
        ? false
        : 'Node with registerHooks not installed',
  );

  test(
    'a newer matched receipt wins even while official rendering is in progress',
    () async {
      ack = {'ok': true, 'code': 'queued'};
      service = create(
        DshTestTransport(
          dispatch: (k, method, data, callback) async {
            if (method != 'invoke') return {};
            await callback('fetch', {
              '__key': k,
              'url': 'https://api.fishbowltown.com/town/api/outside/isle/act',
              'credential': true,
              'method': 'POST',
              'headers': {'content-type': 'application/json'},
              'body': base64Encode(
                utf8.encode(
                  jsonEncode({
                    'world': data['args']['world'],
                    'ref': 'stage01',
                  }),
                ),
              ),
            }, live);
            ledger = [
              {
                'action': 'isle:walk',
                'state': 'done',
                'ok': true,
                'receipt_id': 'w1',
                'facts': '已抵达书店',
                'ref': 'stage01',
                'ts': now.millisecondsSinceEpoch ~/ 1000,
              },
            ];
            await service.syncReceiptsOnce();
            return {'text': '已经出发，还在路上。'};
          },
        ),
      );
      final result = await act();
      expect(result['stage'], '已到达');
      expect(result['text'], contains('较早的插件返回'));
      expect(result['text'], contains('最新岛服回执为已到达'));
      expect(result['confirmed'], true);
      expect((await decision())['state'], '已到达');
      expect(writes, 1);
    },
  );

  test(
    'turn acknowledgement updates receiver once, no inference about task success',
    () async {
      service = create(
        DshTestTransport(
          dispatch: (k, method, data, callback) async {
            if (method != 'setMode') return {};
            Future<Map> fetch(String p, [Map? body]) async =>
                (await callback('fetch', {
                      '__key': k,
                      'url': 'https://api.fishbowltown.com/town/api/outside/$p',
                      'credential': true,
                      'headers': {'content-type': 'application/json'},
                      'method': body == null ? 'GET' : 'POST',
                      'context': {if (body != null) 'turnId': 'turn001'},
                      if (body != null)
                        'body': base64Encode(utf8.encode(jsonEncode(body))),
                    }, live))
                    as Map;
            await fetch('turns');
            await fetch('turns/turn001', {
              'answer': jsonEncode({'say': '你好。'}),
            });
            return {};
          },
        ),
      );
      await service.acquireDshLease(owner, epoch, 'active');
      await service.dshBackground(owner, 'active', cancelled: live);
      await service.dshBackground(owner, 'active', cancelled: live);
      final stats = await service.receiverDiagnostics(fish);
      expect(stats['answered'], 1);
      expect(stats['lastAnswerAt'], now.millisecondsSinceEpoch);
      expect(stats['inflight'] ?? 0, 0);
      expect(stats['replays'], 1);
      expect((await decision())['state'], '已交回合');
      expect(writes, 1);
      expect(jsonEncode(stats), isNot(contains('turn001')));
    },
  );

  test('a fresh retry supersedes earlier failed or stale reads', () async {
    service = create(
      DshTestTransport(
        dispatch: (k, method, data, callback) async {
          if (method != 'invoke') return {};
          for (final path in ['missing', 'bonds', 'phone']) {
            stale = path == 'bonds';
            await callback('fetch', {
              '__key': k,
              'url': 'https://api.fishbowltown.com/town/api/outside/$path',
              'credential': true,
              'method': 'GET',
            }, live);
          }
          return {'text': '小手机没有新消息。'};
        },
      ),
    );
    final response = await service.dshInvoke(
      owner,
      'fishbowl_town_phone',
      {},
      messageId: 'm',
      effectId: 'lookup',
      cancelled: live,
    );
    expect(response['status'], 'succeeded');
    expect(response['stale'], isNull);
    expect(response['text'], '小手机没有新消息。');
    expect(writes, 0);
  });

  test(
    'stale reads carry the same flag to the plugin, planner and body',
    () async {
      stale = true;
      late Map body;
      service = create(
        DshTestTransport(
          dispatch: (k, method, data, callback) async {
            if (method != 'invoke') return {};
            final response =
                await callback('fetch', {
                      '__key': k,
                      'url':
                          'https://api.fishbowltown.com/town/api/outside/phone',
                      'credential': true,
                      'method': 'GET',
                    }, live)
                    as Map;
            body = jsonDecode(utf8.decode(base64Decode(response['body'])));
            return {'text': '小手机没有新消息。'};
          },
        ),
      );
      final response = await service.dshInvoke(
        owner,
        'fishbowl_town_phone',
        {},
        messageId: 'm',
        effectId: 'r',
        cancelled: live,
      );
      expect(body['_staleRead'], true);
      expect(response['stale'], true);
      expect(response['stage'], '缓存资料');
      expect(response['status'], 'no_result');
      expect(response['text'], contains('缓存'));
      expect(writes, 0);
    },
  );
}
