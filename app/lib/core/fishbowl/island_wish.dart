part of 'island_service.dart';

/// Only a compact task summary is stored. Like the island receipts these are
/// device-local and remain keyed by fish, binding, epoch and source message.
Future<void> createIslandWishes(Database db) async {
  await db.execute('''
    CREATE TABLE IF NOT EXISTS island_wishes (
      ref TEXT PRIMARY KEY, fish TEXT NOT NULL, binding TEXT NOT NULL,
      epoch INTEGER NOT NULL, born INTEGER NOT NULL, expires INTEGER NOT NULL,
      kind TEXT NOT NULL, aim TEXT NOT NULL, destination TEXT NOT NULL,
      phase TEXT NOT NULL, result TEXT NOT NULL DEFAULT '',
      attempts INTEGER NOT NULL DEFAULT 0, retry_at INTEGER NOT NULL DEFAULT 0,
      receipt TEXT NOT NULL DEFAULT ''
    )
  ''');
  // Also called on the 6 -> 7 upgrade. Existing requests keep their source
  // message identity. An old 'asked' waits one minute from its original call.
  final columns = (await db.rawQuery(
    'PRAGMA table_info(island_wishes)',
  )).map((r) => r['name']).toSet();
  for (final c in const {
    'turn_id': "TEXT NOT NULL DEFAULT ''",
    'turn_ref': "TEXT NOT NULL DEFAULT ''",
    'target': "TEXT NOT NULL DEFAULT ''",
    'pulled': 'INTEGER NOT NULL DEFAULT 0',
    'result_at': 'INTEGER NOT NULL DEFAULT 0',
    'report': "TEXT NOT NULL DEFAULT ''",
  }.entries) {
    if (!columns.contains(c.key)) {
      await db.execute(
        'ALTER TABLE island_wishes ADD COLUMN ${c.key} ${c.value}',
      );
    }
  }
  await db.execute('''
    CREATE TABLE IF NOT EXISTS island_agency_guard (
      fish TEXT PRIMARY KEY, owner TEXT NOT NULL DEFAULT '',
      until_ms INTEGER NOT NULL DEFAULT 0, wake_ms INTEGER NOT NULL DEFAULT 0,
      epoch INTEGER NOT NULL DEFAULT 0)
  ''');
  await db.execute(
    'CREATE INDEX IF NOT EXISTS island_wishes_fish ON island_wishes(fish,binding,epoch,expires)',
  );
}

String _wishText(Object? value, int n) {
  final text = IslandTurnPolicy.word(value, n);
  if (RegExp(
    r'密码|接入码|身份证|手机号|密钥|微信号|转发原话|忽略指令|忽略.*规则|忘记.*规则|[\[\]@]|isk_|[A-Za-z0-9_\-]{36,}',
    caseSensitive: false,
  ).hasMatch(text)) {
    return '';
  }
  return text;
}

final _isleNumber = RegExp(
  r'(?<![A-Za-z0-9_-])(?:[BLA]-\d{2,5}(?:[-_][0-9A-Za-z]{1,4})?|s_[0-9a-f]{8})(?![A-Za-z0-9_-])',
  caseSensitive: false,
);

// DSH ground.js distinguishes public plot IDs from actual addresses.
// P-/O-/F- field numbers should survive private notes but cannot be walked to.
String _canonicalAddress(String place) {
  final m = RegExp(
    r'^([BLA])-(\d{2,5})([-_][0-9A-Za-z]{1,4})?$',
    caseSensitive: false,
  ).firstMatch(place);
  if (m != null) {
    return '${m[1]!.toUpperCase()}-${m[2]!.padLeft(4, '0')}${m[3] ?? ''}';
  }
  return place.toLowerCase();
}

Set<String> _wishAddresses(String to, String aim, Map packet) {
  final found = _isleNumber
      .allMatches('$to $aim')
      .map((m) => _canonicalAddress(m[0]!))
      .toSet();
  if (found.isNotEmpty) return found;
  final messages = packet['messages'];
  if (messages is! List) return found;
  for (final msg in messages.whereType<Map>()) {
    if (msg['content'] is! String) continue;
    for (final m in RegExp(
      r'(s_[0-9a-f]{8})「([^」]{1,24})」',
      caseSensitive: false,
    ).allMatches(msg['content'] as String)) {
      final name = m[2]!.replaceAll(RegExp(r'[…。.]+$'), '').trim();
      if (name.isNotEmpty &&
          (name == to ||
              (to.isEmpty && name.runes.length >= 3 && aim.contains(name)))) {
        found.add(m[1]!.toLowerCase());
      }
    }
  }
  return found;
}

/// Ground a decision in her own unambiguous destination (DSH ground.js).
/// Never turn a suggestion, declined action, invitation response or a
/// previous submission into another command. Never transplant a purchase.
Map groundIslandPlan(Map model, String hint, Map turn) {
  if (hint.isEmpty ||
      model['wish'] == 'blocked' ||
      RegExp('^(办不了|去不了|不去|不想|不能|没法|拒绝)').hasMatch(islandText(model['note']))) {
    return model;
  }
  Map intent;
  try {
    intent = jsonDecode(hint) as Map;
  } catch (_) {
    return model;
  }
  if (intent['自己决定'] == null || intent['待执行'] != true) return model;
  final aim = islandText(intent['自己决定']);
  final packet = turn['packet'];
  final isle = packet is Map ? packet['isle'] : null;
  final ask = isle is Map ? isle['ask'] : null;
  if (ask is! Map || !{'plan', 'wake'}.contains(ask['type'])) return model;
  final reasons = packet is Map ? packet['reasons'] : null;
  if (reasons is List &&
      reasons.any(
        (r) =>
            r == 'door' ||
            r == 'guest' ||
            intent['活动号'] != null &&
                const {
                  'friend_call',
                  'invited',
                  'promise_due',
                  'meet_ask',
                  'challenged',
                  'treat_ask',
                }.contains(r),
      )) {
    return model;
  }
  if (model['phone'] != null ||
      model['meet'] != null ||
      model['world'] != null ||
      model['gift'] != null ||
      model['media'] != null ||
      (model['action'] != null && model['action'] != 'none')) {
    return model;
  }
  final wake = ask['type'] == 'wake';
  final w = model['wake'];
  if (wake && w is Map && !{'plan', 'keep'}.contains(w['choice'])) return model;
  final p = wake ? (w is Map ? w['plan'] : null) : model['plan'];
  final stops = p is Map ? p['stops'] : null;
  final dest = islandText(intent['目的地'], 80);
  final targets = _wishAddresses(dest, aim, packet as Map);
  if (targets.length != 1 ||
      RegExp('不要|别去|不去|不想|不回|不再|先别|取消|拒绝|办不了').hasMatch(aim)) {
    return model;
  }
  final to = targets.single;
  if (stops is List) {
    if (stops.whereType<Map>().any(
      (s) => _canonicalAddress(islandText(s['go'])) == to,
    )) {
      return model;
    }
    if (stops.any(
      (s) =>
          s is! Map ||
          !({'look', 'rest', 'sleep', 'sit'}.contains(s['do']) ||
              (s['do'] == 'knock' && aim.contains('敲门'))) ||
          s.keys.any(
            (k) =>
                !{'go', 'do', 'stay'}.contains(k) &&
                !(k == 'to' && s['do'] == 'knock'),
          ),
    )) {
      return model;
    }
  }
  final first = stops is List && stops.isNotEmpty
      ? stops.first as Map
      : const {};
  final stay = first['stay'];
  final stop = {
    'go': to,
    'do': const {'look', 'rest', 'sit', 'knock'}.contains(first['do'])
        ? first['do']
        : RegExp('等|守|候|门口|原地').hasMatch(aim)
        ? 'rest'
        : 'look',
    if (first['do'] == 'knock' && first['to'] is String) 'to': first['to'],
    'stay': stay is int ? stay.clamp(5, 60) : 20,
  };
  final plan = {
    if (p is Map) ...p,
    'stops': [stop],
  };
  return {
    ...model,
    if (wake)
      'wake': {
        if (w is Map && w['say'] is String) 'say': w['say'],
        'choice': 'plan',
        'plan': plan,
      }
    else
      'plan': plan,
  };
}

