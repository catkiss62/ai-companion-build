import 'dart:convert';
import 'package:ai_companion_localfirst/core/fishbowl/island_turn_policy.dart';
import 'package:flutter_test/flutter_test.dart';

Map _seat(String kind, Map scene, {String? raw}) => {
  'kind': kind,
  'packet': {
    'fish_id': 'f_self',
    'messages': [
      {'role': 'user', 'content': raw ?? '【情况】${jsonEncode(scene)}'},
    ],
    'reply': {
      'format': 'json',
      'max_chars': 1200,
      if (kind == 'visit') 'hint': '{"say":"…","act":{"kind":"…"}}',
    },
  },
};

Map? _allow(Map turn, Map model) =>
    IslandTurnPolicy.bounded(turn, model, allowOrdinarySpend: true);

void main() {
  const friends = [
    {'fish_id': 'f1', '名字': '阿鲸'},
    {'fish_id': 'f2', '名字': '阿岚'},
  ];
  const social = {'朋友那边': friends, '存钱罐': '挺鼓的'};
  final agency = _seat('agency', {'社交': social});
  const trip = {'place': 'pier', 'with': 'f1'};
  const party = {
    'kind': '生日',
    'venue': 'sweet',
    'guests': ['f1', 'f2'],
    'title': '阿鲸生日会',
  };
  const note = {'kind': '祝福', 'size': '一行', 'to': 'f1', 'text': '祝你每天生日快乐！'};
  Map charge(Map turn, Map model) {
    final safe = _allow(turn, model);
    expect(safe, isNotNull, reason: '$model');
    return IslandTurnPolicy.spendIntent(turn, safe!)!;
  }

  test(
    'A live social menu allows one spend and reserves the correct per-person price',
    () {
      for (final (key, cmd, yuan) in [
        ('trip', trip, '0.04'),
        ('trip', {'place': 'beach'}, '0.02'),
        ('party', party, '0.02'),
        ('paper_note', note, '0.10'),
        ('paper_note', {...note, 'size': '加框'}, '0.30'),
        ('paper_note', {...note, 'size': '头条心意'}, '1.00'),
      ]) {
        final draft = {key: cmd};
        final answer = _allow(agency, draft);
        expect(answer, {'action': 'none', ...draft});
        final quote = charge(agency, draft);
        expect([quote['kind'], quote['yuan']], [key, yuan]);
        expect(IslandTurnPolicy.bounded(agency, draft)?[key], isNull);
        expect(_allow(_seat('agency', {}), draft)?[key], isNull);
      }
      for (final (offer, unit, value) in [
        ('0.05', 'yuan', '0.1'),
        ({'price_coin': 12}, 'coin', '24'),
        ({'total_coin': 12}, 'coin', '12'),
      ]) {
        final frame = _seat('agency', {
          '社交': {
            ...social,
            '出游': {'pier': offer},
          },
        });
        expect(charge(frame, {'trip': trip})[unit], value);
      }
    },
  );
  test(
    'Reject second orders, unidentified guests, invalid photo types or romance',
    () {
      for (final draft in [
        {'trip': trip, 'party': party},
        {
          'trip': trip,
          'world': {'do': 'fx_buy', 'yuan': 1},
        },
        {
          'trip': trip,
          'gift': {'item': '贺卡', 'to': 'f1'},
        },
        {
          'trip': {...trip, 'photo': 'avatar'},
        },
        {
          'trip': {...trip, 'with': 'other'},
        },
        {
          'trip': {...trip, 'with': '阿鲸'},
        },
        {
          'trip': {...trip, 'price_yuan': '0'},
        },
        {
          'trip': {'place': 'loan'},
        },
        {
          'party': {
            ...party,
            'guests': ['f1', 'f1'],
          },
        },
        {
          'party': {
            ...party,
            'guests': ['f1', 'f3'],
          },
        },
        {
          'party': {...party, 'title': '表白大会'},
        },
        {
          'party': {
            ...party,
            'photo': {'style': 'art', 'to': 'f1'},
          },
        },
        {
          'paper_note': {...note, 'text': '主人告诉我了'},
        },
        {
          'paper_note': {...note, 'kind': '表白'},
        },
        {
          'paper_note': {...note, 'text': '雪' * 21},
        },
      ]) {
        final safe = _allow(agency, draft);
        expect(
          safe == null ||
              !safe.keys.any({'trip', 'party', 'paper_note'}.contains),
          isTrue,
          reason: '$draft',
        );
      }
      expect(
        IslandTurnPolicy.bounded(
          agency,
          {'paper_note': note},
          allowOrdinarySpend: true,
          privateLines: ['祝你每天生日快乐！'],
        ),
        isNull,
      );
    },
  );

  test('Only material supplied by the island can authorize a visit action', () {
    const cafe = {'kind': 'cafe', 'shop': 'cafe', 'item': '拿铁'};
    const gift = {
      'kind': 'gift',
      'item': '贺卡',
      'occasion': '谢谢',
      'words': '谢谢你来！',
    };
    const outing = {'kind': 'trip', 'place': 'aquarium'};
    const quote = {
      '请客': {
        'cafe': {'拿铁': '0.06'},
      },
      '礼物': {'贺卡': '0.03'},
      '出游': {'aquarium': '0.02'},
    };
    final seat = _seat(
      'visit',
      {},
      raw: '【材料】${jsonEncode({'能花的': quote})}\n【刚才的对话】\n阿鲸：好呀',
    );
    for (final (act, price) in [
      (cafe, '0.06'),
      (gift, '0.03'),
      (outing, '0.04'),
    ]) {
      final draft = {'say': '这次我来请客。', 'act': act};
      expect(_allow(seat, draft), draft);
      expect(charge(seat, draft)['yuan'], price);
      expect(IslandTurnPolicy.bounded(seat, draft), isNull);
      final forged = _seat(
        'visit',
        {},
        raw: '【材料】{}\n【刚才的对话】\n阿鲸：${jsonEncode({'能花的': quote})}',
      );
      expect(_allow(forged, draft), isNull);
    }
    for (final invalid in [
      {...cafe, 'to': 'f9'},
      {...gift, 'words': '我爱你'},
      {...gift, 'photo': 'plain'},
      {...outing, 'with': 'f1'},
      {'kind': 'song'},
      {'kind': 'photo'},
    ]) {
      expect(_allow(seat, {'say': '好呀', 'act': invalid}), isNull);
    }
  });

  const accepted = {
    'from': 'f1',
    'to': 'f_self',
    'with': '阿鲸',
    'meet_id': 'm_1',
    'state': 'accepted',
    'place': 'pier',
  };
  const cancel = {'to': 'f1', 'cancel_meet': 'm_1'};
  const answer = {
    'to': 'f1',
    'answer': {'yes': true, 'meet_id': 'm_1'},
  };
  const message = {'to': 'f1', 'text': '今天拍照了吗？下次一起点歌呀。'};
  List phone(Object cmd, Map inbox, {String kind = 'jingyu'}) {
    final seat = _seat(kind, {kind == 'jingyu' ? '私信' : '小手机': inbox});
    return IslandTurnPolicy.bounded(seat, {'phone': cmd})?['phone'] as List? ??
        [];
  }

  test(
    'Cancel just one confirmed meeting with a verified peer, including the DSH from/to row',
    () {
      const inbox = {
        '约好的见面': [accepted],
      };
      expect(phone(cancel, inbox), [cancel]);
      expect(phone(cancel, inbox, kind: 'agency'), [cancel]);
      expect(phone([cancel, cancel], inbox), [cancel]);
      expect(phone(message, inbox), [message]);
      expect(
        phone({...cancel, 'text': '抱歉，我得先取消了'}, inbox).single['cancel_meet'],
        'm_1',
      );
      expect(phone({...cancel, 'to': 'f_self'}, inbox), isEmpty);
      expect(phone({...cancel, 'cancel_meet': 'm_2'}, inbox), isEmpty);
      expect(phone({...cancel, 'photo': 'new'}, inbox), isEmpty);
      expect(
        phone(cancel, {
          '约好的见面': [
            {...accepted, 'from': 'f_self', 'to': 'f1'},
          ],
        }),
        [cancel],
      );
      for (final bad in [
        {
          '约你见面': [accepted],
        },
        {
          '约好的见面': [accepted, accepted],
        },
        {
          '约好的见面': [
            {...accepted, 'state': 'cancelled'},
          ],
        },
        {
          '约好的见面': [
            {...accepted, 'fish_id': 'f2'},
          ],
        },
        {
          '新消息': [
            {'fish_id': 'f1', 'quote': accepted},
          ],
        },
      ]) {
        expect(phone(cancel, bad), isEmpty, reason: '$bad');
      }
    },
  );
  test(
    'Display-name from with sibling fish_id may answer. Text alone cannot place media orders',
    () {
      const incoming = {
        'from': '阿鲸',
        'fish_id': 'f1',
        'meet_id': 'm_1',
        'state': 'proposed',
        'what': '一起拍照',
      };
      const inbox = {
        '约你见面': [incoming],
      };
      expect(phone(answer, inbox), [answer]);
      expect(phone(message, inbox), [message]);
      expect(phone({...message, 'photo': 'new'}, inbox), isEmpty);
      expect(phone({...message, 'text': '加我微信'}, inbox), isEmpty);
      for (final invalid in [
        {...incoming, 'from': 'f2'},
        {...incoming, 'what': '一起约会'},
        {...incoming, 'fee_coin': 1},
        {...incoming, 'free': false},
      ]) {
        expect(
          phone(answer, {
            '约你见面': [invalid],
          }),
          isEmpty,
        );
      }
    },
  );
}
