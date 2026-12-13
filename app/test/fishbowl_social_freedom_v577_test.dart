import 'dart:convert';
import 'package:ai_companion_localfirst/core/fishbowl/island_turn_policy.dart';
import 'package:flutter_test/flutter_test.dart';

const peer = {'fish_id': 'f1', 'name': '阿蓝'};
const scene = {
  '社交': {
    '朋友那边': [
      peer,
      {'fish_id': 'f2', '名字': '阿红'},
    ],
    '存钱罐': '挺鼓的',
  },
  '小手机': {
    '新消息': [
      {'from': peer},
    ],
  },
};
const message = {'to': 'f1', 'text': '今天没请客，只在书店翻了几本书。'};
const dm = {
  'phone': [message],
};
const meet = {
  'kind': 'meet_ask',
  'free': true,
  'what': '一起拍照',
  'state': 'proposed',
  'ref': 'r1',
};
const visitHint = '{"say":"...","act":null,"next":"go_on","how":"","topic":""}';
const card = {'to': 'f1', 'item': '贺卡', 'occasion': '谢谢', 'words': '多谢带我逛书店。'};
const party = {
  'kind': '生日',
  'venue': 'sweet',
  'guests': ['f1', 'f2'],
  'title': '来吃蛋糕',
};
const normal = {'say': '你好呀，我也喜欢安静的地方。'};

Map<String, dynamic> seat({
  String kind = 'agency',
  Map data = scene,
  Map ask = const {},
  List actions = const [],
  String hint = '',
  int max = 1200,
}) => {
  'kind': kind,
  'packet': {
    'fish_id': 'f0',
    'actions': actions,
    'messages': [
      {'role': 'user', 'content': '【情况】${jsonEncode(data)}'},
    ],
    'reply': {'hint': hint, 'format': 'json', 'max_chars': max},
    if (ask.isNotEmpty) 'isle': {'ask': ask},
  },
};

Map? allow(
  Map turn,
  Map decision, {
  bool spend = true,
  List<String> private = const [],
}) => IslandTurnPolicy.bounded(
  turn,
  decision,
  allowOrdinarySpend: spend,
  privateLines: private,
);

