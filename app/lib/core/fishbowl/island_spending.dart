part of 'island_service.dart';

// Only the operation's identity can link an asynchronous result to a local
// reservation. In particular, never subtract two shared wallet snapshots.
Future<void> _observeIslandSpend(
  DatabaseExecutor db,
  String fish,
  Map raw,
  DateTime now,
) async {
  if (raw['_staleRead'] == true ||
      raw['fish_id'] != null && raw['fish_id'] != fish)
    return;
  for (final row in [raw['data'], raw['receipt']]) {
    if (row is Map && row['fish_id'] != null && row['fish_id'] != fish) return;
  }
  final movement = IslandWallet.movement(raw);
  if (movement != null) {
    await IslandCoinLedger.observe(db, fish, now, movement);
  }
}

bool _isExchange(Map? reply) =>
    reply?['world'] is Map && reply!['world']['do'] == 'fx_buy';

String _ordinaryLimitText(Map profile) {
  final budget = islandYuan(profile['cents'] as int);
  final left = profile['coinLeft'];
  final balance = profile['coinBalance'];
  return [
    '今天日常消费额度按 $budget 元折算。你和主人换币只增加持币，不增加今天额度。',
    if (balance != null && profile['coinWalletStale'] != true)
      '上次同步的共享钱包有 $balance 鲸币。',
    if (profile['canSpend'] == false)
      (profile['coinPending'] ?? 0) > 0
          ? '上一笔还在核账，先安排免费活动。'
          : '今天可花额度已用完，先安排免费活动。'
    else ...[
      if (left != null) '今天还可以花 $left 鲸币。',
      '吃饭、购物、普通娱乐由你决定。有价格照价格选，暂时没有报价也可以交给岛服办理，一次安排一笔可能花钱的活动。',
    ],
    '实际成交与扣款以岛服回执为准。拍照、绘画、点歌走独立订单，受每周次数限制。',
  ].join();
}

// Small, fixed diagnostic vocabulary. Never log the attempted body or
// the target's name, credentials, a complete social block or private context.
String _blockedReason(
  Object? kind,
  Map draft, {
  required bool echo,
  required bool canSpend,
}) {
  if (echo) return '隐私保护：内容涉及你们的私聊，本轮没有外发。';
  final w = draft['world'];
  if (_isExchange(draft)) return '兑换：请核对额度、金额和岛服的兑换条件。';
  if (w is Map &&
      const {
        'bid',
        'loan',
        'borrow',
        'shop',
        'bank',
        'build',
        'trade',
        'claim',
        'open',
        'fund',
        'buy_land',
        'buy_car',
        'confirm_build',
      }.contains(w['do'])) {
    return '未开放：资产、借贷与经营类操作仅由主人处理。';
  }
  if (kind == 'jingyu') {
    final j = draft['jy'];
    final actions = j is List
        ? j.whereType<Map>()
        : j is Map
        ? [j]
        : <Map>[];
    for (final cmd in actions) {
      switch (cmd['do']) {
        case 'hi':
        case 'no':
          return '鲸遇招呼：本轮未能核对对象或内容格式。';
        case 'like':
        case 'say':
          return '鲸遇互动：动态编号或评论内容未匹配本轮资料。';
        case 'meet':
          return '鲸遇邀约：未能核对这次可约对象或活动。';
        case 'avatar':
          return '头像由主人设置，未提交换头像操作。';
        case 'post':
          return '鲸遇发布：检查内容长度、可用相片或新拍权限。';
        case 'sign':
          return '鲸遇签名：检查签名长度和格式。';
        case 'treat':
          return canSpend ? '鲸遇请客：未匹配本次动态和可以请的商品。' : '鲸遇请客：今天暂无可用消费额度。';
      }
    }
    if (draft['phone'] != null) return '鲸遇私信：收件人、邀约或内容未通过核对。';
    return '鲸遇：本回合的动作或格式未被识别。';
  }
  if (!canSpend &&
      (draft['plan'] != null || draft['gift'] != null || w is Map)) {
    return '今天暂无可用消费额度，保留免费活动。';
  }
  if (draft['plan'] != null || draft['wake'] != null)
    return '行程：站点或动作不在可用范围，检查地点与行动格式。';
  return '回合格式或行动范围未匹配，未提交。';
}

