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
      raw['fish_id'] != null && raw['fish_id'] != fish) {
    return;
  }
  for (final row in [raw['data'], raw['receipt']]) {
    if (row is Map && row['fish_id'] != null && row['fish_id'] != fish) return;
  }
  final movement = IslandWallet.movement(raw);
  if (movement != null) {
    await IslandCoinLedger.observe(db, fish, now, movement);
  }
}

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
      if (left != null)
        profile['coinRateEstimated'] == true
            ? '按上次汇价估算，今天还可以花约 $left 鲸币。'
            : '今天还可以花 $left 鲸币。'
      else if (profile['coinRateMissing'] == true)
        '尚未取到换算价，鲸币额度待核实。',
      '吃饭、购物、普通娱乐由你决定。一次可以安排多站消费，有报价按总额选择，普通活动暂时没有报价也可以交给岛服，按实际回执记账。',
    ],
    '实际成交与扣款以岛服回执为准。拍照、绘画、点歌走独立订单，受每周次数限制。',
  ].join();
}

/// Read-only device reconciliation. The plugin is still the only dispatcher.
/// The UI, background service and the two Flutter engines share one cooldown.
extension IslandWalletSync on IslandService {
  Future<void> syncIslandWallet({Future<bool> Function()? cancelled}) async {
    final binding = await _binding();
    if (binding == null || await cancelled?.call() == true) return;
    final fish = binding['id'] as String;
    final now = clock();
    final f = await store.profile(fish, withBudget: false);
    if (f['enabled'] != true ||
        f['autonomous'] != true ||
        f['state'] == 'paused' ||
        f['websitePaused'] == true) {
      return;
    }
    final epoch = f['epoch'] as int;
    final db = await store.db;
    final date = _islandSpendDay(now);
    // A single indexed probe on idle ticks, no scan over all day's charges.
    final status = (await db.rawQuery(
      "SELECT (SELECT rate FROM island_coin_days WHERE fish=? AND day=?) AS rate, "
      "EXISTS(SELECT 1 FROM island_coin_orders WHERE fish=? AND phase='sent' "
      "AND day=?) AS pending",
      [fish, date, fish, date],
    )).single;
    final noQuote = status['rate'] == null;
    final pending = status['pending'] == 1;
    bool due(String field) =>
        now.millisecondsSinceEpoch - (f[field] as int? ?? 0) >=
        const Duration(minutes: 30).inMilliseconds;
    final refresh = dshOnline && due('coinBalanceAt');
    final bills = pending || (dshOnline && due('coinHistoryAt'));
    if (!noQuote && !refresh && !bills || await cancelled?.call() == true) {
      return;
    }
    await Future.wait([
      if (noQuote || refresh) _walletRead(binding, epoch, IslandRead.myIsland),
      if (bills) _walletRead(binding, epoch, IslandRead.spending),
    ]);
  }

  Future<void> _walletRead(
    Map<String, dynamic> binding,
    int epoch,
    IslandRead page,
  ) {
    final key = (binding['id'] as String, epoch, page);
    return _walletReads[key] ??= _probeWallet(binding, epoch, page)
        .whenComplete(() {
          _walletReads.remove(key);
        });
  }

  Future<void> _probeWallet(
    Map<String, dynamic> binding,
    int epoch,
    IslandRead page,
  ) async {
    final fish = binding['id'] as String;
    final nonce = binding['nonce'] as String;
    if (!await sameIslandOwner(nonce, epoch)) return;
    final now = clock();
    final ms = now.millisecondsSinceEpoch;
    final bj = now.toUtc().add(const Duration(hours: 8));
    final midnight = DateTime.utc(
      bj.year,
      bj.month,
      bj.day + 1,
    ).subtract(const Duration(hours: 8));
    final mine = page == IslandRead.myIsland;
    final next = now.add(Duration(minutes: mine ? 10 : 2));
    final ref = 'wallet:${page.name}';
    final claimed = await (await store.db).transaction((txn) async {
      await txn.insert('island_report_attempts', {
        'fish': fish,
        'ref': ref,
        'n': 0,
        'retry_at': 0,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      return await txn.rawUpdate(
            'UPDATE island_report_attempts SET retry_at=? WHERE fish=? AND ref=? AND retry_at<=? '
            'AND EXISTS(SELECT 1 FROM fish WHERE id=? AND epoch=? AND enabled=1)',
            [
              (next.isBefore(midnight) ? next : midnight)
                  .millisecondsSinceEpoch,
              fish,
              ref,
              ms,
              fish,
              epoch,
            ],
          ) ==
          1;
    });
    if (!claimed || !await sameIslandOwner(nonce, epoch)) return;
    try {
      final data = await client
          .read(page, binding['token'] as String)
          .timeout(const Duration(seconds: 3));
      if (data['ok'] == false ||
          data['_staleRead'] == true ||
          data['stale'] == true ||
          data['fish_id'] != null && data['fish_id'] != fish ||
          !await sameIslandOwner(nonce, epoch)) {
        return;
      }
      await _cacheWallet(
        fish,
        epoch,
        now,
        mine ? data : null,
        mine ? null : data,
      );
    } on IslandError catch (e) {
      await _readFailure(fish, ref, e);
    } on TimeoutException {
      // An earlier confirmed rate remains an estimate, never a fresh quote.
    } on FormatException {
      // No wallet fields are derived from an invalid response.
    }
  }

  // Re-evaluate the unchanged action after a quote, without asking the model
  // again. Never delay free social actions, or a turn near its deadline.
  Future<IslandVerdict> _reviewPrice(
    _DshCall call,
    Map<String, dynamic> initial,
    IslandVerdict Function(Map<String, dynamic>) evaluate, {
    IslandModelWindow? window,
  }) async {
    final first = evaluate(initial);
    if (!first.needsQuote ||
        !call.writes && call.owner ||
        window != null && window.modelTime < const Duration(seconds: 4)) {
      return first;
    }
    await call.check();
    await _walletRead(call.binding, call.epoch, IslandRead.myIsland);
    await call.check();
    return evaluate(await store.profile(call.fish, at: clock()));
  }
}
