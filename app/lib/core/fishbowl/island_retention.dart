part of 'island_service.dart';

extension IslandHistoryMaintenance on IslandService {
  /// Runs behind the existing receiver guard. Never opens a network request.
  Future<void> maintainIslandHistory(
    String lineage, Future<bool> Function() cancelled,
  ) async {
    final owner = await _binding();
    if (owner == null) return;
    final fish = owner['id'] as String;
    final profile = await store.profile(fish, withBudget: false);
    if (profile['enabled'] != true || await cancelled()) return;
    final check = await _binding();
    if (check?['id'] != fish || check?['nonce'] != owner['nonce']) return;
    await IslandHistoryRetention.sweep(await store.db,
        fish: fish, epoch: profile['epoch'] as int, lineage: lineage, now: clock());
  }
}

/// Device cache only. Official plans, order state, payment ledgers, photos,
/// messages, and companion keepsakes do not belong to these retention lanes.
class IslandHistoryRetention {
  static const _noticeActions = """
    ('小店经历','关系动态','游戏高光','小镇日报','朋友见面',
      '岛上偶遇','游戏结算','带新伙伴','离岛期间的问候','小手机','岛上社交',
      '岛上近况','回合超时','未送达的话','约定提醒','关系约定')
  """;
  static const _ordinary = """
    rid GLOB 'event:*' AND spent='' AND coalesce(stage,'')=''
    AND label IN ('已完成','没办成','岛服通知','离岛期间的问候','关系动态',
      '带新伙伴','回合超时','未送达','约定提醒','关系约定')
    AND action IN $_noticeActions
  """;

  static Future<void> _prepare(Transaction tx) async {
    await tx.execute('''CREATE TABLE IF NOT EXISTS island_history_sweeps(
      fish TEXT PRIMARY KEY, at INTEGER NOT NULL)''');
    await tx.execute('''CREATE TABLE IF NOT EXISTS island_history_keys(
      fish TEXT NOT NULL,rid TEXT NOT NULL,lane INTEGER NOT NULL,
      PRIMARY KEY(fish,rid)) WITHOUT ROWID''');
    await tx.execute('CREATE INDEX IF NOT EXISTS island_story_age ON island_stories(fish,at)');
    // Other writers include readback, batch status sync and album recovery.
    // A key must still work after the app is restarted or an archive restored.
    await tx.execute('''CREATE TRIGGER IF NOT EXISTS island_skip_old_story
      BEFORE INSERT ON island_stories WHEN EXISTS (
        SELECT 1 FROM island_history_keys
        WHERE fish=NEW.fish AND rid=NEW.rid AND (lane & 1)<>0)
      BEGIN SELECT RAISE(IGNORE); END''');
    await tx.execute('''CREATE TRIGGER IF NOT EXISTS island_skip_old_notice
      BEFORE INSERT ON receipts WHEN NEW.spent='' AND NEW.rid GLOB 'event:*'
        AND NEW.action IN $_noticeActions AND coalesce(NEW.stage,'')=''
        AND NEW.label NOT IN ('已退款','已取消')
        AND EXISTS (SELECT 1 FROM island_history_keys
          WHERE fish=NEW.fish AND rid=NEW.rid AND (lane & 2)<>0)
      BEGIN SELECT RAISE(IGNORE); END''');
  }

