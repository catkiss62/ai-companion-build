import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'island_client.dart' show islandAmount, islandMicros, islandWorldRefused;

part 'island_asset_movement.dart';

/// Read-only projections. A balance belongs to the family, not to this fish.
/// Neither a change in balance nor an advertised price proves a purchase.
abstract final class IslandWallet {
  static const _number = r'\d{1,12}(?:\.\d{1,6})?';
  static const _grouped = r'\d{1,3}(?:,\d{3}){1,3}(?:\.\d{1,6})?';
  static final _balance = RegExp(
    '^(?:共享)?鲸币(?:余额)?\\s*[：:]?\\s*($_number|$_grouped)'
    r'\s*枚?\s*(?:[（(](?:一个主人的鱼共用|同一主人的鱼共用|一家共用|共享)[）)])?'
    r'(?:\s*[，,]\s*住在[^，,。；;]+)?[。]?$',
  );
  static const _tickets = '饭票(?:余额)?\\s*[：:]?\\s*[¥￥]\\s*$_number';
  static final _ticketLine = RegExp('^$_tickets[；;。]?\$');
  static final _rate = RegExp(
    '^(?:$_tickets\\s*[；;，,]\\s*)?'
    '兑换所(?:现在)?买(?:一|1)枚鲸币\\s*[：:]?\\s*[¥￥]\\s*($_number)[。]?\$',
  );

  static String _tag(Object? v) => v is String ? v.trim().toLowerCase() : '';

  static const _notices = {
    'notice',
    'board',
    'announce',
    'announcement',
    'bulletin',
    'promo',
    'ad',
    'advertisement',
  };

  static bool _usable(Map row) =>
      row['_staleRead'] != true &&
      row['stale'] != true &&
      (row['currency'] == null || row['currency'] == 'CNY') &&
      !_notices.contains(_tag(row['tell_kind'])) &&
      !_notices.contains(_tag(row['kind'])) &&
      _tag(row['scope']) != 'board' &&
      _tag(row['what']) != 'world_board';

  static String? _decimal(Object? v) {
    if (v is! String && v is! num) return null;
    final amount = islandAmount(v is String ? v.trim() : v);
    return amount.isEmpty ? null : amount;
  }

  // Compare at the same precision as the app ledger. Never pick whichever
  // of two disagreeing fields would produce the more favourable result.
  static String? _same(Iterable<Object?> fields) {
    String? found;
    for (final value in fields) {
      if (value == null) continue;
      final amount = _decimal(value);
      if (amount == null ||
          found != null && islandMicros(found) != islandMicros(amount)) {
        return null;
      }
      found ??= amount;
    }
    return found;
  }

  /// The setting is in yuan. The planner gets the ledger's own conversion,
  /// separate from the family's balance. A missing quote is not zero.
  static String allowanceText(Map profile) {
    final limit = islandAmount(profile['coinLimit']);
    final used = islandAmount(
      profile['coinReferenceUsed'] ?? profile['coinSpent'],
    );
    final balance = islandAmount(profile['coinBalance']);
    final visual = islandAmount(profile['coinVisualEquivalent']);
    final estimate = profile['coinRateMissing'] == true
        ? '按岛服起步价暂估'
        : profile['coinRateEstimated'] == true
        ? '按上次汇价估算'
        : '';
    final pending =
        (profile['coinPending'] ?? 0) > 0 ||
        (profile['coinAwaitingReceipt'] ?? 0) > 0;
    return [
      if (limit.isNotEmpty && (islandMicros(limit) ?? 0) > 0)
        '今天日常消费参考$estimate $limit 鲸币。每日参考金额和钱包余额是两回事。'
        '每日消费参考仅供你衡量当天的开销，花多少取决于当天的兴趣和安排。'
        '没有省钱任务，也不用刻意接近或花完参考金额。'
        '没遇到感兴趣的事情，一分钱不花也很好，遇到特别喜欢的事情，偶尔超出也没关系。'
      else
        '今天没有日常消费参考，自主决定花费。',
      if ((islandMicros(used) ?? 0) > 0)
        '本机今日已确认日常花费${profile['coinDirectEquivalent'] != null ? '折合约' : ''} $used 鲸币。',
      if ((islandMicros(visual) ?? 0) > 0)
        '今日单独拍照、绘画另计约 $visual 鲸币，实际已扣，不占日常参考。',
      if (pending) '另有订单等岛服核实。',
      if (balance.isNotEmpty && profile['coinWalletStale'] != true)
        '上次同步的共享钱包有 $balance 鲸币。',
      '换币不算消费。购车、首次上牌和购置税单独结算。',
    ].join();
  }

