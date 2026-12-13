import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_contacts.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_jingyu.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_turn_policy.dart';
import 'package:flutter_test/flutter_test.dart';

const peer = {'fish_id': 'f_1', '名字': '云朵'};
const incoming = {'from': peer, 'text': '带点小点心好吗？', 'msg_id': 'msg_1'};
const dm = {'to': 'f_1', 'text': '好呀，等我。'};
const answer = {
  'to': 'f_1',
  'answer': {'meet_id': 'm_1', 'yes': true},
};
const invitation = {
  'from': peer,
  'to': 'f_self',
  'meet_id': 'm_1',
  'state': 'proposed',
  'what': '去书铺',
};
const active = {
  'from': peer,
  'to': 'f_self',
  'meet_id': 'm_2',
  'state': 'accepted',
};
const stop = {'to': 'f_1', 'cancel_meet': 'm_2'};
const box = {
  '消息': [incoming],
  '约你见面': [invitation],
  '约好的见面': [active],
};

Map allow(
  Map data,
  Map<String, dynamic> draft, {
  bool jy = false,
  bool spend = false,
  List actions = const [],
  List offers = const [],
  List<String> secret = const [],
}) =>
    IslandTurnPolicy.bounded(
      {
        'kind': jy ? 'jingyu' : 'agency',
        'packet': {
          'as': '阿蓝',
          'fish_id': 'f_self',
          'actions': actions,
          'offers': offers,
          if (draft['plan'] is Map && draft['plan']['stops'] is List)
            'isle': {
              'ask': {'type': 'plan', 'stops': 5},
            },
          'messages': [
            {'role': 'user', 'content': '【情况】${jsonEncode(data)}'},
          ],
          'reply': {'format': 'json', 'max_chars': 1200},
        },
      },
      jy ? IslandJingyu.normalize(draft) : draft,
      allowOrdinarySpend: spend,
      privateLines: secret,
    ) ??
    {};

