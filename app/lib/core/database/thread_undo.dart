import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import 'turn_context_source.dart';

typedef _Row = Map<String, Object?>;

/// Undo only the projection of a withdrawn turn. Keep a bounded list of
/// changes to existing threads, never a copy of the conversation or a queue
/// of actions to replay. This setting travels with the thread in a backup.
abstract final class ThreadUndo {
  static const key = 'recent_thread_changes_v1';
  static const _maxChanges = 16;
  static const _fields = {
    'title', 'detail', 'importance', 'status', 'source_message_id', 'topic_key',
    'followup_due_at', 'followup_seeded_at', 'followup_run_token',
    'followup_claimed_at', 'proactive_outcome_message_id', 'resolved_at',
    'resolution_reason', 'updated_at',
  };

  static Future<List<_Row>> _changes(DatabaseExecutor tx) async {
    final rows = await tx.query('settings', columns: ['value'],
        where: 'key=?', whereArgs: [key], limit: 1);
    if (rows.isEmpty || rows.first['value'] is! String) return [];
    try {
      final data = jsonDecode(rows.first['value'] as String);
      if (data is List && data.length <= _maxChanges) {
        return data.whereType<_Row>().toList();
      }
    } on FormatException {
      // Optional recovery metadata must not block stopping a reply.
    }
    return [];
  }

  static Future<void> _save(DatabaseExecutor tx, List<_Row> changes) async {
    if (changes.isEmpty) {
      await tx.delete('settings', where: 'key=?', whereArgs: [key]);
    } else {
      if (changes.length > _maxChanges) changes.removeRange(0, changes.length - _maxChanges);
      await tx.insert('settings', {'key': key, 'value': jsonEncode(changes)},
          conflictAlgorithm: ConflictAlgorithm.replace);
    }
  }

  static Future<List<_Row>> links(DatabaseExecutor tx, String id) =>
      tx.query('derived_source_links', where: "owner_kind='thread' AND owner_id=?",
          whereArgs: [id], orderBy: 'source_id,source_revision,dependency_role');

  static String _digest(_Row row, List<_Row> refs) {
    List<Object?> ordered(_Row r) => [for (final k in r.keys.toList()..sort()) [k, r[k]]];
    return sha256.convert(utf8.encode(jsonEncode([
      ordered(row), for (final ref in refs) ordered(ref)
    ]))).toString();
  }

  static Future<void> record(DatabaseExecutor tx, _Row before,
      TurnContextSource? source, {List<_Row>? priorLinks}) async {
    if (source == null || before['status'] != 'active') return;
    final id = before['id'] as String;
    // Only a completed ordinary turn can be regenerated. Background work
    // on a much older reply must not displace the live turn's undo entries.
    final eligible = await tx.rawQuery(
        "SELECT assistant_message_id FROM generation_jobs WHERE user_message_id=? AND status='completed' "
        "AND assistant_message_id=(SELECT id FROM messages ORDER BY created_at DESC,id DESC LIMIT 1)",
        [source.user.id]);
    if (eligible.isEmpty || source.assistant != null &&
        source.assistant!.id != eligible.single['assistant_message_id']) return;
    final after = await tx.query('unfinished_threads', where: 'id=?', whereArgs: [id]);
    if (after.isEmpty) return;
    final refs = await links(tx, id);
    final changes = await _changes(tx);
    changes.add({
      'id': id, 'user': source.user.id, 'user_rev': source.user.sourceRevision,
      if (source.assistant != null) ...{
        'assistant': source.assistant!.id, 'assistant_rev': source.assistant!.sourceRevision,
      },
      'after': _digest(after.single, refs),
      'before': {for (final k in _fields)
        if (before[k] != after.single[k]) k: before[k]},
      'previous_source': before['source_message_id'],
      'links': priorLinks ?? refs,
    });
    await _save(tx, changes);
  }

