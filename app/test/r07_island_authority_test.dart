import 'package:ai_companion_localfirst/core/agent/dsh_owner.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_vehicle.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fishbowl_dsh_chat_test.dart' show IslandFixture, call, phone;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  const buy = '去鱼缸岛买一辆「星海 GT」';
  const send = '鱼缸岛，给小澄发私信，就说「晚安」';

  test('a changed or conditional purchase never submits the earlier proposal', () async {
    final f = IslandFixture();
    await f.open();
    const action = 'fishbowl_isle_act';
    const offer = {
      'world': {'do': 'buy', 'what': 'car', 'name': '星海 GT'},
    };
    for (final (i, tail) in [
      '，算了，取消', '。撤销刚才的授权。', '。改成「白鸥」。',
      '，先给我看价格。', '。等我确认', '，等我确认', '，先别下单',
    ].indexed) {
      final words = '$buy$tail';
      expect(IslandVehicleSession.fromOwner(words, messageId: 'p$i'), isNull, reason: words);
      await f.chat(words, [[call('stale$i', action, offer)]], id: 'p$i');
      expect(f.host.sent, isEmpty, reason: words);
    }
    await f.chat(buy, [
      [call('first', action, offer)],
      [call('repeat', action, offer)],
    ], id: 'new');
    expect(f.host.sent.map((m) => m['world']), [offer['world']]);
    expect(IslandVehicleSession.fromOwner('去鱼缸岛买一辆「白鸥」', messageId: 'fresh')?.model, '白鸥');
    expect(IslandVehicleSession.fromOwner('$buy。给小澄发私信说「算了，取消」', messageId: 'other')?.model, '星海 GT');
  });

  test('a revised relay or status question cannot reuse the old recipient', () async {
    final f = IslandFixture();
    await f.open();
    for (final (i, words) in [
      '$send，算了，取消', '$send。改成小舟。', '$send，让我先看一下',
      '鱼缸岛，昨天让你给小澄发私信了吗？',
      '鱼缸岛，昨天的私信发了吗？',
      '昨天让你$send，发了吗？', '$send，等我确认', '$send，改给小舟。',
    ].indexed) {
      await f.chat(words, [[phone('小澄')]], id: 'relay$i');
      expect(f.host.sent, isEmpty, reason: words);
    }
    await f.chat('$send，算了。给小舟发私信，说「先别发了，我要睡觉了」', [
      [phone('小澄'), phone('小舟')],
    ], id: 'two');
    expect(f.host.sent, [
      {'to': 'f_two', 'text': '先别发了，我要睡觉了'},
    ]);
    await f.chat(send, [[phone('小澄')]], id: 'fresh');
    expect(f.host.sent.last, {'to': 'f_one', 'text': '晚安'});
    expect(f.host.sent, hasLength(2));
  });

  test('each journal switch follows its own final instruction and the existing snapshot', () async {
    for (final (words, old, keep) in [
      ('解除消费暂停，暂停约见', 'spend', 'promise'),
      ('解除约见暂停。暂停消费', 'promise', 'spend'),
      ('暂停消费，解除约见暂停', 'promise', 'spend'),
      ('解除消费暂停，暂停消费，解除约见暂停', 'promise', 'spend'),
    ]) {
      final next = await DshOwner.parse(words).reviewRules(
        {'hold': [keep]},
        () async => (text: '', spend: old == 'spend', promise: old == 'promise'),
      );
      expect(next?['hold'], [keep], reason: words);
    }
    final both = await DshOwner.parse('暂停约见').reviewRules(
      {'hold': ['promise']}, () async => (text: '', spend: true, promise: false),
    );
    expect(both?['hold'], unorderedEquals(['spend','promise']));
  });
}