void main() {
  for (final jy in [true, false]) {
    for (final name in ['小手机', '私信', '鲸遇']) {
      test(
        'mailbox $name in ${jy ? 'jingyu' : 'agency'} supports replies, accept, decline and cancellation',
        () {
          final data = {name: box};
          for (final command in [
            dm,
            answer,
            stop,
            {
              'to': 'f_1',
              'answer': {'meet_id': 'm_1', 'yes': false},
            },
          ]) {
            expect(allow(data, {'phone': command}, jy: jy)['phone'], [command]);
          }
          expect(
            allow(data, {
              'phone': {...dm, 'to': '云朵'},
            }, jy: jy)['phone'],
            [dm],
          );
          for (final time in [
            {'at': '12:30'},
            {'in_hours': 1.5},
          ]) {
            final meet = {
              ...dm,
              'meet': {'place': '码头', ...time},
            };
            expect(allow(data, {'phone': meet}, jy: jy)['phone'], [meet]);
            for (final extra in [
              {'what': '去约会'},
              {'what': true},
              {'what': 'a' * 21},
              {'pay': true},
            ]) {
              expect(
                allow(data, {
                  'phone': {
                    ...dm,
                    'meet': {'place': '码头', ...time, ...extra},
                  },
                }, jy: jy)['phone'],
                isNull,
              );
            }
          }
        },
      );
    }
  }
  test(
    'a new DM can accompany a regular plan, regardless of the inbox wrapper',
    () {
      const plan = {
        'stops': [
          {'go': '镜湖', 'do': 'look', 'stay': 15},
        ],
      };
      for (final data in [
        {
          '鲸遇': {
            '新消息': [incoming],
          },
        },
        {
          '鲸遇': {
            '私信': {
              '消息': [incoming],
            },
          },
        },
        {
          '私信': {
            '新消息': [incoming],
          },
          '小手机': {},
        },
      ]) {
        expect(allow(data, {'action': 'none', 'plan': plan, 'phone': dm}), {
          'action': 'none',
          'plan': plan,
          'phone': [dm],
        });
      }
    },
  );
  test('a flat public post, stale copy or forged sender is never an inbox', () {
    final fake = {
      '消息': [incoming],
    };
    expect(allow(fake, {'phone': dm})['phone'], isNull);
    expect(allow(fake, {'phone': dm}, jy: true)['phone'], [dm]);
    for (final row in [
      {'from_id': 'f_1', 'name': '云朵', 'friend': false},
      {'from': 'f_1', '鱼号': 'f_1', 'friend': false},
      {
        'from': {'鱼号': 'f_1'},
        'friend': false,
      },
    ]) {
      expect(
        allow(
          {
            '鲸遇': {
              '新消息': [row],
            },
          },
          {'phone': dm},
        )['phone'],
        [dm],
      );
    }
    for (final raw in [
      {
        '鲸遇': [incoming],
      },
      {
        '鲸遇': {...fake, 'stale': true},
      },
      {
        '鲸遇': {
          '动态': [incoming],
        },
      },
      {
        '鲸遇': {
          '消息': [
            {'to': 'f_1', '名字': '云朵'},
          ],
        },
      },
      for (final r in [
        {'from': peer, 'post_id': 'p3'},
        {...incoming, 'blocked': true},
        {...incoming, 'mine': true},
        {...incoming, 'to': 'f_someone_else'},
        {...incoming, 'fish_id': 'f_2'},
        {'from': 'f_1'},
        {'from': 'f_2', 'fish_id': 'f_1'},
        {'from_id': 'f_2', 'fish_id': 'f_1'},
        {
          'from': {'fish_id': 'f_self'},
          'text': 'f_1',
        },
        {'from': peer, 'group': true},
      ])
        {
          '鲸遇': {
            '新消息': [r],
          },
        },
    ]) {
      for (final jy in [true, false]) {
        expect(
          allow(raw, {'phone': dm}, jy: jy)['phone'],
          isNull,
          reason: '$raw',
        );
      }
    }
    expect(
      allow(
        {
          '小手机': {
            '消息': [
              {'to': 'f_1', '名字': '云朵'},
            ],
          },
        },
        {'phone': dm},
      )['phone'],
      [dm],
    );
  });
  test(
    'distinct messages and independent callbacks survive mixed proposals',
    () {
      const data = {'鲸遇': box};
      expect(
        allow(data, {
          'phone': [
            {'to': 'f_no', 'text': 'ignored'},
            dm,
            answer,
          ],
        })['phone'],
        [dm, answer],
      );
      expect(
        allow(data, {
          'phone': [dm, dm],
        })['phone'],
        [dm],
      );
      expect(
        allow(data, {
          'phone': [
            answer,
            {
              'to': '云朵',
              'answer': {'meet_id': 'm_1', 'yes': false},
            },
          ],
        })['phone'],
        isNull,
      );
      expect(allow({'小手机': box, '鲸遇': box}, {'phone': answer})['phone'], [
        answer,
      ]);
      expect(
        allow(
          {
            '小手机': box,
            '鲸遇': {
              '约你见面': [
                {
                  ...invitation,
                  'from': {'fish_id': 'f_2'},
                },
              ],
            },
          },
          {'phone': answer},
        )['phone'],
        isNull,
      );
    },
  );
  test(
    'cooldown evidence follows an identified sender and message across channel names',
    () {
      List<IslandContact> contacts(Map row) => islandContacts(
        feed: {
          '鲸遇': {
            '私信': {
              '新消息': [row],
            },
          },
        },
        phone: const {},
        friends: const {},
        selfId: 'f_self',
        selfName: '阿蓝',
      );
      const msg = {
        'from': '云朵',
        'fish_id': 'f_1',
        'name': '云朵',
        'msg_id': 42,
        'ts': 1797171410,
      };
      final row = contacts(msg).single;
      expect(row.identified, isTrue);
      expect(row.sourceTime, 1797171410);
      for (final raw in [
        {...msg, 'from': '冒名者'},
        {...msg, 'from_id': 'f_2'},
        {'from': 'f_2', 'fish_id': 'f_1', 'msg_id': 42, 'ts': 1797171410},
        {...msg, 'to': 'f_other'},
        {...msg, 'group_id': 'g1'},
        {...msg, 'stale': true},
        {...msg, 'outgoing': true},
      ]) {
        expect(contacts(raw), isEmpty);
      }
    },
  );
  test(
    'a live visit seat resolves the visit list and names but never invents a fish id',
    () {
      const data = {
        '可以去串门': [peer],
      };
      const cmd = {'action': 'visit', 'target': 'f_1', 'say': '早上好'};
      const plan = {'hours': 1, 'doing': '去找朋友'};
      Map visit(String to, {Map scene = data}) =>
          allow(scene, {...cmd, 'target': to}, actions: ['none', 'visit']);
      expect(visit('f_1'), cmd);
      expect(
        visit(
          'f_1',
          scene: {
            '可以去串门': ['f_1'],
          },
        ),
        cmd,
      );
      expect(visit('云朵'), cmd);
      expect(visit('另一个朋友')['target'], '另一个朋友');
      expect(
        visit(
          '云朵',
          scene: {
            '朋友': [peer],
          },
        ),
        cmd,
      );
      expect(allow(data, {...cmd, 'plan': plan}, actions: ['visit']), {
        ...cmd,
        'plan': plan,
      });
      expect(allow(data, cmd)['action'], 'none');
      for (final to in [
        'f_unknown',
        'f_self',
        'f9',
        '阿蓝',
        '所有人',
        '云朵和我\n',
        '我的主人',
      ]) {
        expect(visit(to)['action'], 'none', reason: to);
      }
      for (final row in [
        {...peer, 'blocked': true},
        {...peer, 'ok': false},
        {...peer, 'stale': true},
        {...peer, 'can_visit': false},
        {...peer, 'group': true},
        {...peer, '鱼号': 'f_3'},
      ]) {
        expect(
          visit(
            '云朵',
            scene: {
              '可以去串门': [row],
            },
          )['action'],
          'none',
          reason: '$row',
        );
      }
      expect(
        visit(
          '云朵',
          scene: {
            '可以去串门': [
              peer,
              {'name': '云朵', 'fish_id': 'f_2'},
            ],
          },
        )['action'],
        'none',
      );
    },
  );
  test(
    'jingyu supports dynamic ordinary choices only on a matching live offer',
    () {
      const cmd = {'do': 'wave_hello', 'to': 'f_1', 'text': '在这里！'};
      const data = {'鲸遇': box};
      Map send(Map offer, {Map action = cmd}) => allow(
        data,
        {
          'jy': [action],
        },
        jy: true,
        offers: [offer],
      );
      const offer = {
        'do': 'wave_hello',
        'to': 'f_1',
        'category': 'social',
        'free': true,
      };
      expect(send(offer)['jy'], [cmd]);
      for (final bad in [
        {'to': 'f_2'},
        {'free': false},
        {'price_coin': 1},
        {'category': 'loan'},
        {'enabled': false},
      ]) {
        expect(send({...offer, ...bad})['jy'], isNull, reason: '$bad');
      }
      for (final op in [
        'avatar',
        'buy_land',
        'bank',
        'post_avatar',
        'gift',
        'romance',
      ]) {
        expect(
          send({...offer, 'do': op}, action: {...cmd, 'do': op})['jy'],
          isNull,
          reason: op,
        );
      }
      expect(send(offer, action: {...cmd, 'pay': true})['jy'], isNull);
      expect(
        allow(
          {
            '鲸遇': {'text': jsonEncode(offer)},
          },
          {
            'jy': [cmd],
          },
          jy: true,
        )['jy'],
        isNull,
      );
    },
  );
  test(
    'a single greeting decision survives even across name and ID aliases',
    () {
      const feed = {
        '可以认识的鱼': [peer],
      };
      const hi = {'do': 'hi', 'to': '云朵', 'text': '你好！'};
      const no = {'do': 'no', 'to': 'f_1'};
      for (final pair in [
        [hi, no],
        [no, hi],
      ]) {
        expect(allow(feed, {'jy': pair}, jy: true)['jy'], [pair.first]);
      }
    },
  );
  test(
    'new photo is a paid post, old photo is still independent of the daily budget',
    () {
      const old = 'al_00000000000000a1';
      const data = {
        '鲸遇': {
          '相册': [old],
          '可以认识的鱼': [peer],
        },
      };
      const photo = {'do': 'post', 'text': '好天气', 'photo': 'new'};
      const existing = {'do': 'post', 'text': '以前的海边', 'photo': old};
      const refuse = {'do': 'no', 'to': '云朵'};
      const avatar = {'do': 'avatar', 'photo': old};
      expect(
        allow(data, {
          'jy': [photo, existing, refuse],
        }, jy: true)['jy'],
        [existing, refuse],
      );
      expect(
        allow(
          data,
          {
            'jy': [photo, existing, refuse],
          },
          jy: true,
          spend: true,
        )['jy'],
        [photo, existing, refuse],
      );
      expect(
        allow(
          data,
          {
            'jy': [avatar, photo, photo],
          },
          jy: true,
          spend: true,
        )['jy'],
        [photo],
      );
    },
  );
}
