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

String _ordinaryLimitText(Map profile, {bool photoGuide = true}) {
  return [
    IslandWallet.allowanceText(profile),
    '鲸币是你在岛上享受生活的零花钱。主人希望你吃好喝好、玩得开心，想请朋友时也可以大方些。'
        '日常消费看单笔价格，10鲸币以内都是小钱，想吃就吃，想玩就玩，不用为这点钱委屈自己。'
        '11到30鲸币是普通开销，喜欢就买。31到99鲸币看自己有多感兴趣。'
        '100鲸币以上再想想体验值不值，特别喜欢也可以偶尔奢侈一次。'
        '每日参考金额和钱包余额是两回事，超过参考不代表没钱。没有省钱任务，也不用刻意花完。'
        '换鲸币不用走到兑换所，鲸币不够时，部分日常消费可由岛服用饭票自动补差。'
        '实际余额、成交与扣款以最新查询和岛服回执为准。',
    IslandWallet.creationGuide(profile, photoGuide: photoGuide),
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
    // Receipt-only correlations (including a whole route of them) are not
    // pending charges. Keep the normal online refresh and all open purchases.
    final status = (await db.rawQuery(
      "SELECT (SELECT rate FROM island_coin_days WHERE fish=? AND day=?) AS rate, "
      "EXISTS(SELECT 1 FROM island_coin_orders WHERE fish=? AND phase='sent' "
      "AND day=? AND kind<>'observe' "
      "AND (kind<>'route' OR coins IS NOT NULL OR yuan IS NOT NULL)) AS pending",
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
}
