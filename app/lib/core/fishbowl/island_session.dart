part of 'island_service.dart';

Future<void> createIslandSessions(Database db) async {
  await db.execute('''
    CREATE TABLE IF NOT EXISTS island_sessions(
      ref TEXT PRIMARY KEY, fish TEXT NOT NULL, binding TEXT NOT NULL,
      epoch INTEGER NOT NULL, begin_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL,
      duration_ms INTEGER NOT NULL, elapsed_ms INTEGER NOT NULL DEFAULT 0,
      heartbeat INTEGER NOT NULL DEFAULT 0, aim TEXT NOT NULL,
      destination TEXT NOT NULL, state TEXT NOT NULL DEFAULT 'scheduled',
      reason TEXT NOT NULL DEFAULT '', arrived INTEGER NOT NULL DEFAULT 0)
  ''');
  await db.execute(
    'CREATE INDEX IF NOT EXISTS island_session_scope ON island_sessions(fish, binding, state, begin_ms)',
  );
  await db.execute(
    'CREATE TABLE IF NOT EXISTS island_session_effects (id TEXT PRIMARY KEY, result TEXT NOT NULL)',
  );
  await prepareIslandSessions(db);
}

/// A model may select official go directly for a timed outing. Its wish and
/// plan are distinct. Hold only these arguments until that one launch, and
/// never put the private suggestion into the display text or activity log.
Future<void> prepareIslandSessions(DatabaseExecutor db) async {
  final columns = await db.rawQuery('PRAGMA table_info(island_sessions)');
  if (columns.isEmpty) return;
  if (!columns.any((r) => r['name'] == 'go_args')) {
    await db.execute(
      "ALTER TABLE island_sessions ADD COLUMN go_args TEXT NOT NULL DEFAULT ''",
    );
  }
  await db.execute('''
    CREATE TRIGGER IF NOT EXISTS island_end_go_args
    AFTER UPDATE OF state ON island_sessions
    WHEN NEW.state='ended' AND NEW.go_args<>''
    BEGIN
      UPDATE island_sessions SET go_args='' WHERE ref=NEW.ref;
    END
  ''');
}

const _minute = 60000;
const _sessionMax = 360 * _minute;
const _tickGrace = 15000;
// A pre-DSH scheduled row can outlive an upgrade. It must never create
// a new official go request. Keep the original effect keys for deduplication.
const _currentSession = """
SELECT a.*, f.status AS profile, w.phase AS move_phase, w.result AS movement
FROM island_sessions a JOIN fish f ON f.id=a.fish AND f.epoch=a.epoch
LEFT JOIN island_wishes w ON w.ref=a.ref
WHERE a.fish=? AND a.binding=? AND a.ref GLOB 'time_dsh_*' AND f.enabled=1 AND f.autonomous=1
""";

String islandSessionTime(int ms) {
  final at = DateTime.fromMillisecondsSinceEpoch(
    ms,
    isUtc: true,
  ).add(const Duration(hours: 8));
  String d(int i) => i.toString().padLeft(2, '0');
  return '${at.month}月${at.day}日 ${d(at.hour)}:${d(at.minute)}';
}

/// Only the Android engine holding the DSH lease can add time.
class IslandSession {
  IslandSession(this._row);
  final Map<String, Object?> _row;
  String get ref => _row['ref'] as String;
  String get aim => _row['aim'] as String;
  String get destination => _row['destination'] as String;
  int get start => _row['begin_ms'] as int;
  int get end => _row['end_ms'] as int;
  int get duration => _row['duration_ms'] as int;
  int get elapsed => _row['elapsed_ms'] as int;
  int get heartbeat => _row['heartbeat'] as int;
  bool get fixed => duration == 0;
  bool get finished => _row['state'] == 'ended';
  bool get connected => heartbeat != 0;
  bool get arrived => _row['arrived'] == 1;
  bool get scheduled => _row['state'] == 'scheduled';
  bool get paused {
    final data = jsonDecode(_row['profile'] as String) as Map;
    return data['websitePaused'] == true || data['state'] == 'paused';
  }

  int _delta(int now) =>
      connected && !paused && now >= heartbeat && now - heartbeat <= _tickGrace
      ? now - heartbeat
      : 0;
  bool done(int now) =>
      finished || now >= end || !fixed && elapsed + _delta(now) >= duration;
  bool online(int now) =>
      !paused &&
      connected &&
      now >= heartbeat &&
      now - heartbeat <= _tickGrace &&
      !done(now);
  int remaining(int now) {
    if (done(now)) return 0;
    if (now < start) return start - now;
    if (fixed) return end - now;
    final current = elapsed + (online(now) ? now - heartbeat : 0);
    return (duration - current).clamp(0, end - now);
  }