  static Future<void> revoke(DatabaseExecutor tx, String sourceId, int revision,
      {required bool keepUserBasis}) async {
    final changes = await _changes(tx);
    final count = changes.length;
    // A single turn can first update a thread and then close it.
    for (var i = changes.length - 1; i >= 0; i--) {
      final entry = changes[i];
      final undo = !keepUserBasis && entry['user'] == sourceId && entry['user_rev'] == revision ||
          entry['assistant'] == sourceId && entry['assistant_rev'] == revision;
      if (undo) {
        changes.removeAt(i);
        await _restore(tx, entry);
      } else if (entry['previous_source'] == sourceId ||
          (entry['links'] is List && (entry['links'] as List).whereType<_Row>().any(
            (ref) => ref['source_id'] == sourceId && ref['source_revision'] == revision))) {
        // A future withdrawal must not revive an already withdrawn predecessor.
        changes.removeAt(i);
      }
    }
    if (changes.length != count) await _save(tx, changes);
  }

  static Future<void> _restore(DatabaseExecutor tx, _Row entry) async {
    final id = entry['id'];
    final previous = entry['before'];
    final refs = entry['links'];
    if (id is! String || previous is! _Row || refs is! List || refs.length > 2 ||
        previous.keys.any((k) => !_fields.contains(k))) return;
    final rows = await tx.query('unfinished_threads', where: 'id=?', whereArgs: [id]);
    if (rows.isEmpty || _digest(rows.single, await links(tx, id)) != entry['after']) return;
    final roles = <String>{};
    for (final ref in refs) {
      if (ref is! _Row || ref['owner_kind'] != 'thread' || ref['owner_id'] != id ||
          ref['valid'] != 1 || ref['source_id'] is! String || ref['source_revision'] is! int ||
          !const {'user_basis','assistant_basis'}.contains(ref['dependency_role']) ||
          !roles.add(ref['dependency_role'] as String)) return;
      final live = await tx.rawQuery(
          'SELECT 1 FROM messages WHERE id=? AND source_revision=? AND role=?', [
        ref['source_id'], ref['source_revision'],
        ref['dependency_role'] == 'user_basis' ? 'user' : 'assistant',
      ]);
      if (live.isEmpty) return;
    }
    final oldSource = entry['previous_source'];
    if (refs.isEmpty && oldSource is String && oldSource.isNotEmpty &&
        (await tx.rawQuery('SELECT 1 FROM messages WHERE id=?', [oldSource])).isEmpty) return;
    final prior = {...rows.single, ...previous};
    if (prior['status'] != 'active' || prior['title'] is! String || prior['detail'] is! String ||
        prior['updated_at'] is! int || prior['importance'] is! num ||
        prior['topic_key'] is! String || prior['resolution_reason'] is! String ||
        prior['source_message_id'] != null && prior['source_message_id'] is! String ||
        prior['proactive_outcome_message_id'] != null && prior['proactive_outcome_message_id'] is! String ||
        prior['resolved_at'] != null && prior['resolved_at'] is! int) return;
    final due = prior['followup_due_at'];
    // Never resurrect a worker token, consumed one-shot or overdue reminder.
    final future = due is int && due > DateTime.now().millisecondsSinceEpoch &&
        prior['followup_seeded_at'] == null && prior['followup_claimed_at'] == null &&
        prior['followup_run_token'] == '';
    await tx.update('unfinished_threads', {
      ...previous, 'followup_due_at': future ? due : null,
      'followup_seeded_at': null, 'followup_claimed_at': null, 'followup_run_token': '',
    }, where: 'id=?', whereArgs: [id]);
    await tx.delete('derived_source_links', where: "owner_kind='thread' AND owner_id=?", whereArgs: [id]);
    for (final ref in refs.whereType<_Row>()) {
      await tx.insert('derived_source_links', {
        'owner_kind':'thread','owner_id':id,'source_id':ref['source_id'],
        'source_revision':ref['source_revision'],'dependency_role':ref['dependency_role'],
        'source_hash':ref['source_hash'] is String ? ref['source_hash'] : '',
        'valid':1,
      });
    }
  }
}
