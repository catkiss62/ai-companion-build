import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/dsh_owner.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_time_request.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fishbowl_dsh_chat_test.dart' show IslandFixture, call;

const act = 'fishbowl_isle_act';
const go = 'fishbowl_town_go';
const drive = {
  'world': {'do': 'walk', 'to': '港口', 'how': '开车'},
};
const walk = {
  'world': {'do': 'walk', 'to': '港口', 'how': '步行'},
};
const shop = {
  'world': {'do': 'walk', 'to': '书店', 'how': '开车'},
};
const agency = {'plan': '开车去港口看夜景', 'wish': '去港口看看'};
const queued = {'ok': true, 'code': 'queued', 'text': '正在前往港口。'};
final night = DateTime.utc(2026, 12, 14, 17);
final tenTomorrow = DateTime.utc(2026, 12, 16, 2);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test(
    'the clock belongs to the outing, not an attached question or reply',
    () {
      IslandTimeRequest? atNight(String s) => IslandTimeRequest.forChat(
        DshOwner.parse(s).header,
        night,
        resting: true,
      );
      for (final tail in [
        '，到了之后回复我。',
        '，到地方了记得回复我',
        '，顺便拍照。',
        '，开车大概要10分钟吗？',
        '，到了给我发消息',
        '，到了发消息给我',
        '，顺便拍张照片，到了跟我说一声',
        '，那边风景怎么样？',
      ]) {
        final scheduled = atNight('鱼缸岛，明天上午十点开车去港口$tail');
        expect(scheduled?.start, tenTomorrow, reason: tail);
        expect(scheduled?.borrowed, false, reason: tail);
        final active = atNight('现在开车去港口$tail');
        expect(active?.borrowed, true, reason: tail);
        expect(active?.minutes, 15, reason: tail);
      }
      expect(
        atNight('30分钟后再去鱼缸岛，顺便拍照')?.start,
        night.add(const Duration(minutes: 30)),
      );
      expect(
        atNight('半小时后再开车去港口，到了回复我')?.start,
        night.add(const Duration(minutes: 30)),
      );
      for (final text in [
        '给小澄发消息说「明天上午十点开车去港口，到了给我回复」',
        '去鱼缸岛拍张照片吗？',
        '如果去港口，到了之后告诉我',
        '明天十点给小澄发私信，问她要不要去港口',
        '开车去港口，顺便拍照，算了',
      ]) {
        expect(atNight(text)?.action, isNot('start'), reason: text);
      }
    },
  );

  group('trip execution guard in the owner turn', () {
    late IslandFixture f;
    setUp(() async {
      f = IslandFixture()..now = night;
      await f.open(resting: true);
    });

    for (final tail in ['到了之后回复我', '顺便拍照', '开车大概要10分钟吗？']) {
      test('scheduled travel with $tail never launches early', () async {
        final facts = await f.chat('鱼缸岛，明天上午十点开车去港口，$tail', [
          [call('d', act, drive), call('g', go, agency)],
        ]);
        expect(f.host.invoked, isEmpty, reason: facts);
        final rows = await (await f.store.db).query('island_sessions');
        expect(rows.single['begin_ms'], tenTomorrow.millisecondsSinceEpoch);
        expect(jsonDecode(rows.single['go_args'] as String), drive);
        expect(f.session.ungrounded('我已经出发了。'), true);
      });
    }
    test(
      'an unrelated clause cannot push an unparsed future trip onto the wire',
      () async {
        await f.chat('鱼缸岛，明天十点开车去港口，到地方后把这件事记到提醒里。', [
          [call('move', act, drive), call('request', go, agency)],
        ]);
        expect(f.host.invoked, isEmpty);
        expect(f.session.ungrounded('我已经在路上了。'), isTrue);
      },
    );

    test(
      'the original same-place scheduled drive can still complete a timer booking',
      () async {
        await f.chat('明天上午十点开车去港口，到了回复我', [
          [
            call('book', 'app_island_timer', {'aim': '去港口'}),
            call('d', act, drive),
          ],
        ]);
        expect(f.host.invoked, isEmpty);
        final rows = await (await f.store.db).query('island_sessions');
        expect(jsonDecode(rows.single['go_args'] as String), drive);
      },
    );

    test('only the travel clause may delay the drive', () async {
      f.host.answers.add(queued);
      final facts = await f.chat('鱼缸岛，现在开车去港口，明天十点给小澄发私信。', [
        [call('move', act, drive)],
      ]);
      expect(f.host.sent.single['world'], drive['world'], reason: facts);
      expect(await f.service.readActiveSession(), isNull);
    });

    test(
      'mixed invitation stays direct and repeated submissions are suppressed',
      () async {
        f.host.answers.add(queued);
        final facts = await f.chat('现在开车去港口，到地方了回复我。', [
          [call('1', act, drive), call('2', go, agency), call('3', act, drive)],
        ]);
        expect(f.host.sent, hasLength(1), reason: facts);
        expect(await f.service.readActiveSession(), isNull);
        for (final answer in [
          '我到了就告诉你。',
          '我到了再回你。',
          '我到了，马上发消息给你。',
          '我到港口了就回复你。',
          '我还没到港口。',
          '我已经在路上了。',
        ]) {
          expect(f.session.ungrounded(answer), isFalse, reason: answer);
          expect(f.session.verifiedBody(answer), answer);
        }
        for (final answer in [
          '我到港口了。',
          '「到港口啦！」',
          '我已经到了。',
          '我已经到了，马上回你。',
          '等我到了再告诉你。我到港口了。',
        ]) {
          expect(f.session.ungrounded(answer), isTrue, reason: answer);
        }
      },
    );

    test(
      'the agency path borrows rest only once and is not departure evidence',
      () async {
        final facts = await f.chat('鱼缸岛，去港口逛逛，顺便拍照', [
          [call('g', go, agency), call('d', act, drive)],
        ]);
        expect(f.host.invoked, isEmpty, reason: facts);
        final row = (await (await f.store.db).query('island_sessions')).single;
        expect(row['duration_ms'], const Duration(minutes: 15).inMilliseconds);
        expect(f.session.ungrounded('小糖豆冲出船坞，直奔港口。'), isTrue);
        expect(f.session.ungrounded('我到了就告诉你。'), isFalse);
        expect(f.session.ungrounded('我已经出发了，我到了就告诉你。'), isTrue);
        expect(f.session.ungrounded('「到港口啦！」'), isTrue);
      },
    );

    test(
      'read-only directions and explicit travel holds block movement only',
      () async {
        for (final words in [
          '现在别去港口，只查一下路线。',
          '先查一下港口，不用出门。',
          '我想知道开车到港口大概多久？',
          '如果我说去港口，你会怎么做？',
          '去港口吧，算了。',
        ]) {
          final facts = await f.chat('鱼缸岛，$words', [
            [call('move', act, drive), call('request', go, agency)],
          ], id: words);
          expect(facts, contains('trip_instruction'), reason: words);
          expect(f.host.invoked, isEmpty, reason: words);
        }
        expect(await f.service.readActiveSession(), isNull);
        await f.chat('鱼缸岛，先别去港口，看看小手机。', [
          [call('other', 'fishbowl_town_phone')],
        ]);
        expect(f.host.invoked.single['name'], 'fishbowl_town_phone');
      },
    );

    test(
      'a corrected travel mode and distinct stops remain possible',
      () async {
        // The official plugin issues a unique ref for each independent trip.
        f.host.actRefs.addAll(['on_foot_1', 'drive_2', 'drive_3']);
        f.host.answers.addAll([queued, queued, queued]);
        final facts = await f.chat('鱼缸岛，先别开车，走路去港口。', [
          [call('d', act, drive), call('g', go, agency), call('w', act, walk)],
        ]);
        expect(facts, contains('trip_instruction'));
        expect(f.host.sent.single['world'], walk['world']);
        expect(await f.service.readActiveSession(), isNull);
        await f.chat('现在去港口逛逛，然后去书店。', [
          [call('a', act, drive), call('b', act, shop)],
        ], id: 'next');
        expect(f.host.sent.map((e) => e['world']), [
          walk['world'],
          drive['world'],
          shop['world'],
        ]);
      },
    );

    test(
      'confirmed auto-transit proves movement and does not complete the errand',
      () async {
        f.host.answers.add({'ok': true, 'code': 'queued', 'text': '出发了，到了照办'});
        final facts = await f.chat('鱼缸岛，去旅馆租个床位', [
          [
            call('rent', act, {
              'world': {'do': 'rent_unit', 'unit': 'B-0321', 'kind': 'bed'},
            }),
            call('also', go, {'plan': '去旅馆租个床位'}),
          ],
        ]);
        expect(f.host.sent, hasLength(1), reason: facts);
        expect(f.host.invoked, hasLength(1), reason: facts);
        expect(await f.service.readActiveSession(), isNull);
        expect(f.session.ungrounded('我已经在路上了。'), isFalse, reason: facts);
        expect(f.session.ungrounded('我已经租好床位了。'), isTrue);
        expect(f.session.ungrounded('我到旅馆了。'), isTrue);
        expect(f.session.ungrounded('我已经到达旅馆。'), isTrue);
        expect(f.session.ungrounded('我到了就告诉你。'), isFalse);
      },
    );
  });
}
