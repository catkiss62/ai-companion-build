import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/dsh_owner.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_time_request.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'fishbowl_dsh_chat_test.dart' show IslandFixture, call;

const mixed = '看到啦，走，我们去港口逛逛，我们一起看看夜景。我发现好像港口总是聚集一大堆鱼，鱼们都喜欢港口啊？';
const history = ['用户：修好了，来鱼缸岛，开车上牌试试', '小鲸鱼：「上好牌了，还在船坞。」'];
const act = 'fishbowl_isle_act', go = 'fishbowl_town_go';
const drive = {
  'world': {'do': 'walk', 'to': '港口', 'how': '开车'},
};
const agency = {'plan': '开车去港口看夜景', 'wish': '去港口逛逛'};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final night = DateTime.utc(2026, 12, 14, 17);
  test(
    'follow-up inherits the island and only an imperative can borrow time',
    () {
      for (final text in [
        mixed,
        '走着，开车吧',
        '你申请了行动但是没有开车，现在去港口看看风景',
        '鱼缸岛你去书店，到了之后回复我',
        '去港口',
        '现在去港口',
        '你开车去港口',
      ]) {
        final owner = DshOwner.parse(text);
        expect(owner.relevant(history, false), isTrue, reason: text);
        final timer = IslandTimeRequest.forChat(
          owner.header,
          night,
          resting: true,
        );
        expect(timer?.borrowed, isTrue, reason: text);
        expect(timer?.minutes, 15);
        expect(
          IslandTimeRequest.forChat(owner.header, night, resting: false),
          isNull,
        );
      }
      for (final text in [
        '刚才去港口了吗？',
        '去鱼缸岛逛逛吗？',
        '走着，先别开车',
        '开车吧？',
        '我准备去港口看看',
        '如果你去港口，开车吧',
        '现在去哪里',
        '你去不去港口',
        '你去过港口吗',
        '他跟我说，走着，开车吧',
        '发消息说“走着，开车吧”',
        '以后再去港口看看',
        '我们去港口逛逛，算了',
        '去书店，到了之后回复我？先别去',
        '明天去鱼缸岛逛逛',
      ]) {
        expect(
          IslandTimeRequest.forChat(
            DshOwner.parse(text).header,
            night,
            resting: true,
          )?.borrowed,
          isNot(true),
          reason: text,
        );
      }
      for (final text in ['本区呢？', '各区有什么？', mixed]) {
        final owner = DshOwner.parse(text);
        expect(owner.relevant(history, false), isTrue);
        expect(owner.relevant([], false), isFalse);
        expect(owner.relevant([...history, '用户：换个话题，聊聊QQ群'], false), isFalse);
      }
      expect(
        DshOwner.parse(
          '走着，开车吧',
        ).referenceContext([...history, '用户：$mixed', '小鲸鱼：「去看夜景！」']).join(),
        contains('港口'),
      );
    },
  );

  test(
    'status shows trusted home/visit names; missing or malformed fields stay absent',
    () {
      String? line(Map<String, dynamic> row) =>
          islandStatus({'fish_id': 'my_id', ...row})['divisionLine'] as String?;
      for (final flag in [1, '1', true, '东滩镇']) {
        final raw = {
          'home_division': '南港坊',
          'visiting_div': flag,
          'division': '东滩镇',
        };
        for (final src in [
          raw,
          {'isle': raw},
          {'card': raw},
        ]) {
          expect(line(src), '南港坊住户 · 在东滩镇串门');
        }
      }
      expect(
        line({
          'isle': {'here': true},
        }),
        isNull,
      );
      expect(line({'home_division': '12'}), isNull);
      expect(
        line({'home_division': '海湾', 'visiting_div': true, 'division': '海湾'}),
        '海湾住户',
      );
      expect(
        line({
          'home_division': '海湾',
          'visiting_div': {'debug': 'x'},
        }),
        '海湾住户',
      );
    },
  );

  group('resting trip dispatch', () {
    late IslandFixture f;
    setUp(() async {
      f = IslandFixture()..now = night;
      await f.open(resting: true);
    });
    test(
      'a direct drive stays direct, keeps how and suppresses a second plan',
      () async {
        f.host.answers.add({'ok': true, 'code': 'queued', 'text': '正在前往港口。'});
        final facts = await f.chat(mixed, [
          [call('one', act, drive), call('two', go, agency)],
          [call('three', act, drive)],
        ]);
        expect(f.host.sent, hasLength(1), reason: facts);
        expect(f.host.sent.single['world'], drive['world']);
        expect(f.host.invoked, hasLength(1));
        expect(await f.service.readActiveSession(), isNull);
        expect(f.session.ungrounded('我已经出发了，还在路上。'), isFalse, reason: facts);
        expect(f.session.ungrounded('我已经到达港口了。'), isTrue);
        expect(f.passes.first, contains('优先用 fishbowl_isle_act'));
      },
    );
    test(
      'agency gets a single original 15 minute timer and cannot prove departure',
      () async {
        final facts = await f.chat('走着，开车吧', [
          [call('one', go, agency), call('two', act, drive)],
        ]);
        final saved = await (await f.store.db).query('island_sessions');
        expect(saved, hasLength(1), reason: facts);
        expect(jsonDecode(saved.single['go_args'] as String), agency);
        expect(f.host.sent, isEmpty);
        expect(facts, contains('15 分钟'));
        for (final text in [
          '油门踩下去了，小糖豆正式发车！',
          '「我已经在路上了。」',
          '我已经出发了',
          '（踩下油门）',
          '我正在前往港口',
          '我已经到达港口。',
        ]) {
          expect(f.session.ungrounded(text), isTrue, reason: text);
        }
        expect(f.session.ungrounded('申请交上去了，还没出发。等我到了再告诉你。'), isFalse);
        expect(f.shapes.first.toString(), isNot(contains('app_island_timer')));
      },
    );
    test(
      'accepted request and unknown receipt do not prove a departure',
      () async {
        f.host.answers.add({'ok': true, 'state': 'accepted', 'text': '收到申请'});
        final facts = await f.chat('开车去港口', [
          [call('drive', act, drive)],
        ]);
        expect(f.host.sent, hasLength(1), reason: facts);
        expect(f.session.ungrounded('「小糖豆正式发车」'), isTrue, reason: facts);
        expect(f.session.ungrounded('还不能说已经出发了。'), isFalse);
      },
    );
    test('a refused drive can be retried after a correction', () async {
      f.host.answers.addAll([
        {'ok': false, 'code': 'refused', 'text': '不能开车'},
        {'ok': true, 'code': 'queued', 'text': '正在前往港口。'},
      ]);
      final facts = await f.chat('开车去港口看看风景', [
        [call('one', act, drive)],
        [call('two', act, drive)],
      ]);
      expect(f.host.sent, hasLength(2), reason: facts);
    });
  });
}
