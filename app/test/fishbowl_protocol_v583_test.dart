import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/fishbowl_tools.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_vehicle.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/dsh_process.dart';

typedef _Row = Map<String, dynamic>;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const fish = 'f_protocol';
  const name = '海风 P';
  const act = 'fishbowl_isle_act';
  const look = 'fishbowl_isle_look';
  const buy = {'do': 'buy', 'what': 'car', 'name': name};
  const alias = {'do': 'buy_car', 'model': name};
  const preview = {'do': 'build', 'car': name};
  const registration = {...preview, 'plate': 'yes'};
  const drive = {'do': 'walk', 'how': '开车', 'to': '书店'};
  final sent = <_Row>[];
  final hosts = <String>[];
  final debits = <String>{};
  late Database db;
  late IslandStore store;
  late IslandService service;
  late String firstReply;

  // Only replace the remote island. The real plugin owns ref creation,
  // rendering and transport retries. Charge at most once per server ref.
  Future<http.Response> server(http.Request request) async {
    http.Response reply(_Row value, [int status = 200]) => http.Response.bytes(
      utf8.encode(jsonEncode(value)),
      status,
      headers: {'content-type': 'application/json'},
    );
    final path = request.url.path.split('/outside/').last;
    hosts.add(request.url.host);
    if (path == 'isle/look') {
      if (firstReply == 'failover') {
        throw http.ClientException('first gateway outage');
      }
      return reply({
        'ok': true,
        'cars': [
          {'name': name, 'plated': false},
        ],
      });
    }
    if (path != 'isle/act') return reply({'error': 'unexpected path'}, 400);
    final body = jsonDecode(utf8.decode(request.bodyBytes)) as _Row;
    sent.add(body);
    final ref = body['ref'] as String;
    if (firstReply == 'outage') {
      return reply({'ok': false, 'error': 'temporary'}, 503);
    }
    if (sent.length == 1) {
      if (firstReply == 'network' || firstReply == 'failover') {
        debits.add(ref);
        throw http.ClientException('connection lost after POST');
      }
      if (firstReply == '503') {
        // The server recorded the charge, but the client lost the receipt.
        debits.add(ref);
        return reply({'ok': false, 'error': 'temporary'}, 503);
      }
      if (firstReply == 'unavailable') {
        return reply({'ok': false, 'code': 'unavailable', 'ref': ref});
      }
      if (firstReply == 'preview') {
        return reply({'ok': true, 'accepted': true, 'ref': ref});
      }
      if (firstReply.startsWith('car quote')) {
        return reply({
          'ok': true,
          'ref': ref,
          'receipt': {
            'state': 'quoted',
            'paid': false,
            'amount_coin': 130,
            if (firstReply == 'car quote with id') 'order_id': 'car-number',
            if (firstReply == 'car quote with id') 'receipt_id': 'same-receipt',
          },
        });
      }
    }
    if (body['world']['do'] == 'walk') {
      final allowed = debits.isNotEmpty;
      return reply({
        'ref': ref,
        'ok': allowed,
        'action': 'isle:walk',
        if (allowed) ...{
          'state': 'arrived',
          'to': drive['to'],
          'spent_coin': 0,
        } else ...{
          'code': 'WORLD_REFUSED',
          'reason': '还没上牌，请确认。${jsonEncode(registration)}',
        },
      });
    }
    debits.add(ref);
    final kind = body['world']['do'];
    return reply({
      'ok': true,
      'state': 'done',
      'action': 'isle:$kind',
      'ref': ref,
      if (firstReply == 'car quote with id') 'order_id': 'car-number',
      'receipt_id': firstReply == 'car quote with id'
          ? 'same-receipt'
          : 'settled-$ref',
      'spent_coin': kind == 'buy' && body['world']['what'] != 'car' ? 7 : 137,
    });
  }

  Future<void> startHost() async {
    final node = OfflineNode();
    await node.open();
    addTearDown(node.dispose);
    service = IslandService(
      store: store,
      dshTransport: node,
      readCredential: () async => jsonEncode({
        'nonce': 'protocol',
        'id': fish,
        'token': 'fbo_protocol',
      }),
      writeCredential: (_) async {},
      eraseCredential: () async {},
      client: IslandClient(open: () => MockClient(server)),
    );
  }

  IslandVehicleSession grant(String message) => IslandVehicleSession.fromOwner(
    '去鱼缸岛买一辆「$name」，买回来自己开吧。',
    messageId: message,
  )!;

  Future<_Row> invoke(
    String message,
    _Row world, {
    IslandVehicleSession? vehicle,
  }) {
    final args = {'world': world};
    return service.dshInvoke(
      'protocol',
      act,
      args,
      messageId: message,
      effectId: FishbowlTools.effect(message, act, args),
      vehicle: vehicle,
      cancelled: () async => false,
    );
  }

  Future<void> checkLedger() async {
    final profile = (await service.current())!;
    expect(profile['assetSpent'], '137');
    expect(profile['coinSpent'], '0');
    expect(debits, hasLength(1));
  }

  group(
    'Official island requests across retries and restoration',
    () {
      setUp(() async {
        firstReply = '';
        sent.clear();
        hosts.clear();
        debits.clear();
        db = await databaseFactoryFfi.openDatabase(
          inMemoryDatabasePath,
          options: OpenDatabaseOptions(
            version: 13,
            singleInstance: false,
            onCreate: (db, _) => IslandStore.create(db),
          ),
        );
        addTearDown(db.close);
        store = IslandStore(open: () async => db);
        await store.save(fish, {'id': fish, 'name': '蓝蓝'}, DateTime.now());
        await store.setEnabled(fish, true);
        await store.autonomy(fish, true);
        await store.observeLineage(fish, 'before');
      });

      for (final phase in ['pending', 'confirmed']) {
        test('legacy $phase vehicle record is not a new order', () async {
          // Persist the old device-side shape, independent of how new
          // releases choose to correlate a registration and its receipt.
          final epoch = (await db.query('fish')).single['epoch'];
          await db.insert('island_dsh_effects', {
            'fish': fish,
            'effect': 'old-effect',
            'request': 'old-request',
            'epoch': epoch,
            'phase': phase,
            'at': DateTime.now()
                .subtract(const Duration(days: 1))
                .millisecondsSinceEpoch,
          });
          await db.insert('island_dsh_ids', {
            'fish': fish,
            'request': 'old-request',
            'scope': 'vehicle_plate',
            'value': sha256.convert(utf8.encode(name.toLowerCase())).toString(),
          });
          expect(await store.observeLineage(fish, 'restored'), true);
          await startHost();
          final info = await service.dshInvoke(
            'protocol',
            look,
            {'topic': '我的'},
            messageId: 'new',
            effectId: 'look',
            cancelled: () async => false,
          );
          expect(
            info['vehicleEvidence'],
            containsPair('名下车辆', [
              {'车名': name, '已上牌': false},
            ]),
          );
          final refused = await invoke('new', drive);
          expect(refused['stage'], '未办成');
          expect(sent, hasLength(1));
          final next = await invoke('new', registration);
          expect(next['confirmed'], true, reason: '$next');
          final arrived = await invoke('new', drive);
          expect(arrived['stage'], '已到达');
          expect(sent.map((w) => w['world']), [drive, registration, drive]);
          await checkLedger();
        });
      }

      test(
        'an unconfirmed preview does not swallow a new confirmation',
        () async {
          firstReply = 'preview';
          await startHost();
          final result = await invoke('request', preview);
          expect(result['submitted'], true);
          expect(result['confirmed'], false);
          expect(debits, isEmpty);
          const accept = {...registration, 'extra': 'server option'};
          final approved = await invoke('request', accept);
          expect(approved['confirmed'], true, reason: '$approved');
          expect(sent.map((w) => w['world']), [preview, accept]);
          expect(sent[0]['ref'], isNot(sent[1]['ref']));
          await checkLedger();
        },
      );

      test('DSH retries the same ref across official host failover', () async {
        // The second consecutive network failure switches the DSH client
        // from the API gateway to the main site in the middle of isleAct.
        firstReply = 'failover';
        await startHost();
        await service.dshInvoke(
          'protocol',
          look,
          {'topic': '我的'},
          messageId: 'before',
          effectId: 'before',
          cancelled: () async => false,
        );
        final result = await invoke('request', registration);
        expect(hosts, [
          'api.fishbowltown.com',
          'api.fishbowltown.com',
          'fishbowltown.com',
        ], reason: '$result');
        expect(sent, hasLength(2));
        expect(sent.last, sent.first);
        expect(result['confirmed'], true);
        await checkLedger();
      });

      for (final retry in ['503', 'unavailable', 'network']) {
        test('DSH retries $retry with one reference and one debit', () async {
          firstReply = retry;
          await startHost();
          final result = await invoke('request', registration);
          expect(sent, hasLength(2), reason: '$result');
          expect(sent.first['ref'], isNotEmpty);
          expect(sent.last, sent.first);
          expect(result['confirmed'], true, reason: '$result');
          await checkLedger();
          await invoke('request', registration);
          expect(sent, hasLength(2));
        });
      }

      test(
        'a retry of an ordinary order reuses its original reservation',
        () async {
          firstReply = '503';
          await startHost();
          const snack = {'do': 'buy', 'what': '面包'};
          final result = await invoke('request', snack);
          expect(sent, hasLength(2), reason: '$result');
          expect(sent.first, sent.last);
          expect(result['confirmed'], true);
          final profile = (await service.current())!;
          expect(profile['coinSpent'], '7');
          expect(profile['coinPending'], 0);
          expect(profile['assetSpent'], '0');
          expect(debits, hasLength(1));
        },
      );

      test('an outage stops after the official same-ref retry', () async {
        firstReply = 'outage';
        await startHost();
        final outcome = await invoke('request', registration);
        expect(sent, hasLength(2), reason: '$outcome');
        expect(sent.first, sent.last);
        expect(outcome['confirmed'], false);
        expect(outcome['status'], 'pending');
        expect(debits, isEmpty);
        await invoke('request', registration);
        expect(sent, hasLength(2));
      });

      test(
        'fresh owner instruction after an inconclusive response reaches the island',
        () async {
          firstReply = 'preview';
          await startHost();
          final original = await invoke('old', registration);
          expect(original['confirmed'], false);
          expect(sent, hasLength(1));
          await invoke('old', registration);
          expect(sent, hasLength(1));
          final info = await service.dshInvoke(
            'protocol',
            look,
            {'topic': '我的'},
            messageId: 'new',
            effectId: 'look',
            cancelled: () async => false,
          );
          expect(info['status'], 'succeeded');
          final retry = await invoke('new', registration);
          expect(retry['confirmed'], true, reason: '$retry');
          expect(sent.map((r) => r['world']), [registration, registration]);
          expect(sent.last['ref'], isNot(sent.first['ref']));
          await checkLedger();
        },
      );

      test(
        'only the owner grant authorizes one specified purchase even after a network retry',
        () async {
          firstReply = '503';
          await startHost();
          final permit = grant('owner');
          for (final world in [buy, alias]) {
            expect((await invoke('autonomous', world))['submitted'], false);
            expect(
              (await invoke('wrong-turn', world, vehicle: permit))['submitted'],
              false,
            );
          }
          for (final attempt in <_Row>[
            {...buy, 'name': '$name Plus'},
            {...buy, 'quantity': 2},
            {...alias, 'model': '另一款'},
          ]) {
            final denied = await invoke('owner', attempt, vehicle: permit);
            expect(denied['submitted'], false, reason: '$attempt $denied');
          }
          expect(sent, isEmpty);
          final result = await invoke('owner', buy, vehicle: permit);
          expect(result['confirmed'], true, reason: '$result');
          expect(sent, hasLength(2));
          expect(sent.last, sent.first);
          await checkLedger();
          // A fresh call ID or a different spelling cannot use the same grant twice.
          final repeat = await invoke('owner', alias, vehicle: grant('owner'));
          expect(repeat['submitted'], false);
          expect(sent, hasLength(2));
        },
      );

      for (final offer in ['car quote', 'car quote with id']) {
        test(
          'an explicitly unpaid price quote cannot consume the single purchase grant: $offer',
          () async {
            firstReply = offer;
            await startHost();
            final permit = grant('owner');
            final quoted = await invoke('owner', buy, vehicle: permit);
            expect(quoted['stage'], '待确认');
            expect(debits, isEmpty);
            final confirm = {
              ...buy,
              'price_coin': 137,
              'confirm': 'yes',
              if (offer == 'car quote with id') 'order_id': 'car-number',
            };
            final done = await invoke('owner', confirm, vehicle: permit);
            expect(done['confirmed'], true, reason: '$done');
            expect(sent.map((r) => r['world']), [buy, confirm]);
            await checkLedger();
            final repeat = await invoke('owner', alias, vehicle: permit);
            expect(repeat['submitted'], false);
            expect(sent, hasLength(2));
          },
        );
      }

      test(
        'an alternate purchase verb cannot reuse a grant already in flight',
        () async {
          firstReply = 'preview';
          await startHost();
          final original = await invoke('owner', buy, vehicle: grant('owner'));
          expect(original['submitted'], true, reason: '$original');
          expect(original['confirmed'], false);
          final changed = await invoke('owner', alias, vehicle: grant('owner'));
          expect(changed['submitted'], false);
          expect(sent, hasLength(1));
          expect(debits, isEmpty);
        },
      );

      test(
        'an old same-name vehicle cannot grant or revoke a new purchase',
        () async {
          final epoch = (await db.query('fish')).single['epoch'];
          await db.insert('island_dsh_effects', {
            'fish': fish,
            'effect': 'earlier-effect',
            'request': 'earlier-order',
            'epoch': epoch,
            'phase': 'confirmed',
            'at': DateTime.now().millisecondsSinceEpoch,
          });
          await db.insert('island_dsh_ids', {
            'fish': fish,
            'request': 'earlier-order',
            'scope': 'vehicle_car',
            'value': sha256.convert(utf8.encode(name.toLowerCase())).toString(),
          });
          await startHost();
          expect((await invoke('unrelated', buy))['submitted'], false);
          final order = await invoke('new', buy, vehicle: grant('new'));
          expect(order['confirmed'], true, reason: '$order');
          expect(sent.single['world'], buy);
          await checkLedger();
        },
      );

      test(
        'a replay of the same action cannot cause a second charge',
        () async {
          await startHost();
          final results = await Future.wait([
            invoke('same', registration),
            invoke('same', registration),
          ]);
          expect(results.where((r) => r['confirmed'] == true), hasLength(1));
          await invoke('same', registration);
          expect(sent, hasLength(1));
          await checkLedger();
        },
      );
    },
    skip: OfflineNode.available() ? false : 'Requires Node with registerHooks',
  );
}
