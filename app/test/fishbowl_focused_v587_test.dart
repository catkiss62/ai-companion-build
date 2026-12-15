import 'package:ai_companion_localfirst/core/agent/dsh_owner.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_time_request.dart';
import 'package:ai_companion_localfirst/core/fishbowl/policy/island_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'a complete trial approval can refer to the quote without sharing other words',
    () {
      String? proof(String line) =>
          DshOwner.parse(line).orderWords('gallery_confirm', null, const []);
      const approval = '鱼缸岛刚才那张试画就按她说的来，现在开始吧。';
      expect(proof(approval), approval);
      expect(proof('${approval}顺便说一句，我的小名是蓝鲸。'), approval);
      expect(proof('这次试画，直接开始吧，顺便查一下余额'), '这次试画，直接开始吧');
      expect(proof('那张试画就按你说的来，现在开始吗？'), isNull);
      expect(proof('如果能便宜点，这次试画就按你说的来，现在开始吧。'), isNull);
      expect(proof('这张试画就按她说的来，先不要开始。'), isNull);
      expect(proof('刚才那张试画就按我的小名蓝鲸来，现在开始吧。'), isNull);
    },
  );

  test('plain relays leave tasks for the owner in the current turn', () {
    for (final (raw, text) in [
      ('就说明天见，顺便提醒我吃药', '明天见'),
      ('内容是今晚港口见。然后开车去港口', '今晚港口见'),
      ('就说明天见，后面这句别发', '明天见'),
      ('就说你好，明天见', '你好，明天见'),
      ('就说你说的“旧书铺”在哪？', '你说的“旧书铺”在哪？'),
      ('就说「明天见，然后帮我买本书」，顺便查余额', '明天见，然后帮我买本书'),
    ]) {
      final o = DshOwner.parse('鱼缸岛，给海螺发私信，$raw');
      expect(o.messages.single.text, text, reason: raw);
      if (raw.contains('顺便')) expect(o.header, contains('顺便'));
      if (raw.contains('开车')) expect(o.header, contains('开车去港口'));
    }
  });
  test(
    'the rules tool may clear the whole notebook only by explicit request',
    () async {
      Future<Map<String, dynamic>?> clear(String text) =>
          DshOwner.parse(text).reviewRules({
            'clear': true,
          }, () async => (text: '去书店。去港口。', spend: false, promise: false));
      for (final line in [
        '清空守则前先问我',
        '删除守则里那条多去港口的规定',
        '清掉这条守则',
        '不要清空守则',
        '清空守则之前先征得我同意',
        '帮我删掉一条守则',
        '把守则里去书店的那条删掉',
      ]) {
        expect(await clear('鱼缸岛，$line'), isNull, reason: line);
      }
      for (final line in [
        '清空守则。',
        '帮我把岛上守则全部清掉',
        '删除所有守则',
        '把行为设定清空吧',
        '重置鱼缸岛的行为守则',
      ]) {
        expect(await clear('鱼缸岛，$line'), {'clear': true}, reason: line);
      }
    },
  );
  test(
    'relative departure phrases and durations keep their distinct meanings',
    () {
      final now = DateTime.utc(2026, 12, 15, 12);
      for (final (s, delay) in [
        ('十分钟以后再去港口', 10),
        ('半个小时以后开车去码头，到了回复我', 30),
        ('十五分钟之后你去港口', 15),
        ('一刻钟以后再出门', 15),
        ('10分钟后去港口', 10),
      ]) {
        final line = '鱼缸岛，$s';
        final trip = IslandTimeRequest.forChat(line, now, resting: true);
        expect(trip?.start, now.add(Duration(minutes: delay)), reason: line);
        expect(trip?.minutes, 15);
        expect(IslandTimeRequest.timedDepartureClause(line), true);
      }
      for (final s in ['晚点去港口', '等会儿再开车去港口', '过一会去港口']) {
        expect(IslandTimeRequest.timedDepartureClause(s), true, reason: s);
        expect(
          IslandTimeRequest.forChat(s, now, resting: true)?.action,
          isNot('start'),
        );
      }
      for (final s in [
        '以后多去港口看看',
        '去港口，晚点回复我',
        '去港口，十分钟以后给我发消息',
        '去港口玩十分钟以后回家',
      ]) {
        expect(IslandTimeRequest.timedDepartureClause(s), false, reason: s);
      }
      expect(IslandTimeRequest.parse('去港口玩十分钟以后回家', now)?.minutes, 10);
    },
  );
  test(
    'a greeting or comment quote remains bound to one target and action',
    () {
      const msg = '我来给你加加油';
      for (final (request, verb, field, to) in [
        ('帮我给小松打招呼「$msg」', 'hi', 'to', '小松'),
        ('在鲸遇评论「$msg」', 'say', 'post', 'p1'),
      ]) {
        final owner = DshOwner.parse(request);
        final command = {'do': verb, field: to, 'text': msg};
        final result = owner.delivery('fishbowl_town_friends', {
          'do': 'jy',
          'jy': [command],
        })!;
        bool blocked(Map arg) => IslandPolicy.evaluate(
          'wire',
          'jingyu',
          {
            'jy': [arg],
          },
          authorized: result.authorized,
          privateLines: [msg],
        ).blocked;
        expect(blocked(command), isFalse);
        expect(blocked({...command, field: 'other'}), isTrue);
        expect(blocked({...command, 'text': '$msg！'}), isTrue);
        expect(blocked({'do': 'post', 'text': msg}), isTrue);
      }
    },
  );
}
