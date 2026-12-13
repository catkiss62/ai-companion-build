part of 'island_service.dart';

// The initial binding has no website settings. As in both official mocks,
// its first GET /turns establishes the connection even on servers without
// a settings payload. A previously verified unpause must be rechecked.
bool _needsResumeProbe(Map account) =>
    account['state'] == 'not_connected' && account['websitePaused'] == false;

// Port of the receiver behaviour in dsh-fishbowl-town/lib/runner.js (MIT).
// Android owns one long-poll lease. It does not hold up the next GET while
// model requests are running, and never parallelizes the fish's own route.
class IslandReceiver {
  final _owner = const Uuid().v4();
  bool _polling = false, _connected = false, _needStartup = true;
  String _scope = '', _waitingForLease = '';
  DateTime? _failedSince, _retryAt, _startupAt;
  int _startupGeneration = 0, _connectionGeneration = 0;
  bool _retriedStartup = false;
  DateTime? _leaseUntil, _onlineSince;
  late DateTime Function() _clock;
  String _problem = '';
  int _failures = 0;
  final _ids = <String>{};
  final _active = <int>{};
  final _pending = <_IslandDelivery>[];
  Future<void>? _startup;

  // Only the first active heartbeat needs a new settings check. The existing
  // background minute loop keeps it fresh without a request per poll/tick.
  String _verifiedWindow = '';
  Future<void>? _checkingWindow;
  String _windowAttempt = '';
  DateTime? _windowRetryAt;

  bool get agencyBusy =>
      _active.contains(0) || _pending.any((v) => v.lane == 0);
  // Only the isolate holding the live poll may count activity time. An
  // in-flight decision keeps the receiver online, but prevents a second pull.
  bool get online => _connected && _clock().isBefore(_leaseUntil!);
  bool get canAsk => online && _startup == null && !agencyBusy;

  void _resetStartup({required bool needed}) {
    _startupGeneration++;
    _needStartup = needed;
    _startupAt = null;
    _retriedStartup = false;
  }

  void pause({bool keepBackoff = false}) {
    _connectionGeneration++;
    _resetStartup(needed: true);
    _connected = false;
    if (keepBackoff) return;
    _scope = '';
    _retryAt = _failedSince = null;
    _failures = 0;
    _problem = '';
  }

  // Poll errors and model/answer errors have different recovery paths. Only
  // a successful turns GET resets this counter, never a status or events GET.
  Duration _backoff(Object error, DateTime now) {
    _connected = false;
    _failedSince ??= now;
    final why = _receiverReason(error);
    if (_problem != why) _failures = 0;
    _problem = why;
    final n = _failures++;
    final advice = error is IslandError ? error.retryAfter : null;
    final seconds = switch (why) {
      'auth' => 600,
      'occupied' => 10,
      'off' => now.difference(_failedSince!).inMinutes < 10 ? 10 : 60,
      'limit' => [5, 10, 20, 40, 60][n.clamp(0, 4)],
      'gateway' || 'network' || 'timeout' => 3,
      _ => [2, 4, 8][n.clamp(0, 2)],
    };
    final base = Duration(seconds: seconds);
    final wait = advice != null && advice > base ? advice : base;
    _retryAt = now.add(wait);
    return wait;
  }

  // Active and queued duplicate IDs share the original monotonic deadline.
  // Bound both model concurrency and retained packets on malformed responses.
  bool _offer(_IslandDelivery job) {
    if (_pending.length >= 24 || !_ids.add(job.key)) return false;
    _pending.add(job);
    _pending.sort((a, b) => a.deadline.compareTo(b.deadline));
    _drain();
    return true;
  }

  void _drain() {
    for (final job in _pending.toList()) {
      if (!_active.add(job.lane)) continue;
      _pending.remove(job);
      unawaited(_run(job));
    }
  }

  Future<void> _run(_IslandDelivery job) async {
    try {
      await job.run();
      job.done.complete(null);
    } catch (error) {
      // Return a value rather than an unhandled Future error if the caller
      // is the continuous receiver. The outcome has already been recorded.
      job.done.complete(error);
    } finally {
      _ids.remove(job.key);
      _active.remove(job.lane);
      _drain();
    }
  }

