import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/policy/island_policy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/dsh_process.dart';

typedef _Row = Map<String, dynamic>;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const empty = {'canSpend': false, 'coinLeft': '0'};
  const stop = {'do': 'act', 'go': '码头', 'what': '散步'};
  const activity = {'do': 'try_new_activity', 'id': 'new_01'};
  const snack = {'do': 'act', 'go': '店铺', 'what': '面包'};
  const message = {'to': 'other', 'text': '下次一起去'};
  const drive = {'do': 'walk', 'to': '广场', 'how': '开车'};
  const bundle = {
    'plan': {
      'stops': [snack, stop, activity],
    },
    'phone': message,
  };
  IslandVerdict evaluate(_Row data, _Row profile, List<_Row> offers) {
    final context = {
      'packet': {'offers': offers},
    };
    final v = IslandPolicy.evaluate(
      'turn',
      'agency',
      data,
      profile: profile,
      context: context,
    );
    if (!v.blocked) {
      final answer = jsonEncode(v.payload);
      final wire = IslandPolicy.evaluate(
        'wire',
        'turns/ot_01',
        {'answer': answer},
        kind: 'agency',
        profile: profile,
        context: context,
      );
      expect(wire.reasons, isEmpty);
      expect(wire.payload['answer'], answer);
      expect(wire.charge, v.charge);
    }
    return v;
  }

  test(
    'an empty or temporarily reserved budget does not close ordinary activities or unknown social verbs',
    () {
      for (final draft in <_Row>[
        {'world': drive},
        {
          'world': {'do': 'harvest', 'run_id': 'r_1'},
        },
        {'world': activity},
        {
          'world': {'do': 'rent_unit', 'unit': 'bed.7'},
        },
        {
          'jy': [
            {'do': 'future_social_verb', 'to': 'other'},
          ],
        },
        {
          'wake': {
            'choice': 'plan',
            'plan': {
              'stops': [stop, activity],
            },
          },
        },
      ]) {
        final result = evaluate(draft, empty, const []);
        expect(result.payload, same(draft), reason: '$draft ${result.reasons}');
        expect(result.blocked, false);
        expect(result.reasons, isEmpty);
      }
    },
  );

  test(
    'actual offers determine charges, not quantity fields, another destination or claims from the planner',
    () {
      const model = {
        'world': {...activity, 'free': true, 'receiptOnly': true},
      };
      final free = evaluate(model, empty, [
        {...activity, 'total': 20, 'price_coin': null},
      ]);
      expect(free.payload, same(model));
      final trip = {'world': drive};
      expect(
        evaluate(trip, empty, [
          {...drive, 'to': '海港', 'price_coin': 3},
        ]).payload,
        same(trip),
      );
      for (final price in <_Row>[
        {'paid': true},
        {'free': false},
        {'price_coin': 1},
      ]) {
        final result = evaluate(model, empty, [
          {...activity, ...price},
        ]);
        expect(result.payload, same(model));
        expect(result.reasons, isEmpty);
        expect(result.charge, isNotNull);
      }
      expect(
        evaluate(model, empty, [
          {...activity, 'price_coin': 0},
        ]).blocked,
        false,
      );
    },
  );

  test(
    'a route keeps unpriced stops after exact payment and when one stop is out of reach',
    () {
      const price = [
        {...snack, 'price_coin': 4},
      ];
      final exact = evaluate(bundle, {'coinLeft': '4'}, price);
      expect(exact.payload, same(bundle));
      expect(exact.charge?['coin'], '4');
      final unfunded = evaluate(bundle, empty, price);
      expect(unfunded.payload, same(bundle));
      expect(unfunded.charge, exact.charge);
      expect(unfunded.reasons, isEmpty);
    },
  );

  test(
    'unpriced purchases and independent stops retain order regardless of reference',
    () {
      const arcade = {'do': 'arcade', 'machine': 'claw'};
      const paid = [
        {...snack, 'price_coin': 4},
      ];
      for (final parts in [
        [snack, arcade, stop],
        [arcade, snack, stop],
      ]) {
        final result = evaluate(
          {
            'plan': {'stops': parts},
          },
          {'coinLeft': 4},
          paid,
        );
        expect(result.payload['plan']['stops'], parts);
        expect(result.reasons, isEmpty);
        expect(result.charge?['coin'], '4');
      }
      for (final op in ['buy', 'arcade', 'treat_self', 'payment']) {
        final result = evaluate(
          {
            'world': {'do': op, 'receiptOnly': true},
          },
          empty,
          const [],
        );
        expect(result.blocked, isFalse);
        expect(result.charge?['receiptOnly'], isNot(true));
      }
    },
  );

  group(
    'DSH with the actual dispatch ledger and an offline island',
    () {
      final now = DateTime.utc(2026, 12, 14, 10);
      late IslandService service;
      final writes = <_Row>[];
      late _Row receipt;
      Future<_Row> act(_Row world, _Row response) async {
        receipt = response;
        return service.dshInvoke(
          'test',
          'fishbowl_isle_act',
          {'world': world},
          messageId: 'm',
          effectId: 'e_${writes.length}',
          cancelled: () async => false,
        );
      }

      Future<void> budget(int cents) =>
          service.store.configure('f', cents, islandQuotas);
      Future<_Row> profile() async => (await service.current())!;
      setUp(() async {
        writes.clear();
        final db = await databaseFactoryFfi.openDatabase(
          inMemoryDatabasePath,
          options: OpenDatabaseOptions(
            singleInstance: false,
            version: 13,
            onCreate: (db, _) => IslandStore.create(db),
          ),
        );
        addTearDown(db.close);
        final store = IslandStore(open: () async => db);
        await store.save('f', {'id': 'f', 'coinRate': '0.01'}, now);
        await store.setEnabled('f', true);
        await store.autonomy('f', true);
        final node = OfflineNode();
        await node.open();
        addTearDown(node.dispose);
        service = IslandService(
          store: store,
          dshTransport: node,
          clock: () => now,
          readCredential: () async =>
              '{"id":"f","nonce":"test","token":"fbo_budget_fixture"}',
          writeCredential: (_) async {},
          eraseCredential: () async {},
          client: IslandClient(
            open: () => MockClient((req) async {
              if (!req.url.path.endsWith('/isle/act')) {
                return http.Response('{}', 404);
              }
              final data = jsonDecode(utf8.decode(req.bodyBytes)) as _Row;
              writes.add(data);
              return http.Response.bytes(
                utf8.encode(
                  jsonEncode({
                    'ok': true,
                    'ref': data['ref'],
                    'receipt_id': 'r_${writes.length}',
                    ...receipt,
                  }),
                ),
                200,
                headers: {'content-type': 'application/json'},
              );
            }),
          ),
        );
        await budget(4);
      });

      test(
        'a five-coin quote with a four-coin reference survives both checks',
        () async {
          final before = await profile();
          expect(before['coinLimit'], '4');
          final confirmed = evaluate(bundle, before, [
            {...snack, 'price_coin': 5},
          ]);
          expect(confirmed.payload, same(bundle));
          expect(confirmed.charge?['coin'], '5');
          expect(
            await service.dshReserve(
              'f',
              before['epoch'],
              'route',
              confirmed,
              path: 'turns/ot_01',
              turnId: 'ot_01',
              autonomous: true,
            ),
            isNull,
          );
          expect((await profile())['coinReferenceLeft'], '4');
          await budget(0);
          final after = await profile();
          expect(after['epoch'], before['epoch']);
          expect(after['coinPending'], 1);
          final buy = {'do': 'buy', 'what': '面包'};
          final result = await act(buy, {'state': 'done', 'spent_coin': 8});
          expect(result['submitted'], true);
          expect(writes.map((w) => w['world']), [buy]);
          expect((await profile())['coinSpent'], '8');
        },
      );

      test(
        'a no-price action is submitted with no hold, its later debit is counted once and zero-budget travel remains possible',
        () async {
          final entered = await act(activity, {
            'state': 'queued',
            'receipt_pending': true,
          });
          expect(entered['submitted'], true, reason: '$entered');
          final before = await profile();
          expect(before['coinLeft'], '4');
          expect(before['coinPending'], 0);
          for (var i = 0; i < 2; i++) {
            await service.dshSettle(
              'f',
              before['epoch'],
              'e_0',
              outcome: 'confirmed',
              receipt: {
                'ok': true,
                'state': 'done',
                'ref': writes.first['ref'],
                'receipt_id': 'r_1',
                'spent_coin': 5,
              },
            );
          }
          expect((await profile())['coinSpent'], '5');
          expect((await profile())['coinLeft'], '0');
          expect((await profile())['coinReferenceOver'], '1');
          expect(
            (await act(
              {'do': 'buy', 'what': '面包'},
              {'state': 'done', 'spent_coin': 2},
            ))['submitted'],
            true,
          );
          expect((await profile())['coinReferenceOver'], '3');
          final explore = await act(
            {...activity, 'id': 'new_02'},
            {'state': 'done', 'spent_coin': 0},
          );
          expect(explore['submitted'], true, reason: '$explore');
          final depart = await act(drive, {
            'action': 'isle:walk',
            'state': 'arrived',
            'where': '广场',
            'spent_coin': 0,
          });
          expect(depart['submitted'], true);
          expect(writes.map((w) => w['world']), [
            activity,
            {'do': 'buy', 'what': '面包'},
            {...activity, 'id': 'new_02'},
            drive,
          ]);
        },
      );

      test(
        'the ledger admits an exact-price route with an unknown stop and reconciles each receipt',
        () async {
          final before = await profile();
          final verdict = evaluate(bundle, before, [
            {...snack, 'price_coin': 4},
          ]);
          final issue = await service.dshReserve(
            'f',
            before['epoch'],
            'route',
            verdict,
            path: 'turns/ot_01',
            turnId: 'ot_01',
            autonomous: true,
          );
          expect(issue, isNull);
          expect((await profile())['coinLeft'], '0');
          await service.dshSettle(
            'f',
            before['epoch'],
            'route',
            outcome: 'confirmed',
            receipt: {
              'ok': true,
              'turn_id': 'ot_01',
              'receipts': [
                for (final cost in [3, 0, 2])
                  {
                    'state': 'done',
                    'ok': true,
                    'receipt_id': 'rc_$cost',
                    'spent_coin': cost,
                  },
              ],
            },
          );
          final after = await profile();
          expect(after['coinSpent'], '5');
          expect(after['coinPending'], 0);
        },
      );

      test(
        'an all-unknown route keeps receipt references but never freezes the day',
        () async {
          final before = await profile();
          final verdict = evaluate(bundle, before, const []);
          expect(verdict.charge?['receiptOnly'], true);
          final issue = await service.dshReserve(
            'f',
            before['epoch'],
            'route',
            verdict,
            path: 'turns/ot_01',
            turnId: 'ot_01',
            autonomous: true,
          );
          expect(issue, isNull);
          expect((await profile())['coinLeft'], '4');
          expect((await profile())['coinPending'], 0);
          await service.dshSettle(
            'f',
            before['epoch'],
            'route',
            outcome: 'confirmed',
            receipt: {
              'ok': true,
              'turn_id': 'ot_01',
              'receipts': [
                for (final cost in [1, 0, 2])
                  {
                    'state': 'done',
                    'ok': true,
                    'receipt_id': 'rc_$cost',
                    'spent_coin': cost,
                  },
              ],
            },
          );
          expect((await profile())['coinSpent'], '3');
          expect((await profile())['coinLeft'], '1');
        },
      );
    },
    skip: OfflineNode.available() ? false : 'requires the official DSH host',
  );
}
