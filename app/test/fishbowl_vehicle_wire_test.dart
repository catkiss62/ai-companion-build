import 'dart:convert';
import 'package:ai_companion_localfirst/core/agent/fishbowl_tools.dart';

import 'package:ai_companion_localfirst/core/agent/dsh_owner.dart';
import 'package:ai_companion_localfirst/core/agent/island_private_agent.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_coin_ledger.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_wallet.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_vehicle.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/dsh_process.dart';

typedef _Row = Map<String, dynamic>;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const owner = '去鱼缸岛买一辆「星海 GT」，买回来自己开吧。';
  const car = '星海 GT';
  const buy = {'do': 'buy', 'what': 'car', 'name': car};
  const plate = {'do': 'build', 'car': car, 'plate': 'yes'};
  const quote =
      '还没上牌：上牌 30 + 购置税 693，共 723 鲸币，你钱包现在 2504 鲸币。'
      '要上牌就写 {"do":"build","car":"星海 GT","plate":"yes"}，写了才扣钱。';
  var serverRequiresConfirmation = false;
  var registered = false;
  const drive = {'do': 'walk', 'to': '车行', 'how': '开车'};
  const fish = 'f_self';
  var withBid = false;
  var registrationCost = 10;
  var splitTax = false;
  var itemReceipts = false;
  const token = 'fbo_vehicle_fixture';
  late IslandService service;
  late OfflineNode node;
  late String binding;
  late String messageId;
  late DateTime at;
  late IslandVehicleSession? session;
  late int wallet;
  late bool pending;
  late bool previouslyOwned;
  late bool refusePlate;
  final writes = <_Row>[];
  final unexpected = <String>[];

  // Only the server is simulated. Official DSH still builds the POST body
  // and the app must correlate its receipt using the real wire reference.
  Future<http.Response> serve(http.Request request) async {
    final path = request.url.path.split('/outside/').last;
    http.Response reply(_Row row) => http.Response.bytes(
      utf8.encode(jsonEncode(row)),
      200,
      headers: {'content-type': 'application/json'},
    );
    if (request.headers['Authorization'] != 'Bearer $token') {
      unexpected.add('unauthenticated $path');
    }
    if (path == 'status') {
      return reply({'fish_id': fish, 'town_name': '蓝蓝', 'state': 'ready'});
    }
    if (request.method == 'POST') {
      final data = jsonDecode(utf8.decode(request.bodyBytes)) as _Row;
      if (path == 'isle/look') {
        final topic = data['read']['topic'];
        if (topic == '店') {
          return reply({
            'ok': true,
            'items': [
              {
                'name': car, 'price_coin': 600, 'plate_fee_coin': 10,
                'model_id': 'A', 'car_id': 'a1', 'item_id': 42,
              },
              {'name': '星海 GT Pro', 'model_id': 'B', 'car_id': 'b1', 'item_id': 43},
            ],
          });
        }
        if (topic == '我的') {
          return reply({
            'ok': true,
            'balance_coin': wallet,
            if (withBid)
              'text':
                  '鲸币 $wallet（一个主人的鱼共用）\n我的：\nA-0198 松林 32 平方米：主人替你出的，最多出 800 鲸币，现价 300 鲸币，你领先',
            'coin_rate_yuan': '0.01',
            if (previouslyOwned)
              'cars': [
                {'name': car, 'plated': false},
              ],
          });
        }
      }
      if (path == 'isle/act') {
        writes.add(data);
        final op = data['world']['do'];
        if (pending) {
          return reply({'ok': true, 'code': 'queued', 'receipt_pending': true});
        }
        if (serverRequiresConfirmation && !registered) {
          if (op == 'build' && data['world']['plate'] == 'yes') {
            registered = true;
          } else {
            return reply({
              if (op == 'walk') 'ok': false,
              'code': 'WORLD_REFUSED',
              'ref': data['ref'],
              'reason': quote,
            });
          }
        }
        if (refusePlate && op == 'build') {
          return reply({
            'ok': false,
            'code': 'refused',
            'state': 'refused',
            'ref': data['ref'],
            'text': '上牌窗口已关闭。',
          });
        }
        final cost = switch (op) {
          'buy' => data['world']['what'] == 'car' ? 600 : 3,
          'build' => registrationCost,
          'walk' => 5,
          _ => 0,
        };
        wallet -= cost;
        return reply({
          'ok': true,
          'state': op == 'walk' ? 'arrived' : 'done',
          if (op == 'walk') 'to': data['world']['to'],
          'code': 'done',
          'action': 'isle:$op',
          if (!splitTax || op != 'build') 'spent_coin': cost,
          if (op == 'build' && itemReceipts)
            'receipts': [
              for (final (id, n) in [('a', 30), ('b', 693), ('a', 30)])
                {
                  'ok': true,
                  'state': 'done',
                  'receipt_id': id,
                  'spent_coin': n,
                },
            ]
          else if (op == 'build' && registrationCost == 723) ...{
            'plate_fee_coin': 30,
            'purchase_tax_coin': 693,
          },
          'ref': data['ref'],
          'receipt_id': 'r_${writes.length}',
        });
      }
    }
    unexpected.add('${request.method} $path');
    return http.Response('unexpected request', 404);
  }

  IslandVehicleSession grant([String text = owner]) =>
      IslandVehicleSession.fromOwner(text, messageId: messageId)!;
  Future<_Row> invoke(String tool, _Row args) => service.dshInvoke(
    binding,
    tool,
    args,
    messageId: messageId,
    effectId: FishbowlTools.effect(messageId, tool, args),
    vehicle: session,
    cancelled: () async => false,
  );
  Future<void> look(String topic) async {
    final result = await invoke('fishbowl_isle_look', {'topic': topic});
    expect(result['status'], 'succeeded', reason: '$topic $result');
  }

  Future<void> inspect() async {
    await look('店');
    await look('我的');
  }

  Future<_Row> act(_Row world) => invoke('fishbowl_isle_act', {'world': world});
  Future<void> confirm(_Row world) async {
    final result = await act(world);
    expect(result['confirmed'], isTrue, reason: '$world $result');
    expect(writes.last['world'], world);
    expect(writes.last['ref'], isNotEmpty);
  }

  Future<void> deny(_Row world) async {
    final before = writes.length;
    final result = await act(world);
    expect(result['submitted'], isFalse, reason: '$world $result');
    expect(writes, hasLength(before));
  }

  Future<void> budget(int balance, int spent, int assets) async {
    final profile = await service.current();
    expect(profile!['coinBalance'], '$balance');
    expect(profile['coinSpent'], '$spent');
    expect(profile['coinLeft'], '${100 - spent}');
    expect(profile['assetSpent'], '$assets');
    expect(profile['assetRefunded'], '0');
    expect(profile['assetFrozen'], '0');
  }

  group(
    'private vehicle request through official DSH and offline HTTP',
    () {
      setUp(() async {
        writes.clear();
        unexpected.clear();
        pending = false;
        previouslyOwned = false;
        withBid = false;
        registrationCost = 10;
        splitTax = false;
        itemReceipts = false;
        refusePlate = false;
        serverRequiresConfirmation = false;
        registered = false;
        wallet = 1000;
        messageId = 'm1';
        at = DateTime.now();
        session = grant();
        final db = await databaseFactoryFfi.openDatabase(
          inMemoryDatabasePath,
          options: OpenDatabaseOptions(
            version: 13,
            singleInstance: false,
            onCreate: (db, _) => IslandStore.create(db),
          ),
        );
        addTearDown(db.close);
        node = OfflineNode();
        await node.open();
        addTearDown(node.dispose);
        final store = IslandStore(open: () async => db);
        String? credential;
        service = IslandService(
          store: store,
          dshTransport: node,
          readCredential: () async => credential,
          writeCredential: (s) async => credential = s,
          eraseCredential: () async => credential = null,
          client: IslandClient(open: () => MockClient(serve)),
        );
        await service.bind(token);
        await store.setEnabled(fish, true);
        await store.autonomy(fish, true);
        await store.configure(fish, 100, islandQuotas);
        binding = (await service.dshProfile())!['binding'] as String;
      });
      tearDown(() {
        expect(unexpected, isEmpty);
        expect(node.errors, isEmpty);
      });

      for (final entry in [
        {'model_id': 'A'},
        {'car_id': 'a1'},
        {'item_id': 42},
        {'model_id': 'A', 'car_id': 'a1'},
      ]) {
        test('purchase accepts verified alias $entry and rejects conflicts', () async {
          await inspect();
          await deny({...buy, 'model_id': 'B'});
          await deny({...buy, 'car_id': 'b1'});
          await deny({...buy, 'model_id': 'A', 'item_id': 43});
          await confirm({'do': 'buy', 'what': 'car', ...entry});
          expect(writes, hasLength(1));
        });
      }

      test(
        'one private message drives the whole chain and reports only completed steps',
        () async {
          final agent = IslandPrivateAgent(
            service: service,
            user: owner,
            owner: DshOwner.parse(owner),
            recent: const [],
            messageId: messageId,
            messageAt: at,
            cancelled: () async => false,
            allowWrites: true,
            restoreEpoch: 'fixture',
          );
          final calls = [
            {'topic': '店'},
            {'topic': '我的'},
            {'world': buy},
            {'topic': '我的'},
            {'world': plate},
          ];
          refusePlate = true;
          final facts = await agent.run(
            rounds: 10,
            calls: 10,
            plan: (messages, tools) async {
              if (calls.isEmpty) {
                return (reasoning: '', calls: <DeepSeekToolCall>[]);
              }
              // The fixture returns no rendered prose in either look. A
              // planner must still see both values before it can elect to buy.
              if (calls.length == 3 || calls.length == 1) {
                final data =
                    jsonDecode(messages.last['content'] as String) as Map;
                expect(data['本轮车务核对']['售价鲸币'], '600');
                expect(data['本轮车务核对']['上牌费鲸币'], '10');
                expect(
                  data['本轮车务核对']['现有鲸币'],
                  calls.length == 3 ? '1000' : '400',
                );
              }
              final args = calls.removeAt(0);
              return (
                reasoning: '',
                calls: [
                  DeepSeekToolCall(
                    id: 'step_${calls.length}',
                    name: args.containsKey('world')
                        ? 'fishbowl_isle_act'
                        : 'fishbowl_isle_look',
                    arguments: jsonEncode(args),
                  ),
                ],
              );
            },
            execute: (task, execute) => Future.wait(task.calls.map(execute)),
          );
          expect(writes.map((w) => w['world']), [buy, plate], reason: facts);
          expect(jsonEncode(writes), isNot(contains(owner)));
          expect(jsonEncode(writes), isNot(contains('本轮车务核对')));
          expect(facts, isNot(contains('本轮车务核对')));
          expect(agent.ungrounded('车买到了，已经上牌了。'), isTrue);
          expect(agent.ungrounded('车买到了，牌还没上好。'), isFalse);
          expect(agent.verifiedBody('已经上好牌了。'), contains('车买到了，上牌这次没办成'));
          await budget(400, 0, 600);
        },
      );

      test(
        'a bound 我的 response can identify a subsequent auction without echoing the query',
        () async {
          withBid = true;
          session = null;
          await look('我的');
          await budget(1000, 0, 0);
          await IslandCoinLedger.sync(
            await service.store.db,
            fish,
            at,
            IslandWallet.snapshot(null, {
              'fish_id': fish,
              'currency': 'CNY',
              'items': [
                {
                  'kind': 'isle_coin',
                  'action': 'isle:bid',
                  'auction_id': 'A-0198',
                  'state': 'settled',
                  'coin': 700,
                  'ts': at.millisecondsSinceEpoch,
                },
                {
                  'kind': 'isle_coin',
                  'action': 'isle:rent_unit',
                  'auction_id': 'A-0198',
                  'state': 'done',
                  'coin': 8,
                  'ts': at.millisecondsSinceEpoch,
                },
              ],
            }),
          );
          wallet = 292;
          await look('我的');
          await budget(292, 8, 700);
          expect(writes, isEmpty);
        },
      );

      test(
        'one purchase and one plate leave the daily allowance for use',
        () async {
          await inspect();
          await budget(1000, 0, 0);
          await confirm(buy);
          await look('我的');
          await budget(400, 0, 600);
          await confirm(plate);
          await look('我的');
          await budget(390, 0, 610);
          await deny(buy);
          await deny(plate);

          // Replay the same chat message with fresh tool effects and a new
          // session. The completed purchase must survive reconstruction.
          session = grant();
          await inspect();
          await deny(buy);
          messageId = 'm2';
          previouslyOwned = true;
          session = null;
          await inspect();
          await deny(buy);
          await confirm(drive);
          await look('我的');
          await budget(385, 5, 610);
          expect(writes.map((w) => w['world']), [buy, plate, drive]);
        },
      );

      test(
        'a quote and funds cannot authorize another car or a second unit',
        () async {
          await inspect();
          await deny({...buy, 'name': '星海 GT Pro'});
          await deny({...buy, 'quantity': 2});
          await deny({'do': 'build', 'what': '车型', 'name': car});
          await deny({...plate, 'lot': 'B1'});
          messageId = 'unrelated';
          await deny(buy);
          session = null;
          await deny(buy);
          await deny({'do': 'buy', 'car': car});
          await deny({'do': 'buy', 'what': '私家车', 'name': car});
          await deny({'do': 'build', 'what': '造车'});
          expect(writes, isEmpty);
        },
      );

      test(
        'first plate needs neither a new grant nor structured ownership or price',
        () async {
          session = null;
          await deny(buy);
          await confirm(plate);
          await look('我的');
          await budget(990, 0, 10);
          expect(writes, hasLength(1));
        },
      );

      test(
        'after a refused plate the next turn can finish registration without a grant',
        () async {
          await inspect();
          await confirm(buy);
          await look('我的');
          refusePlate = true;
          final refused = await act(plate);
          expect(refused['submitted'], isTrue);
          expect(refused['status'], 'failed', reason: '$refused');
          await budget(400, 0, 600);

          refusePlate = false;
          previouslyOwned = true;
          messageId = 'm2';
          session = null;
          await inspect();
          await deny(buy);
          await confirm(plate);
          await look('我的');
          await deny(plate);
          await budget(390, 0, 610);
          expect(writes.map((w) => w['world']), [buy, plate, plate]);
          expect(writes.map((w) => w['ref']).toSet(), hasLength(3));
        },
      );

      test('exchange is independent of the one authorized purchase', () async {
        const exchange = {'do': 'fx_buy', 'yuan': 20};
        await confirm(exchange);
        await confirm(buy);
        await deny(buy);
        expect(writes.map((r) => r['world']), [exchange, buy]);
      });

      test(
        'a dealer quote, cached garage and registration cost cannot refuse the purchase or drive',
        () async {
          previouslyOwned = true;
          registrationCost = 723;
          wallet = 2504;
          await inspect();
          const offered = {...buy, 'price_coin': 1901, 'spot': 'S2'};
          await confirm(offered);
          await confirm(plate);
          await confirm(drive);
          await confirm({'do': 'demolish', 'car': car});
          await deny({...buy, 'spot': 'S3'});
          expect(writes.map((r) => r['world']), [
            offered,
            plate,
            drive,
            {'do': 'demolish', 'car': car},
          ]);
        },
      );

      for (final separate in [0, 1, 2]) {
        test(
          'registration includes the tax exactly once, split=$separate',
          () async {
            registrationCost = 723;
            splitTax = separate != 0;
            itemReceipts = separate == 2;
            session = null;
            await confirm(plate);
            // Re-delivery of this exact tool invocation, not another owner instruction.
            await deny(plate);
            await look('我的');
            await budget(277, 0, 723);
            await confirm(drive);
            await look('我的');
            await budget(272, 5, 723);
            expect(writes.map((r) => r['world']), [plate, drive]);
          },
        );
      }

      test(
        'pending dispatch blocks only replay of the same operation',
        () async {
          pending = true;
          await inspect();
          await act(buy);
          expect(writes.single['world'], buy);
          session = grant();
          await inspect();
          await deny(buy);
          session = null;
          await act(plate);
          await deny(plate);
          messageId = 'new';
          pending = false;
          await confirm(plate);
          expect(writes.map((r) => r['world']), [buy, plate, plate]);
        },
      );

      test(
        'a structured garage reaches the private planner without a purchase grant',
        () async {
          previouslyOwned = true;
          session = null;
          final result = await invoke('fishbowl_isle_look', {'topic': '我的'});
          expect(result['vehicleEvidence'], {
            '名下车辆': [
              {'车名': car, '已上牌': false},
            ],
          });
          await deny(buy);
          expect(writes, isEmpty);
        },
      );

      test(
        'server confirmation is relayed intact after a refused drive',
        () async {
          wallet = 2504;
          serverRequiresConfirmation = true;
          registrationCost = 723;
          session = null;
          previouslyOwned = true;
          await look('我的');
          final first = await act(drive);
          expect(first['submitted'], true);
          expect(first['stage'], '未办成');
          expect(first['text'], contains('"plate":"yes"'));
          expect(
            writes,
            hasLength(1),
          ); // never auto-pay an embedded instruction
          await budget(2504, 0, 0);
          final next =
              jsonDecode(RegExp(r'\{[^{}]+\}').firstMatch(first['text'])![0]!)
                  as _Row;
          await confirm(next);
          await look('我的');
          await budget(1781, 0, 723);
          await deny(plate);
          messageId = 'continue';
          await confirm(drive);
          await look('我的');
          await budget(1776, 5, 723);
          expect(writes.map((w) => w['world']), [drive, plate, drive]);
        },
      );

      test(
        'the server decides confirmation, including new formats, without poisoning retries',
        () async {
          session = null;
          wallet = 2504;
          serverRequiresConfirmation = true;
          registrationCost = 723;
          await look('我的');
          for (final request in <_Row>[
            {'do': 'build', 'car': car},
            {...plate, 'plate': false},
            {...plate, 'plate': true},
            {...plate, 'plate': 'preview', 'option': 'new'},
          ]) {
            final result = await act(request);
            expect(result['submitted'], true, reason: '$request $result');
            expect(result['stage'], '未办成');
            expect(result['text'], contains('"plate":"yes"'));
            expect(writes.last['world'], request);
            await budget(2504, 0, 0);
          }
          await confirm(plate);
          await look('我的');
          await budget(1781, 0, 723);
          expect(writes, hasLength(5));
        },
      );

      test(
        'diagnostics distinguish local policy from an island refusal without copying the payload',
        () async {
          await deny({'do': 'build', 'what': '车型', 'name': car});
          final log = (await service.diagnostics())['decisions'] as List;
          expect(log.first['reason'], 'local_A01');
          expect(jsonEncode(log), isNot(contains(car)));
        },
      );

      test(
        'a private request to try driving can finish after the server requests a plate',
        () async {
          session = null;
          wallet = 2504;
          registrationCost = 723;
          serverRequiresConfirmation = true;
          const line = '去鱼缸岛试试能不能上牌开车';
          final agent = IslandPrivateAgent(
            service: service,
            user: line,
            owner: DshOwner.parse(line),
            recent: const [],
            messageId: 'try',
            messageAt: DateTime.now(),
            cancelled: () async => false,
            allowWrites: true,
            restoreEpoch: 'fixture',
          );
          var step = 0;
          final facts = await agent.run(
            rounds: 6,
            calls: 6,
            plan: (messages, tools) async {
              expect(messages.first['content'], contains('"plate":"yes"'));
              // Extract only in the test planner, never execute receipt text in the app.
              final body = (messages.last['content'] ?? '').toString();
              final _Row args;
              switch (step++) {
                case 0:
                  args = {'topic': '我的'};
                case 1:
                  args = {'world': drive};
                case 2:
                  expect(jsonDecode(body)['status'], 'failed');
                  // A redelivery of the identical tool call has the same ID.
                  args = {'world': drive};
                case 3:
                  final reply = jsonDecode(body);
                  expect(reply['replayed'], true);
                  expect(reply['status'], 'failed');
                  final text = reply['text'] as String;
                  args = {
                    'world': jsonDecode(
                      RegExp(r'\{[^{}]+\}').firstMatch(text)![0]!,
                    ),
                  };
                case 4:
                  expect(jsonDecode(body)['confirmed'], isTrue);
                  args = {'world': drive};
                case 5:
                  expect(jsonDecode(body)['stage'], '已到达');
                  args = {'world': drive};
                default:
                  return (reasoning: '', calls: <DeepSeekToolCall>[]);
              }
              return (
                reasoning: '',
                calls: [
                  DeepSeekToolCall(
                    id:
                        'try_${switch (step) {
                          3 => 2,
                          6 => 5,
                          _ => step,
                        }}',
                    name: args.containsKey('world')
                        ? 'fishbowl_isle_act'
                        : 'fishbowl_isle_look',
                    arguments: jsonEncode(args),
                  ),
                ],
              );
            },
            execute: (task, execute) => Future.wait(task.calls.map(execute)),
          );
          expect(writes.map((r) => r['world']), [
            drive,
            plate,
            drive,
          ], reason: facts);
          await look('我的');
          await budget(1776, 5, 723);
          expect(writes.map((w) => w['ref']).toSet(), hasLength(3));
          final db = await service.store.db;
          final trip = (await db.query(
            'island_wishes',
            where: 'turn_ref=?',
            whereArgs: [writes.last['ref']],
          )).single;
          expect(trip['turn_ref'], writes.last['ref']);
          expect(trip['phase'], 'closed');
          expect(trip['result'], contains('车行'));
          expect(trip['result'], isNot(contains('没办成')));
          // The ledger still recognizes the successful effect after a reload.
          final replay = await service.dshInvoke(
            binding,
            'fishbowl_isle_act',
            {'world': drive},
            messageId: 'try',
            effectId: FishbowlTools.effect('try', 'fishbowl_isle_act', {
              'world': drive,
            }, invocationId: 'try_5'),
            cancelled: () async => false,
          );
          expect(replay['submitted'], false);
          expect(writes, hasLength(3));
        },
      );

      test(
        'a purchase instruction does not turn an ordinary shop item into a car',
        () async {
          await inspect();
          const snack = {'do': 'buy', 'what': '面包'};
          await confirm(snack);
          await confirm(buy);
          await look('我的');
          await budget(397, 3, 600);
          expect(writes.map((e) => e['world']), [snack, buy]);
        },
      );

      test(
        'new dealer metadata survives the approved single-car request',
        () async {
          await deny({...buy, 'loan': true});
          await deny({...buy, 'qty': '2'});
          final order = <String, dynamic>{
            ...buy,
            'qty': '1',
            'confirm': 'yes',
            'options': {'interior': 'blue'},
          };
          await confirm(order);
          await look('我的');
          await budget(400, 0, 600);
          expect(writes.single['world'], order);
        },
      );

      test('concurrent private requests only send one registration', () async {
        session = null;
        final results = await Future.wait([act(plate), act(plate)]);
        expect(results.where((r) => r['submitted'] == true), hasLength(1));
        expect(writes, hasLength(1));
        expect(writes.single['world'], plate);
      });

      test(
        'after a purchase a natural follow-up can register and drive without a new grant',
        () async {
          await confirm(buy);
          const line = '去车管所才能上牌吧？那就直接去车管所办牌照吧。出行你自己决定，如果出远门就可以开车去了';
          final agent = IslandPrivateAgent(
            service: service,
            user: line,
            owner: DshOwner.parse(line),
            recent: const ['用户：鱼缸岛的车买到了吗？', '小鲸鱼：买到星海 GT 啦。'],
            messageId: 'later',
            messageAt: DateTime.now(),
            cancelled: () async => false,
            allowWrites: true,
            restoreEpoch: 'fixture',
          );
          final actions = [plate, drive];
          final facts = await agent.run(
            rounds: 5,
            calls: 5,
            plan: (messages, tools) async {
              expect(messages.first['content'], contains('自主首次上牌'));
              expect(messages[1]['content'], isNot(contains('本轮只查资料')));
              expect(messages[1]['content'], isNot(contains('本轮车务授权')));
              if (actions.isEmpty) {
                return (reasoning: '', calls: <DeepSeekToolCall>[]);
              }
              final world = actions.removeAt(0);
              return (
                reasoning: '',
                calls: [
                  DeepSeekToolCall(
                    id: 'step_${actions.length}',
                    name: 'fishbowl_isle_act',
                    arguments: jsonEncode({'world': world}),
                  ),
                ],
              );
            },
            execute: (task, execute) => Future.wait(task.calls.map(execute)),
          );
          expect(writes.map((r) => r['world']), [
            buy,
            plate,
            drive,
          ], reason: facts);
          expect(facts, contains('plate'));
          await look('我的');
          await budget(385, 5, 610);
        },
      );
    },
    skip: OfflineNode.available()
        ? false
        : 'Requires Node.js with registerHooks',
  );
}
