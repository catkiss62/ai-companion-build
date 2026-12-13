import 'dart:async';
import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_turn_policy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

final now = DateTime.utc(2026, 12, 12, 10);
Map<String, dynamic> turn({
  String type = 'plan',
  String id = 'ot_1',
  String kind = 'agency',
  Map? custom,
}) => {
  'kind': kind,
  'turn_id': id,
  'deadline': now.millisecondsSinceEpoch / 1000 + 95,
  'packet': {
    if (type.isNotEmpty)
      'isle': {
        'static': 'abc123',
        'within_s': 120,
        'ask': {'type': type, 'stops': 8, ...?custom},
      },
    'reply': {'format': 'json', 'max_chars': 1200},
    'messages': [
      {'role': 'user', 'content': '今天可以去 B-0421 看书。'},
    ],
  },
};
const stop = {'go': 'B-0421', 'do': 'look', 'stay': 20};
const itinerary = {
  'doing': '去图书馆看看',
  'meet_new': false,
  'then': 'again',
  'stops': [stop],
};
const out = {'action': 'none', 'plan': itinerary};
const meeting = {'ref': 'r1', 'kind': 'meet', 'what': '有鱼想和你说话', 'where': '镜湖'};
const meetWake = {
  'wake': {
    'choice': 'answer',
    'answer': {'ref': 'r1', 'yes': true},
  },
};