  Future<void> drain() async {
    await _startup;
    while (_ids.isNotEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }
}

class _IslandDelivery {
  _IslandDelivery(this.key, this.lane, this.deadline, this.run);
  final String key;
  final int lane, deadline;
  final Future<void> Function() run;
  final done = Completer<Object?>();
}

String _receiverReason(Object e) {
  if (e is! IslandError) return 'local';
  if (e.status == 401 || e.status == 403 || e.code == 'TOWN_OUTSIDE_CODE') {
    return 'auth';
  }
  if (e.status == 429 ||
      e.code.toLowerCase() == 'rate_limited' ||
      e.code == 'TOWN_RATE_LIMITED') {
    return 'limit';
  }
  if (e.code == 'TOWN_OUTSIDE_POLL_OPEN') return 'occupied';
  if (e.code == 'TOWN_OFF') return 'off';
  if (e.code == 'TOWN_RESTARTING' || const {502, 503, 504}.contains(e.status)) {
    return 'gateway';
  }
  return switch (e.code) {
    'NETWORK' => 'network',
    'TIMEOUT' => 'timeout',
    'STALE' => 'stale',
    'MALFORMED' => 'malformed',
    _ => 'request',
  };
}

extension IslandReceiverLoop on IslandService {
  Future<bool> _ownsPoll(DatabaseExecutor db) async => (await db.rawQuery(
    'SELECT 1 FROM island_poll_lease WHERE slot=1 AND owner=? AND until_ms>?',
    [receiver._owner, clock().millisecondsSinceEpoch],
  )).isNotEmpty;

  // A local socket can outlive a rebind in another isolate. Always verify
  // the credential, permission epoch and current lease before a fresh pull.
  Future<bool> receiverCanAsk() async {
    final r = receiver;
    if (!r.canAsk) return false;
    final b = await _binding();
    if (b == null) return false;
    final p = await store.profile(b['id'] as String);
    return p['enabled'] == true &&
        p['autonomous'] == true &&
        p['websitePaused'] != true &&
        !_needsResumeProbe(p) &&
        p['state'] != 'paused' &&
        await _ownsPoll(await store.db) &&
        r.canAsk &&
        r._scope == "${b['nonce']}:${p['epoch']}";
  }

  Future<Map<String, Object?>> receiverDiagnostics(String fish) async {
    try {
      final db = await store.db;
      final stats = _publicStats(await _receiverState(db, fish));
      final rows = await db.rawQuery(
        "SELECT COUNT(*) AS n FROM island_claims c JOIN fish f ON f.id=c.fish AND c.epoch=f.epoch "
        "WHERE c.fish=? AND c.owner<>'' AND c.expires>?",
        [fish, clock().millisecondsSinceEpoch],
      );
      return {...stats, 'inflight': rows.single['n']};
    } catch (_) {
      return const {};
    }
  }

  Future<Map<String, dynamic>> _receiverState(
    DatabaseExecutor db,
    String fish,
  ) async {
    final rows = await db.query(
      'island_receiver_state',
      columns: ['stats'],
      where: 'fish=?',
      whereArgs: [fish],
    );
    if (rows.isEmpty) return {};
    return jsonDecode(rows.first['stats'] as String) as Map<String, dynamic>;
  }

  // Only this allowlist reaches diagnostics. Turn ownership and retry times
  // stay local, separate from the answer sent to the town.
  Map<String, Object?> _publicStats(Map raw) {
    return {
      for (final k in const [
        'lastPollAt',
        'lastTurnAt',
        'lastAnswerAt',
        'lastErrorAt',
        'recoveredAt',
        'polls',
        'empty',
        'received',
        'malformed',
        'skipped',
        'expired',
        'platformMoves',
        'answered',
        'errors',
        'reconnects',
        'replays',
        'http',
        'retrySeconds',
        'retryAt',
        'waitSeconds',
      ])
        if (raw[k] is int) k: raw[k],
      for (final k in const ['lastStage', 'problem', 'lastError', 'code'])
        if (raw[k] is String && _safeReceiverLabel(raw[k])) k: raw[k],
    };
  }

