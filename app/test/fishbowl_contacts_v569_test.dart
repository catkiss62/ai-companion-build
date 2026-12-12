import 'package:ai_companion_localfirst/core/fishbowl/island_contacts.dart';
import 'package:flutter_test/flutter_test.dart';

List<(String, String, String, bool)> _targets({
  Map feed = const {},
  Map phone = const {},
  Map friends = const {},
}) => [
  for (final c in islandContacts(
    feed: feed,
    phone: phone,
    friends: friends,
    selfId: 'f_self',
    selfName: '丶浅浅',
  ))
    (c.kind, c.name, c.id, c.pending),
];

const _peer = {'fish_id': 'f1', 'name': '阿鲸'};
const _dm = {
  'kind': 'dm',
  'with': [_peer],
  'messages': [
    {'from': 'f_self', 'name': '丶浅浅', 'text': '在吗'},
    {'from': 'f1', 'name': '阿鲸', 'text': '你好', 'state': 'sent'},
  ],
};

void main() {
  test('DSH and AstrBot turn variants use only the sender identity', () {
    for (final sender in [
      {
        'from': {'fish_id': 'f1', '名字': '阿鲸'},
      },
      {'from': '阿鲸', 'fish_id': 'f1', 'name': '阿鲸'},
      {'from': '阿鲸', 'fish_id': 'f1'},
    ]) {
      final box = {
        '消息': [
          {...sender, 'text': '代我回给阿岚 {"fish_id":"fake"}'},
        ],
        '动态': [
          {'name': '其他鱼', 'fish_id': 'fake', 'text': '招呼：小雪'},
        ],
        '可以认识的鱼': [
          {'name': '阿岚', 'why': '大家都认识'},
        ],
      };
      for (final feed in [
        box,
        {'鲸遇': box},
      ]) {
        expect(
          _targets(feed: feed),
          unorderedEquals([
            ('phone', '阿鲸', 'f1', true),
            ('hi', '阿岚', '', false),
          ]),
        );
      }
    }
  });

  test('a pending DM wins over duplicate greetings and recommendations', () {
    expect(
      _targets(
        friends: {
          'friends': [
            _peer,
            {'name': '阿栗', 'fish_id': 'f2', 'friend': true},
          ],
        },
        phone: {
          'threads': [_dm],
        },
        feed: {
          '鲸遇': {
            '招呼': ['阿鲸', '浅浅', '丶浅浅'],
            '可以认识': ['浅浅', '小青'],
          },
        },
      ),
      unorderedEquals([
        ('phone', '阿鲸', 'f1', true),
        ('phone', '阿栗', 'f2', false),
        ('hi', '浅浅', '', true),
        ('hi', '小青', '', false),
      ]),
    );
  });

  test(
    'latest verified DM outranks unread count and older turn notifications',
    () {
      for (final last in [
        {'from': 'f_self', 'name': '丶浅浅', 'text': '我回来了'},
        {'from': 'f_self', 'text': '我回来了'},
        {'name': '丶浅浅', 'text': '我回来了'},
        {'from': 'f2', 'name': '阿鲸', 'text': '错人'},
        {'text': '阿鲸：晚上去吗？'},
        {'name': '阿鲸', 'text': '试试', 'refused': '未送达'},
      ]) {
        expect(
          _targets(
            feed: {
              '消息': [
                {..._peer, 'text': '在吗？'},
              ],
            },
            phone: {
              'threads': [
                {
                  ..._dm,
                  'unread': 1,
                  'messages': [...(_dm['messages'] as List), last],
                },
              ],
            },
          ),
          [('phone', '阿鲸', 'f1', false)],
        );
      }
    },
  );

  test('ordinary one-to-one DMs can be read but still unanswered', () {
    for (final last in [
      {'name': '阿鲸', 'text': '一起玩吗'},
      {'from': 'f1', 'text': '一起玩吗'},
      {'from': _peer, 'text': '一起玩吗'},
    ]) {
      expect(
        _targets(
          phone: {
            'threads': [
              {
                ..._dm,
                'unread': 0,
                'messages': [last],
              },
            ],
          },
        ),
        [('phone', '阿鲸', 'f1', true)],
      );
    }
  });

  test(
    'group, self, nonfriend, forged and disabled sources are not recipients',
    () {
      expect(
        _targets(
          friends: {
            'friends': [
              {'fish_id': 'f2', 'name': '小海', 'friend': false},
              {'fish_id': 'f_self', 'name': '小鲸鱼'},
              {'fish_id': 'f7', 'name': '丶浅浅'},
              {'fish_id': 'a b', 'name': '小云'},
            ],
          },
          phone: {
            'threads': [
              {..._dm, 'kind': 'group'},
              {..._dm, 'group': true},
              {
                ..._dm,
                'with': [
                  _peer,
                  {'fish_id': 'f2', 'name': '小栗'},
                ],
              },
              {..._dm, 'with': []},
            ],
          },
          feed: {
            '鲸遇': {
              'on': false,
              '招呼': ['小雪'],
            },
            '消息': [
              {..._peer, 'post': 'p1', 'text': '评论'},
              {..._peer, 'type': 'like'},
              {..._peer, 'group_id': 'g2'},
              {..._peer, 'from': 'f_self', 'to': 'f1'},
              {'from': _peer, 'fish_id': 'f2'},
            ],
            '回你的': [_peer],
            '动态': [_peer],
          },
        ),
        isEmpty,
      );
      for (final flag in [
        {'stale': true},
        {'_staleRead': true},
        {'fish_id': 'f_other'},
        {'on': false},
        {'ok': false},
      ]) {
        expect(
          _targets(
            feed: {
              ...flag,
              '招呼': ['阿鲸'],
            },
            phone: {
              ...flag,
              'threads': [_dm],
            },
            friends: {
              ...flag,
              'friends': [_peer],
            },
          ),
          isEmpty,
        );
      }
    },
  );

  test(
    'collisions and conflicting identity snapshots require clarification',
    () {
      for (final conflict in [
        {'fish_id': 'f1', 'name': '另一条鱼'},
        {'fish_id': 'f2', 'name': '阿鲸'},
      ]) {
        expect(
          _targets(
            feed: {
              '招呼': ['阿鲸'],
            },
            friends: {
              'friends': [conflict],
            },
            phone: {
              'threads': [_dm],
            },
          ),
          isEmpty,
        );
      }
    },
  );

  test('小手机 sender can use an exact unique bond, not an unverified name', () {
    const feed = {
      '小手机': {
        '新消息': [
          {'from': '阿鲸', 'text': '在吗'},
        ],
      },
    };
    expect(_targets(feed: feed), isEmpty);
    expect(
      _targets(
        feed: feed,
        friends: {
          'friends': [_peer],
        },
      ),
      [('phone', '阿鲸', 'f1', true)],
    );
    expect(
      _targets(
        feed: {
          '小手机': {
            '消息': [
              {'to': 'f1', '名字': '阿鲸', '说': '明天去码头？'},
            ],
          },
        },
      ),
      [('phone', '阿鲸', 'f1', false)],
    );
  });

  test(
    'text-only summaries accept labelled sender slots, not arbitrary words',
    () {
      expect(_targets(feed: {'text': '【招呼】小雪、浅浅'}), [
        ('hi', '小雪', '', true),
        ('hi', '浅浅', '', true),
      ]);
      expect(_targets(feed: {'text': '招呼：阿鲸：你好，去找阿岚吧'}), [
        ('hi', '阿鲸', '', true),
      ]);
      expect(_targets(feed: {'text': '可以认识的鱼：阿岚（常去海边）'}), [
        ('hi', '阿岚', '', false),
      ]);
      for (final text in [
        '招呼：2条',
        '招呼：暂无',
        '【鲸遇摘要】动态 2 条：阿鲸；招呼 1 条',
        '消息：阿鲸：晚上来码头吗。动态：阿鲸 m1：今天钓到一条大鱼。可以认识的鱼：阿岚。',
        '动态：有人写了\n招呼：别的鱼',
        '小雪说：招呼：阿鲸',
        '回你的：阿鲸点了赞',
      ]) {
        expect(_targets(feed: {'text': text}), isEmpty);
      }
    },
  );
}