  static String _photoPlan(Object? plan) {
    if (plan is! Map) return '';
    final days = plan['daysLeft'];
    final done = plan['done'];
    if (days is! int || days < 1 || days > 7 || done is! int || done < 0) {
      return '';
    }
    final making = plan['making'];
    final pending = plan['pending'];
    final undated = plan['undated'];
    return [
      '按北京时间，本周还剩$days天（含今天）。今天普通照片已用$done次（按已完成订单计）',
      if (making is int && making > 0) '，另有$making单制作中',
      if (pending is int && pending > 0) '，$pending单待核实',
      '。',
      if (undated is int && undated > 0) '本周另有$undated单普通照片下单时间不明，仅计入周占用。',
    ].join();
  }

  /// The only counters advertised as independent of the daily reference
  /// are visual orders. Other media remain under ordinary spending guidance.
  static String creationGuide(Map profile, {required bool photoGuide}) {
    final left = profile['mediaLeft'];
    const names = {'photo': '普通照片', 'art': '艺术照片', 'paint': '定制绘画'};
    final limits = profile['quotas'];
    String? quota(String kind) {
      final n = left is Map ? left[kind] : null;
      if (n is! int || n < 0 || n > 9999) return null;
      final cap = limits is Map ? limits[kind] : null;
      return cap is int && cap >= n && cap <= 9999 ? '$n/$cap' : '$n';
    }

    final remaining = <String>[
      for (final item in names.entries)
        if (quota(item.key) case final String count) '${item.value}$count次',
    ];
    final plan = profile['photoPlan'];
    final days = plan is Map ? plan['daysLeft'] : null;
    final canPhotograph = left is Map &&
        const ['photo', 'art'].any((k) => quota(k) != null && left[k] > 0);
    final song = quota('song');
    return [
      if (remaining.isNotEmpty)
        '本周单独下单剩余${remaining.join('、')}，北京时间周一零点重置。'
        '${_photoPlan(plan)}'
        '拍照和绘画单独计次，仍需实际付费，不占日常消费参考。',
      if (canPhotograph && days is int && days > 1 && days <= 7)
        '每周次数有限，记得给之后几天可能遇到的新鲜事留些机会，遇到特别喜欢的场景也可以多拍。',
      if (song != null)
        '岛内点歌本机本周剩余$song次，费用计入日常消费参考。',
      if (photoGuide)
        '普通照片通常接近原本形象，适合合影留念。艺术照片重在体验不同画风。'
        '两类都看店铺预设，参考公开介绍、方子名和看过的成片，资料少时也可试试。'
        '没看到的样图和店家提示词别猜。定制绘画由你自己构思，亲自写出想要的场景、人物、服装、动作、构图和画风。',
    ].join();
  }

