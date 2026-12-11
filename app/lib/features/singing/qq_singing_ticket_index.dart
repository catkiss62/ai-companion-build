part of 'qq_singing_requests.dart';

// These are device-only SQLite settings. All indexes and their records are
// updated in the same transaction. Idle QQ polling never walks past deliveries.
extension _QqTicketIndex on QqSingingRequests {
  static const _open = {
    'pending',
    'approved',
    'ready',
    'sending',
    'failed',
    'uncertain',
  };
  String _stamp(int time) => time.toString().padLeft(16, '0');
  String _duePrefix(String scope) => '${QqSingingRequests._prefix}due:$scope:';
  String _noticePrefix(String scope) =>
      '${QqSingingRequests._prefix}notice:$scope:';
  String _personPrefix(String scope, String group, String person) =>
      '${QqSingingRequests._prefix}open:$scope:${qqSongDigest([group, person])}:';
  String _openKey(
    String scope,
    String group,
    String person,
    String signature,
  ) => _personPrefix(scope, group, person) + signature;
  String _renditionPrefix(String scope, String signature) =>
      '${QqSingingRequests._prefix}render:$scope:$signature:';
  Future<bool> _any(
    DatabaseExecutor sql,
    String prefix, {
    String? start,
  }) async => (await sql.query(
    'settings',
    columns: ['key'],
    where: 'key>=? AND key<?',
    whereArgs: [start ?? prefix, '$prefix\u{10ffff}'],
    limit: 1,
  )).isNotEmpty;

  Future<List<QqSingingTicket>> _rows(
    DatabaseExecutor sql,
    String scope, {
    String? index,
    String? start,
  }) async {
    final key = QqSingingRequests._ticketKey(scope, '');
    final prefix = index ?? key;
    final rows = index == null
        ? await sql.query(
            'settings',
            columns: ['value'],
            where: 'key>=? AND key<?',
            whereArgs: [prefix, '$prefix\u{10ffff}'],
          )
        : await sql.rawQuery(
            'SELECT r.value FROM settings i JOIN settings r ON r.key=?||i.value WHERE i.key>=? AND i.key<?',
            [key, start ?? prefix, '$prefix\u{10ffff}'],
          );
    return [
      for (final r in rows)
        QqSingingTicket(
          jsonDecode(r['value'] as String) as Map<String, dynamic>,
        ),
    ];
  }

  Future<QqSingingTicket?> _get(
    DatabaseExecutor sql,
    String scope,
    String id,
  ) async {
    final raw = await BrainWorkFence.value(
      sql,
      QqSingingRequests._ticketKey(scope, id),
    );
    return raw.isEmpty
        ? null
        : QqSingingTicket(jsonDecode(raw) as Map<String, dynamic>);
  }

  Set<String> _indexes(QqSingingTicket t) => {
    if ({'ready', 'approved'}.contains(t.state))
      '${_duePrefix(t.scope)}${_stamp(t.receivedAt)}:${t.id}',
    if (t.state == 'pending' && !t.notified) '${_noticePrefix(t.scope)}${t.id}',
    if (_open.contains(t.state))
      _openKey(t.scope, t.group, t.requester, t.signature),
    if (t.state == 'approved')
      '${_renditionPrefix(t.scope, t.renditionSignature)}${t.id}',
  };
  Future<void> _put(DatabaseExecutor sql, QqSingingTicket t) async {
    final old = await _get(sql, t.scope, t.id);
    final before = old == null ? <String>{} : _indexes(old),
        after = _indexes(t);
    for (final key in before.difference(after)) {
      await sql.delete(
        'settings',
        where: 'key=? AND value=?',
        whereArgs: [key, t.id],
      );
    }
    for (final key in after.difference(before)) {
      await _setting(sql, key, t.id);
    }
    final key = QqSingingRequests._ticketKey(t.scope, t.id);
    await _setting(sql, key, t.encode());
    if (!_open.contains(t.state)) {
      await _expiry(sql, t.scope, t.receivedAt, key);
    }
  }

  Future<void> _setting(DatabaseExecutor sql, String key, String value) async {
    await sql.rawInsert(
      'INSERT OR REPLACE INTO settings(key,value) VALUES(?,?)',
      [key, value],
    );
  }

  Future<void> _expiry(
    DatabaseExecutor sql,
    String scope,
    int received,
    String key,
  ) => _setting(
    sql,
    '${QqSingingRequests._prefix}expiry:$scope:${_stamp(received)}:${qqSongDigest(key)}',
    key,
  );
  Future<void> _rememberAnchor(
    DatabaseExecutor sql,
    String scope,
    int received,
    String key,
    String id,
  ) async {
    await _setting(sql, key, id);
    await _expiry(sql, scope, received, key);
  }

  Future<void> _prune(DatabaseExecutor sql, String scope, int received) async {
    final watermarkKey = '${QqSingingRequests._prefix}newest:$scope';
    final newest =
        int.tryParse(await BrainWorkFence.value(sql, watermarkKey)) ?? 0;
    final latest = received > newest ? received : newest;
    final cutoff = latest - const Duration(days: 30).inMilliseconds;
    if (received < cutoff) throw const BrainWorkInvalidated();
    if (received > newest) await _setting(sql, watermarkKey, '$received');
    if (cutoff < 0) return;
    final prefix = '${QqSingingRequests._prefix}expiry:$scope:';
    final expired = await sql.query(
      'settings',
      columns: ['key', 'value'],
      where: 'key>=? AND key<?',
      whereArgs: [prefix, '$prefix${_stamp(cutoff)}'],
      limit: 32,
    );
    for (final row in expired) {
      await sql.delete(
        'settings',
        where: 'key IN (?,?)',
        whereArgs: [row['key'], row['value']],
      );
    }
  }
}
