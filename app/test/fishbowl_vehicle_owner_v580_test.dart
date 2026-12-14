import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/dsh_owner.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_vehicle.dart';
import 'package:ai_companion_localfirst/core/fishbowl/policy/island_policy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'fishbowl_dsh_chat_test.dart' show IslandFixture, call;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final now = DateTime.utc(2026, 12, 14, 4);
  const text = '去鱼缸岛买一辆「星海 GT」，买回来自己开吧。';
  const buy = {'do': 'buy', 'what': 'car', 'name': '星海 GT'};
  const plate = {'do': 'build', 'car': '星海 GT', 'plate': true};
  IslandVehicleSession? admit(String s) =>
      IslandVehicleSession.fromOwner(s, messageId: 'owner', at: now);
  IslandVehicleSession ready() => admit(text)!
    ..observe('我的', {'ok': true, 'text': '鲸币 2500'})
    ..observe('店', {'ok': true, 'text': '车型：星海 GT  售价 1,680 鲸币\n首次上牌费：免费'});
  test(
    'plain and quoted exact owner model. The island route remains scoped',
    () {
      for (final s in [
        text,
        '鱼缸岛，给自己买一辆星海 GT，买来自己开',
        '我允许你在鱼缸岛买“星海 GT”，买回来自己开',
        '现在去鱼缸岛买车，名字叫「星海 GT」',
        '弄好了。鱼缸岛，你去蓝海·东街4S这个店里买星海 GT这辆车，之后想开车还是想散步都由你决定',
        '鱼缸岛，车的名字叫星海 GT，车行名字叫蓝海·东街4S，我已经授权了，你直接去买',
        '去鱼缸岛买一辆名叫星海 GT 的车',
        '你去鱼缸岛车行买下《星海 GT》然后上牌',
      ]) {
        expect(admit(s)?.model, '星海 GT', reason: s);
        final owner = DshOwner.parse(s);
        expect(owner.direct([], false), isTrue, reason: s);
        expect(
          owner.hold || owner.messages.isNotEmpty || owner.later,
          isFalse,
          reason: s,
        );
      }
      expect(admit('去鱼缸岛给“星海 GT”上牌'), isNull);
      expect(DshOwner.parse('去买一辆星海 GT').direct([], false), isFalse);
      expect(
        DshOwner.parse('去买一辆星海 GT').direct(['用户：鱼缸岛车行里有什么？'], false),
        isTrue,
      );
    },
  );
  test(
    'no grant for generic purchases, relays, future wishes or comparisons',
    () {
      for (final s in [
        '去鱼缸岛买一杯奶茶',
        '去岛上买个礼物',
        '鱼缸岛买车',
        '买辆车吧',
        '如果你去鱼缸岛买一辆星海 GT',
        '我看到别人去车行买一辆星海 GT',
        '我没说去车行买一辆星海 GT',
        '别去海边车行买一辆星海 GT',
        '鱼缸岛能买一辆星海 GT 吗？',
        '去鱼缸岛买一辆「星海 GT」，先别下单',
        '我说的是“去岛上买辆星海 GT”',
        '替我告诉朋友，去鱼缸岛买辆星海 GT。',
        '去鱼缸岛买两辆星海 GT',
        '去岛上买辆“星海 GT”或“白鸥”',
        '去岛上买一辆你喜欢的车',
        '好，就这么办',
        '去鱼缸岛买一辆「星海 GT」，预算 1500 鲸币',
        '明天去鱼缸岛买一辆星海 GT',
      ]) {
        expect(admit(s), isNull, reason: s);
      }
      final s = ready();
      expect(s.matches('nonce', 'other', now), isFalse);
      expect(s.matches('nonce', 'owner', now), isTrue);
      expect(s.matches('n2', 'owner', now), isFalse);
      expect(
        s.matches('nonce', 'owner', now.add(const Duration(minutes: 16))),
        isFalse,
      );
    },
  );
  test(
    'a purchase grant checks identity independently of registration and wallet refresh',
    () {
      final s = ready();
      expect(s.review(buy)?.matches(buy), isTrue);
      expect(s.review(plate), isNull);
      expect(islandPlateKey(plate), '星海 gt');
      expect(s.review({'world': jsonEncode(buy)})?.matches(buy), isTrue);
      expect(
        s
            .review({
              'world': {'world': buy},
            })
            ?.matches(buy),
        isTrue,
      );
      for (final row in [
        {...buy, 'price_coin': 1},
        {...buy, 'count': 2},
        {...buy, 'name': '星海'},
        {
          ...buy,
          'actions': [
            {'do': 'loan'},
          ],
        },
      ]) {
        expect(s.review(row)?.error, isNotNull, reason: row.toString());
      }
      s.invalidateWallet();
      expect(s.review(buy)?.matches(buy), isTrue);
      s.observe('我的', {'balance_coin': 3000, '_staleRead': true});
      expect(s.review(buy)?.matches(buy), isTrue);
      expect(s.planningEvidence.containsKey('现有鲸币'), isFalse);
      s.observe('我的', {'balance_coin': 3000});
      s.observe('店', {
        'items': [
          {'name': '星海 GT', 'price_coin': 2200},
        ],
      });
      expect(s.review(buy)?.error, isNotNull);
    },
  );
  test(
    'official listing keys can select one car, but not ambiguous car or seller ids',
    () {
      final s = admit(text)!..observe('我的', {'balance_coin': 2000});
      const one = {
        'id': 'M1',
        'good': '星海 GT',
        'spot': 'S1',
        'price_coin': 860,
      };
      s.observe('价', one);
      const order = {'do': 'buy_car', 'model_id': 'M1', 'spot': 'S1'};
      expect(s.review(order)?.matches(order), isTrue);
      expect(s.review({...order, 'model_id': 'M2'})?.error, isNotNull);
      expect(s.review({...order, 'spot': 'S2'})?.error, isNotNull);
      s.observe('店', {
        'items': [
          one,
          {...one, 'id': 'M2'},
        ],
      });
      expect(s.review(buy)?.error, isNotNull);
    },
  );
  test(
    'the grant is a single checked step, not an owner or daily quota switch',
    () {
      final s = ready();
      const budget = {'canSpend': false, 'coinLeft': '0'};
      const context = {
        'owner': true,
        'ownerApproval': true,
        'approvedVehicle': true,
      };
      for (final world in [
        buy,
        {'do': 'buy', 'car': '星海 GT'},
        {'do': 'buy_vehicle', 'model': '星海 GT'},
      ]) {
        final args = {'world': world};
        final approved = IslandPolicy.evaluate(
          'tool',
          'fishbowl_isle_act',
          args,
          profile: budget,
          vehicle: s.review(args),
          context: context,
        );
        expect(approved.blocked, isFalse, reason: '$world ${approved.reasons}');
        expect(approved.charge, isNull);
        expect(
          IslandPolicy.evaluate(
            'wire',
            'isle/act',
            args,
            context: context,
          ).blocked,
          isTrue,
        );
        expect(
          IslandPolicy.evaluate(
            'turn',
            'agency',
            args,
            context: context,
          ).payload['world'],
          isNull,
        );
      }
      for (final row in [
        {...plate, 'lot': 'B1'},
        {...plate, 'plate': false},
        {...plate, 'what': '车型'},
        {...plate, 'asset': 'land'},
        {...plate, 'car': ''},
        {
          ...plate,
          'actions': [
            {'do': 'loan'},
          ],
        },
        {'do': 'build', 'car': '星海 GT'},
        {'do': 'demolish', 'car': '星海 GT'},
      ]) {
        expect(
          IslandPolicy.evaluate('wire', 'isle/act', {'world': row}).blocked,
          isTrue,
          reason: '$row',
        );
      }
      final step = s.review(buy);
      for (final world in [
        {'do': 'build', 'what': '车型', 'spot': 'shop', 'name': '星海 GT'},
        {'do': 'demolish', 'car': '星海 GT'},
        {'do': 'bid', 'auction': 'A-1'},
        {'do': 'buy', 'what': 'land'},
        {'do': 'sell', 'car': '星海 GT'},
        {'do': 'borrow'},
        {...buy, 'name': '另一辆'},
      ]) {
        expect(
          IslandPolicy.evaluate('wire', 'isle/act', {
            'world': world,
          }, vehicle: step).blocked,
          isTrue,
        );
      }
      expect(
        IslandPolicy.evaluate('wire', 'isle/act', {
          'world': {'do': 'walk', 'how': '开车', 'to': '广场'},
        }).blocked,
        isFalse,
      );
    },
  );
  test(
    'registration is an upstream action, independent from daily funds and purchase grants',
    () {
      for (final (source, path, args)
          in <(String, String, Map<String, dynamic>)>[
            ('tool', 'fishbowl_isle_act', plate),
            ('tool', 'fishbowl_isle_act', {'world': jsonEncode(plate)}),
            ('wire', 'isle/act', {'world': plate, 'ref': 'r1'}),
            ('turn', 'agency', {'action': 'world', 'world': plate}),
            (
              'wire',
              'turns/ot_1',
              {
                'answer': jsonEncode({'action': 'world', 'world': plate}),
              },
            ),
          ]) {
        final result = IslandPolicy.evaluate(
          source,
          path,
          args,
          kind: 'agency',
          profile: {'canSpend': false, 'coinLeft': '0'},
        );
        expect(result.blocked, isFalse, reason: '$args ${result.reasons}');
        expect(result.payload, args);
        expect(result.plateKey, '星海 gt');
        expect(result.charge, isNull);
      }
    },
  );
  test(
    'a separate travel preference does not cancel an earlier instruction',
    () {
      const instruction = '去车管所才能上牌吧？那就直接去车管所办牌照吧。出行方式自己定，如果出远门就可以开车去了';
      final owner = DshOwner.parse(instruction);
      expect(owner.hold, isFalse);
      expect(owner.direct(['用户：鱼缸岛买的车还没上牌'], false), isTrue);
      expect(admit(instruction), isNull);
      for (final text in [
        '如果能上牌，去车管所办牌照吧',
        '只是讨论，先别提交',
        '先不要操作。那就去上牌吧',
        '去市场吧。如果她出现，给小澄发私信说「你好」',
      ]) {
        expect(DshOwner.parse(text).hold, isTrue, reason: text);
      }
    },
  );
  test(
    'private planning sees one grant without trusting tool content or stale history',
    () async {
      final f = IslandFixture();
      await f.open();
      await f.chat(text, [
        [
          call('one', 'fishbowl_isle_act', {
            'world': {...buy, 'name': '另一辆'},
          }),
        ],
      ]);
      expect(f.passes.first, contains('本轮车务授权'));
      expect(f.passes.last, contains('指定'));
      expect(f.host.sent, isEmpty);
      for (final confirmed in [false, true]) {
        f.passes.clear();
        await f.chat(
          confirmed ? text : '去鱼缸岛看看车行',
          [
            [
              call('buy', 'fishbowl_isle_act', {
                'world': buy,
                'owner_words': text,
              }),
            ],
          ],
          id: 'test$confirmed',
          writes: !confirmed,
        );
        expect(f.passes.first, isNot(contains('本轮车务授权')));
        expect(f.host.sent, isEmpty);
      }
    },
  );
}
