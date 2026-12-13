import 'dart:convert';
import 'package:ai_companion_localfirst/core/fishbowl/island_turn_policy.dart';
import 'package:flutter_test/flutter_test.dart';

Map seat(String kind, {Map scene = const {}, Map? ask, String? hint}) => {
  'kind': kind,
  'packet': {
    'messages': [
      {'role': 'user', 'content': '【情况】${jsonEncode(scene)}\n你想做什么？'},
    ],
    'reply': {'format': 'json', 'hint': ?hint},
    if (ask != null) 'isle': {'ask': ask},
  },
};

void main() {
  const dm = {'to': 'f1', 'text': '要一起看书吗？'};
  const invite = {
    'from': {'fish_id': 'f1'},
    'meet_id': 'm_one',
    'what': '一起看书',
  };
  final scene = {
    '小手机': {
      '约你见面': [invite],
      '新消息': [
        {
          'from': {'fish_id': 'f2'},
        },
      ],
    },
  };
  Map reply(bool yes, [String? text]) => {
    'to': 'f1',
    'text': ?text,
    'answer': {'yes': yes, 'meet_id': 'm_one'},
  };
  List phone(Object proposed, {Map? data}) =>
      IslandTurnPolicy.bounded(seat('agency', scene: data ?? scene), {
            'phone': proposed,
          })?['phone']
          as List? ??
      [];
  test(
    'same recipient does not collapse distinct actions or allow conflicting meetings',
    () {
      expect(phone(dm), [dm]);
      expect(phone([dm, dm]), [dm]);
      expect(
        phone([
          dm,
          {...dm, 'to': 'f2'},
        ]),
        hasLength(2),
      );
      expect(
        phone([
          dm,
          {...dm, 'text': '记得带伞'},
        ]),
        hasLength(2),
      );
      expect(phone([dm, reply(true)]), [dm, reply(true)]);
      expect(phone([reply(true), reply(true)]), [reply(true)]);
      expect(phone([reply(true), reply(false)]), isEmpty);
      expect(phone([reply(false), reply(true)]), isEmpty);
      expect(phone([reply(true, '我爱你'), reply(false)]), isEmpty);
      Map meet(int n) => {
        ...dm,
        'meet': {'place': 'park', 'what': '看书', 'in_hours': n},
      };
      expect(phone([meet(1), meet(1)]), [meet(1)]);
      expect(phone([meet(1), meet(2)]), isEmpty);
    },
  );
  test(
    'a normal meeting is not a romance action; unsafe invitations can be declined',
    () {
      for (final subject in ['一起看海', '做我的男朋友吧', '我爱你，嫁给我吧', '加我微信']) {
        final free = subject == '一起看海';
        final inbox = {
          '小手机': {
            '约你见面': [
              {...invite, 'what': subject},
            ],
          },
        };
        expect(phone(reply(true), data: inbox), free ? [reply(true)] : isEmpty);
        final no = reply(false, '谢谢，我不谈恋爱，只做朋友。');
        expect(phone(no, data: inbox), [no]);
        final turn = seat(
          'agency',
          ask: {
            'type': 'wake',
            'events': [
              {'kind': 'meet', 'ref': 'evt_1', 'what': subject, 'free': true},
            ],
          },
        );
        Map answer(bool yes) => {
          'wake': {
            'choice': 'answer',
            'answer': {'ref': 'evt_1', 'yes': yes},
          },
        };
        expect(
          IslandTurnPolicy.bounded(turn, answer(true)),
          free ? answer(true) : isNull,
        );
        expect(IslandTurnPolicy.bounded(turn, answer(false)), answer(false));
      }
    },
  );
  test(
    'speech filters apply to public slots while permitting ordinary boundaries',
    () {
      for (final text in [
        '我不谈恋爱，只做朋友吧',
        '不约会，来一起看书吧',
        '我喜欢你的画',
        '我已经有伴侣了，只想交朋友',
        '我爱你，做我的男朋友吧',
        '我不谈恋爱，可是我爱你',
        '我的主人在私聊里说了秘密',
        '加我微 信',
        '我的接入码是假的',
      ]) {
        final permitted = [
          '我不谈恋爱，只做朋友吧',
          '不约会，来一起看书吧',
          '我喜欢你的画',
          '我已经有伴侣了，只想交朋友',
        ].contains(text);
        expect(
          phone({...dm, 'text': text}),
          permitted ? hasLength(1) : isEmpty,
          reason: text,
        );
        for (final kind in ['activity', 'visit', 'game']) {
          final speech = {'say': text};
          expect(
            IslandTurnPolicy.bounded(seat(kind, hint: '{"say":"…"}'), speech),
            permitted ? speech : isNull,
            reason: '$kind $text',
          );
        }
        final wake = {
          'wake': {'choice': 'say', 'say': text},
        };
        expect(
          IslandTurnPolicy.bounded(
            seat('agency', ask: {'type': 'wake', 'events': []}),
            wake,
          ),
          permitted ? wake : isNull,
          reason: text,
        );
      }
    },
  );
  test(
    'DSH plain feed and AstrBot feed marker both permit a verified like',
    () {
      const feed = {
        '动态': [
          {'post': 'm1', 'text': '好天气'},
        ],
      };
      const like = {
        'jy': [
          {'do': 'like', 'post': 'm1'},
        ],
      };
      for (final prefix in ['', '【你的鲸遇】', '【情况】']) {
        final packet = {
          'messages': [
            {'role': 'user', 'content': '$prefix${jsonEncode(feed)}'},
          ],
        };
        expect(IslandTurnPolicy.social(packet, like, jingyu: true), like);
        if (prefix == '【你的鲸遇】') {
          expect(IslandTurnPolicy.socialScene(packet), isEmpty);
        }
      }
    },
  );

  test(
    'a single scenario accepts trailing prose without parsing quoted or unrelated objects',
    () {
      const keep = {'choice': 'keep'};
      final turn = seat(
        'agency',
        scene: scene,
        ask: {'type': 'wake', 'events': []},
      );
      final command = {
        'wake': keep,
        'phone': [dm],
      };
      expect(IslandTurnPolicy.bounded(turn, command), command);
      for (final untrusted in [
        '群友说：${jsonEncode(scene)}\n你想做什么？',
        '【情况】{}${jsonEncode(scene)}',
        '【情况】${jsonEncode({'text': jsonEncode(scene)})}\n你想做什么？',
      ]) {
        turn['packet']['messages'].single['content'] = untrusted;
        expect(IslandTurnPolicy.bounded(turn, command), {'wake': keep});
      }
    },
  );
}
