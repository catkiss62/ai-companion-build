import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

typedef _Row = Map<String, Object?>;

/// A temporary chat scene is mutable. Keep only the changed fields needed
/// to undo recent instructions, without copying any raw conversation.
abstract final class InteractionSessionUndo {
  static const _key = 'recent_interaction_changes_v1';
  static const _limit = 16;
  static const _fields = [
    'kind', 'title', 'premise', 'boundaries_json', 'continuity_note',
    'source_message_id', 'updated_at',
  ];

  static String _stamp(_Row row) => sha256.convert(utf8.encode(jsonEncode([
    row['id'], row['status'], row['started_at'], row['ended_at'],
    row['source_reference_document_id'], row['source_reference_document_version'],
    for (final key in _fields) row[key],
  ]))).toString();

  static Future<List<_Row>> _read(DatabaseExecutor tx) async {
    final rows = await tx.query('settings', columns: ['value'],
        where: 'key=?', whereArgs: [_key]);
    if (rows.isEmpty || rows.single['value'] is! String) return [];
    try {
      final data = jsonDecode(rows.single['value'] as String);
      if (data is List && data.length <= _limit) return data.whereType<_Row>().toList();
    } on FormatException {
      // Older or damaged optional history cannot block a stop.
    }
    return [];
  }

  // Keep the newest decision even if the user ends an empty scene or
  // withdraws an update. Ingest cursors change on source requalification.
  // Compare message rowids only inside this transaction for timestamp ties.
  static Future<bool> acceptDecision(DatabaseExecutor tx, _Row? instruction,
      {required bool endingOwnScene}) async {
    const key = 'interaction_decision_v1';
    final saved = (await tx.query('settings', columns: ['value'],
        where: 'key=?', whereArgs: [key])).firstOrNull;
    _Row? previous;
    if (saved == null) {
      // Pre-upgrade sessions already have a source, but no separate cursor.
      previous = (await tx.rawQuery(
          'SELECT m.id, m.created_at FROM interaction_sessions s '
          'JOIN messages m ON m.id=s.source_message_id '
          'ORDER BY s.updated_at DESC, s.rowid DESC LIMIT 1')).firstOrNull;
    } else {
      try {
        final data = jsonDecode(saved['value'] as String);
        if (data is _Row && data['created_at'] is int && data['id'] is String) previous = data;
      } on FormatException {
        // Recover optional tracking metadata on the next valid decision.
      }
    }
    // A manual stop outranks all already submitted user turns, including
    // deferred proposals that have not yet opened their scene.
    final next = instruction ?? (await tx.rawQuery(
        "SELECT id, created_at, rowid AS seq FROM messages WHERE role='user' "
        "ORDER BY created_at DESC, rowid DESC LIMIT 1")).firstOrNull;
    if (next == null) return instruction == null;
    if (previous != null) {
      final cmp = (next['created_at'] as int).compareTo(previous['created_at'] as int);
      if (cmp < 0) return instruction == null;
      if (cmp == 0) {
        if (next['id'] == previous['id']) return instruction == null || endingOwnScene;
        final before = (await tx.rawQuery('SELECT rowid AS seq FROM messages WHERE id=?',
            [previous['id']])).firstOrNull;
        if (before == null || (before['seq'] as int) >= (next['seq'] as int)) {
          return instruction == null;
        }
      }
    }
    await tx.insert('settings', {'key': key, 'value': jsonEncode({
      'id': next['id'], 'created_at': next['created_at'],
    })}, conflictAlgorithm: ConflictAlgorithm.replace);
    return true;
  }

  static Future<void> clear(DatabaseExecutor tx) async {
    await tx.delete('settings', where: 'key=?', whereArgs: [_key]);
  }

