import 'dart:convert';

import 'package:ai_companion_localfirst/core/mcp/cedar_arcade_receipt.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  CedarArcadeReceipt read(String command, String text, {bool failed = false}) =>
      CedarArcadeReceipt.parse(command: command, text: text, failed: failed);
  const balance = '💰 筹码 900 ｜ 🏆 winnings 75';
  const cabinet = '''走到兑奖柜台前。
【她为你戴的】
  ✅ 🎧 耳机  12 币  试听 📌
      → prize buy headphones
【她留给你的】
    🎲 幸运骰  120 币
      放在桌上。
      → prize buy dice
【游戏厅装修】
    💡 灯泡  35 币  亮晶晶
      → prize buy bulb
🎲 扭蛋机  ── 150 winnings 一抽
      → gacha   (随机)
💰 筹码 900 ｜ winnings 75
—— 想兑现哪件？''';

  test('checked rows identify holdings, not prices or displayed commands', () {
    final r = read(' PRIZE   BROWSE ', jsonEncode({'game': 'arcade', 'text': cabinet}));
    expect(r.complete, isTrue);
    expect(r.owned, {'headphones'});
    expect(r.prices, {'headphones': 12, 'dice': 120, 'bulb': 35});
    expect(r.names['dice'], '幸运骰');
    expect(r.winnings, 75);
    expect(r.acquired, isNull);
    expect(r.alreadyOwned, isNull);
    expect(r.insufficient, isNull);
  });

  test('clipped, changed or ambiguous lists cannot overwrite the cabinet', () {
    final part = read('prize browse', cabinet.split('【她留给你的】').first);
    expect(part.complete, isFalse);
    expect(part.winnings, isNull);
    expect(part.owned, {'headphones'});
    for (final text in [
      cabinet.replaceFirst('buy dice', 'buy bulb'),
      cabinet.replaceFirst('【她留给你的】', '【重复商品】'),
      cabinet.replaceFirst('→ prize buy headphones', ''),
      cabinet.replaceFirst('35 币', '价钱未知'),
    ]) {
      expect(read('prize browse', text).isEmpty, isTrue);
    }
    expect(read('prize browse', cabinet, failed: true).isEmpty, isTrue);
    expect(read('prize browse; prize buy bulb', cabinet).isEmpty, isTrue);
    expect(read('prize buy bulb', cabinet).isEmpty, isTrue);
    expect(read('help', cabinet).isEmpty, isTrue);
  });

  test('only documented full aliases replace the regular list', () {
    expect(read('prize', cabinet).complete, isTrue);
    expect(read('prizes list all', cabinet).complete, isTrue);
    final gift = cabinet.substring(0, cabinet.indexOf('【她为你戴的】')) +
        cabinet.substring(cabinet.indexOf('【她留给你的】'), cabinet.indexOf('【游戏厅装修】')) +
        cabinet.substring(cabinet.indexOf('🎲 扭蛋机'));
    final r = read('prize show gift', gift);
    expect(r.complete, isFalse);
    expect(r.winnings, 75);
    expect(r.prices, {'dice': 120});
    expect(read('prize browse', gift).complete, isFalse);
    expect(read('prize show decor', gift).isEmpty, isTrue);
  });

  test('inventory carries display names only, not inferred item IDs', () {
    const page = '''【我的兑奖券】（库存）
她为你戴的（可装备）：
  🎧 耳机 📌 戴着
她留给你的（礼物）：
  🎲 幸运骰
装修：
  💡 灯泡''';
    final r = read('prize mine', page);
    expect(r.ownedNames, {'耳机', '幸运骰', '灯泡'});
    expect(r.owned, isEmpty);
    expect(r.complete, isFalse);
    expect(read('prize mine', 'NPC：我有耳机。').isEmpty, isTrue);
    expect(read('prize mine', page, failed: true).isEmpty, isTrue);
    const album = '【图鉴】 1/2\n穿戴装扮：\n  ✅ 🎧 耳机\n  ❓ ???  80 币';
    final a = read('prize collection', album);
    expect(a.ownedNames, {'耳机'});
    expect(a.prices, isEmpty);
    expect(a.owned, isEmpty);
    expect(a.complete, isFalse);
  });

  test('balance must be explicitly labelled and zero is valid', () {
    const raw = '💰 筹码 900（赌资）\n🏆 winnings 0（兑奖凭证）\n📊 累计买入 50';
    final r = read('chips', '[MCP_STRUCTURED_CONTENT]\n' + jsonEncode({'text': raw}));
    expect(r.winnings, 0);
    expect(r.isEmpty, isFalse);
    expect(read('chips', '💰 筹码 900').winnings, isNull);
    expect(read('chips', '我还有 winnings 900').winnings, isNull);
    expect(read('chips', '$raw\n🏆 winnings 55').winnings, isNull);
    expect(read('bj stand', '获胜，赢了 50 币').winnings, isNull);
  });

  test('explicit refusal is an item fact but never a successful purchase', () {
    for (final reason in [
      '你已经有了。prize mine 看看。', '已经装上了。', '已经拿过了。她每件只留一份。',
    ]) {
      final r = read('prize buy dice', '🎲 幸运骰？$reason', failed: true);
      expect(r.alreadyOwned, 'dice');
      expect(r.owned, {'dice'});
      expect(r.acquired, isNull);
      expect(r.winnings, isNull);
    }
    const short = '🎲 幸运骰 要 120 winnings——你只赢到 75。\n再去赢两把。';
    for (final failed in [true, false]) {
      final r = read('prize buy dice', short, failed: failed);
      expect(r.insufficient, 'dice');
      expect(r.prices['dice'], 120);
      expect(r.winnings, 75);
      expect(r.owned, isEmpty);
      expect(r.acquired, isNull);
    }
    expect(read('prize buy dice', short.replaceFirst('75', '130')).isEmpty, isTrue);
    expect(read('prize buy dice', '有人说你已经有了。').isEmpty, isTrue);
    expect(read('prize buy dice', '连接中断', failed: true).isEmpty, isTrue);
  });

  test('confirmed purchases and random duplicates remain distinct', () {
    const paid = '🎲 幸运骰\n\n拿到骰子。\n（图鉴已记录）\n$balance';
    final r = read('prize buy dice', paid);
    expect(r.acquired, 'dice');
    expect(r.owned, {'dice'});
    expect(r.winnings, 75);
    expect(read('prize buy dice', paid, failed: true).isEmpty, isTrue);
    expect(read('prize buy dice', '🎲 幸运骰\n用 prize equip hat 戴上。\n$balance').isEmpty, isTrue);
    expect(read('prize buy bulb', '💡 灯泡\n\n亮起来了。\n\n$balance').acquired, 'bulb');
    expect(read('prize buy bulb', '💡 灯泡\n我说灯泡买好了。\n$balance').isEmpty, isTrue);
    const draw = '机器转动。\n  🎧 耳机（价值 220 币）';
    final duplicate = read('gacha', '$draw\n重复了。\n$balance');
    expect(duplicate.winnings, 75);
    expect(duplicate.owned, isEmpty);
    expect(duplicate.prices, isEmpty);
    expect(duplicate.alreadyOwned, isNull);
    expect(duplicate.acquired, isNull);
    final first = read('gacha', '$draw\n  用 prize equip headphones 戴上。\n$balance');
    expect(first.acquired, 'headphones');
    expect(first.owned, {'headphones'});
  });
}