void main() {
  test(
    'DSH destination correction keeps travel, duration and continuation for both asks',
    () {
      expect(IslandTurnPolicy.bounded(turn(), out), out);
      const wake = {
        'wake': {'choice': 'plan', 'plan': itinerary},
      };
      expect(IslandTurnPolicy.bounded(turn(type: 'wake'), wake), wake);
      final mixed = {
        'plan': {
          'stops': [
            stop,
            {'go': 's_12345678', 'do': 'sit', 'stay': 5},
          ],
        },
      };
      expect(IslandTurnPolicy.bounded(turn(), mixed)?['plan'], mixed['plan']);
      final long = {
        'plan': {
          'stops': List.generate(8, (i) => {'go': '第$i站', 'do': 'rest'}),
        },
      };
      expect(IslandTurnPolicy.bounded(turn(), long)?['plan'], long['plan']);
      expect(
        IslandTurnPolicy.bounded(turn(custom: {'stops': 4}), long),
        isNull,
      );
    },
  );

  test(
    'Invalidated plans may be repaired but never silently become keep or trigger payment',
    () {
      for (final item in [
        {...stop, 'stay': -1},
        {...stop, 'stay': 'ten'},
        {...stop, 'max': 2},
        {
          ...stop,
          'media': {'kind': 'photo'},
        },
        {...stop, 'do': 'photo'},
        {...stop, 'do': 'borrow'},
        {...stop, 'do': 'door'},
        {...stop, 'do': 'buy_car'},
        {...stop, 'do': 'business'},
        {...stop, 'do': 'knock', 'to': '恋爱对象'},
      ]) {
        final plan = {
          'stops': [stop, item],
        };
        expect(IslandTurnPolicy.bounded(turn(), {'plan': plan}), isNull);
        expect(
          IslandTurnPolicy.bounded(turn(type: 'wake'), {
            'wake': {'choice': 'plan', 'plan': plan},
          }),
          isNull,
        );
      }
    },
  );

  test('Structured wake answers use one exact, free meeting event', () {
    Map? respond(List events, [Map reply = meetWake]) =>
        IslandTurnPolicy.bounded(
          turn(type: 'wake', custom: {'events': events}),
          reply,
        );
    expect(respond([meeting]), meetWake);
    const decline = {
      'wake': {
        'choice': 'answer',
        'answer': {'ref': 'r1', 'yes': false},
      },
    };
    expect(respond([meeting], decline), decline);
    for (final events in [
      [],
      [meeting, meeting],
      [
        {...meeting, 'ref': 'other', 'what': 'r1'},
      ],
      [
        {...meeting, 'kind': 'heart'},
      ],
      [
        {...meeting, 'kind': 'treat_ask'},
      ],
      [
        {...meeting, 'kind': 'unknown'},
      ],
      [
        {...meeting, 'cost': 1},
      ],
      [
        {...meeting, 'free': false},
      ],
      [
        {...meeting, 'what': '去约会吗？'},
      ],
    ]) {
      expect(respond(events), isNull);
    }
    for (final answer in [
      {'ref': 'r1', 'yes': 'true'},
      {'ref': 'r1', 'yes': true, 'pay': true},
      {'ref': 'r2', 'yes': true},
    ]) {
      expect(
        respond(
          [meeting],
          {
            'wake': {'choice': 'answer', 'answer': answer},
          },
        ),
        isNull,
      );
    }
  });
  test(
    'Explicit free activities, zero-cost game responses and text events are separate from paid orders',
    () {
      final p = {
        'plan': {
          'stops': [
            {'go': '书馆', 'do': 'door', 'stay': 12},
          ],
        },
      };
      for (final fee in [0, 1, null]) {
        final choice = turn(
          custom: {
            'offers': [
              {'go': '书馆', 'do': 'door', 'price': fee},
            ],
          },
        );
        expect(
          IslandTurnPolicy.bounded(choice, p)?['plan'],
          fee == 0 ? p['plan'] : null,
        );
      }
      final job = {
        'world': {'do': 'job', 'id': 'job_1'},
      };
      final card = turn(
        type: 'business',
        custom: {
          'offers': [
            {'id': 'job_1', 'do': 'job', 'free': true},
          ],
        },
      );
      expect(IslandTurnPolicy.bounded(card, job)?['world'], job['world']);
      expect(
        IslandTurnPolicy.bounded(turn(type: 'business'), job)?['world'],
        isNull,
      );
      final wake = turn(
        type: 'wake',
        custom: {
          'events': [
            {'id': 'e1', 'kind': 'door', 'do': 'door_step'},
          ],
        },
      );
      final move = {
        'world': {'do': 'door_step', 'id': 'e1', 'choice': 1},
      };
      expect(IslandTurnPolicy.bounded(wake, move)?['world'], move['world']);
      expect(
        IslandTurnPolicy.bounded(wake, {
          'world': {'do': 'door_step', 'bet': 99},
        })?['world'],
        isNull,
      );
      for (final choice in ['answer', 'say']) {
        final a = {
          'wake': {'choice': choice, 'id': 'e1', 'text': '第二个'},
        };
        expect(IslandTurnPolicy.bounded(wake, a), a);
        expect(
          IslandTurnPolicy.bounded(wake, {
            'wake': {'choice': choice, 'id': 'e2', 'text': '第二个'},
          }),
          isNull,
        );
      }
      final game = turn(kind: 'game');
      game['packet']['reply'] = {'hint': '{"play": [],"text": "..."}'};
      final answer = {
        'play': [1, 2, 3],
        'text': '试试这个',
      };
      expect(IslandTurnPolicy.bounded(game, answer), answer);
      expect(
        IslandTurnPolicy.bounded(game, {
          'play': [
            {'order': 'photo'},
          ],
        }),
        isNull,
      );
    },
  );

  test(
    'A phone reply can coexist with a plan and can invite a real friend to a free activity',
    () {
      final frame = turn();
      final scene = {
        '社交': {
          '朋友那边': [
            {'fish_id': 'f2', '名字': '阿鲸'},
          ],
        },
      };
      frame['packet']['messages'] = [
        {'role': 'user', 'content': '【情况】${jsonEncode(scene)}'},
      ];
      final message = {
        'to': 'f2',
        'text': '下午见',
        'meet': {'place': '镜湖', 'in_hours': 3, 'what': '看日落'},
      };
      final accepted = IslandTurnPolicy.bounded(frame, {
        ...out,
        'phone': [message],
      });
      expect(accepted?['phone'], [message]);
      expect(accepted?['plan'], itinerary);
      for (final cmd in [
        {...message, 'to': 'f9'},
        {
          ...message,
          'meet': {'place': '镜湖', 'in_hours': 3, 'what': '去约会'},
        },
        {
          ...message,
          'meet': {'place': '镜湖', 'at': '15:00', 'what': '看日落', 'fee': '1.0'},
        },
      ]) {
        expect(
          IslandTurnPolicy.bounded(frame, {
            ...out,
            'phone': [cmd],
          })?.containsKey('phone'),
          false,
        );
      }
    },
  );

  group('Autonomy with real SQLite and simulated host', () {
    late Database db;
    late IslandService service;
    late String nonce;
    late List<Map<String, dynamic>> turns, answers;
    late List<http.Request> posts;
    late Map<String, dynamic> ack, read;
    late List<String> lanes;
    late bool failRead, retry, here;
    Completer<void>? pause;
    late Completer<void> visitAccepted;
    Future<void> poll() async {
      await service.pollOnce(
        awake: () async => true,
        suggestion: () async => '更想看书。',
      );
    }

    Map body(http.Request r) => jsonDecode(r.body) as Map;
    List<http.Request> sent() =>
        posts.where((r) => r.url.pathSegments.last.startsWith('ot_')).toList();
    Future<Map> lastDecision() async => (await service.decisions(nonce)).first;
    setUp(() async {
      sqfliteFfiInit();
      turns = [turn()];
      answers = [];
      posts = [];
      lanes = [];
      ack = {'ok': true};
      read = {'ok': true, 'text': '书馆在 B-0421。'};
      failRead = false;
      retry = false;
      here = true;
      pause = null;
      visitAccepted = Completer<void>();
      String? credential;
      db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          singleInstance: false,
          version: 1,
          onCreate: (db, _) => IslandStore.create(db),
        ),
      );
      service = IslandService(
        store: IslandStore(open: () async => db),
        clock: () => now,
        readCredential: () async => credential,
        writeCredential: (s) async {
          credential = s;
        },
        eraseCredential: () async {
          credential = null;
        },
        client: IslandClient(
          open: () => MockClient((r) async {
            if (r.method == 'POST') posts.add(r);
            final p = r.url.pathSegments.last;
            if (p == 'read' && failRead) return http.Response('{}', 503);
            if (p == 'ot_1' && retry) {
              retry = false;
              return http.Response('{}', 500);
            }
            if (p == 'ot_v' && !visitAccepted.isCompleted) {
              visitAccepted.complete();
            }
            final result = switch (p) {
              'status' => {
                'fish_id': 'f1',
                'outside_state': 'in_town',
                'isle': {'here': here, 'open': true},
              },
              'static' => {
                'version': 'abc123',
                'blocks': {
                  'rules': '书店开放。',
                  'verbs': ['walk', 'look'],
                },
              },
              'turns' => {'turns': turns},
              'read' => read,
              'ot_1' || 'ot_v' => ack,
              _ => throw StateError(p),
            };
            return http.Response.bytes(utf8.encode(jsonEncode(result)), 200);
          }),
        ),
        decide:
            ({
              required lane,
              required messages,
              required cancelled,
              window,
              fixedHigh = false,
            }) async {
              lanes.add(lane);
              expect(jsonEncode(messages), isNot(contains('fbo_unit')));
              if (lane == 'fishbowl_visit') return {'text': '欢迎'};
              if (pause != null) await pause!.future;
              return answers.removeAt(0);
            },
      );
      await service.bind('fbo_unit');
      nonce = (await service.current())!['binding'] as String;
      await service.enable(nonce, true);
      await service.setAutonomous(nonce, true);
    });
    tearDown(() async {
      await db.close();
    });
    for (final type in ['plan', 'wake']) {
      test(
        'DSH v1 $type without a static hash still uses the verified guide',
        () async {
          final isle = turns.single['packet']['isle'] as Map;
          isle.remove('static');
          isle['version'] = 'v1';
          if (type == 'wake') {
            isle['ask'] = {
              'type': 'wake',
              'events': [meeting],
            };
          }
          final expected = type == 'wake' ? meetWake : out;
          answers.add({'action': 'none', ...expected});
          await poll();
          expect(body(sent().single)['answer'], expected);
        },
      );
    }
    test('Explicitly invalid static hashes still block v1', () async {
      final isle = turns.single['packet']['isle'] as Map;
      isle['static'] = 123;
      isle['version'] = 'v1';
      answers.add(out);
      await poll();
      expect(lanes, isEmpty);
      expect(sent(), isEmpty);
    });
    for (final repeated in [true, false]) {
      test(
        'Preflight reads preserve filters and spend no movement (same page: $repeated)',
        () async {
          final pages = repeated ? [2, 2, 2] : [2, 3, 4];
          Map<String, Object> query(int page) => {
            'do': 'look',
            'topic': '店',
            'page': page,
            'near': '镜湖',
            'spot': 's_12345678',
          };
          answers.addAll([
            for (final page in pages) {'world': query(page)},
            out,
          ]);
          await poll();
          final look = posts.where((r) => r.url.pathSegments.last == 'read');
          expect(look.map((r) => body(r)['read']), pages.toSet().map(query));
          expect(body(sent().single)['answer'], out);
          expect((await lastDecision())['state'], '已交回合');
          expect((await lastDecision())['title'], contains('B-0421'));
        },
      );
    }
    test(
      'Read failure returns to the model with context and does not abort the turn',
      () async {
        failRead = true;
        answers.addAll([
          {
            'world': {'do': 'look', 'topic': '店'},
          },
          out,
        ]);
        await poll();
        expect(body(sent().single)['answer'], out);
        expect((await lastDecision())['detail'], contains('查询未成功'));
      },
    );
    test(
      'Invalid route gets one correction, then a visible denial without leaking fields',
      () async {
        final invalid = {
          'plan': {
            'stops': [
              {
                ...stop,
                'media': {'kind': 'photo'},
              },
            ],
          },
        };
        answers.addAll([invalid, invalid]);
        await poll();
        expect(sent(), isEmpty);
        expect(lanes.length, 2);
        expect((await lastDecision())['state'], '已拦截');
        answers.addAll([invalid, out]);
        await poll();
        expect(body(sent().single)['answer'], out);
      },
    );
    test(
      'Duplicate turns do not cause duplicate model calls and HTTP 500 reuses the same exact wire payload',
      () async {
        turns.add(turn());
        answers.add(out);
        retry = true;
        await poll();
        expect(sent().length, 2);
        expect(body(sent().first), body(sent().last));
        expect(lanes.length, 1);
        await poll();
        expect(sent().length, 2);
        expect((await service.decisions(nonce)).length, 1);
      },
    );
    test(
      'While considering a long route, a short text interaction can still reply',
      () async {
        final v = turn(kind: 'visit', id: 'ot_v', type: '');
        v['packet']['reply'] = {'format': 'text', 'max_chars': 2};
        turns.add(v);
        answers.add(out);
        pause = Completer<void>();
        final pending = poll();
        try {
          await visitAccepted.future.timeout(const Duration(seconds: 4));
          expect(body(sent().single)['answer'], '欢迎');
        } finally {
          pause!.complete();
          await pending;
        }
        expect(sent().length, 2);
      },
    );
    test(
      'Final receipt promotes queued but an old or foreign receipt cannot overwrite final evidence',
      () async {
        ack = {
          'ok': true,
          'receipt': {
            'ok': true,
            'state': 'queued',
            'receipt_id': 'r1',
            'reason': '已出发',
          },
        };
        answers.add(out);
        await poll();
        expect((await lastDecision())['state'], '在路上');
        final done = {
          'turn_id': 'ot_1',
          'ok': true,
          'state': 'done',
          'reason': '已到达书馆',
        };
        await reconcileIslandTurn(db, 'f1', {...done, 'fish_id': 'f2'});
        expect((await lastDecision())['state'], '在路上');
        await reconcileIslandTurn(db, 'f1', done);
        await reconcileIslandTurn(db, 'f1', {...done, 'state': 'waiting'});
        expect((await lastDecision())['state'], '已完成');
        expect((await lastDecision())['detail'], '已到达书馆');
      },
    );
    test(
      'Server refusal and expired choice are visible without inventing arrival',
      () async {
        answers.add(out);
        ack = {
          'ok': true,
          'receipt': {'ok': false, 'state': 'refused', 'reason': '场地暂未开放'},
        };
        await poll();
        expect((await lastDecision())['state'], '未办成');
        expect((await lastDecision())['detail'], '场地暂未开放');
        turns = [
          turn(id: 'ot_new')
            ..['deadline'] = now.millisecondsSinceEpoch / 1000 - 10,
        ];
        await poll();
        expect((await lastDecision())['state'], '超时');
        expect(lanes.length, 1);
      },
    );
    test(
      'Only an explicit server not-here signal schedules island entry',
      () async {
        here = false;
        turns = [turn(type: '')];
        await poll();
        expect(body(sent().single)['answer'], {
          'action': 'world',
          'world': {'do': 'go', 'town': 'isle'},
        });
        expect(lanes, isEmpty);
      },
    );
  });
}