  static Future<void> _save(DatabaseExecutor tx, List<_Row> log) async {
    if (log.isEmpty) return clear(tx);
    await tx.insert('settings', {'key': _key, 'value': jsonEncode(log)},
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<int?> _revision(DatabaseExecutor tx, Object? id) async {
    if (id is! String || id.isEmpty) return null;
    final rows = await tx.query('messages', columns: ['source_revision'],
        where: "id=? AND role='user'", whereArgs: [id]);
    return rows.firstOrNull?['source_revision'] as int?;
  }

  static Future<_Row?> _session(DatabaseExecutor tx, String id) async =>
      (await tx.query('interaction_sessions', where: 'id=?', whereArgs: [id])).firstOrNull;

  static Future<void> record(DatabaseExecutor tx, String id, String user,
      int revision, _Row? before) async {
    final current = (await _session(tx, id))!;
    final log = await _read(tx);
    // Rerolls and post-turn retries may update one instruction repeatedly.
    // Keep its first preimage even if it is retried more than _limit times.
    final last = log.lastOrNull;
    if (before != null && last != null && last['user'] == user &&
        last['revision'] == revision && last['id'] == id && last['after'] == _stamp(before)) {
      if (last['prior'] == id && last['diff'] is _Row) {
        final first = {...before, ...(last['diff'] as _Row)};
        last['diff'] = {for (final key in _fields) if (first[key] != current[key]) key: first[key]};
      }
      last['after'] = _stamp(current);
      await _save(tx, log);
      return;
    }
    if (log.length >= _limit) log.removeAt(0);
    log.add({
      'user': user, 'revision': revision, 'id': id, 'after': _stamp(current),
      if (before != null) ...{
        'prior': before['id'],
        'previous_user': before['source_message_id'],
        'previous_revision': await _revision(tx, before['source_message_id']),
        'before': _stamp(before),
        // Opening a different scene leaves the old row in place, ended.
        // Store no duplicate of its content or any operational settings.
        'diff': {
          for (final key in _fields)
            if (before['id'] == id ? current[key] != before[key] : key == 'updated_at')
              key: before[key],
        },
      },
    });
    await _save(tx, log);
  }

  // An image can be removed after later instructions changed other fields.
  // Reconstruct only this scene's contiguous, verified edits in memory, then
  // replay the later fields without the removed one, including their undo data.
  static Future<void> _removeEarlier(DatabaseExecutor tx, _Row live, _Row removed,
      Iterable<_Row> later) async {
    final id = live['id'];
    final edits = <(_Row, _Row)>[];
    var row = live;
    for (final entry in later.where((e) => e['id'] == id).toList().reversed) {
      final diff = entry['diff'];
      if (entry['prior'] != id || entry['after'] != _stamp(row) ||
          diff is! _Row || diff.keys.any((k) => !_fields.contains(k))) return;
      edits.add((entry, {
        for (final key in diff.keys) key: row[key],
        'kind': row['kind'], 'updated_at': row['updated_at'],
        'source_message_id': row['source_message_id'],
      }));
      row = {...row, ...diff};
      if (entry['before'] != _stamp(row)) return;
    }
    if (edits.isEmpty || _stamp(row) != removed['after']) return;
    if (removed['prior'] == id) {
      final diff = removed['diff'];
      if (diff is! _Row || diff.keys.any((k) => !_fields.contains(k))) return;
      row = {...row, ...diff};
      if (_stamp(row) != removed['before']) return;
    } else {
      row = {...row, 'title': '临时互动', 'premise': '', 'boundaries_json': '[]', 'continuity_note': ''};
    }
    for (final (entry, patch) in edits.reversed) {
      if (identical(entry, edits.last.$1)) {
        // This edit now follows the removed edit's predecessor directly.
        final base = {...removed, 'user': entry['user'], 'revision': entry['revision']};
        entry..clear()..addAll(base);
      }
      final next = {...row, ...patch};
      if (entry['prior'] == id) {
        entry['before'] = _stamp(row);
        entry['diff'] = {for (final key in _fields) if (row[key] != next[key]) key: row[key]};
      }
      entry['after'] = _stamp(next);
      row = next;
    }
    await tx.update('interaction_sessions', {for (final key in _fields) key: row[key]},
        where: 'id=?', whereArgs: [id]);
  }

  static Future<void> revoke(DatabaseExecutor tx, String user, int revision) async {
    if (await _revision(tx, user) != revision) return;
    final log = await _read(tx);
    final count = log.length;
    for (var i = count - 1; i >= 0; i--) {
      final item = log[i];
      if (item['user'] != user || item['revision'] != revision) continue;
      log.removeAt(i);
      final id = item['id'];
      if (id is! String) continue;
      final live = await _session(tx, id);
      if (live == null || live['status'] != 'active' || live['source_reference_document_id'] != '') continue;
      if (live['source_message_id'] != user) {
        await _removeEarlier(tx, live, item, log.skip(i));
        continue;
      }
      if (_stamp(live) != item['after']) continue;
      final prior = item['prior'];
      if (prior != id) {
        await tx.delete('interaction_sessions', where: 'id=?', whereArgs: [id]);
      }
      final diff = item['diff'];
      if (prior is! String || diff is! _Row || diff.keys.any((k) => !_fields.contains(k))) continue;
      final previous = item['previous_user'];
      if (previous != null && (item['previous_revision'] is! int ||
          await _revision(tx, previous) != item['previous_revision'])) continue;
      final old = prior == id ? live : await _session(tx, prior);
      if (old == null || old['source_reference_document_id'] != '') continue;
      if (prior != id && (old['status'] != 'ended' ||
          old['ended_at'] != live['started_at'] || old['updated_at'] != live['started_at'])) continue;
      final values = {...diff, 'status': 'active', 'ended_at': null};
      if (_stamp({...old, ...values}) != item['before']) continue;
      await tx.update('interaction_sessions', values, where: 'id=?', whereArgs: [prior]);
    }
    if (count != log.length) await _save(tx, log);
    // +615 and earlier stored only the opener, or the undo history expired.
    // No previous values can be inferred. Never revive ended or manual cards.
    await tx.delete('interaction_sessions',
        where: "source_message_id=? AND status='active' AND source_reference_document_id=''",
        whereArgs: [user]);
  }
}
