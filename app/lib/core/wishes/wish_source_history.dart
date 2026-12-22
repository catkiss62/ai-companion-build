import 'package:sqflite/sqflite.dart';
import 'companion_wish.dart';

/// Bounded, local undo records for accepted wish judgements. Each judgement
/// owns its own sources. The running evidenceIds list also includes earlier,
/// independent observations, so treating the whole list as one basis is unsafe.
abstract final class WishSourceHistory {
  static CompanionWish bind(CompanionWish before, CompanionWish after,
      Iterable<WishEvidence> accepted) {
    final refs = [
      for (final e in accepted)
        if (e.messageId != null && e.messageRevision != null)
          {'id': e.messageId, 'revision': e.messageRevision, 'key': e.id},
    ];
    // Standalone game/lens receipts supersede earlier chat judgements.
    if (refs.isEmpty) return after.copyWith(sourceHistory: const []);
    if (before.progress == after.progress && before.state == after.state &&
        before.sourceHistory.isNotEmpty) {
      final previous = _refs(before.sourceHistory.first).toList();
      if (previous.length == refs.length && refs.every((r) => previous.any((p) =>
          p['key'] == r['key'] && p['revision'] == r['revision']))) return after;
    }
    final history = <Map<String, dynamic>>[
      {
        'refs': refs,
        'before': {
          'state': before.state,
          'progress': before.progress,
          'last_evidence_at': before.lastEvidenceAt?.millisecondsSinceEpoch,
          'auto_paused_at': before.autoPausedAt?.millisecondsSinceEpoch,
        },
      },
      ...before.sourceHistory.take(7),
    ];
    if (before.sourceHistory.length >= 8) {
      // No untracked progress may reappear when the oldest frame ages out.
      history.last = {...history.last, 'before': {'progress': '', 'last_evidence_at': null}};
    }
    return after.copyWith(sourceHistory: history);
  }

  static Iterable<Map> _refs(Map item) => item['refs'] is List
      ? (item['refs'] as List).whereType<Map>() : const [];

  static Future<bool> reconcile(DatabaseExecutor tx, List<CompanionWish> wishes,
      {String? revoked, int? revision}) async {
    final live = <String, int>{};
    if (revoked == null) {
      final ids = {
        for (final w in wishes)
          for (final frame in w.sourceHistory)
            for (final ref in _refs(frame))
              if (ref['id'] is String) ref['id'] as String,
      }.toList();
      for (var i = 0; i < ids.length; i += 400) {
        final chunk = ids.skip(i).take(400).toList();
        final rows = await tx.query('messages', columns: ['id', 'source_revision'],
            where: 'id IN (${List.filled(chunk.length, '?').join(',')})',
            whereArgs: chunk);
        for (final row in rows) {
          live[row['id'] as String] = (row['source_revision'] as num?)?.toInt() ?? 0;
        }
      }
    }
    bool stale(Map ref) => revoked == null
        ? !live.containsKey(ref['id']) || live[ref['id']] != ref['revision']
        : ref['id'] == revoked && ref['revision'] == revision;
    var changed = false;
    var active = wishes.where((w) => w.active).length;
    for (var i = 0; i < wishes.length; i++) {
      final w = wishes[i];
      final dropped = <String>{};
      final kept = <Map<String, dynamic>>[];
      Map? restore;
      // Splice out an invalid older judgement without undoing a later,
      // independently supported one. Its own undo must skip the removed text.
      for (final frame in w.sourceHistory.reversed) {
        final bad = _refs(frame).where(stale);
        if (bad.isNotEmpty) {
          dropped.addAll(bad.map((r) => r['key']).whereType<String>());
          restore ??= frame['before'] is Map ? frame['before'] as Map : const {};
        } else {
          kept.add(restore == null ? frame : {...frame, 'before': restore});
          restore = null;
        }
      }
      final protected = {
        for (final frame in kept)
          for (final ref in _refs(frame)) ref['key'],
      };
      bool removed(String key) => !protected.contains(key) && (dropped.contains(key) ||
          revoked != null && (key == 'chat:$revoked' || key.startsWith('photo:$revoked:')));
      final notes = w.notes.where((n) => !n.ids.any(removed)).toList();
      final ids = w.evidenceIds.where((id) => !removed(id)).toList();
      if (kept.length == w.sourceHistory.length && notes.length == w.notes.length &&
          ids.length == w.evidenceIds.length) continue;
      // Pre-upgrade saves have no revision record. Only act on a known
      // withdrawal of the latest basis, never on an unrelated earlier turn.
      if (w.sourceHistory.isEmpty && w.evidenceIds.isNotEmpty && removed(w.evidenceIds.last)) {
        restore = const {};
      }
      var next = w.copyWith(sourceHistory: kept.reversed.toList(), notes: notes,
          evidenceIds: ids, evidenceQuote: w.evidenceIds.isNotEmpty && removed(w.evidenceIds.last)
              ? '' : w.evidenceQuote);
      if (restore != null) {
        // A withdrawal never cancels an explicit stop, local hold or archive.
        var state = w.state;
        if (!w.manualHold && (state == 'completed' || state == 'satisfied')) {
          state = const {'paused', 'expired'}.contains(restore['state'])
              ? restore['state'] as String : active < 4 ? 'active' : 'paused';
          if (state == 'active') active++;
        }
        next = CompanionWish.fromJson({
          ...next.forStorage(),
          'state': state,
          'progress': restore['progress'] is String ? restore['progress'] : '',
          'last_evidence_at': restore['last_evidence_at'],
          if (state != w.state) 'auto_paused_at': restore['auto_paused_at'],
          'evidence_quote': '',
        });
      }
      wishes[i] = next;
      changed = true;
    }
    return changed;
  }
}
