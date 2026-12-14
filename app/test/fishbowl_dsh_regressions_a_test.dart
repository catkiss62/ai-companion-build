// Migration of +567 turns, +568 policy, +569 protocol, +576 daily/social,
// +577 freedom/submission and +578 visits/routes. Only the official runner
// interprets protocol validity. Former tests requiring an App allowlist,
// rebuilding optional fields, rechecking friend pages or silently inventing
// a new route are replaced with preservation and mixed-action assertions.
// Statement replay/rollover and transport submission have separate suites.
import 'dart:convert';
import 'package:ai_companion_localfirst/core/fishbowl/policy/island_policy.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _Fields = Map<String, dynamic>;
const _dm = {'to': 'f_one', 'text': '下次一起去呀。'};
const _like = {'do': 'like', 'post': 'p1'};
const _hello = {'do': 'hi', 'to': '丶露露', 'text': '你好呀。'};
const _none = {'canSpend': false};
const _look = {'go': '镜湖', 'do': 'look'};
const _bread = {'go': '麦香面包房', 'do': 'act', 'what': '买可颂', 'stay': 15};
const _meal = {'go': '港口', 'do': 'act', 'what': '吃鱼面', 'stay': 15};
const _guest = {
  'q': 'q1',
  'value': {'go': true},
};

_Fields _context(Object value, [String label = '【情况】']) => {
  'messages': [
    {'role': 'user', 'content': label + jsonEncode(value)},
  ],
};

/// Run both stages. The official runner should receive the exact executable
/// intent; transmitting the approved payload again must be idempotent.
IslandVerdict _check(
  _Fields proposal, {
  String kind = 'agency',
  _Fields packet = const {},
  _Fields profile = const {},
}) {
  final context = {'packet': packet};
  final result = IslandPolicy.evaluate(
    'turn',
    kind,
    proposal,
    context: context,
    profile: profile,
  );
  if (!result.blocked) {
    final approved = jsonEncode(result.payload);
    final wire = IslandPolicy.evaluate(
      'wire',
      'turns/ot_01',
      {'answer': approved},
      kind: kind,
      context: context,
      profile: profile,
    );
    expect(wire.reasons, isEmpty, reason: 'second stage changed $approved');
    expect(wire.payload['answer'], approved);
    expect(wire.charge, result.charge);
    expect(wire.media, result.media);
  }
  return result;
}

