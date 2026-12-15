part of 'island_service.dart';

// A live DSH errand temporarily holds the authorized outbound payload only.
// Keep old rows for history, never interpret old task text as commands.
Future<void> createIslandErrands(Database db) async {
  await db.execute('''
    CREATE TABLE IF NOT EXISTS island_errands (
      ref TEXT PRIMARY KEY, fish TEXT NOT NULL, binding TEXT NOT NULL,
      epoch INTEGER NOT NULL, born INTEGER NOT NULL, due INTEGER NOT NULL,
      expires INTEGER NOT NULL, schedule TEXT NOT NULL, task TEXT NOT NULL,
      phase TEXT NOT NULL DEFAULT 'open', result TEXT NOT NULL DEFAULT '',
      result_at INTEGER NOT NULL DEFAULT 0, report TEXT NOT NULL DEFAULT ''
    )''');
  await db.execute(
    'CREATE INDEX IF NOT EXISTS errands_scope ON island_errands(fish,epoch,phase,due)',
  );
  await db.execute('''
    CREATE TABLE IF NOT EXISTS island_errand_people (
      ref TEXT NOT NULL, peer TEXT NOT NULL, name TEXT NOT NULL, kind TEXT NOT NULL,
      incoming INTEGER NOT NULL, met INTEGER NOT NULL DEFAULT 0,
      stage TEXT NOT NULL DEFAULT 'waiting', retry INTEGER NOT NULL DEFAULT 0,
      tries INTEGER NOT NULL DEFAULT 0, note TEXT NOT NULL DEFAULT '',
      PRIMARY KEY(ref,peer,name)
    )''');
  await upgradeIslandErrandSources(db);
}

Future<void> upgradeIslandErrandSources(Database db) async {
  final columns = await db.rawQuery('PRAGMA table_info(island_errand_people)');
  if (columns.isNotEmpty && !columns.any((c) => c['name'] == 'source_stamp')) {
    await db.execute(
      "ALTER TABLE island_errand_people ADD COLUMN source_stamp TEXT NOT NULL DEFAULT ''",
    );
  }
  await db.execute('''CREATE TABLE IF NOT EXISTS island_phone_limits(
      fish TEXT NOT NULL,peer TEXT NOT NULL,until_ms INTEGER NOT NULL DEFAULT 0,
      sent_at INTEGER NOT NULL DEFAULT 0,last_incoming INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY(fish,peer)
    )''');
}

// The phone endpoint returns retry_at in epoch seconds, independently of
// transport Retry-After. A later incoming DM lifts only this peer's limit.
// Keep its timestamp so a delayed refusal cannot overwrite a newer reply.
Future<void> clearIslandPhoneCooldown(
  DatabaseExecutor tx,
  String fish,
  Map data,
  int at,
) async {
  final sender = data['from'];
  final peer = sender is Map ? sender['fish_id'] : null;
  if (peer is! String ||
      peer.isEmpty ||
      peer == fish ||
      at <= 0 ||
      data['fish_id'] != null && data['fish_id'] != fish ||
      data['ok'] == false ||
      data['is_group'] == true ||
      data['group_id'] != null ||
      data['to'] != null && data['to'] != fish) {
    return;
  }
  await tx.rawInsert(
    'INSERT OR IGNORE INTO island_phone_limits(fish,peer) VALUES(?,?)',
    [fish, peer],
  );
  await tx.rawUpdate(
    'UPDATE island_phone_limits SET last_incoming=MAX(last_incoming,?), '
    'until_ms=CASE WHEN sent_at<? THEN 0 ELSE until_ms END WHERE fish=? AND peer=?',
    [at, at, fish, peer],
  );
}

typedef _ErrandRow = Map<String, Object?>;
const _errandOwner = 'e.fish=? AND e.binding=? AND e.epoch=?';
const _errandScope = "$_errandOwner AND e.phase='open' AND p.kind='dsh_phone'";
const _errandPeople = '''
  SELECT e.*,p.peer,p.name,p.kind,p.incoming,p.source_stamp,p.met,p.stage,p.retry,p.tries,p.note
  FROM island_errands e JOIN island_errand_people p ON p.ref=e.ref
''';

String _errandPerson(_ErrandRow row) =>
    (row['name'] as String).isEmpty ? '这位朋友' : row['name'] as String;

String _errandWhen(_ErrandRow row) {
  if (row['schedule'] == 'meet') return '下次确认见面后';
  final t = DateTime.fromMillisecondsSinceEpoch(
    row['due'] as int,
    isUtc: true,
  ).add(const Duration(hours: 8));
  final minute = t.minute == 0 ? '' : '${t.minute}分';
  return '${t.month}月${t.day}日${t.hour}点$minute起，清醒后当天';
}