  static Future<int> sweep(Database db, {
    required String fish, required int epoch, required String lineage, required DateTime now,
  }) => db.transaction((tx) async {
    final owner = await tx.rawQuery('''
      SELECT f.status FROM fish f WHERE f.id=? AND f.epoch=? AND f.enabled=1
        AND NOT EXISTS (SELECT 1 FROM island_runtime r WHERE r.fish=f.id AND r.lineage<>?)
    ''', [fish, epoch, lineage]);
    if (owner.isEmpty || fish.isEmpty) return 0;
    await _prepare(tx);
    final stamp = now.millisecondsSinceEpoch;
    final last = await tx.query('island_history_sweeps', where: 'fish=?', whereArgs: [fish]);
    if (last.isNotEmpty) {
      final age = stamp - (last.single['at'] as int);
      if (age >= 0 && age < const Duration(hours: 18).inMilliseconds) return 0;
    }
    int cutoff(int days) => now.subtract(Duration(days: days)).millisecondsSinceEpoch;
    final status = jsonDecode(owner.single['status'] as String) as Map;
    // The server can repeat an old relationship event about a future date.
    // Expire the reminder text only after the current schedule is clear.
    final hasPlans = _visiblePromises(status, stamp).items.isNotEmpty ||
        (status['meets'] is List && (status['meets'] as List).any((m) =>
            m is Map && (m['due'] is! int || (m['due'] as int) >= cutoff(3))));
    final bondsAt = status['bondsAt'];
    final confirmedThrough = !hasPlans && bondsAt is int && bondsAt <= stamp &&
            status['bondsOwner'] != null ? bondsAt : 0;

    Future<int> discard(String table, int lane, String condition, List<Object?> args) async {
      final rows = await tx.rawQuery('''
        SELECT h.rid FROM $table h WHERE h.fish=? AND h.at>0 AND ($condition)
          AND NOT EXISTS (SELECT 1 FROM island_album_inbox a
            WHERE a.fish=h.fish AND a.rid=h.rid)
          AND NOT EXISTS (SELECT 1 FROM island_story_photos p
            WHERE p.fish=h.fish AND p.rid=h.rid AND (p.joint<>0 OR p.oid<>'' OR p.parent<>''))
          AND NOT EXISTS (SELECT 1 FROM island_report_attempts t
            WHERE t.fish=h.fish AND t.ref='share:'||h.rid AND t.retry_at>?)
          AND NOT EXISTS (SELECT 1 FROM island_wishes w
            WHERE w.fish=h.fish AND w.phase<>'closed' AND w.receipt<>''
            AND h.rid IN (w.receipt,'confirmed:'||w.receipt))
        ORDER BY h.at ASC LIMIT 512
      ''', [fish, ...args, stamp]);
      if (rows.isEmpty) return 0;
      final ids = rows.map((r) => r['rid'] as String).toList();
      final slots = ids.map((_) => '?').join(',');
      await tx.rawInsert('''
        INSERT OR IGNORE INTO island_history_keys(fish,rid,lane)
        SELECT fish,rid,0 FROM $table WHERE fish=? AND rid IN ($slots)
      ''', [fish, ...ids]);
      // One compact key even when both the story and its notice expire.
      await tx.rawUpdate('''
        UPDATE island_history_keys SET lane=lane | ?
        WHERE fish=? AND rid IN ($slots)
      ''', [lane, fish, ...ids]);
      return tx.delete(table, where: 'fish=? AND rid IN ($slots)', whereArgs: [fish, ...ids]);
    }

    final stories = await discard('island_stories', 1, """
      h.at<=? AND h.kind IN ('visit','buddy','missed_you','digest','service',
        'highlight','social','paper','outside_receipt','friend_made')
      AND NOT EXISTS (SELECT 1 FROM receipts r WHERE r.fish=h.fish
        AND r.rid IN (h.rid,substr(h.rid,11)) AND
        r.label IN ('进行中','待核对','制作中','待审核','处理中'))
    """, [cutoff(7)]);
    final notices = await discard('receipts', 2, """
      ($_ordinary) AND h.at<=? AND (
        (h.action IN ('约定提醒','关系约定') AND h.at<=?)
        OR (h.action NOT IN ('约定提醒','关系约定') AND h.at<=?))
      AND NOT EXISTS (SELECT 1 FROM island_dsh_ids d
        WHERE d.fish=h.fish AND d.scope='receipt' AND d.value=h.rid)
      AND NOT EXISTS (SELECT 1 FROM island_stories s WHERE s.fish=h.fish AND s.rid=h.rid)
    """, [cutoff(3), confirmedThrough, cutoff(14)]);
    await _meetingJournal(tx, stamp, fish);
    // When a device has a backlog, do one bounded batch per hourly tick.
    // Otherwise keep the usual 18-hour maintenance interval across restarts.
    final full = stories == 512 || notices == 512;
    await tx.insert('island_history_sweeps', {
      'fish': fish,
      'at': full ? stamp - const Duration(hours: 17).inMilliseconds : stamp,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    return stories + notices;
  });
}