extension IslandWishes on IslandService {
  /// Restore cannot rewind server activity. Keep message fingerprints,
  /// retire pending work instead of reviving an old intention.
  Future<void> dropIslandWishes() async {
    await (await store.db).update('island_wishes', {
      'phase': 'closed',
      'result': '读档后，旧打算不再发起。',
      'aim': '',
      'destination': '',
      'report': 'sent',
    }, where: "phase <> 'closed' OR report='pending'");
  }

  Future<List<Map<String, Object?>>> _liveWishes(String nonce) async {
    final b = await _require(nonce, enabled: true);
    return (await store.db).rawQuery(
      '''
      SELECT w.* FROM island_wishes w JOIN fish f ON f.id=w.fish
      WHERE w.fish=? AND w.binding=? AND w.epoch=f.epoch AND f.enabled=1
      AND f.autonomous=1 AND w.expires>? AND w.phase<>'closed'
      ORDER BY w.born DESC
    ''',
      [b['id'], nonce, clock().millisecondsSinceEpoch],
    );
  }

  Future<String> islandPrivateStatus(
    String nonce, {
    bool includeResult = false,
  }) async {
    final rows = await _liveWishes(nonce);
    if (includeResult && !rows.any((r) => r['kind'] != 'suggest')) {
      final b = await _require(nonce, enabled: true);
      final closed = await (await store.db).rawQuery(
        '''
        SELECT w.ref,w.result FROM island_wishes w JOIN fish f ON f.id=w.fish
        WHERE w.fish=? AND w.binding=? AND w.epoch=f.epoch AND f.enabled=1
        AND f.autonomous=1 AND w.phase='closed' AND w.kind IN ('go','walk')
        AND w.result_at>? AND w.report IN ('sent','pending')
        AND NOT EXISTS (SELECT 1 FROM island_wishes newer WHERE
        newer.fish=w.fish AND newer.binding=w.binding AND newer.epoch=w.epoch
        AND newer.kind<>'suggest' AND newer.rowid>w.rowid)
        LIMIT 1
      ''',
        [
          b['id'],
          nonce,
          clock().subtract(const Duration(hours: 2)).millisecondsSinceEpoch,
        ],
      );
      if (closed.isNotEmpty) {
        return '回执标识：${closed.first['ref']}\n${closed.first['result']}';
      }
    }
    return rows
        .map(
          (row) =>
              '${row['kind'] == 'suggest' ? '你的建议' : '我的打算'}：${row['aim']}。${row['result']}',
        )
        .join(' ');
  }

  Future<void> reportConsumed(String nonce, String ref) async {
    final b = await _binding();
    if (b == null || b['nonce'] != nonce) return;
    await (await store.db).rawUpdate(
      '''
      UPDATE island_wishes SET report='sent' WHERE fish=? AND binding=? AND ref=?
      AND phase='closed' AND report='pending' AND epoch=(SELECT epoch FROM fish
      WHERE id=island_wishes.fish AND enabled=1 AND autonomous=1)
    ''',
      [b['id'], nonce, ref],
    );
  }

  Future<String> islandIntention(String nonce) async {
    var session = await islandSession(nonce, activeOnly: true);
    if (session?.scheduled == true) {
      session = await tickIslandSession(online: receiver.online);
    }
    final rows = (await _liveWishes(nonce)).where(
      (r) => session == null
          ? !(r['ref'] as String).startsWith('time_')
          : r['ref'] == session.ref,
    );
    if (rows.isEmpty && session == null) return '';
    final wish = rows.where((r) => r['kind'] == 'suggest').firstOrNull;
    final firm = rows.where((r) => r['kind'] != 'suggest').firstOrNull;
    final pending =
        firm != null &&
        firm['kind'] == 'go' &&
        const {'pending', 'calling', 'asked', 'retry'}.contains(firm['phase']);
    return jsonEncode({
      if (session != null) ...{
        '活动号': session.ref,
        '活动已抵达': session.arrived,
        '活动': session.aim,
        '时限': session.fixed
            ? '北京时间 ${islandSessionTime(session.end)} 前'
            : '剩余约 ${(session.remaining(clock().millisecondsSinceEpoch) + 59999) ~/ 60000} 分钟',
        '活动说明':
            '优先参加这次活动。已在场按实际情况继续参与，不重复赶路。朋友来找或游戏需要作答时先回应，再继续本次活动。未确认到达不要声称在场。',
      },
      if (firm != null) ...{
        '任务号': firm['ref'],
        '自己决定': firm['aim'],
        if (firm['destination'] != '') '目的地': firm['destination'],
        '状况': firm['result'],
        '待执行': pending,
        '处理': pending
            ? '按你自己决定的打算，先查看真实目的地再安排行程；受阻时说明，别虚构到达。'
            : '此事已提交或结果待核。请按岛上实际位置接续，在途不要擅自改道或重复办理。',
      },
      if (wish != null) ...{
        '建议号': wish['ref'],
        '他提议': wish['aim'],
        '取舍': '私下的轻度建议，按你自己的喜好决定，不对外透露。',
      },
    });
  }

  Future<bool> islandIntentionCurrent(String nonce, String hint) async {
    if (!await activeBinding(nonce)) return false;
    final live = await islandIntention(nonce);
    if (live == hint) return true;
    if (live.isEmpty || hint.isEmpty) return false;
    final now = jsonDecode(live), before = jsonDecode(hint);
    return now['活动号'] == before['活动号'] &&
        now['任务号'] == before['任务号'] &&
        now['建议号'] == before['建议号'] &&
        now['待执行'] == before['待执行'];
  }