// A visit notification is identity evidence. Text spoken during the visit,
// a mention in someone else's post, or a pre-restore visit is not.
Future<void> _metForErrand(
  Transaction txn,
  String fish,
  Map visit,
  int at,
) async {
  final peer = visit['with'];
  if (peer is! Map ||
      peer['fish_id'] is! String ||
      peer['fish_id'] == fish ||
      !_completedVisit(visit)) {
    return;
  }
  await txn.rawUpdate(
    """
    UPDATE island_errand_people SET met=?,source_stamp=?,retry=0
      WHERE (peer=? OR (peer='' AND name=?)) AND met=0
      AND stage='waiting' AND ref IN (SELECT e.ref FROM island_errands e
      JOIN fish f ON f.id=e.fish AND f.epoch=e.epoch WHERE e.fish=? AND f.enabled=1
      AND e.schedule='meet' AND e.phase='open'
      AND e.born<? AND e.expires>?)
  """,
    [
      at,
      peer['fish_id'],
      peer['fish_id'],
      visit['with_name'] ?? peer['name'] ?? '',
      fish,
      at,
      at,
    ],
  );
}

/// A status read is not a new send. Keep the task body and internal key off
/// both model channels. Only this device's settled outcome can attest a send.
class IslandErrandFact {
  IslandErrandFact._(_ErrandRow row)
    : ref = row['ref'] as String,
      name = _errandPerson(row),
      resultAt = row['result_at'] as int,
      note = row['note'] as String,
      pendingReport = row['report'] == 'pending' && row['phase'] == 'closed',
      closed = row['phase'] == 'closed' && row['stage'] == 'closed',
      line = _describe(row);

  final String ref, name, note, line;
  final int resultAt;
  final bool pendingReport, closed;
  bool get sent => closed && note == _confirmedPhone;

  static String _stamp(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(
      ms,
      isUtc: true,
    ).add(const Duration(hours: 8));
    return '${t.month}月${t.day}日${t.hour}:${t.minute.toString().padLeft(2, '0')}';
  }

  static String _describe(_ErrandRow row) {
    final name = _errandPerson(row);
    final stamp = '登记于${_stamp(row['born'] as int)}';
    if (row['phase'] == 'open') {
      final pending = row['stage'] == 'sending'
          ? '结果待核实'
          : row['note'] == ''
          ? '尚未发送'
          : row['note'];
      return '$name（$stamp），${_errandWhen(row)}。$pending。';
    }
    if (row['phase'] == 'cancelled') {
      if (row['stage'] == 'sending') {
        return '$name（$stamp）的委托停止时正在处理，结果待核实，不会重复发送。';
      }
      return '$name（$stamp）的委托已撤回。';
    }
    final when = _stamp(row['result_at'] as int);
    return '$name（$stamp，$when 核对）：${islandText(row['note'], 180)}';
  }
}

const _confirmedPhone = '岛服确认已发出私信。';

extension DshErrands on IslandService {
  /// Bind once the official address book can resolve a name. A temporary
  /// miss is not a withdrawal and never authorizes delivery to a guess.
  Future<({String id, String name})?> _errandPeer(
    String nonce,
    String name,
    Future<bool> Function() stopped, {
    List<String>? replyRefs,
  }) async {
    try {
      final peer = await dshResolvePeer(
        nonce, name, cancelled: stopped, replyRefs: replyRefs,
      );
      final id = peer?['id'], display = peer?['name'];
      if (id is String &&
          id.isNotEmpty &&
          display is String &&
          display.isNotEmpty) {
        return (id: id, name: display);
      }
    } catch (_) {
      // The original name remains available for a later official lookup.
    }
    return null;
  }