  static Map<String, dynamic> snapshot(Map? mine, Map? bill) {
    final out = <String, dynamic>{};
    if (mine != null &&
        _usable(mine) &&
        mine['ok'] != false &&
        (mine['topic'] == null || mine['topic'] == '我的')) {
      // The official look response also lists bids and assets lower down.
      // Only the fixed wallet header carries balances and exchange prices.
      final text = mine['text'];
      final lines = text is String
          ? text
                .trim()
                .split(RegExp(r'[\r\n]+'))
                .map((l) => l.trim())
                .where((l) => l.isNotEmpty)
                .take(4)
                .toList()
          : <String>[];
      if (lines.isNotEmpty &&
          const {'我的：', '我的:', '【我的】'}.contains(lines.first)) {
        lines.removeAt(0);
      }
      final header = lines.isEmpty
          ? null
          : _balance.firstMatch(lines.first.trim());
      // The ticket balance and the exchange quote can be separate lines.
      // Never scan past the account header into listings or other text.
      final split = lines.length >= 3 && _ticketLine.hasMatch(lines[1]);
      final price = header == null || lines.length < 2
          ? null
          : _rate.firstMatch(lines[split ? 2 : 1]);
      final balance = _same([
        mine['balance_coin'],
        mine['coin_balance'],
        mine['balance_coins'],
        header?[1]?.replaceAll(',', ''),
      ]);
      final rate = _same([
        mine['yuan_per_coin'],
        mine['coin_rate_yuan'],
        mine['coin_price_yuan'],
        price?[1],
      ]);
      if (balance != null &&
          mine['coin_known'] != false &&
          mine['coin_stale'] != true) {
        out['coinBalance'] = balance;
      }
      if (rate != null &&
          islandMicros(rate)! > 0 &&
          mine['coin_stale'] != true &&
          mine['rate_stale'] != true) {
        out['coinRate'] = rate;
      }
      final account =
          mine['fish_id'] ??
          (bill != null && _usable(bill) && bill['ok'] != false
              ? bill['fish_id']
              : null);
      if (header != null &&
          text is String &&
          account is String &&
          mine['topic'] == '我的' &&
          mine['coin_stale'] != true) {
        final ids = _ownerBidLine.allMatches(text).map((m) => m[1]!).toSet();
        if (ids.isNotEmpty) {
          out['ownerAuctionFish'] = account;
          out['ownerAuctionIds'] = ids.toList();
        }
      }
    }
    if (bill == null ||
        !_usable(bill) ||
        bill['ok'] == false ||
        (mine?['fish_id'] != null &&
            bill['fish_id'] != null &&
            mine?['fish_id'] != bill['fish_id'])) {
      return out;
    }
    final items = bill['items'];
    if (items is! List) return out;
    final history = <Map<String, dynamic>>[];
    final keys = <String>[];
    // Keep separate anonymous rows with the same millisecond and price.
    // Hash the label to avoid caching names or shop details in the profile.
    for (final row in items.whereType<Map>()) {
      final payer = row['paid_by'];
      final account = bill['fish_id'] ?? mine?['fish_id'];
      if (row['fish_id'] != null && row['fish_id'] != account ||
          payer is Map &&
              payer['fish_id'] != null &&
              payer['fish_id'] != account) {
        continue;
      }
      if (!_bills.contains(row['kind']) ||
          row.containsKey('data') ||
          row.containsKey('receipt')) {
        continue;
      }
      final tx = movement(row);
      if (tx == null ||
          !const {'done', 'refund'}.contains(tx['finalState']) ||
          tx['coins'] == null) {
        continue;
      }
      // Keep typed references for local reconciliation, never the raw row.
      history.add(tx);
      final label = row['label'];
      keys.add(
        label is String && label.length <= 1024
            ? sha256.convert(utf8.encode(label)).toString()
            : '',
      );
    }
    if (history.isNotEmpty) {
      out['coinHistory'] = history;
      out['coinStatementKeys'] = keys;
      if (bill['fish_id'] != null) out['coinStatementFish'] = bill['fish_id'];
    }
    if (bill['fish_id'] != null &&
        history.length == items.length &&
        history.every((row) => (row['at'] as int) > 0)) {
      out['coinStatementKnown'] = true;
    }
    return out;
  }

  static const _bills = {
    'isle_coin',
    'isle',
    'auction',
    'seat',
    'places',
    'visit',
    'social',
  };
  // The final component of a DSH/AstrBot isle line is the shortfall, not the
  // price of the entire order. Require the ledger's own amount to agree.
  static final _topUp = RegExp(
    r'^「[^「」\r\n·]{1,64}」(?:（[^（）\r\n·]{1,64}）)? · [^·\r\n]{1,100}'
    ' ($_number) 鲸币 · 饭票换 ($_number) 鲸币 [¥￥]($_number)\$',
  );
  static final _exchange = RegExp(
    '^换到\\s*($_number)\\s*鲸币[，,]\\s*付了\\s*[¥￥]($_number)\\s*饭票[。]?\$',
  );
  static final _auto = RegExp(
    '^(?:自动)?(?:补兑|兑换|换)了?\\s*($_number)\\s*枚?鲸币'
    '(?:[，,]\\s*每枚\\s*[¥￥]($_number))?'
    '(?:[，,]\\s*(?:扣|付|花)了?\\s*[¥￥]($_number)\\s*(?:饭票)?)?[。]?\$',
  );
  static final _id = RegExp(r'^[a-zA-Z0-9_.:-]{1,128}$');
  static final _ref = RegExp(r'^[a-zA-Z0-9_-]{1,40}$');

  static String? _identifier(Object? value) =>
      (value is String || value is int && value >= 0) && _id.hasMatch('$value')
      ? '$value'
      : null;