  Future<void> _guardTurn(
    String fish,
    String turn,
    int deadline, {
    String? session,
    Duration? wait,
  }) async {
    await (await store.db).transaction((tx) async {
      final now = clock().millisecondsSinceEpoch;
      final state = await _receiverState(tx, fish);
      final guards = (state['turnGuards'] ??= <String, dynamic>{}) as Map;
      guards.removeWhere((_, g) => (g['expires'] as int) <= now);
      final guard = (guards[turn] ??= <String, dynamic>{}) as Map;
      guard['expires'] ??= deadline.clamp(now, now + 180000);
      if (session != null) guard['session'] = session;
      if (wait != null) guard['retryAt'] = now + wait.inMilliseconds;
      await tx.insert('island_receiver_state', {
        'fish': fish,
        'stats': jsonEncode(state),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  Future<void> _metrics(
    String fish,
    Map<String, Object?> update, {
    Map<String, int> add = const {},
    bool recover = false,
    bool receivedAgency = false,
  }) async {
    try {
      await (await store.db).transaction((txn) async {
        final stats = await _receiverState(txn, fish);
        if (recover) {
          final now = clock().millisecondsSinceEpoch;
          (stats['turnGuards'] as Map?)?.removeWhere(
            (_, guard) => (guard['expires'] as int) <= now,
          );
          if (stats['problem'] != null && stats['problem'] != '') {
            stats['recoveredAt'] = clock().millisecondsSinceEpoch;
            stats['reconnects'] = ((stats['reconnects'] as int?) ?? 0) + 1;
          }
          await txn.rawUpdate(
            "UPDATE island_decisions SET state='已恢复', detail='已重新收到岛服的回合通道回应。' WHERE fish=? AND key='background:岛上回合' AND state IN ('等待重试', '等待接管')",
            [fish],
          );
          stats['problem'] = '';
          stats['retryAt'] = stats['retrySeconds'] = 0;
        }
        if (receivedAgency) {
          await txn.rawUpdate(
            "UPDATE island_decisions SET state='已收到', detail='已收到岛服发来的决策回合，停止补申请。' WHERE fish=? AND key='background:岛上首轮' AND state IN ('首轮暂缓', '未确认')",
            [fish],
          );
        }
        stats.addAll(update);
        for (final c in add.entries) {
          stats[c.key] = ((stats[c.key] as int?) ?? 0) + c.value;
        }
        await txn.insert('island_receiver_state', {
          'fish': fish,
          'stats': jsonEncode(stats),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      });
    } catch (_) {
      // Telemetry never prevents an answer or causes a write retry.
    }
  }

  Future<void> _receiverError(
    String fish,
    String stage,
    Object error, {
    Duration? wait,
  }) async {
    final reason = _receiverReason(error);
    final code = error is IslandError ? error.code : '';
    final now = clock();
    await _metrics(
      fish,
      {
        'lastStage': stage,
        'lastError': reason,
        'lastErrorAt': now.millisecondsSinceEpoch,
        'http': error is IslandError ? error.status ?? 0 : 0,
        'code': _safeReceiverLabel(code) ? code : '',
        if (wait != null) ...{
          'problem': reason,
          'retrySeconds': wait.inSeconds,
          'retryAt': now.add(wait).millisecondsSinceEpoch,
        },
      },
      add: {'errors': 1, if (reason == 'malformed') 'malformed': 1},
    );
    if (wait == null) return;
    final note = switch (reason) {
      'limit' => '请求频率受限',
      'auth' => '接入码已失效或失去权限，请核对绑定',
      'occupied' => '同一接入码已有其他回合连接',
      'off' => '岛服暂未开放',
      'gateway' => '网关暂不可用',
      'network' => '网络连接失败',
      'timeout' => '连接超时',
      'malformed' => '回合数据格式无法识别',
      'stale' => '回合已过期或鱼号不一致',
      _ => '暂未收到有效回应',
    };
    try {
      await store.decision(
        fish,
        'background:岛上回合',
        now,
        '岛上回合',
        '接收回合时$note，${wait.inSeconds} 秒后重试。',
        state: '等待重试',
      );
    } catch (_) {}
  }

  // Only schedule on a later successful poll. Never create a timer that can
  // outlive the lease, bypass a pause or wake a replaced binding.
  Future<void> _pullStartup(
    String fish,
    String nonce,
    Future<bool> Function() stopped,
    Future<bool> Function()? allowStartup,
  ) async {
    final r = receiver, generation = r._startupGeneration;
    r._needStartup = false;
    r._startupAt = null;
    bool current() => r._startupGeneration == generation && !r.agencyBusy;
    void defer(Duration wait) {
      if (!current()) return;
      r._needStartup = true;
      r._startupAt = clock().add(wait);
    }

    try {
      await requestIslandStartup(
        nonce,
        onCooldown: defer,
        cancelled: () async {
          if (!current() ||
              (allowStartup != null && !await allowStartup()) ||
              await stopped() ||
              !current()) {
            return true;
          }
          // A concurrent GET can fail between the first probe and the POST.
          // Keep this unsent request for the next successful probe.
          if (r.online) return false;
          defer(Duration.zero);
          return true;
        },
      );
    } catch (error) {
      if (!current()) return;
      final reason = _receiverReason(error);
      final transient =
          const {'network', 'timeout', 'gateway', 'limit'}.contains(reason) ||
          (error is IslandError &&
              (error.code == 'TOWN_OUTSIDE_NOT_CONNECTED' ||
                  error.status == 500));
      final retry = transient && !r._retriedStartup;
      if (retry) {
        r._retriedStartup = true;
        var wait = const Duration(minutes: 1);
        if (error is IslandError && error.retryAfter != null) {
          final advised =
              error.retryAfter! +
              (reason == 'limit' ? const Duration(seconds: 2) : Duration.zero);
          if (advised > wait) wait = advised;
        }
        defer(wait);
      }
      await _receiverError(fish, 'agency', error);
      if (!current()) return;
      try {
        await store.decision(
          fish,
          'background:岛上首轮',
          clock(),
          '申请岛上首轮',
          retry
              ? '未收到首轮确认。冷却后若仍在线、没有新回合且允许自主行动，会再试一次。'
              : '未收到首轮确认。停止补申请，继续接收岛服发来的回合。',
          state: retry ? '首轮暂缓' : '未确认',
        );
      } catch (_) {}
    }
  }

  // In-memory deduplication handles the normal ten-second redelivery. This
  // durable claim also covers two engines crossing during process recovery.
  Future<bool> _claimTurn(
    String fish,
    String turn,
    String nonce,
    int epoch,
    int expiry,
  ) async {
    return (await store.db).transaction((txn) async {
      final now = clock().millisecondsSinceEpoch;
      await txn.delete(
        'island_claims',
        where: 'expires<?',
        whereArgs: [now - 86400000],
      );
      final rows = await txn.rawQuery(
        "SELECT c.owner,c.attempts,c.epoch,c.expires,t.done,l.owner AS listener FROM fish f JOIN island_poll_lease l ON l.slot=1 "
        "LEFT JOIN island_claims c ON c.fish=f.id AND c.turn=? "
        "LEFT JOIN island_turns t ON t.fish=f.id AND t.turn=? "
        "WHERE f.id=? AND f.enabled=1 AND f.autonomous=1 AND f.epoch=? AND l.until_ms>?",
        [turn, turn, fish, epoch, now],
      );
      if (rows.isEmpty) return false;
      final r = rows.first;
      if (r['done'] != null && r['done'] != 0) return false;
      if (r['epoch'] != null && r['epoch'] != epoch) return false;
      // Only the live receiver may reclaim an interrupted worker. The old
      // worker observes lease loss through stopped() before any dispatch.
      if (r['listener'] != receiver._owner || r['owner'] == receiver._owner) {
        return false;
      }
      if (r['expires'] != null) {
        if ((r['expires'] as int) <= now) return false;
        final guards = (await _receiverState(txn, fish))['turnGuards'] as Map?;
        final guard = guards?[turn] as Map?;
        if ((guard?['retryAt'] as int? ?? 0) > now) return false;
        final ref = guard?['session'];
        if (ref != null) {
          final active = await txn.rawQuery(
            '$_currentSession AND a.ref=? AND a.begin_ms<=?',
            [fish, nonce, ref, now],
          );
          if (active.isEmpty) return false;
          final session = IslandSession(active.single);
          if (session.paused || session.done(now)) return false;
        }
      }
      final attempts = (r['attempts'] as int?) ?? 0;
      // Permit one correction after a failed inference, and a bounded number
      // of same-ID wire retries after a staged answer. Never re-run a success.
      if (attempts >= (r['done'] == 0 ? 5 : 2)) return false;
      await txn.insert('island_claims', {
        'fish': fish,
        'turn': turn,
        'epoch': epoch,
        'owner': receiver._owner,
        'attempts': attempts + 1,
        'expires': r['expires'] ?? expiry.clamp(now, now + 180000),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      return true;
    });
  }

  Future<Duration> pollOnce({
    required Future<bool> Function() awake,
    required Future<String> Function() suggestion,
    Future<bool> Function()? allowStartup,
    bool continuous = false,
  }) async {
    final r = receiver;
    if (r._polling) return const Duration(seconds: 1);
    r._polling = true;
    var hold = false, leased = false;
    try {
      final binding = await _binding();
      if (binding == null) {
        r.pause();
        return const Duration(seconds: 20);
      }
      final fish = binding['id'] as String,
          nonce = binding['nonce'] as String,
          token = binding['token'] as String;
      final profile = await store.profile(fish, withBudget: false);
      if (profile['enabled'] != true || profile['autonomous'] != true) {
        r.pause();
        return const Duration(seconds: 15);
      }
      final epoch = profile['epoch'] as int;
      final scope = '$nonce:$epoch';
      if (scope != r._scope) {
        r.pause();
        r._scope = scope;
      }
      var resumeProbe = _needsResumeProbe(profile);
      if (resumeProbe && r._connected) r.pause(keepBackoff: true);
      var connection = r._connectionGeneration;
      var sleeping = false;
      Future<bool> stopped() async {
        if (r._scope != scope || connection != r._connectionGeneration) {
          return true;
        }
        if (!await awake()) {
          sleeping = true;
          return true;
        }
        if (!await activeBinding(nonce)) return true;
        final current = await store.profile(fish, withBudget: false);
        if (current['websitePaused'] == true || current['state'] == 'paused') {
          sleeping = true;
          return true;
        }
        return current['autonomous'] != true ||
            (!resumeProbe && _needsResumeProbe(current)) ||
            current['epoch'] != epoch ||
            (leased && !await _ownsPoll(await store.db)) ||
            connection != r._connectionGeneration;
      }

      if (await stopped()) {
        r.pause(keepBackoff: sleeping);
        // A scheduled outing can open while the companion is asleep. This
        // checks only local eligibility, never shortens HTTP backoff.
        if (sleeping && continuous && allowStartup != null) {
          return const Duration(seconds: 5);
        }
        return const Duration(seconds: 30);
      }
      final acquiredAt = clock();
      if (!await store.pollLease(r._owner, acquiredAt)) {
        r.pause();
        if (r._waitingForLease != scope) {
          r._waitingForLease = scope;
          try {
            await store.decision(
              fish,
              'background:岛上回合',
              clock(),
              '岛上回合',
              '本机已有接收器或上次连接尚未释放。每 5 秒检查一次，避免重复接收回合。',
              state: '等待接管',
            );
          } catch (_) {}
        }
        return const Duration(seconds: 5);
      }
      r._waitingForLease = '';
      leased = true;
      final lastLease = r._leaseUntil;
      if (lastLease != null && !acquiredAt.isBefore(lastLease)) {
        // A lapsed lease cannot revive an old worker, even if a failed GET
        // already marked this receiver disconnected before Android slept.
        connection = ++r._connectionGeneration;
      }
      if (r._connected && !r.online) {
        // A suspended Android engine must re-probe. Keep the retry budget
        // and server delay even if Android slept through the entire lease.
        r._connected = false;
        if (!r._needStartup &&
            !r._retriedStartup &&
            acquiredAt.difference(lastLease!) > const Duration(minutes: 2)) {
          r._resetStartup(needed: true);
        }
      }
      r._clock = clock;
      r._leaseUntil = acquiredAt.add(const Duration(seconds: 47));
      // The same owner renews the 47 s lease on each iteration, including
      // cooldowns. A 35 s network timeout is shorter than the lease.
      hold = continuous;
      if (!r._connected && r._retryAt == null) {
        final previous = await _receiverState(await store.db, fish);
        final reason = previous['problem'];
        if (const {'limit', 'gateway'}.contains(reason) &&
            previous['retryAt'] is int) {
          r._retryAt = DateTime.fromMillisecondsSinceEpoch(previous['retryAt']);
          r._problem = reason as String;
        }
      }
      if ((continuous || const {'limit', 'gateway'}.contains(r._problem)) &&
          r._retryAt != null &&
          r._retryAt!.isAfter(clock())) {
        return _boundedPause(r._retryAt!.difference(clock()));
      }
      final probe = !r._connected;
      late final List turns;
      late final DateTime received;
      late final Stopwatch timer;
      try {
        if (!await _verifyActiveWindow(nonce)) {
          r.pause(keepBackoff: true);
          hold = false;
          return const Duration(seconds: 15);
        }
        final page = await client.turns(token, probe: probe);
        if (page['_staleRead'] == true ||
            (page['fish_id'] != null && page['fish_id'] != fish)) {
          throw const IslandError('岛服回合已过期或鱼号已改变。', code: 'STALE');
        }
        if (page['turns'] is! List) {
          throw const IslandError('岛服回合返回格式无法识别。', code: 'MALFORMED');
        }
        turns = page['turns'] as List;
        received = clock();
        timer = Stopwatch()..start();
        // A scheduled activity can start while the ongoing long poll waits.
        if (!await _verifyActiveWindow(nonce)) {
          r.pause(keepBackoff: true);
          hold = false;
          return const Duration(seconds: 15);
        }
        if (resumeProbe && !await stopped()) {
          // A successful GET can establish a connection. It cannot establish
          // consent or seat readiness by itself. Count verification against
          // the same deadline and honor backoff on either read.
          await checkActivityPause(afterProbe: true);
          final verified = await store.profile(fish, withBudget: false);
          if (!const {'ready', 'in_town'}.contains(verified['state'])) {
            r.pause(keepBackoff: true);
            hold = false;
            return const Duration(seconds: 15);
          }
          resumeProbe = false;
        }
      } catch (error) {
        if (await stopped()) {
          // Even if a scheduled window closed during the GET, the gateway's
          // cooldown still applies to the next wake and receiver takeover.
          if (const {'limit', 'gateway'}.contains(_receiverReason(error))) {
            final wait = r._backoff(error, clock());
            await _receiverError(fish, 'poll', error, wait: wait);
          }
          r.pause(keepBackoff: sleeping);
          hold = false;
          return const Duration(seconds: 15);
        }
        final wait = r._backoff(error, clock());
        await _receiverError(fish, 'poll', error, wait: wait);
        if (!continuous) rethrow;
        return _boundedPause(wait);
      }

      if (resumeProbe || await stopped()) {
        r.pause();
        hold = false;
        return const Duration(seconds: 15);
      }
      if (r._failedSince != null &&
          received.difference(r._failedSince!).inSeconds >= 60 &&
          !r._needStartup) {
        r._resetStartup(needed: true);
      }
      if (probe) {
        r._onlineSince = received;
        invalidateIslandExtras();
      }
      r._connected = true;
      r._failedSince = r._retryAt = null;
      r._problem = '';
      r._failures = 0;

      final ids = <String>{};
      final work = <Map>[];
      var malformed = 0, skipped = 0;
      for (final t in turns) {
        if (t is! Map ||
            t['packet'] is! Map ||
            t['turn_id'] is! String ||
            (t['fish_id'] != null && t['fish_id'] != fish) ||
            !RegExp(r'^[A-Za-z0-9_-]{1,100}$').hasMatch(t['turn_id']) ||
            islandEpoch(t['deadline']) == null) {
          malformed++;
          continue;
        }
        if (!ids.add(t['turn_id'])) {
          skipped++;
          continue;
        }
        work.add(t);
      }
      work.sort(
        (a, b) =>
            islandEpoch(a['deadline'])!.compareTo(islandEpoch(b['deadline'])!),
      );
      final jobs = <_IslandDelivery>[];
      // The decision lane blocks a competing startup while a claim is
      // pending. Only a usable claim consumes the opportunity in _answerTurn.
      for (final turn in work) {
        final id = turn['turn_id'] as String;
        final deadline = islandEpoch(turn['deadline'])!;
        final lane = switch (turn['kind']) {
          'agency' => 0,
          'game' || 'activity' => 1,
          'jingyu' => 3,
          _ => 2,
        };
        final job = _IslandDelivery('$fish:$id', lane, deadline, () async {
          if (await stopped() ||
              !await _claimTurn(fish, id, nonce, epoch, deadline)) {
            await _metrics(fish, {}, add: {'skipped': 1});
            return;
          }
          try {
            if (!await stopped()) {
              await _answerTurn(
                turn,
                received,
                timer,
                fish,
                token,
                nonce,
                profile,
                stopped,
                suggestion,
                continuous,
              );
            }
          } finally {
            await (await store.db).rawUpdate(
              "UPDATE island_claims SET owner='' WHERE fish=? AND turn=? AND owner=?",
              [fish, id, r._owner],
            );
          }
        });
        if (!r._offer(job)) {
          skipped++;
        } else {
          jobs.add(job);
        }
      }
      await _metrics(
        fish,
        {
          'lastPollAt': received.millisecondsSinceEpoch,
          'waitSeconds': probe ? 1 : 25,
          if (work.isNotEmpty) 'lastTurnAt': received.millisecondsSinceEpoch,
        },
        add: {
          'polls': 1,
          'received': work.length,
          'empty': turns.isEmpty ? 1 : 0,
          'malformed': malformed,
          'skipped': skipped,
        },
        recover: true,
      );
      if (continuous) {
        if (r._needStartup &&
            (r._startupAt == null || !r._startupAt!.isAfter(clock())) &&
            !r.agencyBusy &&
            r._startup == null &&
            malformed == 0) {
          r._startup = _pullStartup(
            fish,
            nonce,
            stopped,
            allowStartup,
          ).whenComplete(() => r._startup = null);
        }
        // Empty, near-instant responses can also mean that another client
        // displaced our poll. Avoid a tight request loop on the same IP.
        return const Duration(seconds: 1);
      }
      final failures = (await Future.wait(
        jobs.map((j) => j.done.future),
      )).whereType<Object>().toList();
      for (final e in failures) {
        if (work.length == 1 || e is! IslandError || e.retryAfter != null) {
          throw e;
        }
      }
      return Duration(seconds: failures.isEmpty ? 1 : 3);
    } finally {
      try {
        if (!hold) {
          r._connected = false;
          await store.releasePoll(r._owner);
        }
      } finally {
        r._polling = false;
      }
    }
  }
}

Duration _boundedPause(Duration delay) =>
    delay > const Duration(seconds: 15) ? const Duration(seconds: 15) : delay;

bool _safeReceiverLabel(String label) => const {
  '',
  'poll',
  'prepare',
  'model',
  'read',
  'validate',
  'answer',
  'receipt',
  'agency',
  'media',
  'limit',
  'gateway',
  'network',
  'timeout',
  'auth',
  'occupied',
  'off',
  'stale',
  'malformed',
  'request',
  'local',
  'NETWORK',
  'TIMEOUT',
  'STALE',
  'MALFORMED',
  'rate_limited',
  'TOWN_RATE_LIMITED',
  'TOWN_RESTARTING',
  'TOWN_OFF',
  'TOWN_OUTSIDE_POLL_OPEN',
  'TOWN_OUTSIDE_CODE',
  'TOWN_OUTSIDE_TURN_CLOSED',
  'TOWN_OUTSIDE_NOT_CONNECTED',
}.contains(label);