  String phase(int now) {
    if (done(now)) return finished ? _row['reason'] as String : '时间已到';
    if (now < start) return '待出发';
    if (paused) return '官网已暂停';
    if (!online(now)) return elapsed > 0 ? '等待重连' : '等待接入';
    if (arrived) return '在线 · 已确认抵达';
    if (_row['move_phase'] == 'closed') return '在线 · 出发未获确认';
    return '在线 · 等待行程回执';
  }

  String description(int now) {
    final window = fixed
        ? '到 ${islandSessionTime(end)} 结束'
        : '累计在线 ${duration ~/ _minute} 分钟，最晚 ${islandSessionTime(end)} 结束';
    if (done(now)) return '已结束 · $aim · ${phase(now)}。';
    final label = now < start ? '距开始' : '剩余';
    return '当前活动 · $aim · ${phase(now)}。北京时间 ${islandSessionTime(start)} 开始，$window。$label${(remaining(now) + 59999) ~/ _minute} 分钟。';
  }
}

Future<void> _endSession(
  Transaction tx,
  String ref,
  String why,
  int now,
) async {
  await tx.rawUpdate(
    "UPDATE island_sessions SET state='ended',reason=?,heartbeat=0 WHERE ref=? AND state!='ended'",
    [why, ref],
  );
  await tx.rawUpdate(
    "UPDATE island_wishes SET phase='closed',result=?,result_at=?,report='sent' WHERE ref=? AND phase!='closed'",
    [why, now, ref],
  );
}

extension IslandSessions on IslandService {
  Future<List<IslandSession>> scheduledSessions(String nonce) async {
    final b = await _binding();
    if (b == null || b['nonce'] != nonce) return const [];
    final db = await store.db;
    final rows = await db.rawQuery(
      """
      $_currentSession AND a.state!='ended' AND a.end_ms>?
      AND (a.duration_ms=0 OR a.elapsed_ms<a.duration_ms) ORDER BY a.begin_ms
    """,
      [b['id'], nonce, clock().millisecondsSinceEpoch],
    );
    if (rows.isNotEmpty) return rows.map(IslandSession.new).toList();
    final last = await islandSession(nonce);
    return [if (last != null && last.aim.isNotEmpty) last];
  }

  Future<IslandSession?> islandSession(
    String nonce, {
    bool activeOnly = false,
  }) async {
    final b = await _binding();
    if (b == null || b['nonce'] != nonce) return null;
    final db = await store.db;
    final now = clock().millisecondsSinceEpoch;
    final rows = await db.rawQuery(
      """
      $_currentSession AND a.state<>'ended' AND a.end_ms>?
      AND (a.duration_ms=0 OR a.elapsed_ms<a.duration_ms)
      ${activeOnly ? 'AND a.begin_ms<=?' : ''} ORDER BY a.begin_ms LIMIT 1
    """,
      [b['id'], nonce, now, if (activeOnly) now],
    );
    if (rows.isNotEmpty) {
      final item = IslandSession(rows.first);
      if (activeOnly && item.done(now)) {
        // The runner is about to leave active mode when this was the last
        // wake window. Commit the final live seconds before the offline tick
        // clears the heartbeat. A read from any other isolate remains inert.
        if (receiver.online && item.connected && !item.fixed) {
          await db.transaction((tx) async {
            if (!receiver.online ||
                receiver._scope != "$nonce:${rows.first['epoch']}" ||
                !await _ownsPoll(tx)) {
              return;
            }
            final live = await tx.rawQuery(
              "$_currentSession AND a.ref=? AND a.state='running'",
              [b['id'], nonce, item.ref],
            );
            if (live.isEmpty) return;
            final current = IslandSession(live.single);
            if (current.paused ||
                !current.done(now) ||
                current.heartbeat <
                    (receiver._onlineSince?.millisecondsSinceEpoch ?? 0)) {
              return;
            }
            await tx.rawUpdate(
              'UPDATE island_sessions SET elapsed_ms=duration_ms WHERE ref=?',
              [current.ref],
            );
            await _endSession(tx, current.ref, '时间已到', now);
          });
        }
        return null;
      }
      return item;
    }
    if (activeOnly) return null;
    final last = await db.rawQuery(
      """
      $_currentSession AND a.begin_ms<=? AND a.end_ms>=? ORDER BY a.begin_ms DESC LIMIT 1
    """,
      [b['id'], nonce, now, now - 12 * 60 * _minute],
    );
    return last.isEmpty ? null : IslandSession(last.first);
  }