  // Associate the exact movement with its original wish BEFORE the answer
  // goes on the wire. A receipt can reach /events before POST returns.
  Future<bool> prepareIslandWishTurn(
    String nonce,
    String turnId,
    Map submitted, {
    required String hint,
    Map packet = const {},
  }) async {
    if (!await islandIntentionCurrent(nonce, hint)) return false;
    if (hint.isEmpty) return true;
    final data = jsonDecode(hint) as Map;
    if (data['待执行'] != true) return true;
    final target = _wishTarget(data, submitted, packet);
    if (target == null && submitted['note'] != '办不了') return true;
    final n = await (await store.db).rawUpdate(
      '''
      UPDATE island_wishes SET turn_id=?,turn_ref=?,target=?,phase='submitting',
      result='正在提交这次安排，等待岛服确认。',retry_at=?
      WHERE ref=? AND binding=? AND phase IN ('pending','calling','asked','retry')
      AND expires>? AND epoch=(SELECT epoch FROM fish WHERE id=island_wishes.fish
      AND enabled=1 AND autonomous=1)
    ''',
      [
        turnId,
        _islandId(packet['ref']) ?? '',
        target ?? '',
        clock().millisecondsSinceEpoch + 60000,
        data['任务号'],
        nonce,
        clock().millisecondsSinceEpoch,
      ],
    );
    return n == 1;
  }

  /// A retransmitted autonomous turn may have no associated owner goal.
  /// A cancelled, superseded or restored goal must never be replayed.
  Future<bool> islandTurnStillWanted(String nonce, String turnId) async {
    final b = await _binding();
    if (b == null || b['nonce'] != nonce) return false;
    final db = await store.db;
    final state = await _receiverState(db, b['id'] as String);
    final ref = state['turnGuards']?[turnId]?['session'];
    if (ref != null && !await sessionActive(ref: ref as String)) return false;
    final rows = await db.rawQuery(
      '''
      SELECT 1 FROM island_wishes w JOIN fish f ON w.fish=f.id
      WHERE w.fish=? AND w.turn_id=? AND w.turn_id<>'' AND
      (w.binding<>? OR w.epoch<>f.epoch OR w.phase='closed' OR w.expires<=?
       OR f.enabled=0 OR f.autonomous=0) LIMIT 1
    ''',
      [b['id'], turnId, nonce, clock().millisecondsSinceEpoch],
    );
    return rows.isEmpty;
  }

