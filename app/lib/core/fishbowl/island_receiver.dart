part of 'island_service.dart';

// Port of the receiver behaviour in dsh-fishbowl-town/lib/runner.js (MIT).
// Android owns one long-poll lease. It does not hold up the next GET while
// model requests are running, and never parallelizes the fish's own route.
class IslandReceiver {
  final _owner = const Uuid().v4();
  bool _polling = false, _connected = false, _needStartup = true;
  String _scope = '';
  DateTime? _failedSince, _retryAt;
  String _problem = '';
  int _failures = 0;
  final _ids = <String>{};
  final _active = <int>{};
  final _pending = <_IslandDelivery>[];
  Future<void>? _startup;

  bool get agencyBusy =>
      _active.contains(0) || _pending.any((v) => v.lane == 0);
  bool get canAsk => _connected && _startup == null && !agencyBusy;

  void pause() {
    _scope = '';
    _needStartup = true;
    _connected = false;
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
  Future<Map<String, Object?>> receiverDiagnostics(String fish) async {
    try {
      final db = await store.db;
      final stats = await _stats(db, fish);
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

  Future<Map<String, Object?>> _stats(DatabaseExecutor db, String fish) async {
    final rows = await db.query(
      'island_receiver_state',
      columns: ['stats'],
      where: 'fish=?',
      whereArgs: [fish],
    );
    if (rows.isEmpty) return {};
    final raw = jsonDecode(rows.first['stats'] as String) as Map;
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

  Future<void> _metrics(
    String fish,
    Map<String, Object?> update, {
    Map<String, int> add = const {},
    bool recover = false,
  }) async {
    try {
      await (await store.db).transaction((txn) async {
        final stats = await _stats(txn, fish);
        if (recover) {
          if (stats['problem'] != null && stats['problem'] != '') {
            stats['recoveredAt'] = clock().millisecondsSinceEpoch;
            stats['reconnects'] = ((stats['reconnects'] as int?) ?? 0) + 1;
          }
          await txn.rawUpdate(
            "UPDATE island_decisions SET state='已恢复', detail='已重新收到岛服的回合通道回应。' WHERE fish=? AND key='background:岛上回合' AND state='等待重试'",
            [fish],
          );
          stats['problem'] = '';
          stats['retryAt'] = stats['retrySeconds'] = 0;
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

  // In-memory deduplication handles the normal ten-second redelivery. This
  // durable claim also covers two engines crossing during process recovery.
  Future<bool> _claimTurn(
    String fish,
    String turn,
    int epoch,
    int expiry,
  ) async {
    final now = clock().millisecondsSinceEpoch;
    return (await store.db).transaction((txn) async {
      await txn.delete(
        'island_claims',
        where: 'expires<?',
        whereArgs: [now - 86400000],
      );
      final rows = await txn.rawQuery(
        "SELECT c.owner,c.attempts,c.epoch,t.done,l.owner AS listener FROM fish f JOIN island_poll_lease l ON l.slot=1 "
        "LEFT JOIN island_claims c ON c.fish=f.id AND c.turn=? "
        "LEFT JOIN island_turns t ON t.fish=f.id AND t.turn=? "
        "WHERE f.id=? AND f.enabled=1 AND f.autonomous=1 AND f.epoch=?",
        [turn, turn, fish, epoch],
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
        'expires': expiry.clamp(now, now + 180000),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      return true;
    });
  }

  Future<Duration> pollOnce({
    required Future<bool> Function() awake,
    required Future<String> Function() suggestion,
    bool continuous = false,
  }) async {
    final r = receiver;
    if (r._polling) return const Duration(seconds: 1);
    r._polling = true;
    var hold = false;
    try {
      final binding = await _binding();
      if (binding == null) {
        r.pause();
        return const Duration(seconds: 20);
      }
      final fish = binding['id'] as String,
          nonce = binding['nonce'] as String,
          token = binding['token'] as String;
      final profile = await store.profile(fish);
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
      Future<bool> stopped() async {
        if (r._scope != scope ||
            !await awake() ||
            !await activeBinding(nonce)) {
          return true;
        }
        if (hold) {
          final lease = await (await store.db).query(
            'island_poll_lease',
            where: 'slot=1 AND owner=?',
            whereArgs: [r._owner],
          );
          if (lease.isEmpty) return true;
        }
        final current = await store.profile(fish);
        return current['autonomous'] != true || current['epoch'] != epoch;
      }

      if (await stopped()) {
        r.pause();
        return const Duration(seconds: 30);
      }
      if (!await store.pollLease(r._owner, clock())) {
        r.pause();
        return const Duration(seconds: 5);
      }
      // The same owner renews the 47 s lease on each iteration, including
      // cooldowns. A 35 s network timeout is shorter than the lease.
      hold = continuous;
      if (continuous && r._retryAt != null && r._retryAt!.isAfter(clock())) {
        return _boundedPause(r._retryAt!.difference(clock()));
      }
      final probe = !r._connected;
      late final List turns;
      try {
        final page = await client.turns(token, probe: probe);
        if (page['_staleRead'] == true ||
            (page['fish_id'] != null && page['fish_id'] != fish)) {
          throw const IslandError('岛服回合已过期或鱼号已改变。', code: 'STALE');
        }
        if (page['turns'] is! List) {
          throw const IslandError('岛服回合返回格式无法识别。', code: 'MALFORMED');
        }
        turns = page['turns'] as List;
      } catch (error) {
        if (await stopped()) {
          r.pause();
          hold = false;
          return const Duration(seconds: 15);
        }
        final wait = r._backoff(error, clock());
        await _receiverError(fish, 'poll', error, wait: wait);
        if (!continuous) rethrow;
        return _boundedPause(wait);
      }

      final received = clock();
      final timer = Stopwatch()..start();
      if (await stopped()) {
        r.pause();
        hold = false;
        return const Duration(seconds: 15);
      }
      if (r._failedSince != null &&
          received.difference(r._failedSince!).inSeconds >= 60) {
        r._needStartup = true;
      }
      if (probe) invalidateIslandExtras();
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
          if (await stopped() || !await _claimTurn(fish, id, epoch, deadline)) {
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
        final startup = r._needStartup;
        if (malformed == 0 || work.any((t) => t['kind'] == 'agency')) {
          r._needStartup = false;
        }
        if (startup &&
            !r.agencyBusy &&
            r._startup == null &&
            malformed == 0 &&
            !work.any((t) => t['kind'] == 'agency')) {
          Future<void> ask() async {
            try {
              await requestIslandStartup(
                nonce,
                cancelled: () async =>
                    !r._connected || r.agencyBusy || await stopped(),
              );
            } catch (error) {
              await _receiverError(fish, 'agency', error);
            }
          }

          r._startup = ask().whenComplete(() => r._startup = null);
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
      r._polling = false;
      if (!hold) await store.releasePoll(r._owner);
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