  /// A scheduled DM originates in the same registered tool selection as a
  /// direct DM. Resolve the identity now and dispatch by immutable ID later.
  Future<Map<String, dynamic>> dshQueueErrand(
    String nonce,
    Map<String, dynamic> args, {
    required String messageId,
    required String effectId,
    required DateTime at,
    required ({bool meet, int day, int minute}) schedule,
    required List<String> authorized,
    required List<String> privateLines,
    required Future<bool> Function() cancelled,
    String? replyId,
    List<String>? replyRefs,
  }) async {
    Map<String, dynamic> result(String message, {bool queued = false}) => {
      'status': queued ? 'succeeded' : 'blocked',
      'queued': queued,
      'text': message,
      'submitted': false,
      'confirmed': false,
    };
    final b = await _require(nonce, enabled: true);
    final fish = b['id'] as String;
    final profile = await store.profile(fish, at: clock());
    final epoch = profile['epoch'] as int;
    if (await cancelled() || messageId.isEmpty || effectId.isEmpty) {
      return result('当前没有登记委托。');
    }
    final decision = IslandPolicy.evaluate(
      'tool',
      'fishbowl_town_friends',
      args,
      profile: profile,
      authorized: authorized,
      privateLines: privateLines,
      context: const {'owner': true},
    );
    if (decision.blocked) return result(decision.reasons.join('、'));
    final payload = decision.payload;
    final to = payload['to'];
    if (to is! String ||
        to.isEmpty ||
        payload['text'] is! String ||
        payload['do'] != 'phone') {
      return result('还缺收件人或私信正文。');
    }
    final peer = replyId != null
        ? (id: replyId, name: to)
        : await _errandPeer(nonce, to, cancelled, replyRefs: replyRefs);
    if (replyRefs != null && peer == null) {
      return result('还不能确定“对方”指谁，请指定昵称再登记。');
    }
    if (peer?.id == fish || to == fish) return result('收件人是自己，未登记。');
    final target = peer?.name ?? to;
    final date = at.toUtc().add(const Duration(hours: 8));
    final start = DateTime.utc(
      date.year,
      date.month,
      date.day + schedule.day,
    ).subtract(const Duration(hours: 8));
    final meet = schedule.meet;
    if (!meet && schedule.day < 0) return result('尚未确定委托时间，没有发送。');
    final now = clock().millisecondsSinceEpoch;
    final due = meet
        ? now
        : start.add(Duration(minutes: schedule.minute)).millisecondsSinceEpoch;
    final expires = meet
        ? 253402300799999 // The next verified encounter, or explicit withdrawal.
        : start.add(const Duration(days: 1)).millisecondsSinceEpoch;
    if (now >= expires ||
        await cancelled() ||
        !await sameIslandOwner(nonce, epoch)) {
      return result('绑定或委托时间已失效。');
    }
    final db = await store.db;
    final saved = await db.transaction((tx) async {
      final active = await tx.rawQuery(
        "SELECT id FROM fish WHERE id=? AND epoch=? AND enabled=1",
        [fish, epoch],
      );
      if (active.isEmpty) return false;
      final old = await tx.query(
        'island_errands',
        columns: ['phase'],
        where: 'ref=?',
        whereArgs: [effectId],
      );
      if (old.isNotEmpty) return old.single['phase'] == 'open';
      await tx.insert('island_errands', {
        'ref': effectId,
        'fish': fish,
        'binding': nonce,
        'epoch': epoch,
        'born': now,
        'due': due,
        'expires': expires,
        'schedule': meet ? 'meet' : 'date',
        'task': jsonEncode({
          'args': {...payload, 'to': peer?.id ?? to},
          'authorized': authorized,
          'messageId': messageId,
        }),
      });
      await tx.insert('island_errand_people', {
        'ref': effectId,
        'peer': peer?.id ?? '',
        'name': target,
        if (peer == null) 'note': '待核实收件人，尚未发送',
        'kind': 'dsh_phone',
        'incoming': 0,
      });
      return true;
    });
    if (!saved) return result('原委托已结束或绑定已变化，没有再次登记。');
    return result(
      "已登记给$target的委托，${peer == null ? '收件人暂未能唯一核实，将再查询。' : ''}${_errandWhen({'schedule': meet ? 'meet' : 'date', 'due': due})}办理。还没有发出。",
      queued: true,
    );
  }

  /// Apply identity/date conditions before pagination. Older open errands
  /// must remain visible even after many more recent results.
  Future<List<IslandErrandFact>> dshErrandFacts(
    String nonce, {
    String to = '',
    int? day,
    DateTime? at,
    String dateBy = 'born',
    int offset = 0,
  }) async {
    final profile = await current();
    if (profile == null ||
        profile['binding'] != nonce ||
        profile['enabled'] != true) {
      return [];
    }
    final date = (at ?? clock()).toUtc().add(const Duration(hours: 8));
    final start = DateTime.utc(
      date.year,
      date.month,
      date.day + (day ?? 0),
    ).subtract(const Duration(hours: 8)).millisecondsSinceEpoch;
    final field = switch (dateBy) {
      'due' => 'e.due',
      'result' => 'e.result_at',
      _ => 'e.born',
    };
    final rows = await (await store.db).rawQuery(
      'SELECT e.ref,e.phase,e.report,e.born,e.due,e.result_at,e.schedule,p.name,p.stage,p.note '
      'FROM island_errands e JOIN island_errand_people p ON p.ref=e.ref '
      "WHERE $_errandOwner AND p.kind='dsh_phone' "
      "AND (?='' OR p.name=? OR p.peer=?) "
      "AND (? IS NULL OR ($field>=? AND $field<?)) "
      "ORDER BY (e.phase='open') DESC, e.born DESC, e.rowid DESC LIMIT 12 OFFSET ?",
      [
        profile['id'],
        nonce,
        profile['epoch'],
        to,
        to,
        to,
        day,
        start,
        start + 86400000,
        offset,
      ],
    );
    return rows.map(IslandErrandFact._).toList();
  }