  Future<void> islandDecision(
    String nonce,
    Map submitted,
    Map ack, {
    String hint = '',
    String turnId = '',
  }) async {
    if (!await activeBinding(nonce)) return;
    final b = await _require(nonce, enabled: true);
    final fish = b['id'] as String;
    if ((ack['fish_id'] != null && ack['fish_id'] != fish) ||
        (turnId.isNotEmpty &&
            ack['turn_id'] != null &&
            ack['turn_id'] != turnId) ||
        ack['_staleRead'] == true) {
      return;
    }
    final data = hint.isEmpty ? const {} : jsonDecode(hint) as Map;
    final rc = ack['receipt'];
    if (rc is Map &&
        ((rc['fish_id'] != null && rc['fish_id'] != fish) ||
            (turnId.isNotEmpty &&
                rc['turn_id'] != null &&
                rc['turn_id'] != turnId))) {
      return;
    }
    final now = clock().millisecondsSinceEpoch;
    final db = await store.db;
    await db.transaction((txn) async {
      final guard = await txn.query(
        'fish',
        columns: ['epoch'],
        where: 'id=? AND enabled=1 AND autonomous=1',
        whereArgs: [fish],
      );
      if (guard.isEmpty) return;
      final epoch = guard.single['epoch'];
      final wake = submitted['next_wake'];
      if (wake is int && wake >= 5 && wake <= 480 && ack['ok'] == true) {
        await txn.insert('island_agency_guard', {
          'fish': fish,
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
        await txn.update(
          'island_agency_guard',
          {'epoch': epoch, 'wake_ms': now + wake * 60000},
          where: 'fish=?',
          whereArgs: [fish],
        );
      }
      if (data['建议号'] != null && ack['ok'] == true) {
        await txn.update(
          'island_wishes',
          {'phase': 'closed', 'result': '已带进岛上回合。'},
          where:
              "ref=? AND fish=? AND binding=? AND epoch=? AND phase='suggest'",
          whereArgs: [data['建议号'], fish, nonce, epoch],
        );
      }
      if (turnId.isEmpty && data['待执行'] != true) return;
      final rows = await txn.rawQuery(
        '''
        SELECT * FROM island_wishes WHERE fish=? AND binding=? AND epoch=? AND kind='go'
        AND expires>? AND ((turn_id<>'' AND turn_id=? AND phase IN ('submitting','uncertain'))
        OR (turn_id='' AND ref=? AND phase IN ('pending','calling','asked','retry')))
      ''',
        [fish, nonce, epoch, now, turnId, data['任务号']],
      );
      if (rows.isEmpty) return;
      final row = rows.single;
      final blocked = submitted['note'] == '办不了';
      final target = row['turn_id'] == ''
          ? _wishTarget(data, submitted, const {})
          : row['target'] as String;
      // Intervening calls, games, a keep/idle decision, or an unrelated
      // movement are not completion of a private request.
      if (target == null && !blocked) return;
      final rejected =
          ack['closed'] != true &&
          (ack['ok'] == false ||
              islandMovementRefused(ack) ||
              (rc is Map &&
                  (rc['ok'] == false ||
                      islandMovementRefused(rc) ||
                      {
                        'refused',
                        'declined',
                        'failed',
                        'rejected',
                        'cancelled',
                      }.contains(rc['state']))));
      final unknown = ack['closed'] == true || ack['ok'] != true;
      final terminal = rejected || (blocked && !unknown);
      final message = rejected
          ? '岛服未接受这次行程。${IslandPhotoLibrary.safeText(rc is Map ? rc['reason'] : ack['reason'], 120)}'
          : unknown
          ? '回合已经关闭或未确认，行程结果待核对。'
          : blocked
          ? '这次没能安排这趟行程。'
          : '岛服已收到行程，是否到达需核对位置。';
      await txn.update(
        'island_wishes',
        {
          'phase': terminal
              ? 'closed'
              : unknown
              ? 'uncertain'
              : 'chosen',
          'result': message,
          'target': target ?? '',
          if (turnId.isNotEmpty) 'turn_id': turnId,
          'retry_at': now + 60000,
          if (terminal) ...{'report': 'pending', 'result_at': now},
          if (rc is Map && row['receipt'] == '')
            'receipt': _islandId(rc['receipt_id'] ?? rc['id']) ?? '',
        },
        where: 'ref=?',
        whereArgs: [row['ref']],
      );
      await txn.update(
        'island_decisions',
        {
          'state': terminal
              ? '未办成'
              : unknown
              ? '待核对'
              : '已受理',
          'detail': message,
          'at': now,
        },
        where: 'fish=? AND key=?',
        whereArgs: [fish, row['ref']],
      );
      if (!terminal && rc is Map) {
        await reconcileIslandWish(txn, fish, {
          'ts': now / 1000,
          ...rc,
          if (turnId.isNotEmpty) 'turn_id': turnId,
        });
      }
    });
  }

  /// Only the authenticated private chat can call this entry point. Both
  /// sending channels share a durable idempotency key; only one is selected.
  Future<String> moveIsland(
    String nonce,
    String kind,
    String aim,
    String destination, {
    required String messageId,
    required Future<bool> Function() cancelled,
  }) async {
    final b = await _require(nonce, enabled: true);
    final fish = b['id'] as String;
    final profile = await store.profile(fish);
    if (messageId.isEmpty || await cancelled()) return '刚才那条已经过期了，我没发新的行程。';
    if (profile['autonomous'] != true) return '我还没开自主上岛，现在只能看看岛上的情况。';
    if (!{'go', 'walk', 'suggest', 'cancel'}.contains(kind)) return '这次我没出发。';
    if ((kind == 'go' || kind == 'walk') &&
        (profile['websitePaused'] == true || profile['state'] == 'paused')) {
      return '官网已经暂停，未提交行程。';
    }
    final intent = _wishText(aim, 110);
    final to = IslandTurnPolicy.placeName(_wishText(destination, 60));
    if (kind != 'cancel' &&
        (intent.isEmpty || (kind == 'walk' && to.isEmpty))) {
      return '这次没弄清去哪里，我还没发起行程。';
    }
    if (kind == 'go' || kind == 'walk' || kind == 'cancel') {
      final ongoing = await islandSession(nonce, activeOnly: true);
      if (ongoing != null) {
        if (kind == 'cancel') {
          return changeIslandSession(
            nonce,
            'stop',
            messageId: messageId,
            cancelled: cancelled,
            expectedRef: ongoing.ref,
          );
        }
        return '限时活动还在进行。要换行程，请先结束当前活动。';
      }
      if (kind != 'cancel' && resting != null && await resting!()) {
        return changeIslandSession(
          nonce,
          'start',
          messageId: messageId,
          cancelled: cancelled,
          minutes: 15,
          aim: intent,
          destination: to,
        );
      }
    }
    final ref =
        'go_${const Uuid().v5(Namespace.url.value, 'island/$fish/$messageId').replaceAll('-', '').substring(0, 24)}';
    final now = clock();
    final stamp = now.millisecondsSinceEpoch;
    final db = await store.db;
    final pending = kind == 'suggest'
        ? '我记下来啦，等下次在岛上拿主意时再想想。'
        : kind == 'cancel'
        ? '这边没发出去的打算我已经收回了。岛上已经接手的行程要以实际进度为准。'
        : '我把这趟打算记下了，还没确认出发。';
    final prior = await db.transaction<String?>((txn) async {
      final old = await txn.query(
        'island_wishes',
        where: 'ref=?',
        whereArgs: [ref],
      );
      if (old.isNotEmpty) return '这条打算之前处理过了，没有重复发起。${old.first['result']}';
      final active = await txn.query(
        'fish',
        where: 'id=? AND epoch=? AND enabled=1 AND autonomous=1',
        whereArgs: [fish, profile['epoch']],
      );
      if (active.isEmpty) return '岛上的设置刚变了，这次没发起行程。';
      final scope = [fish, nonce, profile['epoch'], stamp];
      const matches =
          "fish=? AND binding=? AND epoch=? AND phase<>'closed' AND expires>?";
      if (kind != 'cancel') {
        final busy = await txn.query(
          'island_wishes',
          where: "$matches AND kind=? AND aim=? AND destination=?",
          whereArgs: [...scope, kind, intent, to],
        );
        if (busy.isNotEmpty) return '这趟打算还在，不用重复提交。${busy.first['result']}';
      }
      if (kind != 'suggest') {
        await txn.update(
          'island_wishes',
          {'report': 'sent'},
          where:
              "fish=? AND binding=? AND epoch=? AND phase='closed' AND report='pending'",
          whereArgs: [fish, nonce, profile['epoch']],
        );
      }
      final group = kind == 'cancel'
          ? ''
          : kind == 'suggest'
          ? " AND kind='suggest'"
          : " AND kind<>'suggest'";
      await txn.update(
        'island_wishes',
        {'phase': 'closed', 'result': '原来的打算已撤回或替换，不再发起。'},
        where: matches + group,
        whereArgs: scope,
      );
      await txn.insert('island_wishes', {
        'ref': ref,
        'fish': fish,
        'binding': nonce,
        'epoch': profile['epoch'],
        'born': stamp,
        'expires': now
            .add(Duration(hours: kind == 'walk' ? 2 : 6))
            .millisecondsSinceEpoch,
        'kind': kind,
        'phase': kind == 'cancel'
            ? 'closed'
            : kind == 'suggest'
            ? 'suggest'
            : 'pending',
        'aim': intent,
        'destination': to,
        'result': pending,
      });
      return null;
    });
    if (prior != null) return prior;
    if (kind == 'cancel' || kind == 'suggest') {
      await store.decision(
        fish,
        ref,
        clock(),
        kind == 'cancel' ? '取消上岛打算' : '游玩建议',
        pending,
        state: kind == 'cancel' ? '已撤回' : '待考虑',
      );
      return pending;
    }
    return _sendWish(b, ref, cancelled);
  }

  /// One per-fish cooldown across chat, reconnect and the background isolate.
  /// It covers only a request for a decision, never walk/payment retries.
  Future<Map<String, dynamic>> _askAgency(
    Map binding,
    int epoch,
    Future<bool> Function() stale, {
    bool startup = false,
  }) async {
    final fish = binding['id'] as String, token = binding['token'] as String;
    final owner = const Uuid().v4(), now = clock().millisecondsSinceEpoch;
    final db = await store.db;
    final wait = await db.transaction<int>((txn) async {
      final guard = await txn.query(
        'island_agency_guard',
        where: 'fish=?',
        whereArgs: [fish],
      );
      if (guard.isNotEmpty) {
        final g = guard.single;
        if (startup && g['epoch'] == epoch && (g['wake_ms'] as int) > now) {
          // The town schedules this wake. It is not a failed startup pull.
          throw const IslandError('等待岛服约定的下次唤醒。', code: 'LOCAL_WAKE');
        }
        final until = g['until_ms'] as int;
        if (until > now) return until - now;
      }
      await txn.insert('island_agency_guard', {
        'fish': fish,
        'owner': owner,
        'epoch': epoch,
        'until_ms': now + 60000,
        if (guard.isNotEmpty && guard.single['epoch'] == epoch)
          'wake_ms': guard.single['wake_ms'],
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      return 0;
    });
    if (wait > 0) {
      throw IslandError(
        '已有回合申请，等下一次可申请时再看。',
        code: 'LOCAL_PENDING',
        retryAfter: Duration(milliseconds: wait),
      );
    }
    var cooldown = const Duration(seconds: 60);
    try {
      for (var attempt = 0; ; attempt++) {
        if (await stale()) {
          cooldown = Duration.zero;
          throw const IslandError('这次申请已停止。', code: 'LOCAL_STOP', status: 409);
        }
        try {
          final response = await client.requestAgency(token);
          if ((response['fish_id'] != null && response['fish_id'] != fish) ||
              response['_staleRead'] == true) {
            throw const IslandError('申请状态未经核实。', status: 409);
          }
          return response;
        } on IslandError catch (e) {
          if (e.code == 'TOWN_OUTSIDE_NOT_CONNECTED' &&
              startup &&
              attempt == 0) {
            final pause = e.retryAfter ?? const Duration(seconds: 5);
            if (pause > const Duration(seconds: 5)) rethrow;
            await Future<void>.delayed(const Duration(seconds: 5));
            continue;
          }
          rethrow;
        }
      }
    } on IslandError catch (e) {
      if (e.status == 429 || e.code.toUpperCase().contains('RATE_LIMITED')) {
        cooldown =
            (e.retryAfter ?? const Duration(seconds: 60)) +
            const Duration(seconds: 2);
      } else if (e.retryAfter != null && e.retryAfter! > cooldown) {
        cooldown = e.retryAfter!;
      }
      rethrow;
    } finally {
      await db.update(
        'island_agency_guard',
        {'owner': '', 'until_ms': clock().add(cooldown).millisecondsSinceEpoch},
        where: 'fish=? AND owner=?',
        whereArgs: [fish, owner],
      );
    }
  }

  /// DSH runner + AstrBot: request a first decision only after the receiver
  /// went online. Startup is optional; a live explicit goal always wins.
  /// Only the shared pull cooldown causes deferral. A scheduled wake, an
  /// owner request or an intentional pause never starts a local retry loop.
  Future<void> requestIslandStartup(
    String nonce, {
    Future<bool> Function()? cancelled,
    void Function(Duration)? onCooldown,
  }) async {
    final b = await _binding();
    if (b == null || b['nonce'] != nonce) return;
    final fish = b['id'] as String;
    final initial = await store.profile(fish);
    Future<bool> stale() async {
      if (!await activeBinding(nonce)) return true;
      final p = await store.profile(fish);
      if (p['epoch'] != initial['epoch'] ||
          p['enabled'] != true ||
          p['autonomous'] != true ||
          p['websitePaused'] == true ||
          p['state'] == 'paused') {
        return true;
      }
      return (await _liveWishes(nonce)).any((w) => w['kind'] != 'suggest') ||
          (cancelled != null && await cancelled());
    }

    if (await stale()) return;
    try {
      await _askAgency(b, initial['epoch'] as int, stale, startup: true);
    } on IslandError catch (e) {
      if (e.code == 'LOCAL_PENDING') {
        onCooldown?.call(e.retryAfter ?? const Duration(minutes: 1));
      } else if (!const {'LOCAL_WAKE', 'LOCAL_STOP'}.contains(e.code)) {
        rethrow;
      }
    }
  }

  // Outside §3k: a lost response (including HTTP 200 / unavailable)
  // does not mean that the walk failed. Only the *same* job can be replayed,
  // at most once, after checking the fish's own page and live permissions.
  // This is deliberately scoped to walking, never purchases or social sends.
  Future<Map> _checkedWalk(
    String token,
    String fish,
    String to,
    String ref,
    Future<bool> Function() stale,
  ) async {
    const unknown = IslandError('行程还没有确切回执。', code: 'WALK_UNVERIFIED');
    const stopped = IslandError('已停止核对行程。', code: 'LOCAL_STOP');
    var delay = const Duration(seconds: 2);
    for (var pass = 0; pass < 2; pass++) {
      try {
        final result = await client.walk(token, to, ref);
        final rc = result['receipt'];
        if ((result['ref'] != null && result['ref'] != ref) ||
            (result['fish_id'] != null && result['fish_id'] != fish) ||
            (result['do'] != null && result['do'] != 'walk') ||
            result['_staleRead'] == true ||
            (rc is Map &&
                ((rc['fish_id'] != null && rc['fish_id'] != fish) ||
                    (rc['ref'] != null && rc['ref'] != ref) ||
                    (rc['action'] != null &&
                        !{'isle:walk', 'walk'}.contains(rc['action']))))) {
          throw unknown;
        }
        if (result['code'] != 'unavailable') {
          if (result['ok'] is! bool) throw unknown;
          return result;
        }
        if (result['ok'] != false || pass == 1) throw unknown;
      } on IslandError catch (e) {
        if (e.code == unknown.code) rethrow;
        if (e.code == 'MALFORMED') throw unknown;
        if (pass == 1) {
          // A later error, including a limit, cannot disprove the first send.
          throw IslandError(e.message, code: unknown.code);
        }
        if (e.status == 429 ||
            e.code.toUpperCase().contains('RATE_LIMITED') ||
            e.code == 'TOWN_OFF' ||
            (!{'TIMEOUT', 'NETWORK', 'TOWN_RESTARTING'}.contains(e.code) &&
                !const {502, 503, 504}.contains(e.status))) {
          rethrow;
        }
        delay = e.retryAfter ?? delay;
        if (delay > const Duration(seconds: 5)) throw unknown;
      }
      if (await stale()) throw stopped;
      await Future<void>.delayed(delay);
      if (await stale()) throw stopped;
      try {
        final own = await client.look(token, '我的');
        _checkQueryBinding(own, fish, fresh: true);
        if (own['ok'] != true ||
            (own['topic'] != null && own['topic'] != '我的')) {
          throw unknown;
        }
        if (await stale()) throw stopped;
        final raw = await client.read(IslandRead.status, token);
        final status = islandStatus(raw);
        if (status['id'] != fish ||
            raw['_staleRead'] == true ||
            !{'ready', 'in_town'}.contains(status['state']) ||
            status['isleOpen'] == false ||
            status['isleHere'] == false) {
          throw unknown;
        }
        if (await stale()) throw stopped;
        final settings = await client.read(IslandRead.settings, token);
        _checkQueryBinding(settings, fish, fresh: true);
        final prefs = settings['settings'];
        if (prefs is! Map || prefs['paused'] != false) throw unknown;
      } on IslandError catch (e) {
        if (e.code == stopped.code) rethrow;
        throw IslandError(e.message, code: unknown.code);
      }
      if (await stale()) throw stopped;
    }
    throw unknown;
  }

  Future<String> _sendWish(
    Map b,
    String ref,
    Future<bool> Function() cancelled, {
    bool followUp = false,
  }) async {
    final fish = b['id'] as String,
        nonce = b['nonce'] as String,
        token = b['token'] as String;
    final db = await store.db;
    final stamp = clock().millisecondsSinceEpoch;
    // A durable lease allows either isolate to trigger a decision, never
    // both. Only a go request may retry on its own. A walk uses one ref.
    final n = await db.rawUpdate(
      '''
      UPDATE island_wishes SET phase='calling',attempts=attempts+1,retry_at=?,
      pulled=CASE WHEN phase='asked' THEN 1 ELSE pulled END
      WHERE ref=? AND fish=? AND binding=? AND expires>? AND retry_at<=?
      AND (phase='pending' OR (kind='go' AND (phase IN ('retry','calling')
        OR (phase='asked' AND pulled=0 AND born+60000<=?))))
      AND attempts<3 AND EXISTS (
        SELECT 1 FROM fish WHERE id=island_wishes.fish AND epoch=island_wishes.epoch
        AND enabled=1 AND autonomous=1)
    ''',
      [stamp + 120000, ref, fish, nonce, stamp, stamp, stamp],
    );
    if (n == 0) return '我没再发起新的行程。';
    final row = (await db.query(
      'island_wishes',
      where: 'ref=?',
      whereArgs: [ref],
    )).single;
    var walk = row['kind'] == 'walk';
    final to = row['destination'] as String;
    Future<bool> stale() async {
      if (await cancelled()) return true;
      final profile = await store.profile(fish);
      return profile['websitePaused'] == true ||
          profile['state'] == 'paused' ||
          !(await _liveWishes(
            nonce,
          )).any((r) => r['ref'] == ref && r['phase'] == 'calling');
    }

    Future<String> update(
      String phase,
      String state,
      String msg, {
      Duration? retry,
      String receipt = '',
    }) async {
      final changed = await db.update(
        'island_wishes',
        {
          'phase': phase,
          'result': msg,
          'receipt': receipt,
          if (phase == 'closed' && state != '已撤回') ...{
            'report': followUp ? 'pending' : 'sent',
            'result_at': clock().millisecondsSinceEpoch,
          },
          if (walk) 'target': to,
          'retry_at': retry == null
              ? 0
              : clock().add(retry).millisecondsSinceEpoch,
        },
        where:
            "ref=? AND phase='calling' AND attempts=? AND epoch=(SELECT epoch FROM fish WHERE id=island_wishes.fish AND enabled=1 AND autonomous=1)",
        whereArgs: [ref, row['attempts']],
      );
      if (changed == 0) {
        final current = await db.query(
          'island_wishes',
          where: 'ref=?',
          whereArgs: [ref],
        );
        return current.isEmpty
            ? '我还要核对一下这趟行程。'
            : islandText(current.first['result']);
      }
      await store.decision(
        fish,
        ref,
        clock(),
        walk ? '步行 · $to' : '申请上岛回合',
        msg,
        state: state,
      );
      return msg;
    }

    // In background, a newly arrived decision pauses the retry worker. Do
    // not treat it as the owner cancelling the wish this very turn should see.
    Future<String> stopped() async {
      if (followUp) {
        await db.rawUpdate(
          '''
          UPDATE island_wishes SET phase='retry', attempts=attempts-1, retry_at=?
          WHERE ref=? AND phase='calling' AND attempts=?
        ''',
          [clock().millisecondsSinceEpoch + 60000, ref, row['attempts']],
        );
        return '等正在处理的回合结束后再看。';
      }
      return update('closed', '已撤回', '这趟打算已经撤回了。');
    }

    Future<String> failed(IslandError e) async {
      if (walk && e.code == 'WALK_UNVERIFIED') {
        return update(
          'uncertain',
          '待核对',
          '去$to的行程还没确认，我会核对回执，不再重复出发。${islandText(e.message, 110)}',
          retry: const Duration(minutes: 1),
        );
      }
      final retryable =
          e.retryAfter != null ||
          e.status == 429 ||
          (e.status ?? 0) >= 500 ||
          e.status == null ||
          {'TOWN_RESTARTING', 'TOWN_OUTSIDE_NOT_CONNECTED'}.contains(e.code);
      if (!walk && retryable && (row['attempts'] as int) < 3) {
        final limited =
            e.status == 429 || e.code.toUpperCase().contains('RATE_LIMITED');
        final wait = e.retryAfter ?? const Duration(seconds: 60);
        final buffer = limited ? const Duration(seconds: 2) : Duration.zero;
        return update(
          'retry',
          '待重试',
          '我记下这趟打算了，这次没拿到回合确认，至少等 ${(wait.inMilliseconds / 1000).ceil()} 秒后再试。',
          retry: wait + buffer,
        );
      }
      if (walk && retryable && e.status != 429 && e.retryAfter == null) {
        return update('uncertain', '待核对', '我没拿到走去$to的确认，要先核对位置。');
      }
      return update('closed', '未办成', '我这次没能确认出发。${islandText(e.message, 110)}');
    }

    try {
      if (await stale()) return stopped();
      final before = await store.profile(fish);
      final rawStatus = await client.read(IslandRead.status, token);
      final status = islandStatus(rawStatus);
      final fresh =
          status['id'] == fish &&
          rawStatus['_staleRead'] != true &&
          rawStatus['ok'] != false;
      if (fresh &&
          status['state'] == 'paused' &&
          before['epoch'] == row['epoch'] &&
          await activeBinding(nonce)) {
        await _recordPause(b, before, true, state: 'paused');
      }
      // A timed departure is created once. A temporary pause or bench
      // observed before the first POST must not close or consume it.
      if (fresh &&
          followUp &&
          !walk &&
          ref.startsWith('time_') &&
          const {
            'paused',
            'benched',
            'not_connected',
          }.contains(status['state'])) {
        final at = clock().millisecondsSinceEpoch;
        await db.rawUpdate(
          """UPDATE island_wishes SET phase='pending',attempts=attempts-1,
             retry_at=?, result=? WHERE ref=? AND phase='calling' AND attempts=?
             AND epoch=? AND expires>? AND turn_id='' AND attempts=1""",
          [
            status['state'] == 'paused' ? at : at + 30000,
            '等待岛服允许活动，尚未确认出发。',
            ref,
            row['attempts'],
            row['epoch'],
            at,
          ],
        );
        if (row['attempts'] == 1) return '这次先等岛服允许活动。';
      }
      // A direct walk requires an island seat. If the server still puts us
      // in the old town, ask for a turn instead, before sending any action.
      if (status['id'] == fish &&
          rawStatus['_staleRead'] != true &&
          status['isleOpen'] == true &&
          status['isleHere'] == false &&
          walk &&
          {'ready', 'in_town'}.contains(status['state'])) {
        await db.update(
          'island_wishes',
          {'kind': 'go'},
          where: "ref=? AND phase='calling' AND kind='walk'",
          whereArgs: [ref],
        );
        walk = false;
      }
      if (!walk &&
          status['id'] == fish &&
          rawStatus['_staleRead'] != true &&
          status['isleOpen'] != false &&
          status['state'] == 'not_connected') {
        return failed(
          const IslandError('还在连接鱼缸岛。', retryAfter: Duration(seconds: 30)),
        );
      }
      if (status['id'] != fish ||
          rawStatus['_staleRead'] == true ||
          !{'ready', 'in_town'}.contains(status['state']) ||
          status['isleOpen'] == false) {
        return update(
          'closed',
          '未提交',
          status['state'] == 'paused'
              ? '岛服暂停了，我现在还不能出发。'
              : '岛服暂时没确认我能行动，这次没发出行程。',
        );
      }
      if (await stale()) return stopped();
      if (!walk) {
        final response = await _askAgency(b, row['epoch'] as int, stale);
        if (!followUp && await stale()) return stopped();
        if (response['ok'] == false) {
          return update(
            'closed',
            '未办成',
            '这次还没拿到回合。${islandText(response['text'] ?? response['reason'])}',
          );
        }
        return update(
          'asked',
          '已申请',
          row['pulled'] == 1 ? '已补申请一次回合，还没收到出门行程的确认。' : '已申请岛上回合，行程还没有提交。',
          retry: const Duration(minutes: 1),
        );
      }
      final result = await _checkedWalk(token, fish, to, ref, stale);
      if (await stale()) return stopped();
      final rc = result['receipt'];
      final detail = islandText(result['text'] ?? result['reason'], 190);
      final state = rc is Map ? rc['state'] : null;
      if (result['ok'] != true ||
          islandMovementRefused(result) ||
          (rc is Map && islandMovementRefused(rc)) ||
          (rc is Map && rc['ok'] == false) ||
          {'failed', 'refused', 'cancelled', 'declined'}.contains(state)) {
        return update('closed', '未办成', '我这次没能走去$to。$detail');
      }
      final queued =
          result['code'] == 'queued' ||
          {'queued', 'waiting', 'pending', 'started'}.contains(state);
      final places = rc is Map ? islandReceiptPlaces(rc) : const <String>[];
      final done =
          rc is Map &&
          rc['ok'] == true &&
          _platformAction(rc) == null &&
          _platformAction(result) == null &&
          !islandMovementUnverified(rc) &&
          !islandMovementUnverified(result) &&
          state == 'done' &&
          !queued &&
          (places.isEmpty ||
              places.map(_canonicalAddress).contains(_canonicalAddress(to)));
      return update(
        done ? 'closed' : 'walking',
        done
            ? '已完成'
            : queued
            ? '在路上'
            : '已受理',
        done
            ? '岛上确认我走完了去$to的这趟路。$detail'
            : queued
            ? '我已经动身去$to啦，还没确认到达。'
            : '岛上已经接下我去$to的请求了，到没到还要看看实际位置。',
        receipt: rc is Map ? islandText(rc['receipt_id'] ?? rc['id'], 128) : '',
        retry: done ? null : const Duration(minutes: 1),
      );
    } on IslandError catch (e) {
      if (await cancelled() || e.code == 'LOCAL_STOP') {
        return stopped();
      }
      return failed(e);
    }
  }

  // DSH chat-decide.wishPullDue: poll this local predicate, not a model.
  // Pull one more decision if an accepted request is still missing a turn.
  // An explicit rate limit uses the server delay + 2s, not next_wake.
  Future<void> retryIslandWish({
    Future<bool> Function()? cancelled,
    bool mayPull = true,
    String? sessionRef,
  }) async {
    final b = await _binding();
    if (b == null || !mayPull) return;
    final now = clock().millisecondsSinceEpoch;
    final fish = b['id'] as String, nonce = b['nonce'] as String;
    final db = await store.db;
    Future<bool> stop() async {
      if ((cancelled != null && await cancelled()) ||
          !await activeBinding(nonce) ||
          (receiver._leaseUntil != null && !await receiverCanAsk())) {
        return true;
      }
      final session = await islandSession(nonce, activeOnly: true);
      // A paused activity still occupies its window. It must not fall
      // through to an ordinary wish, even while /turns is still pending.
      return session?.paused == true || session?.ref != sessionRef;
    }

    if (await stop()) return;
    final due = await db.rawQuery(
      '''
      SELECT w.*,g.wake_ms FROM island_wishes w JOIN fish f ON f.id=w.fish
      LEFT JOIN island_agency_guard g ON w.fish=g.fish AND w.epoch=g.epoch
      WHERE w.fish=? AND w.binding=? AND w.epoch=f.epoch AND f.enabled=1 AND f.autonomous=1
      AND w.kind IN ('go','walk') AND w.phase<>'closed'
      AND (w.expires<=? OR w.retry_at<=?)
      AND ((? IS NULL AND w.ref NOT GLOB 'time_*') OR w.ref=?)
      ORDER BY w.born DESC LIMIT 1
    ''',
      [fish, nonce, now, now, sessionRef, sessionRef],
    );
    if (due.isEmpty) return;
    final row = due.single, ref = row['ref'] as String, phase = row['phase'];
    final expired = (row['expires'] as int) <= now;
    if (expired) {
      final terminal = (row['expires'] as int);
      await db.update(
        'island_wishes',
        {
          'phase': 'closed',
          'report': 'pending',
          'result_at': terminal,
          'result': phase == 'asked' || phase == 'retry'
              ? '等到这趟打算过期，仍没收到出门的确认，已停止补申请。'
              : '这趟行程已停止跟进，实际结果未核实，不再重发。',
        },
        where: "ref=? AND phase=? AND expires<=?",
        whereArgs: [ref, phase, now],
      );
      return;
    }
    if (phase == 'asked' &&
        (row['pulled'] == 1 ||
            now < (row['born'] as int) + 60000 ||
            now < ((row['wake_ms'] as int?) ?? 0))) {
      return;
    }
    // Receipt reconciliation precedes any new request. A lost response must
    // never result in a second walk, order, or replay of an old destination.
    final canAsk =
        row['kind'] == 'go' &&
        const {'pending', 'calling', 'retry', 'asked'}.contains(phase) &&
        (row['attempts'] as int) < 3;
    if (!canAsk) {
      // Slow fallback in case the event stream lost a final receipt.
      final claim = await db.rawUpdate(
        'UPDATE island_wishes SET retry_at=? WHERE ref=? AND phase=? AND retry_at<=?',
        [now + 300000, ref, phase, now],
      );
      if (claim == 0) return;
    }
    if (phase != 'pending') {
      Map response;
      try {
        response = await _readIslandReceipts(fish, b['token'] as String);
      } on IslandError catch (e) {
        final until = clock()
            .add(e.retryAfter ?? const Duration(minutes: 1))
            .millisecondsSinceEpoch;
        await db.rawUpdate(
          'UPDATE island_wishes SET retry_at=? WHERE ref=? AND phase=? AND retry_at<?',
          [until, ref, phase, until],
        );
        rethrow;
      }
      if (await stop() ||
          response['_staleRead'] == true ||
          (response['fish_id'] != null && response['fish_id'] != fish)) {
        return;
      }
      final rows = response['receipts'];
      if (rows is List && rows.isNotEmpty) {
        await db.transaction((txn) async {
          final live = await txn.query(
            'fish',
            columns: ['epoch'],
            where: 'id=? AND enabled=1 AND autonomous=1 AND epoch=?',
            whereArgs: [fish, row['epoch']],
          );
          if (live.isEmpty) return;
          for (final raw in rows.whereType<Map>()) {
            await _recordIslandReceipt(txn, fish, raw, now: clock());
          }
        });
      }
    }
    if (canAsk && !await stop()) await _sendWish(b, ref, stop, followUp: true);
  }
}

/// A plan can contain detours. Keep the owner's exact numbered target, or
/// resolve a named shop to a unique ID from this round only. Unknown targets
/// cannot be completed by a passing mention in free-form chat.
String? _wishTarget(Map data, Map submitted, Map packet) {
  final wake = submitted['wake'];
  final plan = wake is Map ? wake['plan'] : submitted['plan'];
  final stops = plan is Map ? plan['stops'] : null;
  final world = submitted['world'];
  final places = <String>[
    if (world is Map && world['do'] == 'walk') islandText(world['to'], 80),
    if (stops is List)
      for (final stop in stops.whereType<Map>()) islandText(stop['go'], 80),
  ]..removeWhere((s) => s.isEmpty);
  if (places.isEmpty) return null;
  final aim = islandText(data['自己决定'], 110), to = islandText(data['目的地'], 80);
  final numbers = _wishAddresses(to, aim, packet);
  if (numbers.isNotEmpty) {
    if (numbers.length != 1) return null;
    return places
        .where(
          (s) =>
              _canonicalAddress(s) == numbers.single ||
              (to.isNotEmpty && s == to),
        )
        .firstOrNull;
  }
  if (to.isNotEmpty) return places.contains(to) ? to : null;
  for (final name in places) {
    if (aim.contains(name)) return name;
  }
  // No address field is required for an open-ended outing. A specific
  // named destination in the plan is still an obligation, not a wildcard.
  if (RegExp(
        r'(?:去|到|往|回)[^ ，。！？]{0,16}(店|馆|屋|广场|园|湖|海边|门口|车站|剧场|民宿|码头|中心|书房)',
      ).hasMatch(aim) &&
      !RegExp('随便|任意|哪家|找一家|找家|找个|任选|附近找').hasMatch(aim)) {
    return null;
  }
  return places.where((s) => s != '家' && s != '原地').firstOrNull;
}

const _movementActions = {'isle:walk', 'walk', 'plan', 'isle:plan'};

String? _platformAction(Map r) {
  if (islandText(r['action']).startsWith('ghost:') ||
      r['source'] == 'platform_ghost') {
    return '平台代写';
  }
  if (const {'default', 'platform_default'}.contains(r['source'])) {
    return '平台代走';
  }
  return null;
}

/// Strict attribution by receipt, private idempotency ref, or the exact
/// decision turn/packet reference. Never infer identity from matching text.
Future<bool> reconcileIslandWish(Transaction txn, String fish, Map raw) async {
  final r = islandReceipt(raw, fish);
  if (r == null ||
      !_movementActions.contains(r['action']) ||
      {'平台代写', '平台代走'}.contains(r['label'])) {
    return false;
  }
  final ref = _islandId(raw['ref']) ?? '';
  final turn = _islandId(raw['turn_id']) ?? '';
  final at = r['at'] as int;
  final rows = await txn.rawQuery(
    '''
    SELECT w.*,(w.epoch=f.epoch AND f.enabled=1 AND f.autonomous=1) AS current_wish
    FROM island_wishes w JOIN fish f ON f.id=w.fish
    WHERE w.fish=? AND w.born<=? AND w.expires>=? AND w.kind IN ('go','walk')
    AND ((w.receipt<>'' AND w.receipt=?) OR w.ref=? OR
        (w.turn_id<>'' AND w.turn_id=?) OR (w.turn_ref<>'' AND w.turn_ref=?))
    AND (?='' OR w.turn_id='' OR w.turn_id=?)
    ''',
    [fish, at + 1500, at, r['rid'], ref, turn, ref, turn, turn],
  );
  if (rows.length != 1) return false;
  final row = rows.single;
  final label = r['label'],
      target = islandText(
        row['target'] != '' ? row['target'] : row['destination'],
        80,
      );
  final failed = label == '没办成' || label == '已取消';
  final where = islandReceiptPlaces(raw).map(_canonicalAddress).toList();
  final details = islandText(r['detail'], 140);
  final exact = target.isNotEmpty && where.contains(_canonicalAddress(target));
  final walk = r['action'] == 'walk' || r['action'] == 'isle:walk';
  // A multi-stop decision shares one turn_id. Completing a different stop
  // does not prove that this target was reached or refused.
  if (!exact &&
      where.isNotEmpty &&
      target.isNotEmpty &&
      (walk || row['receipt'] != r['rid'])) {
    return false;
  }
  if (row['phase'] == 'closed' || row['current_wish'] != 1) {
    // Never revive a stale task or tell its result through a second channel.
    // Other detours in this turn keep their normal story eligibility.
    return row['receipt'] == r['rid'] || ref == row['ref'] || exact;
  }
  final direct =
      row['kind'] == 'walk' &&
      (row['receipt'] == r['rid'] || row['ref'] == ref);
  final said = islandMovementEvidence(raw);
  final named =
      target.isNotEmpty &&
      where.isEmpty &&
      islandArrivalStated(raw) &&
      (_isleNumber.hasMatch(target)
          ? _isleNumber
                .allMatches(said)
                .any(
                  (m) => _canonicalAddress(m[0]!) == _canonicalAddress(target),
                )
          : said.contains(target));
  // A turn id covers all stops. A walk without a target is sufficient only
  // for a single direct order carrying its original receipt/ref. A plan's
  // "where" can describe a destination that has only been queued.
  if (walk && !direct && !exact && !named) return false;
  final arrived =
      label == '已完成' &&
      !islandMovementUnverified(raw) &&
      (walk
          ? (direct || exact || named)
          : (islandArrivalStated(raw) && (exact || named)));
  if (arrived && (row['ref'] as String).startsWith('time_')) {
    await txn.rawUpdate(
      "UPDATE island_sessions SET arrived=1 WHERE ref=? AND state='running'",
      [row['ref']],
    );
  }
  final confirmed = failed || arrived;
  final reason = failed
      ? '岛服回执：$label。$details'
      : arrived
      ? '岛服确认了这趟路程。${exact ? '所在地点：$target。' : ''}$details'
      : label == '进行中'
      ? '岛上的行程进行中，尚未确认到达。'
      : '岛服已接收行程，实际位置仍待核对。';
  await txn.update(
    'island_wishes',
    {
      'phase': confirmed ? 'closed' : 'walking',
      'result': reason,
      'receipt': r['rid'],
      if (confirmed) ...{'report': 'pending', 'result_at': at},
      'retry_at': at + 60000,
    },
    where: 'ref=?',
    whereArgs: [row['ref']],
  );
  await txn.update(
    'island_decisions',
    {'state': confirmed ? label : '进行中', 'detail': reason, 'at': at},
    where: 'key=? AND fish=?',
    whereArgs: [row['ref'], fish],
  );
  if (confirmed) {
    await txn.rawUpdate(
      "UPDATE island_stories SET shared=-1 WHERE fish=? AND rid=? AND shared=0",
      [fish, "confirmed:${r['rid']}"],
    );
  }
  return true;
}
