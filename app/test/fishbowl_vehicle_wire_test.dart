import 'dart:convert';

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
  const plateOnly = '去鱼缸岛给「星海 GT」上牌';
  const car = '星海 GT';
  const buy = {'do': 'buy', 'what': 'car', 'name': car};
  const plate = {'do': 'build', 'car': car, 'plate': true};
  const drive = {'do': 'walk', 'to': '车行', 'how': '开车'};
  const fish = 'f_self';
  var withBid = false;
  const token = 'fbo_vehicle_fixture';
  late IslandService service;
  late OfflineNode node;
  late String binding;
  late String messageId;
  late DateTime at;
  late IslandVehicleSession? session;
  late int wallet;
  late int serial;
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
              {'name': car, 'price_coin': 600, 'plate_fee_coin': 10},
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
          'buy' => 600,
          'build' => 10,
          'walk' => 5,
          _ => 0,
        };
        wallet -= cost;
        return reply({
          'ok': true,
          'state': 'done',
          'code': 'done',
          'action': 'isle:$op',
          'spent_coin': cost,
          'ref': data['ref'],
          'receipt_id': 'r_${writes.length}',
        });
      }
    }
    unexpected.add('${request.method} $path');
    return http.Response('unexpected request', 404);
  }

  IslandVehicleSession grant([String text = owner]) =>
      IslandVehicleSession.fromOwner(text, messageId: messageId, at: at)!;
  Future<_Row> invoke(String tool, _Row args) => service.dshInvoke(
    binding,
    tool,
    args,
    messageId: messageId,
    effectId: 'e${++serial}',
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
        serial = 0;
        pending = false;
        previouslyOwned = false;
        withBid = false;
        refusePlate = false;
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
              if (calls.isEmpty)
                return (reasoning: '', calls: <DeepSeekToolCall>[]);
              // The fixture returns no rendered prose in either look. A
              // planner must still see both values before it can elect to buy.
              if (calls.length == 3 || calls.length == 1) {
                final data =
                    jsonDecode(messages.last['content'] as String) as Map;
                expect(data['本轮车务核对']['售价鲸币'], '600');
                expect(data['本轮车务核对']['首次上牌鲸币'], '10');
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
          session = grant();
          await inspect();
          await deny(buy);
          session = null;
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
          await deny({...buy, 'price_coin': 1});
          await deny({'do': 'build', 'what': '车型', 'name': car});
          await deny({'do': 'fx_buy', 'yuan': 1});
          await deny(plate);
          messageId = 'unrelated';
          await deny(buy);
          session = null;
          await deny(buy);
          await deny({'do': 'buy', 'car': car});
          await deny({'do': 'buy', 'what': '私家车', 'name': car});
          await deny(plate);
          expect(writes, isEmpty);
        },
      );

      test(
        'an owner request to plate an existing car never grants a purchase',
        () async {
          session = grant(plateOnly);
          await inspect();
          await deny(plate);
          previouslyOwned = true;
          await inspect();
          await deny(buy);
          await confirm(plate);
          await look('我的');
          await budget(990, 0, 10);
          expect(writes, hasLength(1));
        },
      );

      test(
        'after a refused plate a fresh owner message can only finish registration',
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
          session = grant(plateOnly);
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

      test(
        'neither missing quotes nor insufficient coins can trigger a top-up',
        () async {
          await look('我的');
          await deny(buy);
          wallet = 599;
          await inspect();
          await deny(buy);
          expect(writes, isEmpty);
          // A fresh wallet result can make the same request viable before
          // dispatch. A rejected local check did not consume the grant.
          wallet = 1000;
          await look('我的');
          await confirm(buy);
          expect(writes, hasLength(1));
        },
      );

      test(
        'a shared wallet change between purchase and registration is respected',
        () async {
          await inspect();
          await confirm(buy);
          wallet = 9;
          await deny(plate);
          await look('我的');
          await deny(plate);
          await budget(9, 0, 600);
          expect(writes, hasLength(1));
        },
      );

      test(
        'a purchase acknowledgement cannot authorize plating or a retry',
        () async {
          pending = true;
          await inspect();
          await act(buy);
          expect(writes.single['world'], buy);
          session = grant();
          await inspect();
          await deny(plate);
          await deny(buy);
        },
      );
    },
    skip: OfflineNode.available()
        ? false
        : 'Requires Node.js with registerHooks',
  );
}