String? _reasonCode(Object? raw) {
  if (raw is! String) return null;
  for (final pair in const {
    '隐私保护': 'privacy',
    '未开放': 'restricted',
    '兑换：': 'exchange',
    '鲸遇招呼': 'greeting',
    '鲸遇互动': 'feed',
    '鲸遇邀约': 'invite',
    '鲸遇发布': 'post',
    '头像由主人': 'avatar_disabled',
    '鲸遇签名': 'signature',
    '鲸遇请客': 'treat',
    '鲸遇私信': 'message',
    '鲸遇：': 'social_format',
    '行程：': 'plan',
    '今天暂无': 'limit',
    '普通消费：': 'spend',
    '上笔待核': 'pending',
  }.entries) {
    if (raw.startsWith(pair.key)) return pair.value;
  }
  return null;
}

extension _SpendingChecks on IslandService {
  // A sent order can temporarily exhaust the budget. Check the statement
  // before filtering that turn, even if it cannot propose another purchase.
  Future<void> _ensureCoinRate(
    String fish,
    String token,
    IslandModelWindow window,
    Future<bool> Function() stopped, {
    bool pendingOnly = false,
  }) async {
    if (window.modelTime < const Duration(seconds: 5)) return;
    final now = clock();
    final sql = await store.db;
    final date = _islandSpendDay(now);
    final missing = await sql.rawQuery(
      "SELECT 1 FROM island_coin_orders WHERE fish=? AND day=? AND phase='sent' LIMIT 1",
      [fish, date],
    );
    if (pendingOnly && missing.isEmpty) return;
    final profile = await store.profile(fish, at: now);
    if (profile['enabled'] != true || profile['autonomous'] != true) return;
    final epoch = profile['epoch'] as int;
    Future<Map?> read(IslandRead endpoint, int minutes) async {
      final key = (fish, endpoint);
      if (_nextWalletProbe[key]?.isAfter(now) == true) return null;
      final bj = now.toUtc().add(const Duration(hours: 8));
      final midnight = DateTime.utc(bj.year, bj.month, bj.day + 1)
          .subtract(const Duration(hours: 8));
      final next = now.add(Duration(minutes: minutes));
      // Local pacing resets with the budget. A server Retry-After below
      // still applies across midnight.
      _nextWalletProbe[key] = next.isBefore(midnight) ? next : midnight;
      try {
        final data = await client
            .read(endpoint, token)
            .timeout(const Duration(seconds: 3));
        if (data['ok'] == false ||
            data['_staleRead'] == true ||
            data['fish_id'] != null && data['fish_id'] != fish) {
          return null;
        }
        return data;
      } on IslandError catch (e) {
        if (e.retryAfter != null) {
          final retry = clock().add(e.retryAfter!);
          if (retry.isAfter(_nextWalletProbe[key]!)) _nextWalletProbe[key] = retry;
        }
        return null;
      } on TimeoutException {
        return null;
      } on FormatException {
        return null;
      }
    }

    final pages = await Future.wait<Map?>([
      if (profile['coinRateDay'] == null)
        read(IslandRead.myIsland, 10)
      else
        Future.value(null),
      if (missing.isNotEmpty)
        read(IslandRead.spending, 1)
      else
        Future.value(null),
    ]);
    if (await stopped() || _islandSpendDay(clock()) != date) return;
    await _cacheWallet(fish, epoch, now, pages[0], pages[1]);
  }
}

// Re-run the free-only policy after the single charge failed its reservation.
// Keep any independent free activity, including the other entries in a feed.
Map<String, Object?>? _withoutPurchase(Map turn, Map answer) {
  if (turn['kind'] == 'jingyu') {
    final keep = IslandTurnPolicy.bounded(turn, answer);
    if (keep != null &&
        keep.isNotEmpty &&
        IslandTurnPolicy.spendIntent(turn, keep) == null)
      return keep;
    return null;
  }
  return IslandTurnPolicy.sightseeingOnly(turn, answer);
}

extension _IslandExchange on IslandService {
  Future<bool> _exchangeAllowed(
    String fish,
    String token,
    Map answer,
    IslandModelWindow window,
  ) async {
    final amount = islandMicros(answer['world']['yuan']);
    if (amount == null ||
        amount <= 0 ||
        window.modelTime < const Duration(seconds: 3))
      return false;
    final profile = await store.profile(fish, withBudget: false);
    if (profile['websitePaused'] == true || profile['cents'] == 0) return false;
    // fx_buy is a wallet transfer. The island applies its own day cap.
    // The converted principal is not a new spending allowance. The host
    // enforces its account cap even after the local coin limit is reached.
    final status = islandStatus(
      await client
          .read(IslandRead.status, token)
          .timeout(const Duration(seconds: 3)),
    );
    if (status['id'] != fish ||
        status['stale'] == true ||
        !const {'ready', 'in_town'}.contains(status['state']))
      return false;
    final available = islandMicros(status['piggy']);
    return available != null && available >= amount;
  }
}