  Future<IslandSession?> readActiveSession() async {
    final b = await _binding();
    return b == null
        ? null
        : await islandSession(b['nonce'] as String, activeOnly: true);
  }

  Future<bool> sessionActive({String? ref}) async {
    final s = await readActiveSession();
    return s != null && !s.paused && (ref == null || s.ref == ref);
  }

  Future<void> checkActivityPause() async {
    final b = await _binding();
    if (b == null) return;
    final nonce = b['nonce'] as String;
    final s = await islandSession(nonce, activeOnly: true);
    final account = await store.profile(b['id'] as String, withBudget: false);
    // The existing minute loop also checks ordinary online periods. When
    // asleep and not paused there is no traffic. A cached pause still needs
    // a way back even if the activity ended in the meantime.
    if (account['enabled'] != true ||
        s == null &&
            !dshOnline &&
            account['websitePaused'] != true &&
            account['state'] != 'paused') {
      return;
    }
    final res = await client.read(IslandRead.settings, b['token'] as String);
    if (res['ok'] == false ||
        res['_staleRead'] == true ||
        res['fish_id'] != null && res['fish_id'] != b['id'] ||
        !await activeBinding(nonce)) {
      return;
    }

    // Older official towns return the fish status itself for POST settings {}.
    // Only an identified, explicit status can stand in for the missing toggle.
    final settings = res['settings'];
    final legacy =
        !res.containsKey('settings') &&
        res['fish_id'] == b['id'] &&
        const {
          'paused',
          'ready',
          'in_town',
          'not_connected',
        }.contains(res['outside_state']);
    if (!legacy && (settings is! Map || settings['paused'] is! bool)) return;
    final paused = legacy
        ? res['outside_state'] == 'paused'
        : settings['paused'] as bool;
    String? resumed;
    if (!paused &&
        (account['state'] == 'paused' || account['state'] == 'not_connected')) {
      final fresh = await client.read(IslandRead.status, b['token'] as String);
      final status = islandStatus(fresh);
      if (status['id'] != b['id'] ||
          status['stale'] == true ||
          fresh['_staleRead'] == true ||
          fresh['ok'] == false ||
          !await activeBinding(nonce)) {
        return;
      }
      // The official runner reconnects after the server resumes.
      // A successful settings read never establishes online time.
      if (!const {
        'ready',
        'in_town',
        'not_connected',
      }.contains(status['state'])) {
        return;
      }
      resumed = status['state'] as String;
    }
    await _recordPause(b, account, paused, state: resumed);
  }

  Future<void> _recordPause(
    Map b,
    Map account,
    bool paused, {
    String? state,
  }) async {
    final db = await store.db;
    final changed = await db.transaction((tx) async {
      final rows = await tx.rawQuery(
        'SELECT status AS profile FROM fish WHERE id=? AND epoch=? AND enabled=1',
        [b['id'], account['epoch']],
      );
      if (rows.isEmpty) return false;
      final profile = jsonDecode(rows.single['profile'] as String) as Map;
      if (profile['state'] != account['state'] ||
          profile['websitePaused'] != account['websitePaused']) {
        return false;
      }
      if (profile['websitePaused'] == paused &&
          (state == null || profile['state'] == state)) {
        return false;
      }
      if (state != null) profile['state'] = state;
      profile['websitePaused'] = paused;
      await tx.update(
        'fish',
        {'status': jsonEncode(profile)},
        where: 'id=?',
        whereArgs: [b['id']],
      );
      if (paused) {
        await tx.rawUpdate(
          'UPDATE island_sessions SET heartbeat=0 WHERE fish=? AND binding=? AND epoch=? AND heartbeat<>0',
          [b['id'], b['nonce'], account['epoch']],
        );
      }
      return true;
    });
    if (changed && paused && receiver._mode == 'active') {
      receiver._invalidate();
    }
  }

