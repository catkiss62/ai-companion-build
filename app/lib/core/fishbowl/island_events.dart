part of 'island_service.dart';

String? _islandId(Object? value) {
  if (value is! String && value is! int) return null;
  final s = value.toString();
  return RegExp(r'^[a-zA-Z0-9_.:-]{1,128}$').hasMatch(s) ? s : null;
}

extension IslandEvents on IslandService {
  /// Reads notifications without claiming a turn. This is also available to a
  /// synced fish whose owner has not enabled autonomous decisions.
  Future<Duration> syncEventsOnce() async {
    final binding = await _binding();
    if (binding == null) return const Duration(seconds: 30);
    final fish = binding['id'] as String,
        token = binding['token'] as String,
        nonce = binding['nonce'] as String;
    final owner = const Uuid().v4(), now = clock().millisecondsSinceEpoch;
    final db = await store.db;
    final state = await db.transaction((txn) async {
      final fishRows = await txn.query(
        'fish',
        columns: ['epoch'],
        where: 'id=? AND enabled=1',
        whereArgs: [fish],
      );
      if (fishRows.isEmpty) return null;
      await txn.insert('island_stream', {
        'fish': fish,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      final rows = await txn.query(
        'island_stream',
        where: 'fish=? AND until_ms<=?',
        whereArgs: [fish, now],
      );
      if (rows.isEmpty) return null;
      await txn.update(
        'island_stream',
        {'owner': owner, 'until_ms': now + 120000},
        where: 'fish=?',
        whereArgs: [fish],
      );
      return {...rows.single, 'epoch': fishRows.single['epoch']};
    });
    if (state == null) return const Duration(seconds: 20);
    var wait = const Duration(minutes: 1);
    try {
      final cursor = state['cursor'] as String;
      final page = await client.events(token, cursor);
      final items = page['items'];
      final next = _islandId(page['next']);
      if (page['_staleRead'] == true ||
          (page['fish_id'] != null && page['fish_id'] != fish) ||
          items is! List ||
          (items.isNotEmpty && next == null) ||
          (page['next'] != null && next == null))
        throw const IslandError('事件页暂未核实。');
      // An old installation or an interrupted reader can be missing receipts.
      // Reconcile facts only; never re-submit the previous action.
      List recovered = [];
      if (now - (state['synced'] as int) > 300000) {
        try {
          final res = await client.read(IslandRead.receipts, token);
          if (res['_staleRead'] != true &&
              (res['fish_id'] == null || res['fish_id'] == fish) &&
              res['receipts'] is List)
            recovered = res['receipts'] as List;
        } on IslandError {
          /* Event progress has its own checkpoint. */
        }
      }
      if (!await activeBinding(nonce)) return wait;
      await db.transaction((txn) async {
        final same = await txn.rawQuery(
          'SELECT 1 FROM island_stream s JOIN fish f ON f.id=s.fish WHERE s.fish=? AND s.owner=? AND s.cursor=? AND f.enabled=1 AND f.epoch=?',
          [fish, owner, cursor, state['epoch']],
        );
        if (same.isEmpty) return;
        for (final item in items.whereType<Map>()) {
          await _recordIslandEvent(txn, fish, item);
        }
        for (final raw in recovered.whereType<Map>()) {
          await _recordIslandReceipt(txn, fish, raw);
        }
        if (items.length >= 50 && next != cursor)
          wait = const Duration(seconds: 1);
        await txn.update(
          'island_stream',
          {'cursor': next ?? cursor, 'synced': now},
          where: 'fish=? AND owner=?',
          whereArgs: [fish, owner],
        );
      });
    } finally {
      await db.update(
        'island_stream',
        {
          'owner': '',
          'until_ms': clock().millisecondsSinceEpoch + wait.inMilliseconds,
        },
        where: 'fish=? AND owner=?',
        whereArgs: [fish, owner],
      );
    }
    return wait;
  }
}

Future<void> _recordIslandReceipt(Transaction txn, String fish, Map r) async {
  final row = islandReceipt(r, fish);
  if (row == null) return;
  // Preserve a final state against replay of an earlier acknowledgement.
  final older = await txn.query(
    'receipts',
    columns: ['label'],
    where: 'fish=? AND rid=?',
    whereArgs: [fish, row['rid']],
  );
  if (older.isNotEmpty &&
      {'已完成', '没办成', '已取消'}.contains(older.first['label']) &&
      !{'已完成', '没办成', '已取消'}.contains(row['label']))
    return;
  await txn.insert('receipts', {
    'fish': fish,
    ...row,
  }, conflictAlgorithm: ConflictAlgorithm.replace);
  await IslandStore.spriteReceipt(txn,fish,r);
  final turn = r['turn_id'];
  if (turn is String) await IslandStore.settleReceipt(txn, fish, turn, r);
}

Future<void> _recordIslandEvent(Transaction txn, String fish, Map event) async {
  final id = _islandId(event['id']),
      at = islandEpoch(event['ts']),
      data = event['data'],
      kind = event['kind'];
  if (id == null ||
      at == null ||
      data is! Map ||
      kind is! String ||
      (event['fish_id'] != null && event['fish_id'] != fish) ||
      (data['fish_id'] != null && data['fish_id'] != fish))
    return;
  final entity = kind == 'visit'
      ? _islandId(data['visit_id'] ?? data['ref'])
      : kind == 'digest'
      ? _islandId(data['game_id'] ?? data['ref'])
      : null;
  final rid = entity == null ? 'event:$id' : 'event:$kind:$entity';
  if (kind == 'outside_receipt') {
    final receipt = data['receipt'] is Map ? data['receipt'] as Map : data;
    final raw = {'ts': event['ts'], ...receipt};
    if (islandReceipt(raw, fish) != null) {
      await _recordIslandReceipt(txn, fish, raw);
      return;
    }
  }
  const actions = {
    'visit': '朋友见面',
    'digest': '游戏结算',
    'buddy': '伙伴消息',
    'tie': '关系约定',
    'tie_due': '约定到期',
    'phone': '小手机',
    'outside_fee': '岛上账务',
    'outside_ghost': '平台代写',
    'decided': '岛服执行',
    'outside_receipt': '行动回执',
    'social': '岛上社交',
    'paint_commission': '定制绘画',
    'outside_paused': '岛端暂停',
    'town_news': '岛上近况',
  };
  final action = actions[kind];
  if (action == null) return;
  String clean(Object? v) => v is String ? islandText(v, 240) : '';
  final who = clean(data['with_name'] ?? data['other'] ?? data['target_name']);
  final game = clean(data['game_zh'] ?? data['game']),
      outcome = clean(data['outcome_zh'] ?? data['result'] ?? data['outcome']);
  String detail = clean(
    data['facts'] ?? data['summary'] ?? data['reason'] ?? data['title'],
  );
  String label = '岛服通知';
  bool important = false;
  if (kind == 'visit') {
    label = '已完成';
    final hasSummary = detail.isNotEmpty;
    if (detail.isEmpty && who.isNotEmpty) detail = '和${who}见了面。';
    important =
        detail.isNotEmpty &&
        (hasSummary ||
            (await txn.query(
              'island_stories',
              columns: ['rid'],
              where: 'fish=? AND kind=? AND detail=?',
              whereArgs: [fish, kind, detail],
              limit: 1,
            )).isEmpty);
  } else if (kind == 'digest') {
    label = '已完成';
    if (detail.isEmpty)
      detail = [game, outcome].where((s) => s.isNotEmpty).join(' · ');
    important =
        detail.isNotEmpty &&
        (data['highlights'] is List && (data['highlights'] as List).isNotEmpty);
    if (important) {
      final highlight = (data['highlights'] as List).first;
      final line = clean(
        highlight is Map
            ? highlight['text'] ?? highlight['summary'] ?? highlight['line']
            : highlight,
      );
      if (line.isNotEmpty) detail = islandText('$detail · $line', 240);
    }
  } else if (kind == 'buddy') {
    important = detail.isNotEmpty;
    label = '伙伴消息';
  } else if (kind == 'phone') {
    // Full private messages belong on the island; they are not shareable facts.
    detail = data['meet'] is Map ? '收到见面相关消息，约见状态以小手机为准。' : '收到小手机消息。';
  } else if (kind == 'decided') {
    label =
        {'default': '平台代走', 'plan': '按计划执行', 'auto': '自动兑换'}[data['source']] ??
        '岛服执行';
  } else if (kind == 'outside_ghost') {
    label = '平台代写';
  } else if (kind == 'outside_receipt') {
    label = data['ok'] == false ? '没办成' : '待核对';
  }
  await txn.insert('receipts', {
    'fish': fish,
    'rid': rid,
    'at': at,
    'label': label,
    'action': action,
    'detail': detail.isEmpty ? action : detail,
    'spent': islandAmount(data['amount_yuan'] ?? data['spent_yuan']),
  }, conflictAlgorithm: ConflictAlgorithm.ignore);
  if (important)
    await txn.insert('island_stories', {
      'fish': fish,
      'rid': rid,
      'at': at,
      'kind': kind,
      'detail': detail,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
}