  static int _at(Object? raw) {
    if (raw is! num && raw is! String) return 0;
    final t = num.tryParse('$raw');
    if (t == null || !t.isFinite || t <= 0) return 0;
    final ms = t >= 1000000000000 ? t : t * 1000;
    return ms > 4102444800000 ? 0 : ms.round();
  }

  /// An acknowledgement may precede the actual charge. In particular,
  /// neither ok:true nor an advertised fee settles a pending reservation.
  static String _state(
    Map row, {
    required bool pending,
    required bool posted,
    required bool refund,
    required bool paid,
  }) {
    final state = row['state'];
    final code = row['code'];
    final ok = row['ok'];
    if (pending ||
        const {
          'timeout',
          'unknown',
          'unavailable',
          'duplicate',
        }.contains(code)) {
      return 'pending';
    }
    if (ok != false &&
        (state == 'refunded' || refund && (state == null || state == 'done'))) {
      return 'refund';
    }
    if (islandWorldRefused(row) ||
        state == 'refused' ||
        state == null && code == 'refused') {
      return ok != true && !paid ? 'refused' : 'pending';
    }
    if (ok == false) return 'pending';
    if (const {'done', 'completed', 'arrived'}.contains(state) &&
            (ok == true || posted && ok == null) ||
        state == null && (posted || ok == true && code == 'done')) {
      return 'done';
    }
    return 'pending';
  }

