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
  r'(?<![A-Za-z0-9_])(?:[BLA]-\d{2,5}(?:[-_][0-9A-Za-z]{1,4})?|s_[0-9a-f]{8})(?![A-Za-z0-9_])',
  caseSensitive: false,
);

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
  if (model['world'] != null ||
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
  final targets = _isleNumber
      .allMatches('$dest $aim')
      .map((m) => m[0]!)
      .toSet();
  // Resolve a name only if it matches one shop in the server scene.
  if (targets.isEmpty && dest.isNotEmpty && packet is Map) {
    final scene = jsonEncode(packet['messages']);
    for (final m in RegExp(
      r'(s_[0-9a-f]{8})「([^」]{1,24})」',
      caseSensitive: false,
    ).allMatches(scene)) {
      if (m[2] == dest) targets.add(m[1]!);
    }
  }
  if (targets.length != 1 ||
      RegExp('不要|别去|不去|不想|不回|不再|先别|取消|拒绝|办不了').hasMatch(aim)) {
    return model;
  }
  final to = targets.single;
  if (stops is List) {
    if (stops.whereType<Map>().any(
      (s) => islandText(s['go']).toLowerCase() == to.toLowerCase(),
    )) {
      return model;
    }
    if (stops.any(
      (s) =>
          s is! Map ||
          !{'look', 'rest', 'sleep'}.contains(s['do']) ||
          s.keys.any((k) => !{'go', 'do', 'stay'}.contains(k)),
    )) {
      return model;
    }
  }
  final stop = {
    'go': to,
    'do': RegExp('等候|守着|门口等').hasMatch(aim) ? 'rest' : 'look',
    'stay': 20,
  };
  final plan = {
    if (p is Map) ...p,
    'stops': [stop],
  };
  return {
    ...model,
    if (wake) 'wake': {'choice': 'plan', 'plan': plan} else 'plan': plan,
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
    }, where: "phase <> 'closed'");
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

  Future<String> islandPrivateStatus(String nonce) async {
    final rows = await _liveWishes(nonce);
    return rows
        .map(
          (row) =>
              '${row['kind'] == 'suggest' ? '你的建议' : '我的打算'}：${row['aim']}。${row['result']}',
        )
        .join(' ');
  }

  Future<String> islandIntention(String nonce) async {
    final rows = await _liveWishes(nonce);
    if (rows.isEmpty) return '';
    final wish = rows.where((r) => r['kind'] == 'suggest').firstOrNull;
    final firm = rows.where((r) => r['kind'] != 'suggest').firstOrNull;
    final pending =
        firm != null &&
        firm['kind'] == 'go' &&
        const {'pending', 'calling', 'asked', 'retry'}.contains(firm['phase']);
    return jsonEncode({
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
    return now['任务号'] == before['任务号'] &&
        now['建议号'] == before['建议号'] &&
        now['待执行'] == before['待执行'];
  }

  Future<void> islandDecision(
    String nonce,
    Map submitted,
    Map ack, {
    String hint = '',
  }) async {
    if (hint.isEmpty ||
        ack['ok'] != true ||
        !await islandIntentionCurrent(nonce, hint)) {
      return;
    }
    final data = jsonDecode(hint);
    final rc = ack['receipt'];
    final rejected =
        rc is Map &&
        (rc['ok'] == false ||
            {'refused', 'declined', 'failed'}.contains(rc['state']));
    final w = submitted['wake'];
    final p = w is Map ? w['plan'] : submitted['plan'];
    final stops = p is Map ? p['stops'] : null;
    final world = submitted['world'];
    final moving =
        (stops is List && stops.isNotEmpty) ||
        (world is Map && world['do'] == 'walk');
    // Keep the destination while the island interrupts with a mini-game,
    // a friend's invitation or a transfer from the old town to the isle.
    if (!moving &&
        (submitted['phone'] != null ||
            submitted['gift'] != null ||
            (world is Map &&
                {
                  'door',
                  'door_join',
                  'door_step',
                  'go',
                }.contains(world['do'])) ||
            (w is Map && {'answer', 'say'}.contains(w['choice'])))) {
      return;
    }
    final db = await store.db;
    if (data['建议号'] != null) {
      await db.update(
        'island_wishes',
        {'phase': 'closed', 'result': '已带进岛上回合。'},
        where: "ref=? AND phase='suggest'",
        whereArgs: [data['建议号']],
      );
    }
    if (data['任务号'] == null || data['待执行'] != true) return;
    final msg = rejected
        ? '岛服未接受本次安排。'
        : moving
        ? '岛服已收到行程，是否到达需核对位置。'
        : '本轮没有提交出门行程。';
    await db.update(
      'island_wishes',
      {
        'phase': rejected || !moving ? 'closed' : 'chosen',
        'result': msg,
        'expires': clock().add(const Duration(hours: 2)).millisecondsSinceEpoch,
        if (rc is Map) 'receipt': islandText(rc['receipt_id'] ?? rc['id'], 128),
      },
      where: "ref=? AND phase IN ('pending','calling','asked','retry')",
      whereArgs: [data['任务号']],
    );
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
    final intent = _wishText(aim, 110);
    final to = _wishText(destination, 60);
    if (kind != 'cancel' &&
        (intent.isEmpty || (kind == 'walk' && to.isEmpty))) {
      return '这次没弄清去哪里，我还没发起行程。';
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

  Future<String> _sendWish(
    Map b,
    String ref,
    Future<bool> Function() cancelled,
  ) async {
    final fish = b['id'] as String,
        nonce = b['nonce'] as String,
        token = b['token'] as String;
    final db = await store.db;
    final stamp = clock().millisecondsSinceEpoch;
    // A durable lease allows either isolate to trigger a decision, never
    // both. Only a go request may retry on its own. A walk uses one ref.
    final n = await db.rawUpdate(
      '''
      UPDATE island_wishes SET phase='calling',attempts=attempts+1,retry_at=?
      WHERE ref=? AND fish=? AND binding=? AND expires>? AND retry_at<=?
      AND (phase='pending' OR (kind='go' AND phase IN ('retry','calling')))
      AND attempts<3 AND EXISTS (
        SELECT 1 FROM fish WHERE id=island_wishes.fish AND epoch=island_wishes.epoch
        AND enabled=1 AND autonomous=1)
    ''',
      [stamp + 120000, ref, fish, nonce, stamp, stamp],
    );
    if (n == 0) return '我没再发起新的行程。';
    final row = (await db.query(
      'island_wishes',
      where: 'ref=?',
      whereArgs: [ref],
    )).single;
    var walk = row['kind'] == 'walk';
    final to = row['destination'] as String;
    Future<bool> stale() async =>
        await cancelled() ||
        !(await _liveWishes(
          nonce,
        )).any((r) => r['ref'] == ref && r['phase'] == 'calling');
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
          'retry_at': retry == null
              ? 0
              : clock().add(retry).millisecondsSinceEpoch,
        },
        where: "ref=? AND phase='calling'",
        whereArgs: [ref],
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

    Future<String> failed(IslandError e) async {
      final retryable =
          e.retryAfter != null ||
          e.status == 429 ||
          (e.status ?? 0) >= 500 ||
          e.status == null ||
          {'TOWN_RESTARTING', 'TOWN_OUTSIDE_NOT_CONNECTED'}.contains(e.code);
      if (!walk && retryable && (row['attempts'] as int) < 3) {
        final wait = e.retryAfter ?? const Duration(seconds: 60);
        return update(
          'retry',
          '待重试',
          '我记下这趟打算了，这次没拿到回合确认，${wait.inSeconds} 秒后再试。',
          retry: wait,
        );
      }
      if (walk && retryable && e.status != 429 && e.retryAfter == null) {
        return update('uncertain', '待核对', '我没拿到走去$to的确认，要先核对位置。');
      }
      return update('closed', '未办成', '我这次没能确认出发。${islandText(e.message, 110)}');
    }

    try {
      if (await stale()) return update('closed', '已撤回', '这趟打算已经撤回了。');
      final rawStatus = await client.read(IslandRead.status, token);
      final status = islandStatus(rawStatus);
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
      if (await stale()) return update('closed', '已撤回', '这趟打算已经撤回了。');
      if (!walk) {
        final response = await client.requestAgency(token);
        if (response['ok'] == false) {
          return update(
            'closed',
            '未办成',
            '这次还没拿到回合。${islandText(response['text'] ?? response['reason'])}',
          );
        }
        return update('asked', '已申请', '我已经跟岛上申请了一个回合，等岛上叫到我才能安排行程。');
      }
      Map result;
      try {
        result = await client.walk(token, to, ref);
      } on IslandError catch (e) {
        if (e.retryAfter != null ||
            (e.status != null && e.status! < 500) ||
            await stale()) {
          rethrow;
        }
        // Same ref only, after a fresh check. Repeating a charge or using
        // a different action is never an error recovery strategy.
        await client.look(token, '我的');
        if (await stale()) rethrow;
        result = await client.walk(token, to, ref);
      }
      if ((result['ref'] != null && result['ref'] != ref) ||
          (result['fish_id'] != null && result['fish_id'] != fish) ||
          (result['do'] != null && result['do'] != 'walk') ||
          result['_staleRead'] == true) {
        return update('uncertain', '待核对', '这条回执没法核实，我先确认自己在哪儿。');
      }
      final rc = result['receipt'];
      final detail = islandText(result['text'] ?? result['reason'], 190);
      final state = rc is Map ? rc['state'] : null;
      if (result['ok'] != true ||
          (rc is Map && rc['ok'] == false) ||
          {'failed', 'refused', 'cancelled', 'declined'}.contains(state)) {
        return update('closed', '未办成', '我这次没能走去$to。$detail');
      }
      final queued =
          result['code'] == 'queued' ||
          {'queued', 'waiting', 'pending', 'started'}.contains(state);
      final done = rc is Map && rc['ok'] == true && state == 'done' && !queued;
      return update(
        done ? 'confirmed' : 'walking',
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
      );
    } on IslandError catch (e) {
      if (await cancelled()) {
        return update('closed', '已撤回', '这次已停止，发出去的行程要再核实。');
      }
      return failed(e);
    }
  }

  Future<void> retryIslandWish({Future<bool> Function()? cancelled}) async {
    final b = await _binding();
    if (b == null) return;
    final now = clock().millisecondsSinceEpoch;
    final due = await (await store.db).query(
      'island_wishes',
      where:
          "fish=? AND binding=? AND kind='go' AND phase IN ('retry','calling','pending') AND retry_at<=? AND expires>? AND attempts<3 AND epoch=(SELECT epoch FROM fish WHERE id=island_wishes.fish AND enabled=1 AND autonomous=1)",
      whereArgs: [b['id'], b['nonce'], now, now],
      orderBy: 'born DESC',
      limit: 1,
    );
    if (due.isNotEmpty && (cancelled == null || !await cancelled())) {
      await _sendWish(
        b,
        due.first['ref'] as String,
        () async =>
            (cancelled != null && await cancelled()) ||
            !await activeBinding(b['nonce'] as String),
      );
    }
  }
}

/// Strictly match a final receipt. A mention of the same destination in a
/// conversation, cached status, or another fish's receipt proves nothing.
Future<void> reconcileIslandWish(Transaction txn, String fish, Map raw) async {
  final r = islandReceipt(raw, fish);
  if (r == null || !{'已完成', '没办成', '已取消'}.contains(r['label'])) return;
  final ref = islandText(raw['ref'], 100);
  if (!{'isle:walk', 'walk', 'plan', 'isle:plan'}.contains(r['action'])) return;
  final rows = await txn.rawQuery(
    '''
    SELECT ref FROM island_wishes
    WHERE fish=? AND born<=? AND phase IN ('chosen','walking','calling','uncertain','confirmed')
    AND ((receipt<>'' AND receipt=?) OR (ref=? AND receipt=''))
    ''',
    [fish, (r['at'] as int) + 1500, r['rid'], ref],
  );
  for (final row in rows) {
    final key = row['ref'];
    final message = '岛服回执：${r['label']}。${islandText(r['detail'], 120)}';
    await txn.update(
      'island_wishes',
      {'phase': 'closed', 'result': message},
      where: 'ref=? AND fish=?',
      whereArgs: [key, fish],
    );
    await txn.update(
      'island_decisions',
      {'state': r['label'], 'detail': message, 'at': r['at']},
      where: 'key=? AND fish=?',
      whereArgs: [key, fish],
    );
  }
}
