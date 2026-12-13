import 'dart:async';
import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Database db;
  late IslandService island;
  late IslandStore store;
  late String nonce;
  late DateTime now;
  late int billed, photos, submitted;
  late int deadline;
  late String turnPrice;
  String? menuPrice;
  late Future<http.Response> Function() answer;
  Future<void> Function()? beforePhotoAck, beforeAlbum;
  String? secret;
  http.Response json(Map m, [int status = 200]) =>
      http.Response.bytes(utf8.encode(jsonEncode(m)), status);

  Future<String> photo(String id) => island.requestIslandMedia(
    nonce,
    'photo',
    id,
    {'kind': 'photo'},
    ownerRequest: '现在在岛上拍张普通照',
    cancelled: () async => false,
  );
  Future<void> gift() async {
    try {
      await island.pollOnce(
        awake: () async => true,
        suggestion: () async => '',
      );
    } on IslandError catch (error) {
      // Transport and gateway errors are expected for some replies. Check
      // both the captured submission and the durable accounting below.
      expect(error.status ?? error.code, isIn([400, 409, 429, 503, 'NETWORK']));
    }
  }

  setUp(() async {
    now = DateTime.utc(2026, 12, 12, 7);
    deadline = now.millisecondsSinceEpoch ~/ 1000 + 118;
    billed = photos = submitted = 0;
    turnPrice = '0.12';
    menuPrice = null;
    secret = null;
    beforePhotoAck = beforeAlbum = null;
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 1,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    store = IslandStore(open: () async => db);
    island = IslandService(
      store: store,
      clock: () => now,
      readCredential: () async => secret,
      writeCredential: (s) async {
        secret = s;
      },
      eraseCredential: () async {
        secret = null;
      },
      decide:
          ({
            required messages,
            required lane,
            required cancelled,
            window,
            fixedHigh = false,
          }) async => {
            'action': 'none',
            'gift': {'to': 'f2', 'item': '小蛋糕'},
          },
      client: IslandClient(
        open: () => MockClient((r) async {
          final money = (billed / 100).toStringAsFixed(2);
          final path = r.url.pathSegments.last;
          switch (path) {
            case 'status':
              return json({
                'fish_id': 'f1',
                'outside_state': 'ready',
                'town_name': '小鱼',
                'piggy_known': true,
                'piggy_yuan': '3.15',
                'today_town_spend_yuan': money,
              });
            case 'spending':
              return json({'fish_id': 'f1', 'currency': 'CNY', 'today': money});
            case 'social':
              return json({
                'fish_id': 'f1',
                '今天还能花': '2.45',
                '普通照': '0.25',
                if (menuPrice != null) '礼物': {'小蛋糕': menuPrice},
              });
            case 'settings':
              return json({
                'settings': {'paused': false, 'day_cap_cents': null},
              });
            case 'album':
              await beforeAlbum?.call();
              return json({
                'items': [],
                'making': [],
                'given_back': [],
                'fish_id': 'f1',
              });
            case 'photo':
              final id = ++photos;
              await beforePhotoAck?.call();
              return json({
                'order_id': 'sm_$id',
                'state': 'done',
                'price_yuan': '0.25',
              });
            case "static":
              return json({
                "version": "abc123",
                "blocks": {
                  "rules": ["当前规矩"],
                  "verbs": "散步",
                },
              });
            case 'turns':
              return json({
                'turns': [
                  {
                    'turn_id': 'ot_abc',
                    'kind': 'agency',
                    'deadline': deadline,
                    'packet': {
                      'isle': {'within_s': 120},
                      'messages': [
                        {
                          'role': 'user',
                          'content': jsonEncode({
                            '社交': {
                              '朋友那边': [
                                {'fish_id': 'f2', '名字': '蓝蓝'},
                              ],
                              '送礼': {'小蛋糕': turnPrice},
                            },
                          }),
                        },
                      ],
                      'reply': {'format': 'json', 'max_chars': 1600},
                    },
                  },
                ],
              });
            case 'ot_abc':
              ++submitted;
              expect(jsonDecode(r.body)['answer']['gift']['to'], 'f2');
              return answer();
            default:
              throw StateError(path);
          }
        }),
      ),
    );
    await island.bind('fbo_test');
    nonce = (await island.current())!['binding'] as String;
    await island.enable(nonce, true);
    await island.setAutonomous(nonce, true);
  });
  tearDown(() => db.close());

  for (final concurrent in [false, true]) {
    test(
      'a payment overlapping an external spend cannot silently consume the same daily headroom twice ($concurrent)',
      () async {
        await store.configure('f1', 50, islandQuotas);
        final started = Completer<void>(), release = Completer<void>();
        beforePhotoAck = () async {
          beforePhotoAck = null;
          started.complete();
          await release.future;
        };
        final first = photo('a');
        await started.future;
        billed = 20;
        Future<void> confirm() async {
          beforeAlbum = null;
          release.complete();
          await first;
          billed = 45;
        }

        if (concurrent) {
          beforeAlbum = confirm;
        } else {
          await confirm();
        }
        await photo('b');
        expect(photos, 1);
        expect(await store.heldMicros('f1'), 0);
      },
    );
  }

  for (final (quote, menu, posts) in [
    ('0.12', '0.12', 1),
    ('0.12', '0.22', 0),
    ('0.00', '0.12', 0),
    ('0.00', null, 0),
    ('0.00', '0.00', 1),
  ]) {
    test('gift quote $quote and menu $menu', () async {
      turnPrice = quote;
      menuPrice = menu;
      answer = () async => json({'ok': true});
      await gift();
      expect(submitted, posts);
      expect(
        await store.heldMicros('f1'),
        posts == 1 && quote != '0.00' ? 120000 : 0,
      );
    });
  }

  test(
    'the first photo after an interruption releases expired unsent gifts only',
    () async {
      await store.configure('f1', 30, islandQuotas);
      final epoch = (await store.profile('f1'))['epoch'] as int;
      for (final id in ['staged', 'sent']) {
        expect(
          await store.stageTurn(
            'f1',
            id,
            {},
            now.millisecondsSinceEpoch + 10000,
            now,
            reserveCents: 5,
            spentMicros: 0,
          ),
          isTrue,
        );
      }
      expect(await store.dispatch('f1', 'sent', epoch), isTrue);
      now = now.add(const Duration(minutes: 1));
      await photo('new');
      expect(photos, 1);
      expect(await store.heldMicros('f1'), 50000);
    },
  );

  test(
    'a delayed gift decision uses the confirmed ledger it observed at billing time',
    () async {
      final snapshot = await IslandStore.settledSnapshot(
        db,
        'f1',
        '2026-12-12',
      );
      await photo('a');
      expect(photos, 1);
      expect(
        await store.stageTurn(
          'f1',
          'old',
          {},
          now.millisecondsSinceEpoch + 10000,
          now,
          reserveCents: 12,
          spentMicros: 200000,
          beforeBill: snapshot,
        ),
        isFalse,
      );
      expect(await store.heldMicros('f1'), 0);
      expect(
        await store.stageTurn(
          'f1',
          'fresh',
          {},
          now.millisecondsSinceEpoch + 10000,
          now,
          reserveCents: 12,
          spentMicros: 450000,
          beforeBill: await IslandStore.settledSnapshot(db, 'f1', '2026-12-12'),
        ),
        isTrue,
      );
      expect(await store.heldMicros('f1'), 120000);
    },
  );

  for (final (status, body, expected) in <(int, Map, int)>[
    (429, {'ok': false, 'error': 'TOWN_RATE_LIMITED'}, 0),
    (
      429,
      {'ok': false, 'error': 'TOWN_RATE_LIMITED', 'turn_id': 'other'},
      120000,
    ),
    (503, {'ok': false, 'error': 'TOWN_RESTARTING', 'retry_after': 300}, 0),
    (
      503,
      {'ok': false, 'error': 'TOWN_UNAVAILABLE', 'retry_after': 300},
      120000,
    ),
    (
      200,
      {
        'ok': false,
        'receipt': {
          'action': 'gift',
          'ok': false,
          'state': 'done',
          'spent_yuan': '0',
        },
      },
      120000,
    ),
    (
      200,
      {
        'ok': false,
        'receipt': {
          'action': 'gift',
          'ok': false,
          'unit': '鲸币',
          'spent_yuan': '0',
        },
      },
      120000,
    ),
    (400, {'ok': false, 'error': 'TOWN_BAD_REQUEST'}, 0),
    (409, {'ok': false, 'error': 'TOWN_OUTSIDE_TURN_CLOSED'}, 0),
    (200, {'ok': false, 'code': 'TOWN_DAY_CAP', 'spent_yuan': '0.00'}, 0),
    (200, {'ok': false, 'code': 'UNKNOWN_FAIL'}, 120000),
    (200, {'ok': false, 'code': 'TOWN_DAY_CAP', 'spent_yuan': '0.12'}, 120000),
    (
      200,
      {
        'ok': false,
        'code': 'TOWN_DAY_CAP',
        'fish_id': 'other',
        'spent_yuan': '0',
      },
      120000,
    ),
    (200, {'ok': true}, 120000),
    (
      200,
      {
        'ok': true,
        'receipt': {
          'action': 'gift',
          'ok': true,
          'state': 'done',
          'spent_yuan': '0.12',
        },
      },
      0,
    ),
    (
      200,
      {
        'ok': false,
        'receipt': {'action': 'gift', 'ok': false, 'spent_yuan': '0.00'},
      },
      0,
    ),
  ]) {
    test('gift reservation respects first reply $status $body', () async {
      answer = () async => json(body, status);
      await gift();
      expect(submitted, 1);
      expect(await store.heldMicros('f1'), expected);
      final ledger = await IslandStore.spendLedger(db, 'f1', '2026-12-12', 0);
      expect(ledger.floor, body['receipt']?['ok'] == true ? 120000 : 0);
      now = now.add(const Duration(days: 31));
      await store.stageTurn(
        'f1',
        'ot_b',
        {},
        now.millisecondsSinceEpoch + 60000,
        now,
      );
      expect(await store.heldMicros('f1'), expected);
    });
  }

  for (final next in [429, 409]) {
    test(
      'lost response followed by $next never releases a possible payment',
      () async {
        answer = () async => throw http.ClientException('offline');
        await gift();
        expect(await store.heldMicros('f1'), 120000);
        now = now.add(const Duration(seconds: 15));
        answer = () async => json({
          'ok': false,
          'error': next == 409
              ? 'TOWN_OUTSIDE_TURN_CLOSED'
              : 'TOWN_RATE_LIMITED',
        }, next);
        await gift();
        expect(submitted, 2);
        expect(await store.heldMicros('f1'), 120000);
      },
    );
  }

  test('a refused gift is not replayed against a new Beijing day', () async {
    now = DateTime.utc(2026, 12, 12, 15, 59, 55);
    deadline = now.millisecondsSinceEpoch ~/ 1000 + 118;
    answer = () async => json({
      'ok': false,
      'error': 'TOWN_RATE_LIMITED',
      'retry_after': 8,
    }, 429);
    await gift();
    expect(submitted, 1);
    expect(await store.heldMicros('f1'), 0);
    now = now.add(const Duration(seconds: 15));
    await gift();
    expect(submitted, 1);
  });
  test(
    'fresh attempt after explicit rate rejection rechecks and reserves the same gift',
    () async {
      answer = () async => json({
        'ok': false,
        'error': 'TOWN_RATE_LIMITED',
        'retry_after': 6,
      }, 429);
      await gift();
      expect(await store.heldMicros('f1'), 0);
      now = now.add(const Duration(seconds: 15));
      answer = () async {
        expect(await store.heldMicros('f1'), 120000);
        return json({'ok': true});
      };
      await gift();
      expect(submitted, 2);
      expect(await store.heldMicros('f1'), 120000);
    },
  );
}
