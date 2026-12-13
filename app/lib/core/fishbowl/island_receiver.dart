part of 'island_service.dart';

/// App ownership of the official runner, never a second network receiver.
/// A lease also fences outstanding calls from a suspended Flutter engine.
class IslandReceiver {
  final _owner = const Uuid().v4();
  DateTime Function() _clock = DateTime.now;
  DateTime? _leaseUntil, _onlineSince, _lastPoll;
  String _scope = '';
  int _generation = 0;
  String? _mode;

  bool get held => _leaseUntil?.isAfter(_clock()) == true;
  bool get online =>
      held &&
      _mode == 'active' &&
      _onlineSince != null &&
      _lastPoll!.add(const Duration(minutes: 1)).isAfter(_clock());

  static String? selectMode(
    Map? profile, {
    required bool resting,
    required bool timed,
  }) {
    if (profile?['enabled'] != true) return null;
    if (profile?['autonomous'] != true) return 'sync';
    if (profile?['websitePaused'] == true || profile?['state'] == 'paused') {
      return 'passive';
    }
    if (resting && !timed) return 'sync';
    return 'active';
  }

  void _invalidate() {
    _generation++;
    _mode = null;
    _onlineSince = _lastPoll = null;
  }
}

extension IslandRunnerLease on IslandService {
  bool get dshOnline => receiver.online;

  Future<bool> _ownsPoll(DatabaseExecutor db) async => (await db.rawQuery(
    'SELECT 1 FROM island_poll_lease WHERE slot=1 AND owner=? AND until_ms>?',
    [receiver._owner, clock().millisecondsSinceEpoch],
  )).isNotEmpty;

  /// Return a guard for this particular uninterrupted ownership and mode.
  /// Even if the same engine regains the lease, old tasks stay cancelled.
  Future<Future<bool> Function()?> acquireDshLease(
    String nonce,
    int epoch,
    String mode,
  ) async {
    final r = receiver;
    final binding = await _binding();
    if (binding == null || binding['nonce'] != nonce) return null;
    final fish = binding['id'] as String;
    r._clock = clock;
    final scope = '$nonce:$epoch';
    final continued = r.held && r._scope == scope && r._mode == mode;
    if (!await store.pollLease(r._owner, clock())) {
      r._invalidate();
      r._leaseUntil = null;
      return null;
    }
    final rows = await (await store.db).rawQuery(
      'SELECT until_ms FROM island_poll_lease WHERE slot=1 AND owner=?',
      [r._owner],
    );
    if (!continued || !r.held) r._invalidate();
    if (rows.isEmpty) {
      r._leaseUntil = null;
      return null;
    }
    r._leaseUntil = DateTime.fromMillisecondsSinceEpoch(
      rows.single['until_ms'] as int,
    );
    r._scope = scope;
    r._mode = mode;
    final generation = r._generation;
    return () async {
      if (!r.held || generation != r._generation) return true;
      final valid = await (await store.db).rawQuery(
        'SELECT 1 FROM island_poll_lease l JOIN fish f ON f.id=? '
        'WHERE l.slot=1 AND l.owner=? AND l.until_ms>? '
        'AND f.enabled=1 AND f.epoch=? AND (?=0 OR f.autonomous=1)',
        [
          fish,
          r._owner,
          clock().millisecondsSinceEpoch,
          epoch,
          mode == 'active' ? 1 : 0,
        ],
      );
      return valid.isEmpty || generation != r._generation;
    };
  }

  Future<void> releaseDshLease() async {
    final r = receiver;
    r._invalidate();
    if (r._leaseUntil == null) return;
    r._leaseUntil = null;
    try {
      if (await _ownsPoll(await store.db)) await dshStop();
    } finally {
      await store.releasePoll(r._owner);
    }
  }

