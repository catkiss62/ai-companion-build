import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_coin_ledger.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_wallet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fishbowl_dsh_chat_test.dart' show IslandFixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test(
    'wallet headers separate a grouped family balance from a split quote',
    () {
      for (final prefix in ['', '【我的】\n']) {
        final wallet = IslandWallet.snapshot({
          'topic': '我的',
          'text':
              '${prefix}鲸币 2,504（一个主人的鱼共用），住在民宿\n'
              '饭票 ¥9.99\n兑换所现在买一枚鲸币 ¥0.005\n'
              '我的：\n鲸币 998\n兑换所现在买一枚鲸币 ¥0.090',
        }, null);
        expect(wallet, {'coinBalance': '2504', 'coinRate': '0.005'});
      }
    },
  );

  test('no quote taken from ads, quoted costs or malformed amounts', () {
    for (final text in [
      '鲸币 25,04',
      '鲸币 1,0000',
      '广告\n鲸币 2,000\n饭票 ¥9.99\n兑换所现在买一枚鲸币 ¥1',
      '岛上活动：收费 12 鲸币，你钱包现在 500 鲸币。',
    ]) {
      expect(
        IslandWallet.snapshot({'topic': '我的', 'text': text}, null),
        isEmpty,
      );
    }
    expect(
      IslandWallet.snapshot({'text': '鲸币 2,400\n商品广告\n兑换所现在买一枚鲸币 ¥1'}, null),
      {'coinBalance': '2400'},
    );
  });

  test(
    'planning and diagnostics use the ledger rate even if the last page had no price',
    () async {
      final f = IslandFixture();
      await f.open();
      final db = await f.store.db;
      await f.store.configure('me', 150, islandQuotas);
      Future<Map> diagnostics() async =>
          (await f.service.diagnostics())['wallet'] as Map;
      Future<String> hint() async =>
          IslandWallet.allowanceText((await f.service.current())!);
      expect((await diagnostics())['budgetRate'], 'reference');
      expect(await hint(), contains('按岛服起步价暂估上限 375 鲸币'));
      expect((await f.service.current())!['coinRateDay'], isNull);
      expect(await hint(), isNot(contains('1.50')));
      await IslandCoinLedger.sync(
        db,
        'me',
        f.now.subtract(const Duration(days: 1)),
        {'coinRate': '0.005'},
      );
      expect((await diagnostics())['budgetRate'], 'previous');
      expect(await hint(), contains('上次汇价估算'));
      expect(await hint(), contains('300 鲸币'));
      await IslandCoinLedger.sync(db, 'me', f.now, {'coinRate': '0.006'});
      final text = await hint();
      expect(text, contains('上限 250 鲸币，当前可用 250 鲸币'));
      expect(text, contains('首次上牌和购置税单独结算'));
      expect(text, isNot(contains('元')));
      expect(text, isNot(contains('估算')));
      final report = await diagnostics();
      expect(report['budgetRate'], 'today');
      expect(report['quote'], false);
      expect(report['hasAssetSpend'], false);
      expect(report['dailyPending'], false);
      expect(jsonEncode(report), isNot(contains('0.006')));
      expect(jsonEncode(report), isNot(contains('250')));
    },
  );

  test(
    'the remaining daily allowance never equals a copied household balance',
    () {
      const values = {
        'coinLimit': '300',
        'coinLeft': '215',
        'coinBalance': '985',
      };
      expect(IslandWallet.allowanceText(values), contains('当前可用 215 鲸币'));
      expect(IslandWallet.allowanceText(values), contains('共享钱包有 985 鲸币'));
      expect(
        IslandWallet.allowanceText({...values, 'coinWalletStale': true}),
        isNot(contains('985')),
      );
    },
  );
}
