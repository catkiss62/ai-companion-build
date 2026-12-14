import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/dsh_process.dart';

typedef _Row = Map<String, dynamic>;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const fish = 'f_mobile';
  const car = '海风·蓝';
  const registration = {'do': 'build', 'car': car, 'plate': 'yes'};
  const drive = {'do': 'walk', 'to': '广场', 'how': '开车'};
  const walk = {'do': 'walk', 'to': '旧书铺', 'how': '步行'};
  final writes = <_Row>[];
  late IslandService service;
  late _Row receipt;
  late int serial;

  // No purchase grant, planner override or substitute for the official DSH.
  // The simulated server is given its response independently of the request.
  Future<http.Response> serve(http.Request req) async {
    final path = req.url.path.split('/outside/').last;
    http.Response ok(_Row data) => http.Response.bytes(
      utf8.encode(jsonEncode(data)),
      200,
      headers: {'content-type': 'application/json'},
    );
    if (path == 'isle/act' && req.method == 'POST') {
      final body = jsonDecode(utf8.decode(req.bodyBytes)) as _Row;
      writes.add(body);
      return ok({
        if (!receipt.containsKey('code')) 'ok': true,
        if (!receipt.containsKey('code')) 'state': 'done',
        'ref': body['ref'],
        'receipt_id': 'r_${writes.length}',
        ...receipt,
      });
    }
    if (path == 'isle/look') {
      return ok({'ok': true});
    }
    return http.Response('Unexpected $path', 404);
  }

  Future<_Row> act(_Row world, _Row response) async {
    receipt = response;
    return service.dshInvoke(
      'mobile',
      'fishbowl_isle_act',
      {'world': world},
      messageId: 'outdoor',
      effectId: 'act_${++serial}',
      cancelled: () async => false,
    );
  }

  group(
    'Official DSH with an owned vehicle and no new purchase authority',
    () {
      setUp(() async {
        writes.clear();
        serial = 0;
        final node = OfflineNode();
        await node.open();
        addTearDown(node.dispose);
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
        await store.save(fish, {'id': fish, 'name': '小蓝'}, DateTime.now());
        await store.setEnabled(fish, true);
        await store.autonomy(fish, true);
        await store.configure(fish, 10, islandQuotas);
        service = IslandService(
          store: store,
          dshTransport: node,
          readCredential: () async => jsonEncode({
            'nonce': 'mobile',
            'id': fish,
            'token': 'fbo_offline',
          }),
          writeCredential: (_) async {},
          eraseCredential: () async {},
          client: IslandClient(open: () => MockClient(serve)),
        );
      });

      test(
        'mode and destination survive subsequent trips and extra fields',
        () async {
          const back = {
            'do': 'walk',
            'to': '民宿',
            'how': '开车',
            'car': car,
            // Simulate extra server-defined metadata, not a second operation.
            'extra': {'road': '东街', 'name': '借贷小说'},
          };
          for (final world in <_Row>[drive, walk, back]) {
            final result = await act(world, {
              'action': 'isle:walk',
              'how': world['how'],
              'facts': '已抵达${world['to']}。',
              'spent_coin': 0,
            });
            expect(result['stage'], '已到达', reason: '$world $result');
          }
          expect(writes.map((r) => r['world']), [drive, walk, back]);
          expect(writes.map((r) => r['ref']).toSet(), hasLength(3));
        },
      );

      test(
        'an unrelated pending order and missing wallet quote do not block registration',
        () async {
          const activity = {'do': 'arcade'};
          final pending = await act(activity, {
            'action': 'isle:arcade',
            'state': 'queued',
            'receipt_pending': true,
          });
          expect(pending['submitted'], true, reason: '$pending');
          final before = (await service.current())!;
          expect(before['coinRateMissing'], true);
          expect(before['coinPending'], 1);
          final plate = await act(registration, {
            'action': 'isle:build',
            'spent_coin': 412,
          });
          expect(plate['confirmed'], true, reason: '$plate');
          final depart = await act(drive, {
            'action': 'isle:walk',
            'spent_coin': 0,
          });
          expect(depart['confirmed'], true, reason: '$depart');
          expect(writes.map((r) => r['world']), [
            activity,
            registration,
            drive,
          ]);
          final after = (await service.current())!;
          expect(after['assetSpent'], '412');
          expect(after['coinPending'], 1);
        },
      );

      test(
        'an overspent daily reference permits another purchase and driving',
        () async {
          await service.store.save(fish, {
            'id': fish,
            'name': '小蓝',
            'coinRate': '0.01',
            'coinBalance': '2000',
          }, DateTime.now());
          const activity = {'do': 'arcade'};
          final entered = await act(activity, {
            'action': 'isle:arcade',
            'spent_coin': 11,
          });
          expect(entered['confirmed'], true, reason: '$entered');
          expect((await service.current())!['coinSpent'], '11');
          final plate = await act(registration, {
            'action': 'isle:build',
            'spent_coin': 412,
          });
          expect(plate['confirmed'], true, reason: '$plate');
          for (final world in [drive, walk]) {
            final free = await act(world, {
              'action': 'isle:walk',
              'spent_coin': 0,
            });
            expect(free['confirmed'], true, reason: '$free');
          }
          final next = await act(activity, {
            'action': 'isle:arcade',
            'spent_coin': 5,
          });
          expect(next['submitted'], true, reason: '$next');
          expect(next['confirmed'], true, reason: '$next');
          expect(writes.map((r) => r['world']), [
            activity,
            registration,
            drive,
            walk,
            activity,
          ]);
          final profile = (await service.current())!;
          expect(profile['assetSpent'], '412');
          expect(profile['coinSpent'], '16');
        },
      );

      test(
        'a quote reserves no payment and the island can require new fields',
        () async {
          const preview = {'do': 'build', 'car': car};
          final quoted = await act(preview, {
            'state': 'quoted',
            'code': 'quoted',
            'price_coin': 412,
          });
          expect(quoted['stage'], '待确认');
          expect(quoted['confirmed'], false);
          expect((await service.current())!['assetSpent'], '0');
          const approved = {...registration, 'receipt_option': 'v2'};
          final result = await act(approved, {'spent_coin': 412});
          expect(result['confirmed'], true, reason: '$result');
          expect((await service.current())!['assetSpent'], '412');
          expect(writes.map((r) => r['world']), [preview, approved]);
        },
      );

      test(
        'a refused receipt list does not consume the registration',
        () async {
          final rejected = await act(
            {'do': 'build', 'car': car},
            {
              'receipts': [
                {'code': 'WORLD_REFUSED'},
              ],
            },
          );
          expect(rejected['stage'], '未办成');
          expect((await service.current())!['assetSpent'], '0');
          final approved = await act(registration, {'spent_coin': 412});
          expect(approved['confirmed'], true, reason: '$approved');
          expect((await service.current())!['assetSpent'], '412');
        },
      );

      for (final refusal in <_Row>[
        {'code': 'WORLD_REFUSED', 'orders': [], 'order': {}, 'receipts': []},
        {
          'ok': true,
          'receipt': {'code': 'WORLD_REFUSED'},
          'receipts': [],
        },
        {'code': 'quoted', 'price_coin': 412},
      ]) {
        test(
          'empty server collections do not create an order: $refusal',
          () async {
            final first = await act({'do': 'build', 'car': car}, refusal);
            expect(first['confirmed'], false);
            expect(first['stage'], refusal['code'] == 'quoted' ? '待确认' : '未办成');
            expect((await service.current())!['assetSpent'], '0');
            final registered = await act(registration, {'spent_coin': 412});
            expect(registered['confirmed'], true, reason: '$registered');
            expect((await service.current())!['assetSpent'], '412');
            expect(writes, hasLength(2));
          },
        );
      }

      for (final evidence in <_Row>[
        {'order_id': 'busy'},
        {
          'orders': [
            {'id': 'busy'},
          ],
        },
        {'paid': true},
        {'spent_coin': 412},
        {'receipt_pending': true},
      ]) {
        test(
          'an unresolved receipt keeps its own identity, not a claim on the vehicle: $evidence',
          () async {
            await act(
              {'do': 'build', 'car': car},
              {'code': 'WORLD_REFUSED', ...evidence},
            );
            final old = (await (await service.store.db).query(
              'island_dsh_effects',
            )).single;
            expect(old['phase'], 'pending');
            final second = await act(registration, {
              'ok': false,
              'code': 'WORLD_REFUSED',
              'state': 'refused',
            });
            expect(second['submitted'], true, reason: '$second');
            expect(writes, hasLength(2));
            expect(writes.last['ref'], isNot(writes.first['ref']));
            expect(
              (await (await service.store.db).query(
                'island_dsh_effects',
                where: 'request=?',
                whereArgs: [old['request']],
              )).single['phase'],
              'pending',
            );
          },
        );
      }

      test(
        'an uncharged nested quote can be followed by a new confirmation',
        () async {
          final offer = await act(
            {'do': 'build', 'car': car},
            {
              'receipts': [
                {'code': 'quoted', 'price_coin': 412},
              ],
            },
          );
          expect(offer['stage'], '待确认');
          final confirmation = await act(
            {...registration, 'orders': [], 'lot': null},
            {'spent_coin': 412},
          );
          expect(confirmation['confirmed'], true, reason: '$confirmation');
          expect(writes, hasLength(2));
          expect((await service.current())!['assetSpent'], '412');
        },
      );

      test('a parking charge on arrival stays in ordinary spending', () async {
        await act(registration, {'action': 'isle:build', 'spent_coin': 412});
        // Exercise receipt accounting without assuming a parking command.
        final parked = await act(drive, {
          'action': 'isle:parking',
          'spent_coin': 2,
          'car': car,
        });
        expect(parked['confirmed'], true, reason: '$parked');
        final profile = (await service.current())!;
        expect(profile['coinSpent'], '2');
        expect(profile['assetSpent'], '412');
        expect(writes.map((r) => r['world']), [registration, drive]);
      });

      test(
        'owning a car never grants purchase or business privileges',
        () async {
          final plate = await act(registration, {
            'action': 'isle:build',
            'spent_coin': 412,
          });
          expect(plate['confirmed'], true, reason: '$plate');
          for (final world in [
            {'do': 'buy', 'what': 'car', 'name': '海风·白'},
            {'do': 'build', 'what': '车型', 'name': '海风·白'},
            {'do': 'build', 'lot': 'B-1000'},
            {'do': 'borrow'},
            {'do': 'open'},
            {'do': 'bid', 'auction': 'A-0007', 'max': 600},
          ]) {
            final result = await act(world, {});
            expect(result['submitted'], false, reason: '$world $result');
          }
          expect(writes.map((r) => r['world']), [registration]);
        },
      );
    },
    skip: OfflineNode.available() ? false : 'requires Node with registerHooks',
  );
}
