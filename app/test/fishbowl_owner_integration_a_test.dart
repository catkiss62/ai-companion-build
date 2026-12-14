import 'package:ai_companion_localfirst/core/agent/dsh_owner.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_nickname.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_photo_library.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'fishbowl_dsh_chat_test.dart' show IslandFixture, phone;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const name = '秋天的雨';
  const context = ['用户：鱼缸岛今天过得怎么样？', '小鲸鱼：刚刚回到广场。'];
  const body = '你说的“旧书铺”在哪？  我在等你。🐟';
  const people = [
    {
      'kind': 'photo',
      'with': [
        {'name': '秋天的雨点'},
      ],
    },
    {
      'kind': 'photo',
      'with': [
        {'name': name},
      ],
    },
  ];

  for (final form in [
    name,
    for (final q in islandNameQuotes.entries) q.key + name + q.value,
  ]) {
    test('one name for encounter, DM, meeting, album and memory ($form)', () {
      final ask = DshOwner.parse('你遇到$form了吧');
      expect(ask.referenceText, '你遇到秋天的雨了吧');
      expect(ask.direct(context, false), isTrue);
      expect(ask.direct([], false), isFalse);
      expect(islandNameMentions('上次遇到$form了吧'), '上次遇到秋天的雨了吧');
      final owner = DshOwner.parse('鱼缸岛，明天给$form发私信，就说「$body」');
      expect(owner.messages, [(to: name, text: body)]);
      expect(owner.scheduledFor(form)?.day, 1);
      expect(owner.referenceText, isNot(contains('旧书铺')));
      final sent = owner.delivery('fishbowl_town_friends', {
        'do': 'phone',
        'to': form,
        'text': '简写',
      });
      expect(sent?.args, {'do': 'phone', 'to': name, 'text': body});
      expect(sent?.authorized, [body]);
      expect(
        owner.delivery('fishbowl_town_friends', {'do': 'phone', 'to': '秋天'}),
        isNull,
      );
      expect(DshOwner.parse('鱼缸岛，撤回给$form的委托').withdraw?.to, name);
      for (final method in ['app_island_cancel_meet', 'app_island_status']) {
        expect(owner.delivery(method, {'to': form})?.args['to'], name);
      }
      final album = DshOwner.parse('鱼缸岛相册里跟$form一起拍的合影给我看');
      for (final key in ['最新', form]) {
        expect(
          IslandPhotoLibrary.selectExisting(
            people,
            key,
            ownerRequest: album.albumRequest,
          ),
          people[1],
        );
      }
      expect(
        owner.delivery('fishbowl_town_friends', {
          'do': 'photo',
          'names': [form, '「小舟」'],
          'post': body,
        })?.args,
        {
          'do': 'photo',
          'names': [name, '小舟'],
          'post': body,
        },
      );
    });
  }
  test(
    'only full name fields change and raw message punctuation is retained',
    () {
      expect(islandNickname('“云”和“雨”'), '“云”和“雨”');
      expect(islandNickname('“云'), '“云');
      expect(islandNickname("O'Reilly"), "O'Reilly");
      expect(islandNickname('丶浅浅'), '丶浅浅');
      final source = DshOwner.parse('给「小舟」发消息，就说你说的“旧书铺”在哪？');
      expect(source.messages.single.text, '你说的“旧书铺”在哪？');
      expect(source.referenceText, isNot(contains('旧书铺')));
      expect(DshOwner.parse('给“小舟”发私信，就说「明天别发，去游戏厅」').later, isFalse);
      expect(
        DshOwner.argumentsFor('other_plugin', {'to': '「小舟」', 'text': body}),
        {'to': '「小舟」', 'text': body},
      );
    },
  );
  test(
    'island follow-up restores names but breaks at an explicit topic switch',
    () {
      final follow = DshOwner.parse('给她回个消息');
      final recent = ['用户：你手机里的日记写了什么', '用户：刚才在鱼缸岛串门的是「秋天的雨」吧', '小鲸鱼：「对，是她。」'];
      expect(follow.referenceContext(recent).join(), contains(name));
      expect(follow.referenceContext(recent).join(), isNot(contains('日记')));
      expect(
        follow.referenceContext(['用户：你遇到“秋天的雨”了吧', '小鲸鱼：是啊。']).join(),
        contains(name),
      );
      expect(follow.direct(recent, false), isTrue);
      expect(follow.direct(recent, false, anotherDomain: true), isFalse);
      expect(follow.direct([...recent, '用户：说回现实，我要买书'], false), isFalse);
      for (final user in [
        '给我看你手机里的日记',
        '我问的是 QQ 群聊的活动',
        '给我看一下今天的日记',
        '工作模式的进度呢',
        '游戏厅的活动呢',
      ]) {
        final other = DshOwner.parse(user);
        expect(other.direct(recent, false), isFalse, reason: user);
        expect(other.relevant(recent, true), isFalse, reason: user);
        expect(other.referenceContext(recent), isEmpty);
      }
      final relay = DshOwner.parse('给“小舟”发条消息，就说「去游戏厅吧，QQ群的活动开始了」');
      expect(relay.direct(recent, false, anotherDomain: true), isTrue);
      expect(
        follow.referenceContext([...recent, '用户：给“小舟”发消息，就说「今天去游戏厅」']).join(),
        isNot(contains('今天去游戏厅')),
      );
    },
  );
  test('two quoted recipients keep conjunctions within a single name', () {
    final request = DshOwner.parse('给“晴和雨”和「小舟」发私信，就说「一会儿见」');
    expect(request.messages, [
      (to: '晴和雨', text: '一会儿见'),
      (to: '小舟', text: '一会儿见'),
    ]);
    expect(DshOwner.parse('给小舟发私信，说＂没写完').holdMessages, isTrue);
  });
  test(
    'quoted and plain name arguments within the same turn make one exact DM',
    () async {
      final f = IslandFixture();
      await f.open();
      await f.chat('鱼缸岛，给“小舟”发私信，就说「$body」', [
        [phone('「小舟」', id: 'quoted'), phone('小舟', id: 'plain')],
      ]);
      expect(f.host.sent, [
        {'to': 'f_two', 'text': body},
      ]);
    },
  );
}