  /// Parse an event envelope, an action receipt, or a spending.items row.
  /// Missing amounts remain absent even when the other currency is zero.
  static Map<String, dynamic>? movement(Map raw) {
    if (!_usable(raw)) return null;
    final tag = raw['kind'];
    final bill = _bills.contains(tag);
    final fee = tag == 'outside_fee';
    final automatic = tag == 'decided';
    final service = tag == 'service';
    if (tag != null &&
        !bill &&
        !fee &&
        !automatic &&
        !service &&
        tag != 'outside_receipt') {
      return null;
    }
    final data = raw['data'] ?? raw;
    if (data is! Map || !_usable(data)) return null;
    if (automatic && data['source'] != 'auto') return null;
    final row = data['receipt'] ?? data;
    if (row is! Map || !_usable(row)) return null;
    final parts = [raw, data, row];
    for (final part in parts) {
      final payer = part['paid_by'];
      if (payer is Map &&
          payer['fish_id'] != null &&
          parts.any(
            (p) => p['fish_id'] != null && p['fish_id'] != payer['fish_id'],
          )) {
        return null;
      }
    }
    for (final field in [
      'fish_id',
      'turn_id',
      'receipt_id',
      'order_id',
      'ref',
    ]) {
      final ids = parts
          .map((m) => m[field])
          .where((v) => v != null)
          .map((v) => '$v')
          .toSet();
      if (ids.length > 1) return null;
    }
    Object? field(String key) => row[key] ?? data[key] ?? raw[key];
    final action = field('action') ?? field('do');
    final asset = _assetContext(field, tag, action);
    // Some /isle/act responses contain only ok/code/text. In that case
    // accept only the complete, fixed success sentence from the island.
    final plainExchange =
        tag == null &&
            action == null &&
            row['ok'] == true &&
            row['code'] == 'done' &&
            row['text'] is String
        ? _exchange.firstMatch(row['text'])
        : null;
    final receipt = _identifier(field('receipt_id'));
    var turn = _identifier(field('turn_id'));
    if (field('turn_id') != null && turn == null ||
        field('receipt_id') != null && receipt == null) {
      return null;
    }
    // A description, event id or arbitrary service ref cannot identify an order.
    final ref = field('ref');
    final immediate =
        ref is String && RegExp(r'^ia_[a-f0-9]{32}$').hasMatch(ref);
    if (immediate && turn != null && turn != ref) return null;
    final canLink =
        fee ||
        automatic ||
        bill ||
        tag == 'outside_receipt' ||
        (tag == null && receipt != null && row['state'] != null) ||
        plainExchange != null ||
        action is String && action.startsWith('isle:') ||
        immediate ||
        field('do') is String;
    if (canLink && ref is String && _ref.hasMatch(ref)) turn ??= ref;
    final identified = receipt != null || turn != null;
    final isReceipt =
        immediate ||
        tag == 'outside_receipt' ||
        row['state'] != null ||
        raw['receipt_pending'] == true ||
        plainExchange != null ||
        action is String;
    if (!bill && !fee && !automatic && !service && !isReceipt) return null;
    // outside_fee.amount_yuan is only the conversion component. A fee quote
    // or a spent_yuan copied from another context cannot substitute for it.
    final rawYuan = fee || bill
        ? row['amount_yuan']
        : row['spent_yuan'] ?? row['amount_yuan'];
    final exchangeLine = tag == 'isle' && row['label'] is String
        ? _exchange.firstMatch(row['label'])
        : plainExchange;
    final exchange =
        automatic ||
        action == 'isle:fx_buy' ||
        action == 'fx_buy' ||
        exchangeLine != null;
    if (tag == 'isle' && rawYuan == null && exchangeLine != null) return null;
    final rawCoins = [
      row['amount_coin'],
      if (!fee) row['spent_coin'],
      if (tag == 'isle_coin' || tag == 'isle' || tag == 'auction' || exchange)
        row['coin'],
    ];
    bool negative(Object? x) =>
        bill && (x is String && x.startsWith('-') || x is num && x < 0);
    Object? magnitude(Object? x) => negative(x) ? '$x'.substring(1) : x;
    var yuan = _decimal(magnitude(rawYuan));
    var coins = _same(rawCoins.map(magnitude));
    if (rawYuan != null && yuan == null ||
        rawCoins.any((x) => x != null) && coins == null) {
      return null;
    }
    final refund =
        negative(rawYuan) && islandMicros(yuan)! > 0 ||
        rawCoins.any(negative) && islandMicros(coins)! > 0;
    var label = fee || tag == 'seat'
        ? '座位费'
        : automatic
        ? '自动补兑'
        : exchange
        ? '兑换鲸币'
        : '岛上消费';
    if (tag == 'isle' && row['label'] is String && yuan != null) {
      final m = _topUp.firstMatch(row['label']);
      if (m != null) {
        if (islandMicros(yuan) != islandMicros(m[3]) ||
            islandMicros(yuan) == 0 ||
            islandMicros(m[2])! <= 0 ||
            islandMicros(m[2])! > islandMicros(m[1])!) {
          return null;
        }
        coins = _same([coins, m[1]]);
        if (coins == null) return null;
        label = '岛上消费（含补兑）';
      }
    }
    final line = automatic ? row['facts'] : field('text') ?? row['reason'];
    if (exchange) {
      final m =
          exchangeLine ??
          (line is String
              ? (automatic ? _auto : _exchange).firstMatch(line.trim())
              : null);
      if (m != null) {
        final cost = m[automatic ? 3 : 2];
        coins = _same([coins, m[1]]);
        yuan = _same([yuan, cost]);
        if (coins == null || cost != null && yuan == null) return null;
      }
    }
    if (coins == null && yuan == null && !(identified && isReceipt)) {
      return null;
    }
    if (tag == 'isle_coin' && coins == null) return null;
    final positiveYuan = yuan != null && islandMicros(yuan)! > 0;
    final auctionPhase = asset['auctionPhase'];
    final finalState = _state(
      auctionPhase == null || _auctionPhase(row['state']) == null
          ? row
          : {...row, 'state': 'done'},
      pending: parts.any((m) => m['receipt_pending'] == true),
      posted: fee || bill || automatic || service,
      refund: refund || auctionPhase == 'refund' || auctionPhase == 'released',
      paid: positiveYuan || coins != null && islandMicros(coins)! > 0,
    );
    final direct =
        positiveYuan &&
        !fee &&
        tag != 'isle' &&
        !(action is String && action.startsWith('isle:'));
    final kind = finalState == 'refund'
        ? 'refund'
        : exchange
        ? 'exchange'
        : coins != null || direct
        ? 'purchase'
        : 'other';
    return {
      'at': _at(field('ts')),
      if (field('fish_id') != null) 'fish_id': field('fish_id'),
      if (fee || bill)
        'entryId': ?_identifier(
          field('entry_id') ?? field('event_id') ?? raw['id'],
        ),
      'label': kind == 'refund'
          ? '退款'
          : kind == 'other'
          ? '岛上账务'
          : label,
      'kind': kind,
      'coins': ?coins,
      'yuan': ?yuan,
      'turn': ?turn,
      'receipt': ?receipt,
      ...asset,
      if (const {
        'plan',
        'wake',
        'isle:plan',
        'isle:wake',
        'replies',
      }.contains(action))
        'routeTotal': true,
      'finalState': finalState,
    };
  }
}
