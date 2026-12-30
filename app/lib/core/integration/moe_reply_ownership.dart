import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../moe/application/moe_dynamics_policy.dart';
import '../moe/domain/moe_models.dart';
import '../moe/infrastructure/sqlite_moe_repository.dart';

typedef _Undo = ({String id, int revision, MoeStateSnapshot? withoutReply});

/// Only the latest reply can be regenerated. Keep one portable, text-free
/// alternative state, never a second live event or an inverse pulse (coupling,
/// clipping and recipe cooldowns are not reversible by subtraction).
class MoeReplyOwnership {
  static const setting = 'moe_shadow_reply_undo_v1';

  static Map<String, Object?> _dynamics(MoeStateSnapshot state) =>
      state.toJson()..remove('expression_mode');

  static Future<_Undo?> _read(DatabaseExecutor txn, MoeStateSnapshot current) async {
    final rows = await txn.query('settings', columns: ['value'],
        where: 'key = ?', whereArgs: [setting], limit: 1);
    if (rows.isEmpty) return null;
    try {
      final data = jsonDecode(rows.single['value'] as String) as Map;
      // Don't overwrite an independently replaced or migrated state.
      if (!data.containsKey('without') ||
          jsonEncode(data['after']) != jsonEncode(_dynamics(current))) return null;
      final raw = data['without'];
      final prior = raw == null ? null
          : MoeStateSnapshot.fromJson(Map<String, Object?>.from(raw as Map));
      if (prior != null && jsonEncode(prior.toJson()) != jsonEncode(raw)) return null;
      return (id: data['id'] as String, revision: data['revision'] as int,
          withoutReply: prior);
    } catch (_) {
      return null;
    }
  }

  static Future<void> capture(DatabaseExecutor txn, String id, int revision, {
    required MoeStateSnapshot previous,
    required MoeStateSnapshot next,
    required MoeStateSnapshot Function(MoeStateSnapshot previous) advance,
  }) async {
    // A later user turn may still be stopped and withdrawn before completion.
    final latest = await txn.query('messages', columns: ['id'], where: "role = 'assistant'",
        orderBy: 'created_at DESC, id DESC', limit: 1);
    final _Undo undo;
    if (latest.isNotEmpty && latest.single['id'] == id) {
      final empty = (await txn.query('moe_axis_state', columns: ['axis_key'], limit: 1)).isEmpty;
      undo = (id: id, revision: revision, withoutReply: empty ? null : previous);
    } else {
      // An older independent turn can finish observation after the newest one.
      // Advance that same independent input on both branches exactly once.
      final saved = await _read(txn, previous);
      if (saved == null) return;
      final independent = advance(saved.withoutReply ?? MoeStateSnapshot.initial(
          now: next.updatedAt, expressionMode: previous.expressionMode));
      undo = (id: saved.id, revision: saved.revision, withoutReply: independent);
    }
    await txn.insert('settings', {
      'key': setting,
      'value': jsonEncode({
        'id': undo.id, 'revision': undo.revision,
        'without': undo.withoutReply?.toJson(), 'after': _dynamics(next),
      }),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Run inside the transaction that retires the old message. A failed
  /// regeneration transaction therefore cannot consume the undo record.
  static Future<void> retire(DatabaseExecutor txn, String id, int revision) async {
    final key = 'turn:$id';
    final rows = await txn.query('moe_events', where: 'idempotency_key = ?',
        whereArgs: [key], limit: 1);
    if (rows.isEmpty || rows.single['source_type'] != 'completed_assistant_turn') return;
    final current = await SqliteMoeRepository.storedDynamics(txn);
    if (current == null) return;
    final undo = await _read(txn, current);
    if (undo == null) {
      // Older backups lack pre-event state and drive inputs. Only reverse an
      // exactly reproducible first event; never reset unrelated earlier work.
      if (!await _verifiedFirstEvent(txn, rows.single, current)) return;
    } else if (undo.id != id || undo.revision != revision) {
      return;
    }
    await SqliteMoeRepository.restoreDynamics(txn, undo?.withoutReply);
    await txn.delete('moe_events', where: 'idempotency_key = ?', whereArgs: [key]);
    await txn.delete('settings', where: 'key = ?', whereArgs: [setting]);
    await txn.rawDelete('''DELETE FROM settings
      WHERE key IN ('moe_shadow_last_message_id','moe_shadow_last_observed_at','moe_shadow_last_primary')
      AND EXISTS (SELECT 1 FROM settings WHERE key = 'moe_shadow_last_message_id' AND value = ?)''', [id]);
  }

  static Future<bool> _verifiedFirstEvent(DatabaseExecutor txn,
      Map<String, Object?> event, MoeStateSnapshot current) async {
    if ((await txn.query('moe_events', columns: ['idempotency_key'], limit: 2)).length != 1) {
      return false;
    }
    try {
      final at = DateTime.fromMillisecondsSinceEpoch(event['occurred_at'] as int);
      final pulses = jsonDecode(event['pulses_json'] as String) as Map;
      final original = MoeObservedEvent(
        idempotencyKey: event['idempotency_key'] as String,
        sourceType: event['source_type'] as String,
        causeTag: event['cause_tag'] as String,
        occurredAt: at,
        axisPulses: {
          for (final entry in pulses.entries)
            moeAxisFromKey(entry.key as String)!: (entry.value as num).toDouble(),
        },
        contextTags: (jsonDecode(event['context_tags_json'] as String) as List).cast<String>().toSet(),
      );
      final replayed = const MoeDynamicsPolicy().advance(
        previous: MoeStateSnapshot.initial(now: at),
        input: MoeInputSnapshot(capturedAt: at, event: original), now: at,
      );
      return jsonEncode(_dynamics(replayed)) == jsonEncode(_dynamics(current));
    } catch (_) {
      return false;
    }
  }
}