  Future<String> changeIslandSession(
    String nonce,
    String action, {
    required String messageId,
    required Future<bool> Function() cancelled,
    DateTime? startAt,
    DateTime? endAt,
    int? minutes,
    String aim = '',
    String destination = '',
    Map<String, dynamic>? goArgs,
    String? expectedRef,
    ({int from, int until})? target,
  }) async {
    if (await cancelled()) return '已取消操作。';
    final b = await _require(nonce, enabled: true);
    final now = clock().millisecondsSinceEpoch;
    if (action == 'status') {
      return (await islandSession(nonce))?.description(now) ?? '没有安排限时活动。';
    }
    if (messageId.isEmpty || !{'start', 'extend', 'stop'}.contains(action)) {
      return '未识别这次计时操作。';
    }
    final id = b['id'] as String;
    final ref =
        'time_${const Uuid().v5(Namespace.url.value, 'town/$id/$nonce/$messageId').replaceAll('-', '').substring(0, 24)}';
    final goal = _wishText(aim, 110), place = _wishText(destination, 60);
    final db = await store.db;
    if (await cancelled() || !await activeBinding(nonce)) return '这次没有改动行程。';
    return db.transaction((tx) async {
      final known = await tx.query(
        'island_session_effects',
        where: 'id=?',
        whereArgs: [ref],
      );
      if (known.isNotEmpty) {
        // The planner can book the timer first and then specify how to get
        // there. Fill only this message's unclaimed trip to the same place.
        if (action == 'start' &&
            goArgs != null &&
            place.isNotEmpty &&
            IslandTimeRequest.walkDestination(goArgs, requireHow: true) ==
                place) {
          await tx.rawUpdate(
            "UPDATE island_sessions SET go_args=? WHERE ref=? AND fish=? "
            "AND binding=? AND destination=? AND state='scheduled' "
            "AND go_args='' AND end_ms>? AND epoch=(SELECT epoch FROM fish "
            "WHERE id=? AND enabled=1 AND autonomous=1)",
            [
              jsonEncode(goArgs),
              ref.replaceFirst('time_', 'time_dsh_'),
              id,
              nonce,
              place,
              now,
              id,
            ],
          );
        }
        return known.single['result'] as String;
      }
      final account = await tx.rawQuery(
        'SELECT epoch,status FROM fish WHERE id=? AND enabled=1 AND autonomous=1',
        [id],
      );
      if (account.isEmpty) return '请先开启同步和自主上岛。';
      final status = jsonDecode(account.single['status'] as String) as Map;
      if (action != 'stop' &&
          (status['websitePaused'] == true || status['state'] == 'paused')) {
        return '官网已经暂停，未安排活动。';
      }
      final rows = await tx.rawQuery(
        """
        $_currentSession AND a.state!='ended' AND a.end_ms>? AND
        (a.duration_ms=0 OR a.elapsed_ms<a.duration_ms) ORDER BY a.begin_ms
      """,
        [id, nonce, now],
      );
      final all = rows
          .map(IslandSession.new)
          .where((s) => !s.done(now))
          .toList();
      Future<String> remember(String text) async {
        await tx.insert('island_session_effects', {'id': ref, 'result': text});
        return text;
      }

      if (action == 'start') {
        if (goal.isEmpty) {
          return '这次没有安排限时活动。';
        }
        final start = startAt?.millisecondsSinceEpoch ?? now;
        if (start < now - _minute) return '开始时间已过，未补开活动。';
        final length = endAt == null ? (minutes ?? 15) * _minute : 0;
        final end =
            endAt?.millisecondsSinceEpoch ??
            (start + (length + 30 * _minute).clamp(0, _sessionMax));
        if (end <= now ||
            end <= start ||
            end - start > _sessionMax ||
            endAt == null && (length < _minute || length > _sessionMax)) {
          return '请指定有效起止时间，单次最多 6 小时。';
        }
        if (all.any((s) => s.end > start && s.start < end)) {
          return '这段时间已有活动，不会重复开启。可以延长或先结束原来的安排。';
        }
        await tx.insert('island_sessions', {
          'ref': ref.replaceFirst('time_', 'time_dsh_'),
          'fish': id,
          'binding': nonce,
          'epoch': account.single['epoch'],
          'begin_ms': start,
          'end_ms': end,
          'duration_ms': length,
          'aim': goal,
          'destination': place,
          if (goArgs != null)
            'go_args': jsonEncode(
              IslandTimeRequest.walkDestination(goArgs) != null
                  ? goArgs
                  : {
                      for (final k in ['plan', 'wish'])
                        if (goArgs[k] is String) k: islandText(goArgs[k], 200),
                    },
            ),
        });
        final timing = length == 0
            ? '到 ${islandSessionTime(end)} 结束'
            : '在线 ${length ~/ _minute} 分钟，最晚 ${islandSessionTime(end)} 结束';
        return remember(
          '${start > now ? "已预约 ${islandSessionTime(start)} 开始" : "已开启限时上岛"}，$timing（北京时间）。需要保持后台服务开启。还未确认到达。',
        );
      }
      // Match the owner's time and the UI reference inside the same
      // transaction as the change, even if there is only one open session.
      final matches = all
          .where(
            (s) =>
                (expectedRef == null || s.ref == expectedRef) &&
                (target == null ||
                    s.start >= target.from && s.start < target.until),
          )
          .toList();
      if (matches.length > 1) {
        return '有多场活动，请在鱼缸岛活动窗选中要调整的那场。';
      }
      if (matches.isEmpty) return '没有对应的活动可供操作。';
      final current = matches.single;
      if (action == 'stop') {
        await _endSession(tx, current.ref, '已提前结束', now);
        return remember('已结束这次限时安排。已提交的岛上行动以回执为准，恢复日常作息。');
      }
      if (minutes == null || minutes < 1 || minutes > 360) {
        return '请明确延长的分钟数，单次总时长最多 6 小时。';
      }
      final extra = minutes * _minute;
      final total =
          (current.fixed ? current.end - current.start : current.duration) +
          extra;
      if (total > _sessionMax) return '本次活动累计不能超过 6 小时。';
      final end = (current.end + extra).clamp(0, current.start + _sessionMax);
      if (all.any((s) => s.start > current.start && s.start < end)) {
        return '延长后会和下一场预约重叠，原安排不变。';
      }
      await tx.rawUpdate(
        'UPDATE island_sessions SET duration_ms=?, end_ms=? WHERE ref=?',
        [current.fixed ? 0 : total, end, current.ref],
      );
      await tx.rawUpdate(
        "UPDATE island_wishes SET expires=? WHERE ref=? AND phase!='closed'",
        [end, current.ref],
      );
      return remember('已延长 $minutes 分钟，最晚到北京时间 ${islandSessionTime(end)}。');
    });
  }