  Future<String> dshErrandStatus(String nonce) async =>
      (await dshErrandFacts(nonce)).map((e) => e.line).join('\n');

  Future<void> consumeErrandReports(
    String nonce,
    Iterable<IslandErrandFact> facts,
  ) async {
    final b = await _binding();
    if (b == null || b['nonce'] != nonce) return;
    await (await store.db).transaction((tx) async {
      for (final fact in facts.where((e) => e.pendingReport && e.closed)) {
        await tx.rawUpdate(
          "UPDATE island_errands SET report='sent' WHERE fish=? AND binding=? AND ref=? "
          "AND phase='closed' AND report='pending' AND result_at=? "
          "AND epoch=(SELECT epoch FROM fish WHERE id=island_errands.fish AND enabled=1) "
          "AND EXISTS(SELECT 1 FROM island_errand_people p WHERE p.ref=island_errands.ref "
          "AND p.stage='closed' AND p.kind='dsh_phone' AND p.note=?)",
          [b['id'], nonce, fact.ref, fact.resultAt, fact.note],
        );
      }
    });
  }

  Future<String> dshWithdrawErrand(
    String nonce,
    String to, {
    required DateTime at,
    int? day,
  }) async {
    final date = at.toUtc().add(const Duration(hours: 8));
    final start = DateTime.utc(
      date.year,
      date.month,
      date.day + (day ?? 0),
    ).subtract(const Duration(hours: 8)).millisecondsSinceEpoch;
    final profile = await current();
    if (profile == null || profile['binding'] != nonce) return '绑定已变化。';
    return (await store.db).transaction((tx) async {
      final rows = await tx.rawQuery(
        "$_errandPeople WHERE $_errandScope AND p.stage='waiting' AND (?='' OR p.name=? OR p.peer=?) AND (? IS NULL OR (e.schedule='date' AND e.due>=? AND e.due<?))",
        [
          profile['id'],
          nonce,
          profile['epoch'],
          to,
          to,
          to,
          day,
          start,
          start + 86400000,
        ],
      );
      if (rows.isEmpty) return '没有找到相应的待发委托。';
      if (rows.length > 1) return '有多份委托，未能唯一确认要撤回的那份。';
      await tx.rawUpdate(
        "UPDATE island_errands SET phase='cancelled',task='',report='' WHERE ref=? AND phase='open'",
        [rows.single['ref']],
      );
      return '已撤回给${_errandPerson(rows.single)}的待办委托。';
    });
  }