void main() {
  for (final (name, from) in [
    (
      'DSH',
      {
        'from': {'fish_id': 'f_one', '名字': '蓝蓝'},
      },
    ),
    ('AstrBot', {'from': '蓝蓝', 'name': '蓝蓝', 'fish_id': 'f_one'}),
  ]) {
    for (final nested in [true, false]) {
      test('$name phone and feed stay independent, nested=$nested', () {
        final feed = {
          '动态': [
            {'post': 'p1', 'text': '朋友的近况'},
          ],
          '消息': [from],
        };
        final packet = _context(
          nested ? {'鲸遇': feed} : feed,
          nested ? '【情况】' : '',
        );
        final draft = {
          'phone': [_dm],
          'jy': [_like, _hello],
        };
        final result = _check(
          draft,
          kind: 'jingyu',
          packet: packet,
          profile: _none,
        );
        expect(result.payload, same(draft));
        expect(result.charge, isNull);
      });
    }
  }
  for (final item in const [
    _like,
    _hello,
    {'do': 'no', 'to': 'f2'},
    {'do': 'say', 'post': 'id', 'text': '你好！'},
    {'do': 'post', 'text': '新书到啦', 'photo': 'al_existing'},
  ]) {
    test('single official jingyu object remains single: $item', () {
      final draft = {'jy': item, 'note': '下次去看看。', 'phone': _dm};
      expect(
        _check(draft, kind: 'jingyu', profile: _none).payload,
        same(draft),
      );
    });
  }
  for (final body in [
    _dm,
    {
      ..._dm,
      'meet': {'where': '镜湖', 'after': 15},
    },
    {'to': 'f_one', 'answer': 'yes'},
    {'to': 'f_one', 'answer': 'no'},
    {'to': 'f_one', 'cancel_meet': 'm1'},
  ]) {
    test('phone action needs no second friend-page check: $body', () {
      final draft = {'phone': body, 'action': 'none', 'next_wake': 25};
      expect(_check(draft, profile: _none).payload, same(draft));
    });
  }

  for (final (kind, raw) in <(String, _Fields)>[
    (
      'agency',
      {
        'action': 'visit',
        'target': 'f2',
        'place': 'home',
        'intent': '聊书',
        'next_wake': 45,
      },
    ),
    ('visit', {'say': '今天拍照了吗？\n我没请客。', 'next': 'go_on'}),
    (
      'visit',
      {
        'text': '说好啦',
        'act': {'kind': 'promise', 'after': 60},
      },
    ),
    (
      'game',
      {
        'action': 'play',
        'cards': [4, 5, 6],
        'say': '',
        'flags': {'choice': 1},
      },
    ),
    ('game', {'action': 'open', 'feeling': '放松', 'vote': 5}),
    ('activity', {'answer': '想去看海', 'feeling': '开心'}),
    (
      'agency',
      {
        'world': {'do': 'door_step', 'run': 'r1', 'choice': 'A'},
        'phone': _dm,
      },
    ),
    (
      'agency',
      {
        'plan': {
          'hours': 2,
          'doing': '做点手工',
          'steps': [
            {'do': 'visit', 'target': 'f_one'},
          ],
        },
      },
    ),
    (
      'agency',
      {
        'world': {'do': 'fx_buy', 'yuan': 1},
        'phone': [_dm],
      },
    ),
    (
      'agency',
      {
        'wake': {'choice': 'keep'},
        'phone': _dm,
      },
    ),
    (
      'agency',
      {
        'wake': {'choice': 'say', 'say': '我来了。'},
      },
    ),
  ]) {
    test('opaque $kind answer survives without normalization: $raw', () {
      expect(_check(raw, kind: kind).payload, same(raw));
    });
  }

  for (final yes in [true, false]) {
    test(
      'wake event $yes keeps ordinary meeting, authoritative bill applies only on acceptance',
      () {
        final wake = {
          'choice': 'answer',
          'answer': {'ref': 'r1', 'yes': yes},
        };
        final draft = {'wake': wake, 'phone': _dm};
        final event = {
          'kind': 'meet',
          'what': '一起拍照',
          'where': '镜湖',
          'ref': 'r1',
        };
        _Fields packet(_Fields event) => {
          'isle': {
            'ask': {
              'events': [event],
            },
          },
        };
        expect(
          _check(draft, packet: packet(event), profile: _none).payload,
          same(draft),
        );
        final limited = _check(
          draft,
          packet: packet({...event, 'coin': 1}),
          profile: _none,
        );
        expect(limited.payload, same(draft));
        expect(limited.charge?['coin'], yes ? '1' : null);
      },
    );
  }

  for (final op in const [
    {'do': 'treat_self', 'shop': 's_12345678', 'item': '拿铁'},
    {'do': 'arcade', 'machine': 'claw', 'tries': 2},
    {'do': 'sign_up', 'activity_id': 'a_42'},
    {'do': 'door_join', 'id': 'd_42'},
    {'do': 'craft', 'go': '手作间', 'activity': '陶艺'},
    {'do': 'harvest', 'go': '手作间', 'run_id': 'r1'},
    {'do': 'shop_sample', 'shop': 's_12345678', 'item': '曲奇'},
    {'do': 'fly_kite', 'target': 'f1', 'new_field': 12},
  ]) {
    test(
      'ordinary activity may have a free, paid, mismatched or absent quote: $op',
      () {
        final model = {...op, 'price_coin': 0, 'free': true};
        final draft = {'world': model, 'phone': _dm};
        final unpriced = _check(draft);
        expect(unpriced.payload, same(draft));
        expect(unpriced.charge?['kind'], 'open');
        _Fields quoted(_Fields changes) => {
          'isle': {
            'ask': {
              'options': [
                {'world': op, ...changes},
              ],
            },
          },
        };
        final paid = _check(draft, packet: quoted({'price_coin': '3.4'}));
        expect(paid.charge?['coin'], '3.4');
        final disabled = _check(
          draft,
          packet: quoted({'price_coin': '3.4'}),
          profile: _none,
        );
        expect(disabled.payload, same(draft));
        expect(disabled.charge, paid.charge);
        final free = _check(
          draft,
          packet: quoted({'free': true}),
          profile: _none,
        );
        expect(free.payload, same(draft));
        final mismatch = _check(
          draft,
          packet: quoted({
            'world': {...op, 'id': 'other'},
            'free': true,
          }),
          profile: _none,
        );
        expect(mismatch.payload, same(draft));
        expect(mismatch.reasons, isEmpty);
        if (const {'arcade', 'treat_self'}.contains(op['do'])) {
          expect(mismatch.charge?['kind'], 'open');
        } else {
          expect(mismatch.charge?['receiptOnly'], isTrue);
        }
      },
    );
  }
  for (final op in [
    {'do': 'walk', 'to': '镜湖'},
    {'do': 'job', 'job_id': 'j_42'},
    {'do': 'work', 'id': 'w9'},
    {
      'do': 'reply',
      'q': 'q1',
      'value': {'text': '请少放些糖'},
    },
    {'do': 'door_step', 'run': 'r1', 'choice': 'B'},
  ]) {
    test('free navigation/work/playing turn remains available: $op', () {
      final draft = {'world': op};
      expect(_check(draft, profile: _none).payload, same(draft));
    });
  }
  for (final what in [
    '店主推荐的面',
    '翻一本摄影集',
    '喝一杯奶茶（2鲸币）',
    '用2鲸币喝奶茶',
    '参观摄影展',
    '看《买地》',
  ]) {
    test('quoted topic does not imply a purchase type or price: $what', () {
      final draft = {
        'plan': {
          'stops': [
            {..._meal, 'what': what},
          ],
        },
      };
      final result = _check(draft);
      expect(result.payload, same(draft));
      expect(result.charge?['kind'], 'open');
      expect(result.media, isEmpty);
    });
  }
  for (final wake in [true, false]) {
    test(
      'multiple stops keep order and opaque metadata under partial funding, wake=$wake',
      () {
        const stops = [_bread, _meal, _look, _bread];
        final draftPlan = {'stops': stops, 'doing': '散步', 'continuation': 't1'};
        final packet = {
          'isle': {
            'ask': {
              'offers': [
                {..._bread, 'coin': 1},
                {..._meal, 'coin': 3},
              ],
            },
          },
        };
        _Fields draft(Map p) => wake
            ? {
                'wake': {'choice': 'plan', 'plan': p},
              }
            : {'plan': p};
        final request = draft(draftPlan);
        final result = _check(
          request,
          profile: {'coinLeft': 2},
          packet: packet,
        );
        expect(result.payload, same(request));
        expect(result.charge?['coin'], '5');
        expect(result.charge?['parts'], hasLength(3));
        expect(
          _check(request, profile: _none, packet: packet).payload,
          same(request),
        );
      },
    );
  }
  test(
    'official shop frames may be nested, dedicated or batched; customer chat is never a quote',
    () {
      const reply = {'do': 'reply', ..._guest};
      const wrapper = {'world': reply, 'price_coin': 2};
      for (final packet in [
        _context({
          '等你回': [wrapper],
        }),
        _context(wrapper, '【等你回】'),
        _context({
          '等你回': [
            {
              'world': {
                'do': 'replies',
                'replies': [
                  {..._guest, 'price_coin': 2},
                ],
              },
            },
          ],
        }),
      ]) {
        final accepted = _check({'world': reply}, packet: packet);
        expect(accepted.charge?['coin'], '2');
      }
      final text = _context(wrapper, '店里留言：【等你回】');
      expect(_check({'world': reply}, packet: text).charge?['kind'], 'open');
    },
  );

  for (final (kind, item, section, label, price, expected)
      in <(String, _Fields, String, String, Object, String)>[
        ('gift', {'item': '一束小花', 'words': '谢谢'}, '送礼', '一束小花', '0.12', '0.12'),
        ('trip', {'place': 'pier', 'with': 'f1'}, '出游', 'pier', '0.05', '0.1'),
        (
          'trip',
          {'place': 'pier', 'with': 'f1'},
          '出游',
          'pier',
          {'price_coin': 12},
          '24',
        ),
        (
          'trip',
          {'place': 'pier', 'with': 'f1'},
          '出游',
          'pier',
          {'total_coin': 12},
          '12',
        ),
        (
          'party',
          {
            'venue': 'sweet',
            'guests': ['f1', 'f2'],
          },
          '组局',
          'sweet',
          '0.02',
          '0.02',
        ),
        ('paper_note', {'size': '一行', 'kind': '祝福'}, '心意', '一行', '0.10', '0.1'),
        ('paper_note', {'size': '加框', 'kind': '祝福'}, '心意', '加框', '0.30', '0.3'),
        (
          'paper_note',
          {'size': '头条心意', 'kind': '祝福'},
          '心意',
          '头条心意',
          '1.00',
          '1',
        ),
      ]) {
    test('per-ticket versus total social pricing: $kind $label $price', () {
      final draft = {kind: item, 'phone': _dm};
      final packet = _context({
        '社交': {
          section: {label: price},
        },
      });
      final result = _check(draft, packet: packet);
      expect(result.charge?[price is Map ? 'coin' : 'yuan'], expected);
      expect(
        _check(draft, packet: packet, profile: _none).payload,
        same(draft),
      );
    });
  }
  test(
    'a visit drinks menu, price supplied by the model and independent greeting',
    () {
      const act = {'kind': 'cafe', 'shop': 'cafe', 'item': '拿铁', 'price': 0};
      final packet = _context({
        '能花的': {
          '请客': {
            'cafe': {'拿铁': '0.02'},
          },
        },
      }, '【材料】');
      final draft = {'act': act, 'say': '很高兴见到你。'};
      expect(
        _check(draft, kind: 'visit', packet: packet).charge?['yuan'],
        '0.02',
      );
      expect(
        _check(draft, kind: 'visit', packet: packet, profile: _none).payload,
        same(draft),
      );
    },
  );
  for (final treat in [true, false]) {
    test('per-seat fees have an explicit unit, treat=$treat', () {
      final packet = {
        'offers': [
          {'kind': 'invite', 'game': 'mj', 'seat_fee': 3, 'unit': '鲸币'},
        ],
      };
      final draft = {
        'act': {'kind': 'invite', 'game': 'mj', 'treat': treat},
      };
      expect(
        _check(draft, kind: 'visit', packet: packet).charge?['coin'],
        treat ? '6' : '3',
      );
    });
  }
  for (final op in [
    'shop_open',
    'shop_loan',
    'shop_serve',
    'shop_avatar',
    'borrow',
    'buy_land',
    'romance',
  ]) {
    test(
      'known boundary $op cannot be waived by a free offer; retain independent DM',
      () {
        final world = {'do': op, 'id': 'a'};
        final packet = {
          'offers': [
            {...world, 'free': true},
          ],
        };
        final result = _check({'world': world, 'phone': _dm}, packet: packet);
        expect(result.payload, {'phone': _dm});
        expect(result.reasons, hasLength(1));
      },
    );
  }

  // +569/+571/+573/+578. Sender evidence and target resolution live in
  // tools/fishbowl/contacts.test.mjs. These tests start with a resolved ID.
  for (final channel in ['小手机', '鲸遇', '私信']) {
    for (final kind in ['agency', 'jingyu']) {
      test(
        'DM, RSVP, cancel and plan remain separate across $channel in $kind',
        () {
          const accept = {
            'to': 'f_one',
            'answer': {'meet_id': 'm1', 'yes': true},
          };
          const cancel = {'to': 'f_one', 'cancel_meet': 'm2'};
          const draft = {
            'phone': [_dm, accept, cancel],
            'plan': {
              'stops': [_look],
            },
          };
          final packet = _context({
            channel: {
              '新消息': [
                {
                  'from': {'fish_id': 'f_one', '名字': '云朵'},
                },
              ],
            },
          });
          final result = _check(
            draft,
            kind: kind,
            packet: packet,
            profile: _none,
          );
          expect(result.payload, same(draft));
          expect(result.charge, isNull);
        },
      );
    }
  }
  for (final time in const [
    {'in_hours': 0.5},
    {'in_hours': 1.25},
    {'in_hours': 48},
    {'at': '00:05'},
  ]) {
    test('direct DSH meeting preserves fractional and clock fields $time', () {
      final body = {
        ..._dm,
        'meet': {'place': '码头', 'what': '散步', ...time},
      };
      final args = {'do': 'phone', ...body};
      final call = IslandPolicy.evaluate(
        'tool',
        'fishbowl_town_friends',
        args,
        profile: _none,
      );
      expect(call.payload, same(args));
      final wire = IslandPolicy.evaluate('wire', 'phone', body, profile: _none);
      expect(wire.payload, same(body));
      expect(wire.charge, isNull);
    });
  }

  test(
    'an ordinary refusal and the actual recipient are not changed by other inbox contents',
    () {
      const decline = {
        'to': 'f_one',
        'answer': {'meet_id': 'm1', 'yes': false},
        'text': '只做朋友，谢谢邀请。',
      };
      const draft = {
        'phone': [decline, _dm],
      };
      final packet = _context({
        '小手机': {
          '约你见面': [
            {
              'from': {'fish_id': 'f_one'},
              'meet_id': 'm1',
              'what': '约会',
            },
          ],
        },
      });
      expect(
        _check(draft, packet: packet, profile: _none).payload,
        same(draft),
      );
    },
  );
  for (final read in const [
    {'topic': '样子', 'spot': 'B-0421'},
    {'topic': '统计', 'panel': '我的店'},
    {'topic': '价', 'good': 'milk'},
  ]) {
    test(
      'appearance, statistics and price filters stay in the official POST read $read',
      () {
        final envelope = {'read': read};
        final result = IslandPolicy.evaluate(
          'wire',
          'isle/look',
          envelope,
          profile: _none,
          context: {'method': 'POST'},
        );
        expect(result.payload, same(envelope));
        expect(result.write, isFalse);
        expect(result.charge, isNull);
      },
    );
  }
}