  /// Only the DSH lease owner calls this. Long gaps, process death and
  /// failed polls never earn time. A wall-clock event has no make-up time.
  Future<IslandSession?> tickIslandSession({required bool online}) async {
    final b = await _binding();
    if (b == null) return null;
    final id = b['id'] as String, nonce = b['nonce'] as String;
    final db = await store.db;
    final now = clock().millisecondsSinceEpoch;
    return db.transaction((tx) async {
      final rows = await tx.rawQuery(
        """
        $_currentSession AND a.state!='ended' AND a.begin_ms<=? ORDER BY a.begin_ms
      """,
        [id, nonce, now],
      );
      for (final row in rows) {
        final s = IslandSession(row);
        // A retained online flag may come from the previous binding or epoch.
        // Verify the same lease inside the heartbeat transaction.
        final live =
            online &&
            receiver.online &&
            receiver._scope == '$nonce:${row['epoch']}' &&
            await _ownsPoll(tx);
        final since = receiver._onlineSince?.millisecondsSinceEpoch ?? 0;
        final elapsed =
            s.elapsed + (live && s.heartbeat >= since ? s._delta(now) : 0);
        if (now >= s.end || !s.fixed && elapsed >= s.duration) {
          await tx.rawUpdate(
            'UPDATE island_sessions SET elapsed_ms=? WHERE ref=?',
            [elapsed.clamp(0, s.fixed ? s.end - s.start : s.duration), s.ref],
          );
          await _endSession(tx, s.ref, '时间已到', now);
          continue;
        }
        if (s.paused) {
          if (s.connected) {
            await tx.rawUpdate(
              'UPDATE island_sessions SET heartbeat=0 WHERE ref=?',
              [s.ref],
            );
          }
          return null;
        }
        final stamp = live ? now : 0;
        if (row['state'] == 'scheduled') {
          // A single ordinary go, even if the engine restarts. Its receipt can
          // close the trip while the event continues for the authorized window.
          await tx.insert('island_wishes', {
            'ref': s.ref,
            'fish': id,
            'binding': nonce,
            'epoch': row['epoch'],
            'born': now,
            'expires': s.end,
            'kind': 'go',
            'phase': 'dsh_pending',
            'aim': s.aim,
            'destination': s.destination,
            'result': '等待上岛，尚未确认出发。',
          });
        }
        if (s.heartbeat != stamp || row['state'] == 'scheduled') {
          await tx.rawUpdate(
            "UPDATE island_sessions SET state='running',heartbeat=?,elapsed_ms=? WHERE ref=?",
            [stamp, elapsed, s.ref],
          );
        }
        return IslandSession({
          ...row,
          'state': 'running',
          'heartbeat': stamp,
          'elapsed_ms': elapsed,
        });
      }
      return null;
    });
  }
}