  /// A crash after claiming the task is ambiguous. Do not feed it back into
  /// another agency loop. Interrupted, expired and refused sends are reported
  /// independently of successful sends to other recipients.
  Future<void> followIslandErrands({
    required Future<bool> Function() cancelled,
    Future<bool> Function()? chatBusy,
  }) async {
    if (await cancelled() || await chatBusy?.call() == true) return;
    final profile = await current();
    if (profile == null ||
        profile['enabled'] != true ||
        profile['websitePaused'] == true ||
        profile['state'] == 'paused') {
      return;
    }
    final fish = profile['id'] as String,
        nonce = profile['binding'] as String,
        epoch = profile['epoch'] as int;
    final db = await store.db;
    final ms = clock().millisecondsSinceEpoch;
    final row = await db.transaction((tx) async {
      final rows = await tx.rawQuery(
        """
        $_errandPeople WHERE $_errandScope AND (
          (p.stage='sending' AND p.retry<=?) OR
          (p.stage='waiting' AND (e.expires<=? OR
            (p.retry<=? AND e.due<=? AND (e.schedule='date' OR p.met>0)))))
        ORDER BY e.expires,e.born LIMIT 1
      """,
        [fish, nonce, epoch, ms, ms, ms, ms],
      );
      if (rows.isEmpty) return null;
      final item = rows.single;
      await tx.rawUpdate(
        "UPDATE island_errand_people SET stage='sending',retry=? WHERE ref=?",
        [ms + 180000, item['ref']],
      );
      return item;
    });
    if (row == null) return;
    final ref = row['ref'] as String;
    Future<bool> stop() async =>
        await cancelled() ||
        !await sameIslandOwner(nonce, epoch) ||
        clock().millisecondsSinceEpoch >= (row['expires'] as int);
    // Only an outcome known to precede submission, or an explicit retry
    // time from the island, may go back to waiting. An uncertain POST may
    // have succeeded, so never automatically send that one again.
    Future<void> waitFor(
      String note, {
      int? until,
      bool nextEncounter = false,
    }) async {
      final gap = Duration(minutes: 1 << (row['tries'] as int).clamp(0, 4));
      await db.rawUpdate(
        "UPDATE island_errand_people SET stage='waiting',retry=?,tries=tries+1,note=?,"
        "met=CASE WHEN ? THEN 0 ELSE met END WHERE ref=? AND stage='sending' "
        "AND EXISTS(SELECT 1 FROM island_errands WHERE ref=? AND binding=? AND epoch=? AND phase='open')",
        [
          until ?? clock().add(gap).millisecondsSinceEpoch,
          note,
          nextEncounter ? 1 : 0,
          ref,
          ref,
          nonce,
          epoch,
        ],
      );
    }

    var result = '发送结果待核实，未重复发送。';
    if (row['stage'] == 'waiting') {
      if (await stop()) {
        result = '委托已到期或中止，未发送。';
      } else {
        try {
          final order = jsonDecode(row['task'] as String) as Map;
          final args = Map<String, dynamic>.from(order['args'] as Map);
          final unresolved = row['peer'] == '';
          if (args['to'] != (unresolved ? row['name'] : row['peer']) ||
              args['do'] != 'phone') {
            throw const FormatException();
          }
          if (unresolved) {
            final found = await _errandPeer(nonce, row['name'] as String, stop);
            if (found == null || found.id == fish) {
              await waitFor('待核实收件人，尚未发送');
              return;
            }
            if (row['schedule'] == 'meet' && found.id != row['source_stamp']) {
              await waitFor('见面对象与收件人不同，尚未发送', nextEncounter: true);
              return;
            }
            args['to'] = found.id;
            order['args'] = args;
            // Persist the resolved fish id before dispatch; if a cooldown
            // follows, a subsequent rename must not move the order.
            final bound = await db.transaction((tx) async {
              final ok = await tx.rawUpdate(
                "UPDATE island_errands SET task=? WHERE ref=? AND binding=? AND epoch=? AND phase='open'",
                [jsonEncode(order), ref, nonce, epoch],
              );
              if (ok != 1) return false;
              await tx.rawUpdate(
                "UPDATE island_errand_people SET peer=? WHERE ref=? AND stage='sending'",
                [found.id, ref],
              );
              return true;
            });
            if (!bound) return;
          }
          final reply = await dshInvoke(
            nonce,
            'fishbowl_town_friends',
            args,
            messageId: order['messageId'] as String,
            effectId: ref,
            cancelled: stop,
            authorized: List<String>.from(order['authorized'] as List),
          );
          if (reply['submitted'] == true && reply['confirmed'] == true) {
            result = _confirmedPhone;
          } else if (reply['submitted'] == false ||
              reply['status'] == 'failed') {
            final receipt = reply['receipt'];
            final retryAt = receipt is Map
                ? islandEpoch(receipt['retry_at'])
                : null;
            if (retryAt != null &&
                retryAt > ms &&
                reply['status'] == 'failed') {
              await waitFor('岛服暂未接受，待冷却结束后再办', until: retryAt);
              return;
            }
            if (reply['submitted'] == false &&
                (reply['status'] == 'no_result' ||
                    reply['status'] == 'failed')) {
              await waitFor('插件尚未提交，等待重试');
              return;
            }
            result = '未发出。${islandText(reply['reason'] ?? reply['text'], 140)}';
          }
        } catch (_) {
          /* Keep the unknown outcome, without a second send. */
        }
      }
    }
    await db.transaction((tx) async {
      final changed = await tx.rawUpdate(
        "UPDATE island_errands SET phase='closed',task='',result=?,result_at=?,report='pending' "
        "WHERE ref=? AND phase='open' AND binding=? AND epoch=?",
        [
          '回应委托。\n${_errandPerson(row)}：$result',
          clock().millisecondsSinceEpoch,
          ref,
          nonce,
          epoch,
        ],
      );
      if (changed == 1) {
        await tx.rawUpdate(
          "UPDATE island_errand_people SET stage='closed',note=? WHERE ref=?",
          [result, ref],
        );
      }
    });
  }
}
