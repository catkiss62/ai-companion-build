import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_turn_policy.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, Object?>? _answer(
  Map scene,
  Map model, {
  String kind = 'jingyu',
  bool label = false,
}) {
  return IslandTurnPolicy.bounded({
    'kind': kind,
    'packet': {
      'game': kind,
      'purpose': kind,
      'messages': [
        {'role': 'system', 'content': '鲸遇'},
        {'role': 'user', 'content': (label ? '【情况】' : '') + jsonEncode(scene)},
      ],
      'reply': {'format': 'json', 'max_chars': 1200},
    },
  }, model);
}

void main() {
  const reply = {'to': 'f_one', 'text': '下次一起去呀。'};
  const like = {'do': 'like', 'post': 'p1'};
  const hello = {'do': 'hi', 'to': '丶露露', 'text': '你好呀。'};
  const answers = {
    'jy': [like, hello],
    'phone': [reply],
  };
  const rows = {
    'DSH': {
      'from': {'fish_id': 'f_one', '名字': '蓝蓝'},
      'text': '来听书吗？',
    },
    'AstrBot': {
      'from': '蓝蓝',
      'name': '蓝蓝',
      'fish_id': 'f_one',
      'text': '来听书吗？',
    },
  };

  for (final shape in rows.entries) {
    for (final nested in [true, false]) {
      test('${shape.key} message and feed survive nested=$nested', () {
        final feed = {
          '动态': [
            {'post': 'p1', 'text': '朋友的近况'},
          ],
          '消息': [shape.value],
          '招呼': [
            {'名字': '丶露露'},
          ],
        };
        expect(
          _answer(nested ? {'鲸遇': feed} : feed, answers, label: nested),
          answers,
        );
      });
    }
  }

  test(
    'Single jy proposals still require a known target and a free action',
    () {
      final scene = {
        '招呼': ['丶露露'],
      };
      expect(_answer(scene, {'jy': hello}), {
        'jy': [hello],
      });
      expect(_answer(scene, {'jy': like}), isEmpty);
      expect(
        _answer(scene, {
          'jy': {'do': 'post', 'photo': 'new', 'text': '今天的照片'},
        }),
        isEmpty,
      );
    },
  );

  test('Message contents and display names are not IDs', () {
    final feed = {
      '消息': [
        {'from': 'f_one', 'text': 'f_one', 'to': 'f_one'},
        {
          'from': {'fish_id': 'f_two'},
          'fish_id': 'f_one',
        },
        {'fish_id': 'f_other', 'text': 'f_one'},
      ],
      '动态': [
        {'post': 'p2', 'text': 'p1', 'name': 'p1'},
      ],
      '招呼': [
        {'名字': '露露', 'text': '丶露露'},
      ],
    };
    expect(_answer(feed, answers), isEmpty);
  });

  test(
    'A non-social turn cannot use an unrelated flat message as a contact',
    () {
      final result = _answer(
        {
          '消息': [rows['DSH']],
        },
        answers,
        kind: 'agency',
      );
      expect(result, {'action': 'none'});
    },
  );
}