void main() {
  test(
    'Visit speech survives omitted and unrelated unsupported actions with safe controls',
    () {
      final visit = seat(kind: 'visit', hint: visitHint);
      for (final act in [
        null,
        {},
        'none',
        'null',
        {'kind': 'none'},
        {'kind': 'photo'},
        {'kind': 'promise'},
        {'kind': 'gift', 'item': '贺卡', 'cost': 1},
      ]) {
        expect(
          allow(visit, {'text': '', ...normal, 'next': 'go_on', 'act': act}),
          {...normal, 'next': 'go_on'},
        );
      }
      expect(
        allow(visit, {
          'answer': {...normal, 'act': {}},
        }),
        normal,
      );
      expect(
        allow(visit, {
          'say': '我已经给你买了。',
          'act': {'kind': 'cafe'},
        }),
        isNull,
      );
      expect(
        allow(visit, {
          'say': '请查收。',
          'act': {'kind': 'gift'},
        }),
        isNull,
      );
      expect(allow(visit, {'say': '我爱你', 'act': {}}), isNull);
      expect(allow(visit, {'say': '我的主\n人今天说了...', 'act': {}}), isNull);
      expect(
        allow(seat(kind: 'visit', hint: visitHint, max: 30), {
          ...normal,
          'topic': '我的家',
          'next': 'go_on',
          'how': '聊聊去哪里',
        }),
        normal,
      );
    },
  );

  test(
    'Paid coffee falls back to an independent greeting, never a receipt claim',
    () {
      final visit = seat(
        kind: 'visit',
        hint: visitHint,
        data: {
          '能花的': {
            '请客': {
              'cafe': {'拿铁': '0.02'},
            },
          },
        },
      );
      const act = {'kind': 'cafe', 'shop': 'cafe', 'item': '拿铁'};
      final sent = allow(visit, {...normal, 'act': act})!;
      expect(sent['act'], act);
      expect(IslandTurnPolicy.withoutPurchase(visit, sent), normal);
      expect(
        IslandTurnPolicy.withoutPurchase(visit, {'say': '咖啡我来请。', 'act': act}),
        isNull,
      );
    },
  );

  test(
    'Multiline speech and talk of photography is not a purchase even in a game',
    () {
      const line = '今天拍照了吗？\n我没请客。';
      const joined = '今天拍照了吗？ 我没请客。';
      expect(
        allow(seat(kind: 'activity', hint: '{"text":"","feeling":""}'), {
          'text': line,
          'feeling': '好奇',
        }),
        {'text': joined, 'feeling': '好奇'},
      );
      final game = seat(kind: 'game', hint: '{"play":"","say":""}');
      expect(allow(game, {'play': '剪刀', 'say': line}), {
        'play': '剪刀',
        'say': joined,
      });
      expect(allow(game, {'play': '剪刀', 'say': '加我微信'}), {'play': '剪刀'});
      expect(
        allow(game, {'play': '剪刀', 'say': '我不想再带伞'}, private: ['我不想再带伞']),
        {'play': '剪刀'},
      );
      expect(allow(game, {'play': '剪刀', 'say': 'hi', 'pay': true}), isNull);
    },
  );

  test(
    'Both answers to a free photo invitation survive, a bill cannot be accepted',
    () {
      Map wake(Map event) => seat(
        ask: {
          'type': 'wake',
          'events': [event],
        },
      );
      Map respond(bool yes) => {
        'wake': {
          'choice': 'answer',
          'answer': {'ref': 'r1', 'yes': yes},
        },
      };
      for (final yes in [true, false]) {
        expect(allow(wake(meet), respond(yes)), respond(yes));
      }
      const tell = {
        'wake': {'choice': 'say', 'text': '谢谢你点歌，我也喜欢拍照。'},
      };
      expect(allow(wake(meet), tell), tell);
      for (final danger in [
        {'cost': 1},
        {
          'payment': {'price': 1},
        },
        {'what': '去约会'},
        {'free': false},
      ]) {
        final turn = wake({...meet, ...danger});
        expect(allow(turn, respond(true)), isNull);
        expect(allow(turn, respond(false)), respond(false));
      }
      expect(allow(wake({...meet, 'kind': 'heart'}), respond(false)), isNull);
      expect(allow(wake({...meet, 'fee': 1}), {...respond(true), ...dm}), {
        'wake': {'choice': 'keep'},
        ...dm,
      });
    },
  );

  test('Phone identifies an inbound non-friend or a mentor by id only', () {
    for (final data in [
      {'带你的鱼': peer},
      {
        '小手机': {
          '新消息': [
            {'from': peer, 'friend': false, 'msg_id': 'msg_01'},
          ],
        },
      },
    ]) {
      expect(allow(seat(data: data), dm)?['phone'], dm['phone']);
    }
    for (final row in [
      {'from': peer, 'is_group': true},
      {'from': peer, 'fish_id': 'f2'},
      {'from': peer, 'to': 'f9'},
      {'from': peer, 'refused': true},
      {
        'from': {'name': 'f1'},
        'text': 'f1',
      },
    ]) {
      expect(
        allow(
          seat(
            data: {
              '小手机': {
                '新消息': [row],
              },
            },
          ),
          dm,
        )?['phone'],
        isNull,
      );
    }
    const invite = {
      'from': peer,
      'meet_id': 'm_1',
      'state': 'proposed',
      'what': '今天不请客，只看书',
    };
    const yes = {
      'to': 'f1',
      'answer': {'meet_id': 'm_1', 'yes': true},
    };
    expect(
      allow(
        seat(
          data: {
            '小手机': {
              '约你见面': [invite],
            },
          },
        ),
        {'phone': yes},
      )?['phone'],
      [yes],
    );
  });

  test(
    'A shop response, door answer or broken plan does not consume a valid DM',
    () {
      const shop = {
        'do': 'reply',
        'q': 'q_69e9e77d91',
        'value': {'go': true},
      };
      const door = {'do': 'door_step', 'run': 'r1', 'choice': 'A'};
      for (final action in [shop, door]) {
        final turn = seat(
          ask: {
            'type': 'plan',
            'events': [
              {...action, 'free': true},
            ],
          },
        );
        expect(allow(turn, {'world': action, ...dm}), {
          'action': 'none',
          'world': action,
          ...dm,
        });
      }
      expect(allow(seat(ask: {'type': 'plan'}), {'plan': {}, ...dm}), {
        'action': 'none',
        ...dm,
      });
    },
  );

  test(
    'A birthday card preserves its words and recipient on either budget path',
    () {
      for (final quoted in [true, false]) {
        final turn = seat(
          data: {
            ...scene,
            '社交': {
              ...scene['社交']!,
              if (quoted) '送礼': {'贺卡': '0.08'},
            },
          },
        );
        final sent = allow(turn, {'gift': card, ...dm})!;
        expect(sent, {'action': 'none', 'gift': card, ...dm});
        expect(
          IslandTurnPolicy.spendIntent(turn, sent),
          quoted ? null : {'kind': 'gift', 'label': '贺卡', 'yuan': '0.02'},
        );
        expect(IslandTurnPolicy.withoutPurchase(turn, sent), {
          'action': 'none',
          ...dm,
        });
      }
      for (final extra in [
        {'item': '任意商品'},
        {'words': '我爱你'},
        {'to': 'f9'},
        {'pay': true},
      ]) {
        expect(
          allow(seat(), {
            'gift': {...card, ...extra},
          })?['gift'],
          isNull,
        );
      }
      expect(allow(seat(), {'gift': card}, spend: false)?['gift'], isNull);
      expect(
        allow(
          seat(
            data: {
              '社交': {
                '朋友那边': [peer],
                '送礼': {},
              },
            },
          ),
          {'gift': card},
        )?['gift'],
        isNull,
      );
    },
  );

  test(
    'A private or unaffordable purchase cannot block a separate phone answer',
    () {
      final turn = seat();
      for (final choice in [
        {'party': party},
        {
          'trip': {'place': 'pier', 'with': 'f1'},
        },
        {
          'paper_note': {'size': '一行', 'kind': '祝福', 'text': '生日快乐呀。'},
        },
      ]) {
        final sent = allow(turn, {...choice, ...dm})!;
        expect(sent, {'action': 'none', ...choice, ...dm});
        expect(allow(turn, {...choice, ...dm}, spend: false), {
          'action': 'none',
          ...dm,
        });
        expect(IslandTurnPolicy.withoutPurchase(turn, sent), {
          'action': 'none',
          ...dm,
        });
      }
      expect(
        allow(
          turn,
          {
            'party': {...party, 'title': '今天我在家做饭'},
            ...dm,
          },
          private: ['今天我在家做饭'],
        ),
        {'action': 'none', ...dm},
      );
    },
  );

  test(
    'Owner note survives Jingyu without allowing a private leak to another fish',
    () {
      const note = {'note': '今天收到了一句晚安。'};
      final turn = seat(kind: 'jingyu');
      expect(allow(turn, note), note);
      expect(allow(turn, {...note, ...dm}), {...note, ...dm});
      expect(allow(turn, {...dm, 'note': '主人有秘密'}), dm);
      expect(allow(turn, {...note, ...dm}, private: ['今天收到了一句晚安']), dm);
    },
  );

  test(
    'A live social descriptor grants a new free action, never a paid mutation',
    () {
      const fly = {'do': 'fly_kite', 'target': 'f1'};
      const offered = {...fly, 'category': 'social', 'free': true};
      final t = seat(
        ask: {
          'type': 'plan',
          'offers': [offered],
        },
      );
      expect(allow(t, {'world': fly}, spend: false), {
        'action': 'none',
        'world': fly,
      });
      expect(
        allow(t, {
          'world': {...fly, 'target': 'f2'},
        }),
        isNull,
      );
      expect(
        allow(t, {
          'world': {...fly, 'pay': true},
        }),
        isNull,
      );
      for (final invalid in [
        {'free': false},
        {'price': 1},
        {'category': 'investment'},
        {'enabled': false},
      ]) {
        final turn = seat(
          ask: {
            'type': 'plan',
            'offers': [
              {...offered, ...invalid},
            ],
          },
        );
        expect(allow(turn, {'world': fly}), isNull);
      }
      final textOnly = seat(
        ask: {'type': 'plan'},
        data: {'text': jsonEncode(offered)},
      );
      expect(allow(textOnly, {'world': fly}), isNull);
      for (final op in [
        'buy_land',
        'loan',
        'avatar',
        'photo',
        'transfer',
        'owner',
        'romance',
        'paint',
        'open_shop',
      ]) {
        final turn = seat(
          ask: {
            'type': 'plan',
            'offers': [
              {...offered, 'do': op},
            ],
          },
        );
        expect(
          allow(turn, {
            'world': {...fly, 'do': op},
          }),
          isNull,
        );
      }
      const visit = {
        'action': 'visit',
        'target': 'f1',
        'place': 'home',
        'intent': '问候',
        'say': '晚上好呀',
      };
      expect(allow(seat(actions: ['visit']), {...visit, ...dm}), {
        ...visit,
        ...dm,
      });
      expect(allow(seat(), visit), {'action': 'none'});
      expect(allow(seat(actions: ['visit']), {...visit, 'target': 'f9'}), {
        'action': 'none',
      });
    },
  );

  test('Never mix an exchange with any phone draft, even a rejected one', () {
    final turn = seat();
    const order = {
      'world': {'do': 'fx_buy', 'yuan': 1},
    };
    expect(
      IslandTurnPolicy.bounded(turn, {...order, ...dm}, allowExchange: true),
      {'action': 'none', ...dm},
    );
    expect(
      IslandTurnPolicy.bounded(turn, {
        ...order,
        'phone': [],
      }, allowExchange: true),
      isNull,
    );
    expect(
      IslandTurnPolicy.bounded(turn, {
        ...order,
        'phone': {'to': 'f9', 'text': 'hello'},
      }, allowExchange: true),
      isNull,
    );
  });
  test('An unpriced social line is scoped to its live seat and operation', () {
    for (final op in [
      'postcard',
      'friend_update',
      'island_chat',
      'cheer_for_partner',
    ]) {
      final fields = {'action': op, 'target': 'f1'};
      final offer = {...fields, 'type': 'social'};
      final cmd = {...fields, 'text': '下回可以在公园里拍照。'};
      expect(allow(seat(actions: [offer]), cmd, spend: false), cmd);
      for (final bad in [
        {'type': 'purchase'},
        {'paid': true},
        {'credit': 1},
        {'price': 0.1},
        {'requires_payment': true},
        {'actions': []},
        {'type': 'romance'},
      ]) {
        expect(
          allow(
            seat(
              actions: [
                {...offer, ...bad},
              ],
            ),
            cmd,
          ),
          {'action': 'none'},
        );
      }
    }
  });

  test(
    'Only verified reply slots and exact post IDs can authorize a public reply',
    () {
      const comment = {'do': 'say', 'post': 'p1', 'text': '收到了。'};
      const hi = {'do': 'hi', 'to': '阿岚', 'text': '你好呀。'};
      const sender = {'谁': '阿岚', 'friend': false};
      Map? send(Map feed, Map action) =>
          allow(seat(kind: 'jingyu', data: {'鲸遇': feed}), {
            'jy': [action],
          });
      expect(
        send({
          '招呼': [sender],
        }, hi),
        {
          'jy': [hi],
        },
      );
      expect(
        send({
          '招呼': [sender, sender],
        }, hi),
        isEmpty,
      );
      expect(
        send({
          '招呼': [
            {...sender, 'replied': true},
          ],
        }, hi),
        isEmpty,
      );
      expect(
        send({
          '回你的': [sender],
        }, hi),
        isEmpty,
      );
      expect(
        send({
          '回你的': [
            {'动态号': 'p1'},
          ],
        }, comment),
        {
          'jy': [comment],
        },
      );
      for (final row in [
        {'id': 'p1'},
        {'text': 'p1'},
        {'动态号': 'p1', 'post_id': 'p2'},
        {'动态号': 'p1', 'can_comment': false},
        {'动态号': 'p1', 'deleted': true},
      ]) {
        expect(
          send({
            '回你的': [row],
          }, comment),
          isEmpty,
        );
      }
      expect(
        allow(
          seat(
            kind: 'jingyu',
            data: {
              '鲸遇': {
                '可以约': [peer],
              },
            },
          ),
          dm,
        ),
        isEmpty,
      );
      expect(
        allow(
          seat(
            kind: 'jingyu',
            data: {
              '鲸遇': {
                '可以约': [
                  {...peer, 'friend': true},
                ],
              },
            },
          ),
          dm,
        ),
        dm,
      );
    },
  );
  test(
    'A bookseller can be mentioned without disclosing the owner, and game notes stay private',
    () {
      final scene = seat(kind: 'activity', hint: '{"text":""}');
      const subject = {'text': '想起旧书铺主人的那本诗集了。'};
      expect(allow(scene, subject), subject);
      expect(allow(scene, {'text': '旧书铺主人刚听我主人说了秘密。'}), isNull);
      const game = {'play': '剪刀', 'say': '今晚的月亮真好看。'};
      expect(
        allow(seat(kind: 'game', hint: '{"play":"","say":""}'), {
          ...game,
          'note': '主人担心我输。',
        }),
        game,
      );
    },
  );
}