  /// Only a completed GET /turns establishes online time. Host startup,
  /// settings, receipts and event reads are not evidence of that connection.
  Future<void> recordDshPoll(
    String fish,
    int epoch, {
    int? status,
    int turns = 0,
    Object? error,
    Iterable<Map>? packets,
    int? retrySeconds,
    String? problem,
    String? answerId,
  }) async {
    final poll = answerId == null;
    final r = receiver;
    if (!r.held || r._mode != 'active') return;
    final generation = r._generation;
    try {
      final b = await _binding();
      if (b?['id'] != fish || r._scope != "${b?['nonce']}:$epoch") return;
      await (await store.db).transaction((tx) async {
        if (!await _ownsPoll(tx)) return;
        final valid = await tx.rawQuery(
          'SELECT 1 FROM fish WHERE id=? AND epoch=? AND enabled=1 AND autonomous=1',
          [fish, epoch],
        );
        if (valid.isEmpty || generation != r._generation) return;
        final now = clock();
        final ok =
            error == null && status != null && status >= 200 && status < 300;
        if (poll && ok) {
          if (!r.online) r._onlineSince = now;
          r._lastPoll = now;
        } else if (poll) {
          r._onlineSince = null;
        }
        final stats = await _receiverState(tx, fish);
        final stamp = now.millisecondsSinceEpoch;
        void add(String key, [int n = 1]) =>
            stats[key] = ((stats[key] as int?) ?? 0) + n;
        // These transient IDs are never present in exported diagnostics.
        // The wire ledger already rejects repeated answers across restarts.
        final inflight = _dshMap(stats['open']);
        inflight.removeWhere((_, expiry) => expiry is! int || expiry <= stamp);
        final answered = _dshMap(stats['acks']);
        if (!poll) {
          final id = _dshHash(answerId);
          inflight.remove(id);
          if (ok && !answered.containsKey(id)) {
            answered[id] = stamp;
            while (answered.length > 32) {
              answered.remove(answered.keys.first);
            }
            stats['lastAnswerAt'] = stamp;
            add('answered');
          }
        } else if (ok && turns > 0 && packets != null) {
          var validCount = 0;
          for (final packet in packets) {
            final id = _islandId(packet['turn_id']);
            if (id == null) continue;
            validCount++;
            final key = _dshHash(id);
            if (answered.containsKey(key) || inflight.containsKey(key)) {
              add('replays');
              continue;
            }
            final expires = islandEpoch(packet['deadline']) ?? stamp + 120000;
            if (expires <= stamp) {
              add('expired');
            } else {
              inflight[key] = expires.clamp(stamp, stamp + 600000);
              if (inflight.length > 256) inflight.remove(inflight.keys.first);
            }
          }
          if (turns > validCount) add('malformed', turns - validCount);
        }
        stats['lastStage'] = poll ? 'poll' : 'answer';
        stats['http'] = status ?? 0;
        if (ok) {
          if (stats['problem'] != null && stats['problem'] != '') {
            stats['recoveredAt'] = stamp;
            add('reconnects');
          }
          stats['problem'] = '';
          stats.remove('retryAt');
          stats.remove('retrySeconds');
          if (poll) {
            stats['lastPollAt'] = stamp;
            add('polls');
            if (turns > 0) {
              stats['lastTurnAt'] = stamp;
              add('received', turns);
            } else {
              add('empty');
            }
          }
        } else {
          add('errors');
          stats['lastErrorAt'] = stamp;
          if (retrySeconds != null && retrySeconds > 0) {
            stats['retrySeconds'] = retrySeconds;
            stats['retryAt'] = stamp + retrySeconds * 1000;
          }
          if (problem == 'malformed') add('malformed');
          stats['lastError'] = stats['problem'] =
              problem ??
              switch (status) {
                401 || 403 => 'auth',
                429 => 'limit',
                502 || 503 || 504 => 'gateway',
                null || 0 => 'network',
                _ => 'request',
              };
        }
        await tx.insert('island_receiver_state', {
          'fish': fish,
          'stats': jsonEncode({
            ..._publicStats(stats),
            if (inflight.isNotEmpty) 'open': inflight,
            if (answered.isNotEmpty) 'acks': answered,
            if (stats['reading'] is Map) 'reading': stats['reading'],
          }),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      });
    } catch (_) {
      // Diagnostics cannot affect the network result or cause a resend.
    }
  }

  Future<Map<String, Object?>> receiverDiagnostics(String fish) async {
    try {
      final raw = await _receiverState(await store.db, fish);
      final now = clock().millisecondsSinceEpoch;
      return {
        ..._publicStats(raw),
        if (raw['open'] is Map)
          'inflight': (raw['open'] as Map).values
              .where((v) => v is int && v > now)
              .length,
      };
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
}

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
