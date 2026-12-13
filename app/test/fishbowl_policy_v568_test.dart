// Behavioral fixtures adapted from the MIT-licensed DSH plugin tests
// (Ornn8/dsh-fishbowl-town, de81d57). No live island or model calls.
import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_turn_policy.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Map<String, Object?> scene({
  String kind = 'agency',
  String format = 'json',
  String hint = '',
  int limit = 1600,
  Map? ask,
  Map extra = const {},
}) => {
  'kind': kind,
  'packet': {
    'reply': {'format': format, 'hint': hint, 'max_chars': limit},
    if (ask != null) 'isle': {'version': 'v1', 'ask': ask},
    ...extra,
  },
};

void main() {
  const trip = [
    {'go': '镜湖', 'do': 'look'},
    {'go': '麦香面包房', 'do': 'act', 'what': '买可颂'},
    {'go': '家', 'do': 'sleep'},
  ];
  const plan = {'stops': trip, 'doing': '买到可颂再回家'};
  const promise = {
    'say': '好，明天带饭',
    'act': {'kind': 'promise', 'text': '明天带饭给你', 'due_days': 1},
  };
  final answer = IslandTurnPolicy.bounded;

  // DSH isle-plan-0914: keep legitimate destinations. A bakery purchase
  // without an enforceable quote is never treated as a successful order.
  for (final kind in ['plan', 'wake']) {
    test(
      'DSH mixed route retains destinations without the unquoted purchase on $kind',
      () {
        final turn = scene(ask: {'type': kind, 'stops': 5});
        final reply = {
          if (kind == 'plan')
            'plan': plan
          else
            'wake': {'choice': 'plan', 'plan': plan},
          'next_wake': 40,
        };
        expect(answer(turn, reply), isNull);
        final fallback = IslandTurnPolicy.sightseeingOnly(turn, reply)!;
        final p = kind == 'plan'
            ? fallback['plan']
            : (fallback['wake'] as Map)['plan'];
        expect(p, {
          'stops': [
            trip.first,
            {'go': '麦香面包房', 'do': 'look'},
            trip.last,
          ],
        });
        expect(fallback, isNot(contains('next_wake')));
        expect(jsonEncode(fallback), isNot(contains('可颂')));
        expect(answer(turn, fallback), fallback);
      },
    );
  }
  test(
    'Mixed-route repair never degrades a stand-alone order or hidden command to success',
    () {
      final turn = scene(ask: {'type': 'plan'});
      for (final stops in [
        [trip[1]],
        [
          trip.first,
          {
            ...trip[1],
            'fields': {'pay': true},
          },
        ],
        [
          trip.first,
          {...trip[1], 'do': 'loan'},
        ],
        [
          trip.first,
          trip[1],
          {'go': '家', 'do': 'business'},
        ],
      ]) {
        expect(
          IslandTurnPolicy.sightseeingOnly(turn, {
            'plan': {'stops': stops},
          }),
          isNull,
        );
      }
    },
  );
  test(
    'A free activity needs the exact trusted location and verb, never a self-quoted cap',
    () {
      const act = {'go': 'B-0348', 'do': 'act', 'what': '看展'};
      const response = {
        'action': 'none',
        'plan': {
          'stops': [act],
        },
      };
      const offer = {...act, 'price_coin': 0};
      Map turn(List entries) => scene(ask: {'type': 'plan', 'offers': entries});
      expect(answer(turn([offer]), response), response);
      for (final list in [
        [],
        [act],
        [
          {...offer, 'go': 'B-0438'},
        ],
        [
          {...offer, 'what': '看海'},
        ],
        [
          {...offer, 'free': false},
        ],
        [
          offer,
          {...offer, 'fee_cents': 1},
        ],
        [
          {...offer, 'price_coin': null},
        ],
      ]) {
        expect(answer(turn(list), response), isNull);
      }
      for (final op in [
        {...act, 'max': 1},
        {...act, 'pay': true},
        {...act, 'what': '充值'},
        {...act, 'what': '去买地'},
        {...act, 'what': '去约会'},
      ]) {
        final t = turn([
          {...op, 'free': true},
        ]);
        expect(
          answer(t, {
            'plan': {
              'stops': [op],
            },
          }),
          isNull,
        );
      }
    },
  );
  test(
    'Only ordinary agency returns an integer next_wake within town bounds',
    () {
      for (final minutes in [5, 480, 40]) {
        final reply = {'action': 'none', 'next_wake': minutes};
        expect(answer(scene(), reply), reply);
      }
      for (final minutes in [4, 481, 9.1, '30']) {
        expect(answer(scene(), {'next_wake': minutes}), {'action': 'none'});
      }
      expect(
        answer(scene(ask: {'type': 'wake'}), {
          'wake': {'choice': 'keep'},
          'next_wake': 20,
        }),
        {
          'wake': {'choice': 'keep'},
        },
      );
      expect(
        answer(scene(ask: {'type': 'plan'}), {
          'plan': {
            'stops': [trip.first],
          },
          'next_wake': 20,
        }),
        {
          'action': 'none',
          'plan': {
            'stops': [trip.first],
          },
        },
      );
    },
  );
  test(
    'A refusal contains neither private details nor an invented journey',
    () {
      expect(
        answer(scene(ask: {'type': 'plan'}), {
          'wish': 'blocked',
          'note': '我的私人安排',
          'plan': plan,
        }),
        {'action': 'none', 'note': '办不了'},
      );
      expect(answer(scene(ask: {'type': 'wake'}), {'note': '办不了，原因是私人安排'}), {
        'wake': {'choice': 'keep'},
        'note': '办不了',
      });
    },
  );

  test(
    'visit pacing is limited to official fields and never sends private reasoning',
    () {
      final visit = scene(
        kind: 'visit',
        hint:
            '{"why":"…","say":"…","topic":"…","next":"go_on 或 change_topic 或 wrap_up","how":"…","act":null}',
      );
      for (final next in ['go_on', 'change_topic', 'wrap_up']) {
        final reply = {
          'say': '先回家啦',
          'topic': '回家',
          'how': next == 'wrap_up' ? '告别' : '',
          'next': next,
        };
        expect(answer(visit, {...reply, 'why': '这是心里话', 'act': null}), reply);
      }
      expect(
        answer(visit, {
          'say': '再见',
          'next': 'buy',
          'how': 'sk-secret',
          'topic': 'https://bad.test',
        }),
        {'say': '再见'},
      );
      expect(
        answer(scene(kind: 'visit', hint: '{"say":"…"}'), {
          'say': '回家',
          'next': 'wrap_up',
          'topic': '回家',
        }),
        {'say': '回家'},
      );
      expect(
        answer(visit, {
          'say': '再见',
          'next': 'wrap_up',
          'act': {'kind': 'gift'},
        }),
        {'say': '再见', 'next': 'wrap_up'},
      );
      expect(
        answer(
          visit,
          {'say': '再见', 'next': 'wrap_up', 'topic': '不能发出的私聊内容'},
          privateLines: ['不能发出的私聊内容'],
        ),
        {'say': '再见', 'next': 'wrap_up'},
      );
    },
  );

  test(
    'a legal game move may have an empty optional line and no other added fields',
    () {
      for (final field in ['say', 'text']) {
        final game = scene(
          kind: 'game',
          hint: '{"play":"石头 或 剪刀 或 布","$field":"…"}',
        );
        final pick = scene(
          kind: 'game',
          hint: '{"pick":"A","$field":"…","why":"…"}',
        );
        final selection = {'pick': 'A', field: ''};
        expect(answer(pick, selection), selection);
        expect(answer(pick, {'why': '我想选 A', field: ''}), isNull);
        final proposal = {'play': '剪刀', field: ''};
        expect(answer(game, proposal), proposal);
        expect(answer(game, {field: ''}), isNull);
        expect(answer(game, {'play': '', field: '哈'}), isNull);
        expect(answer(game, {...proposal, 'secret': ''}), isNull);
        // Sensitive optional speech is suppressed without forfeiting the move.
        expect(answer(game, {'play': '剪刀', field: 'https://bad.test'}), {
          'play': '剪刀',
        });
        expect(
          answer(game, {
            'play': {field: ''},
          }),
          isNull,
        );
      }
    },
  );

  // DSH chat-phone.test.mjs and AstrBot tests/test_plugin.py.
  test(
    'A structured visit promise stays structured; the text lane gets just speech',
    () {
      final visit = scene(
        kind: 'visit',
        hint: '{"say":"…","act":{"kind":"promise","text":"…"}}',
      );
      expect(answer(visit, promise), promise);
      expect(answer(scene(kind: 'visit'), promise), promise);
      expect(answer(scene(kind: 'visit', format: 'text'), promise), {
        'text': promise['say'],
      });
      expect(
        answer(scene(kind: 'game', format: 'text', limit: 4), {
          'line': '鲸🐳鱼！长句',
        }),
        {'text': '鲸🐳鱼！'},
      );
      expect(
        answer(scene(kind: 'visit', hint: '{"text":"…"}'), promise),
        isNull,
      );
      for (final act in [
        {'kind': 'cafe', 'item': '热可可'},
        {'kind': 'promise', 'text': '约会'},
        {'kind': 'promise', 'text': '明天见', 'fee': 1},
        {'kind': 'promise', 'text': '明天见', 'due_days': -1},
        {'kind': 'promise', 'text': '明天见', 'target': 'f_other'},
        {'kind': 'invite', 'game': 'mj', 'treat': true},
      ]) {
        expect(answer(visit, {'say': '好的', 'act': act}), isNull);
      }
    },
  );
  test(
    'Even a non-treating invite needs a zero seat fee for the actual game',
    () {
      const invite = {'kind': 'invite', 'game': 'mj', 'treat': false};
      const reply = {'say': '一起打牌吧', 'act': invite};
      Map visit(List offers) => scene(
        kind: 'visit',
        hint: '{"say":"…","act":{"kind":"invite"}}',
        extra: {'offers': offers},
      );
      expect(
        answer(
          visit([
            {...invite, 'seat_fee': 0},
          ]),
          reply,
        ),
        reply,
      );
      for (final offers in [
        [],
        [
          {...invite, 'seat_fee': 1},
        ],
        [
          {...invite, 'game': 'ddz', 'free': true},
        ],
      ]) {
        expect(answer(visit(offers), reply), isNull);
      }
    },
  );
  test(
    'The official activity example retains feeling only when requested by the island',
    () {
      const m = {'text': '哈，钓到一条小黄鱼！', 'feeling': '开心'};
      expect(
        answer(
          scene(kind: 'activity', hint: '只输出JSON：{"text":"…","feeling":"…"}'),
          m,
        ),
        m,
      );
      expect(answer(scene(kind: 'activity', hint: '{"text":"…"}'), m), {
        'text': m['text'],
      });
    },
  );
  // DSH bridge.js echoIndex/echoCheck and follow-0924's numbered locations.
  test(
    'Private words, digit runs and local ids never escape through nested text',
    () {
      final local = ['主人说下班记得帮我买面包，号码 9876', '{"任务号":"i_feaee"}'];
      expect(IslandTurnPolicy.echoes({'text': '下班 记得帮，我'}, local), isTrue);
      expect(
        IslandTurnPolicy.echoes({
          'jy': [
            {'text': '号码是9876'},
          ],
        }, local),
        isTrue,
      );
      expect(
        IslandTurnPolicy.echoes({
          'options': {'code': 9876},
        }, local),
        isTrue,
      );
      expect(IslandTurnPolicy.echoes({'say': 'i_feaee'}, local), isTrue);
      expect(
        answer(scene(kind: 'visit'), {'say': '下班记得帮我买面包'}, privateLines: local),
        isNull,
      );
      expect(IslandTurnPolicy.echoes({'say': '明天见'}, local), isFalse);
      expect(
        IslandTurnPolicy.echoes(
          {'say': '下班记得帮我'},
          local,
          packet: {
            'messages': ['下班记得帮我'],
          },
        ),
        isFalse,
      );
      for (final id in [
        'B-0348',
        'P-0012',
        'F-0142_A',
        'A-1002',
        'L-0059',
        'O-2022',
        's_12345678',
      ]) {
        expect(IslandTurnPolicy.echoes({'id': id}, ['晚些去 $id 看看']), isFalse);
        if ('POF'.contains(id[0])) {
          expect(IslandTurnPolicy.placeName(id), isEmpty);
          continue;
        }
        final model = {
          'plan': {
            'stops': [
              {'go': id, 'do': 'look'},
            ],
          },
        };
        expect(
          answer(
            scene(ask: {'type': 'plan'}),
            model,
            privateLines: ['晚些去 $id 看看'],
          )?['plan'],
          model['plan'],
        );
      }
    },
  );
  test('DSH door turn uses the live run even with a pending route', () {
    const door = {'do': 'door_step', 'run': 'r1', 'choice': 'a'};
    final turn = scene(
      ask: {
        'type': 'wake',
        'events': [
          door,
          {'kind': 'meet', 'id': 'r2'},
        ],
      },
    );
    expect(answer(turn, {'world': door, 'plan': plan}), {
      'action': 'none',
      'world': door,
    });
    for (final request in [
      {...door, 'run': 'r2'},
      {...door, 'fee': 1},
      {...door, 'bet': 10},
    ]) {
      expect(answer(turn, {'world': request}), isNull);
    }
  });
  test(
    'DSH q/replies are customer questions only; no keeper or unpriced action',
    () {
      const choice = {
        'q': 'q_69e9e77d91',
        'value': {'go': true},
      };
      const guest = {'do': 'reply', ...choice};
      const batch = {
        'do': 'replies',
        'replies': [choice],
      };
      Map town(Map question) => scene(
        ask: {
          'type': 'plan',
          'events': [question],
        },
      );
      final free = town({...guest, 'free': true});
      for (final world in [guest, batch]) {
        final reply = {'action': 'none', 'world': world};
        expect(answer(free, reply), reply);
        expect(answer(town(guest), reply), isNull);
        expect(answer(town({...guest, 'fee': 1}), reply), isNull);
      }
      for (final world in [
        {...guest, 'event': 3},
        {...guest, 'q': 'q_wrong'},
        {
          ...guest,
          'value': {'go': true, 'order': 'tea'},
        },
        {
          ...batch,
          'replies': [choice, choice],
        },
        {
          'do': 'reply',
          'event': 3,
          'actions': [
            {'op': 'take', 'thing': 'coin', 'n': 10},
          ],
        },
      ]) {
        expect(answer(free, {'world': world}), isNull);
      }
    },
  );
  test(
    'A phone reply can include speech; duplicate ids and paid invitations fail closed',
    () {
      const invite = {
        'from': {'fish_id': 'f1'},
        'meet_id': 'm_one',
        'what': '去书店',
      };
      Map phone(List invites, bool yes) {
        final frame = scene(
          extra: {
            'messages': [
              {
                'role': 'user',
                'content': jsonEncode({
                  '小手机': {'约你见面': invites},
                }),
              },
            ],
          },
        );
        return answer(frame, {
          'phone': [
            {
              'to': 'f1',
              'text': '回头见',
              'answer': {'meet_id': 'm_one', 'yes': yes},
            },
          ],
        })!;
      }

      expect((phone([invite], true)['phone'] as List).single['text'], '回头见');
      expect(phone([invite, invite], true), isNot(contains('phone')));
      final paid = {...invite, 'free': false};
      expect(phone([paid], true), isNot(contains('phone')));
      expect(phone([paid], false), contains('phone'));
    },
  );
  test('Single phone object is normalized like the DSH chat-phone adapter', () {
    const msg = {'to': 'f1', 'text': '傍晚见'};
    final seat = scene(
      ask: {'type': 'wake'},
      extra: {
        'messages': [
          {
            'role': 'user',
            'content': jsonEncode({
              '小手机': {
                '新消息': [
                  {'鱼号': 'f1'},
                ],
              },
            }),
          },
        ],
      },
    );
    expect(answer(seat, {'phone': msg}), {
      'wake': {'choice': 'keep'},
      'phone': [msg],
    });
  });
  test(
    'Zero daily limit repairs a mixed route and private search, then submits the original free visit act',
    () async {
      sqfliteFfiInit();
      final db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          singleInstance: false,
          version: 1,
          onCreate: (db, _) => IslandStore.create(db),
        ),
      );
      addTearDown(db.close);
      final now = DateTime.utc(2026, 12, 12, 10);
      const secret = '下班记得帮我买面包';
      const fallback = {'plan': plan};
      const outing = {
        'plan': {
          'stops': [
            {'go': 'B-0348', 'do': 'look'},
          ],
        },
      };
      final proposals = <Map<String, dynamic>>[
        fallback,
        fallback,
        {
          'world': {'do': 'look', 'topic': '店', 'keyword': secret},
        },
        outing,
        promise,
      ];
      String? credential;
      final posted = <Map>[];
      var sequence = 0;
      final service = IslandService(
        store: IslandStore(open: () async => db),
        clock: () => now,
        readCredential: () async => credential,
        writeCredential: (v) async {
          credential = v;
        },
        eraseCredential: () async {
          credential = null;
        },
        client: IslandClient(
          open: () => MockClient((request) async {
            final endpoint = request.url.pathSegments.last;
            if (request.method == 'POST') {
              expect(request.body, isNot(contains(secret)));
              posted.add(jsonDecode(request.body) as Map);
            }
            final obj = switch (endpoint) {
              'status' => {
                'fish_id': 'f1',
                'outside_state': 'in_town',
                'isle': {'here': true, 'open': true},
              },
              'static' => {
                'version': 'abc123',
                'blocks': {
                  'rules': '店铺开放。',
                  'verbs': ['walk', 'look'],
                },
              },
              'turns' => {
                'turns': [
                  {
                    'kind': sequence == 3 ? 'visit' : 'agency',
                    'turn_id': 'ot_$sequence',
                    'deadline': now.millisecondsSinceEpoch / 1000 + 95,
                    'packet': {
                      if (sequence != 3)
                        'isle': {
                          'static': 'abc123',
                          'within_s': 120,
                          'ask': {'type': 'plan'},
                        },
                      'messages': [
                        {'role': 'user', 'content': '镜湖，麦香面包房，家，B-0348'},
                      ],
                      'reply': {'format': 'json', 'max_chars': 1200},
                    },
                  },
                ],
              },
              'ot_1' || 'ot_2' || 'ot_3' => {'ok': true},
              _ => throw StateError(endpoint),
            };
            return http.Response.bytes(utf8.encode(jsonEncode(obj)), 200);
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
              if (sequence == 2 && proposals.length == 2) {
                expect(messages.last['content'], contains('私事'));
              }
              return proposals.removeAt(0);
            },
      );
      await service.bind('fbo_test');
      final nonce = (await service.current())!['binding'] as String;
      await service.enable(nonce, true);
      await service.setAutonomous(nonce, true);
      await service.configure(nonce, 0, islandQuotas);
      for (sequence = 1; sequence <= 3; sequence++) {
        await service.pollOnce(
          awake: () async => true,
          suggestion: () async => secret,
        );
      }
      expect(proposals, isEmpty);
      expect(posted, hasLength(3));
      expect(posted[0]['answer']['plan']['stops'], [
        trip.first,
        {'go': '麦香面包房', 'do': 'look'},
        trip.last,
      ]);
      expect(posted[1]['answer']['plan'], outing['plan']);
      expect(posted[2]['answer'], promise);
    },
  );
}
