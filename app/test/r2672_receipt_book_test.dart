import 'dart:convert';

import 'package:ai_companion_localfirst/core/mcp/cedar_receipt_book.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final start = DateTime.utc(2026, 1, 2);
  final scope = 'a' * 64;
  DateTime after(int seconds) => start.add(Duration(seconds: seconds));
  CedarReceiptNote? observe(
    CedarReceiptNote? previous,
    String command,
    String text, {
    int seconds = 0,
    bool failed = false,
    String game = 'arcade',
  }) => CedarReceiptNote.update(
    previous: previous,
    scope: scope,
    event: 'test-$seconds',
    now: after(seconds),
    game: game,
    action: 'cmd',
    params: {'command': command, 'slot': 1},
    text: text,
    failed: failed,
    settled: !failed,
  );

  const buy = 'prize buy dice';
  const short = '🎲 幸运骰 要 120 winnings——你只赢到 75。\n再去赢两把。';
  const duplicate = '🎲 幸运骰？已经拿过了。她每件只留一份。';
  String balance(int amount) => '💰 筹码 900（赌资）\n🏆 winnings $amount（兑奖凭证）';
  const tail = '''🎲 扭蛋机  ── 150 winnings 一抽
      → gacha   (随机)
💰 筹码 900 ｜ winnings 75
—— 想兑现哪件？''';
  const gift = '''【她留给你的】
   ✅ 🎲 幸运骰  120 币
      一颗骰子。
      → prize buy dice''';
  const all = '''走到兑奖柜台前。
【她为你戴的】
    🎩 帽子  20 币
      → prize buy hat
$gift
【游戏厅装修】
    💡 灯泡  35 币
      → prize buy bulb
$tail''';

  test('a fresh refusal uses winnings and is cleared when the price is met', () {
    var note = observe(null, buy, short, failed: true)!;
    expect(note.describe(start), contains('120'));
    expect(note.describe(start), contains('75'));
    expect(note.issue(buy, start), contains('winnings'));
    expect(note.issue('prize buy other', start), isEmpty);
    expect(note.issue('prize buy dice extra', start), isEmpty);
    expect(note.issue(buy, after(3600)), isEmpty);
    note = observe(note, 'chips', balance(119), seconds: 1)!;
    expect(note.issue(buy, after(1)), isNotEmpty);
    note = observe(note, 'chips', balance(120), seconds: 2)!;
    expect(note.issue(buy, after(2)), isEmpty);
    expect(note.describe(after(2)), isNot(contains('幸运骰')));
    note = observe(note, 'chips', balance(10), seconds: 3)!;
    expect(note.issue(buy, after(3)), isEmpty);
  });

  test('the lookup route outlives a balance until rejected or expired', () {
    var note = observe(null, 'chips', balance(75))!;
    note = observe(note, 'bj stand', '结算完毕', seconds: 2)!;
    expect(note.describe(after(2)), contains('chips'));
    expect(note.describe(after(2)), isNot(contains('75')));
    expect(note.describe(after(7 * 86400)), isEmpty);
    final changed = observe(note, 'chips', '未知指令 chips', failed: true, seconds: 4);
    expect(changed?.describe(after(4)) ?? '', isNot(contains('chips')));
  });

  test('a wager invalidates the observed balance without estimating from chips', () {
    var note = observe(null, buy, short)!;
    note = observe(note, 'prize mine', '【我的兑奖券】\n装修：\n💡 灯泡', seconds: 1)!;
    expect(note.issue(buy, after(1)), isNotEmpty);
    note = observe(note, 'bj stand', '这一局赢了 600 筹码。', seconds: 2)!;
    expect(note.issue(buy, after(2)), isEmpty);
    expect(note.describe(after(2)), isNot(contains('75')));
    expect(note.describe(after(2)), isNot(contains('600')));
    expect(note.describe(after(2)), contains('灯泡'));
  });

  test('recent precise ownership advises briefly and expires from context at seven days', () {
    final rejected = observe(null, buy, short, failed: true);
    final note = observe(rejected, buy, duplicate, failed: true)!;
    expect(note.describe(start), isNot(contains('额度不足')));
    expect(note.describe(start), contains('幸运骰(dice)'));
    expect(note.issue(' PRIZE   BUY DICE ', after(3599)), contains('已持有'));
    expect(note.issue('prizes buy dice', start), isNotEmpty);
    expect(note.issue('gacha', start), isEmpty);
    expect(note.issue(buy, after(3600)), isEmpty);
    expect(note.describe(after(7 * 86400 - 1)), contains('幸运骰'));
    expect(note.describe(after(7 * 86400)), isEmpty);
    expect(note.describe(after(-1)), isEmpty);
  });

  test('only a complete regular cabinet can withdraw earlier holdings', () {
    const draw = '转动。 \n👓 眼镜（价值 350 币）\n用 prize equip glasses 戴上。\n'
        '💰 筹码 900 ｜ 🏆 winnings 75';
    var note = observe(null, 'gacha', draw)!;
    note = observe(note, 'prize browse', all, seconds: 1)!;
    expect(note.issue(buy, after(1)), isNotEmpty);
    const partial = '走到兑奖柜台前。\n$gift\n$tail';
    note = observe(note, 'prize browse gift', partial.replaceFirst('✅ ', ''), seconds: 2)!;
    expect(note.issue(buy, after(2)), isNotEmpty);
    note = observe(note, 'prize browse', all.replaceFirst('✅ ', ''), seconds: 3)!;
    expect(note.issue(buy, after(3)), isEmpty);
    expect(note.describe(after(3)), isNot(contains('幸运骰')));
    expect(note.describe(after(3)), contains('眼镜'));
    expect(note.issue('gacha', after(3)), isEmpty);
  });

  test('a changed price on the relevant row invalidates even a partial quote', () {
    final old = observe(null, buy, short, failed: true);
    const page = '走到兑奖柜台前。\n$gift\n$tail';
    final cheaper = page.replaceFirst('✅ ', '').replaceFirst('120 币', '40 币');
    final updated = observe(old, 'prize browse gift', cheaper, seconds: 1)!;
    expect(updated.issue(buy, after(1)), isEmpty);
    expect(updated.describe(after(1)), isNot(contains('120')));
  });

  test('inventory names remain useful without guessing an ID after serialization', () {
    final note = observe(null, 'prize mine', '【我的兑奖券】\n装修：\n💡 灯泡')!;
    final data = jsonDecode(jsonEncode({'1': note.toJson()}));
    final restored = CedarReceiptNote.decode(data)['1']!;
    expect(restored.describe(start, compact: true), contains('灯泡'));
    expect(restored.issue('prize buy bulb', start), isEmpty);
    expect(restored.version, note.version);
  });

  test('parameter hints omit the raw reply and clear after success or expiry', () {
    final note = observe(null, 'mix', '参数无效：synthetic_private_value',
        game: 'bar', failed: true)!;
    expect(note.describe(start), contains('参数'));
    expect(jsonEncode(note.toJson()), isNot(contains('synthetic_private_value')));
    expect(note.describe(after(3600)), isEmpty);
    final done = observe(note, 'mix', '已完成。', game: 'bar', seconds: 1);
    expect(done?.describe(after(1)) ?? '', isEmpty);
  });
}
