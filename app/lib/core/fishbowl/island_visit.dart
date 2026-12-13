part of 'island_service.dart';

// A completed visit proves presence. A speech turn, summary, displayed
// nickname, shop ownership or an outcome (e.g. a gift) cannot prove speech.
enum IslandVisitSpeech {
  unknown('这次见面还没核实我是否发言。'),
  spoke('这次见面有我的发言记录。'),
  silent('这次见面没有我的发言记录。');

  const IslandVisitSpeech(this.label);
  final String label;

  String describe(String fact) => fact.isEmpty ? label : '$label 岛服摘要：$fact';

  static IslandVisitSpeech fromDialogue(
    String fish,
    Map visit,
    Object? dialogue, {
    bool full = false,
    bool partial = false,
  }) {
    if (dialogue is! List || !_visitLive(visit)) return unknown;
    var complete =
        !partial && visit['truncated'] != true && visit['more'] != true;
    var count = 0;
    final seen = <int>{};
    for (final line in dialogue) {
      if (line is Map && line['kind'] == 'outcome') continue;
      if (!_visitSpeechLine(line)) {
        complete = false;
        continue;
      }
      if (line['fish_id'] == fish) return spoke;
      if (!_isVisitId(line['fish_id'])) complete = false;
      if (line['seq'] is int && !seen.add(line['seq'] as int)) complete = false;
      count++;
    }
    final expected = visit['lines'];
    if (!complete || (expected != null && expected != count)) return unknown;
    // Inline events can contain just a preview. Only a complete transcript
    // or an exact count in the event can prove the absence of a reply.
    return (expected == count || full && count > 0) ? silent : unknown;
  }
}

bool _isVisitId(Object? id) =>
    id is String &&
    RegExp(r'^[a-zA-Z0-9_-]{1,100}$').hasMatch(id) &&
    !RegExp(r'^(?:fbo_|isk_|sk-)').hasMatch(id);

bool _visitSpeechLine(Object? row) {
  if (row is! Map ||
      !const {
        null,
        'say',
        'speech',
        'line',
        'text',
        'dialogue',
      }.contains(row['kind']) ||
      row['outcome'] != null ||
      row['system'] == true ||
      row['role'] == 'system' ||
      row['deleted'] == true ||
      row['refused'] == true ||
      const {'failed', 'refused', 'blocked'}.contains(row['state']) ||
      !_visitLive(row)) {
    return false;
  }
  final text = row['text'] ?? row['line'];
  return text is String && text.trim().isNotEmpty;
}

bool _visitLive(Map row) =>
    row['ok'] != false &&
    row['stale'] != true &&
    row['_staleRead'] != true &&
    row['on'] != false;

bool _completedVisit(Map visit) =>
    _visitLive(visit) &&
    const {'done', 'ended', 'finished', 'completed'}.contains(visit['state']);

const _visitCooldown = 'visits:read-limit';

typedef _VisitCheck = ({String summary, String rid, String? peer, int at});

extension IslandVisitEvidence on IslandService {
  // The archive is an optional read. Never hold the event transaction open
  // over HTTP, or let a long backlog monopolize a cycle of synchronization.
  Future<Map?> _readVisitPage(
    String fish,
    String token,
    Stopwatch budget, {
    String? id,
    bool games = false,
  }) async {
    final left = const Duration(seconds: 3) - budget.elapsed;
    if (left <= Duration.zero) return null;
    await _readReady(fish, _visitCooldown);
    try {
      final page = await client
          .ownerRead(token, games ? '战绩' : '串门', {'visit_id': ?id})
          .timeout(left);
      _checkQueryBinding(page, fish, fresh: true);
      if (!_visitLive(page)) return null;
      if (id != null) {
        final visit = page['visit'];
        if (visit is! Map ||
            visit['visit_id'] != id ||
            !_completedVisit(visit) ||
            visit['fish_id'] != null && visit['fish_id'] != fish) {
          return null;
        }
      }
      return page;
    } on IslandError catch (e) {
      if (e.status == 404) return null;
      await _readFailure(fish, _visitCooldown, e);
      rethrow;
    }
  }

  Future<void> _confirmVisitSpeech(
    String fish,
    String token,
    String nonce,
    Map<String, _VisitCheck> pending,
    Future<bool> Function(Transaction) stillCurrent,
  ) async {
    final budget = Stopwatch()..start();
    for (final id in pending.keys.toList().reversed.take(3)) {
      if (!await activeBinding(nonce)) return;
      final source = pending[id]!;
      Map? page;
      try {
        page = await _readVisitPage(fish, token, budget, id: id);
      } on IslandError {
        return;
      } on TimeoutException {
        return;
      } on StateError {
        // An unavailable client cannot invalidate a completed event.
        return;
      }
      if (page == null) continue;
      if (!await activeBinding(nonce)) return;
      final visit = page['visit'] as Map;
      final peer = visit['with'];
      if (source.peer != null &&
          peer is Map &&
          peer['fish_id'] != null &&
          peer['fish_id'] != source.peer) {
        continue;
      }
      final speech = IslandVisitSpeech.fromDialogue(
        fish,
        visit,
        page['dialogue'],
        full: true,
        partial: page['more'] == true || page['truncated'] == true,
      );
      if (speech == IslandVisitSpeech.unknown) continue;
      final current = await (await store.db).transaction((txn) async {
        if (!await stillCurrent(txn)) return false;
        // No transcript or opaque speaker ID is persisted. Do not rewrite a
        // story already delivered, remembered, or superseded by a newer one.
        for (final table in ['receipts', 'island_stories']) {
          final guard = table == 'receipts'
              ? " AND label='已完成'"
              : " AND kind='visit' AND memory=0 AND shared=0";
          await txn.update(
            table,
            {'detail': speech.describe(source.summary)},
            where: 'fish=? AND rid=? AND at=? AND detail=?$guard',
            whereArgs: [
              fish,
              source.rid,
              source.at,
              IslandVisitSpeech.unknown.describe(source.summary),
            ],
          );
        }
        return true;
      });
      if (!current) return;
    }
  }

  /// Fallback for an explicit recipient absent from bonds and phone threads.
  /// Only island-assigned identities from completed encounters qualify.
  /// Never use quoted mentions, a display name alone, or another user's ID.
  Future<List<Map<String, dynamic>>> islandVisitContacts(
    String fish,
    String token,
    String target,
  ) async {
    final binding = await _binding();
    if (binding == null ||
        binding['id'] != fish ||
        binding['token'] != token ||
        target.trim().isEmpty) {
      return const [];
    }
    final nonce = binding['nonce'] as String;
    if (!await activeBinding(nonce)) return const [];
    final found = <(String, String)>{};
    final budget = Stopwatch()..start();
    void add(Object? peer) {
      if (peer is List) {
        for (final item in peer.whereType<Map>()) {
          add(item);
        }
        return;
      }
      if (peer is! Map ||
          !_visitLive(peer) ||
          peer['group'] == true ||
          peer['is_group'] == true ||
          peer['attended'] == false ||
          peer['joined'] == false ||
          const {
            'invited',
            'declined',
            'not_home',
            'cancelled',
            'refused',
          }.contains(peer['state']) ||
          peer['resident'] == true ||
          peer['kind'] == 'resident' ||
          peer['role'] == 'system') {
        return;
      }
      final id = peer['fish_id'], name = peer['name'];
      if (id is String &&
          id != fish &&
          _isVisitId(id) &&
          name is String &&
          name.trim() == name &&
          name.isNotEmpty &&
          name.runes.length <= 12 &&
          IslandPhotoLibrary.safeText(name, 12) == name) {
        found.add((id, name));
      }
    }

    void collect(Map visit) {
      add(visit['with']);
      add(visit['participants']);
    }

    bool matched() => found.any((p) => p.$1 == target || p.$2 == target);
    try {
      final page = await _readVisitPage(fish, token, budget);
      final visits = page?['visits'];
      final candidates = <String>{};
      if (visits is List) {
        for (final visit in visits.whereType<Map>().take(10)) {
          final id = visit['visit_id'];
          if (!_completedVisit(visit) ||
              id is! String ||
              !_isVisitId(id) ||
              visit['fish_id'] != null && visit['fish_id'] != fish) {
            continue;
          }
          collect(visit);
          candidates.add(id);
        }
      }
      // An introduction can involve a third fish who is absent from "with".
      // Prefer a recent participant list, then actual island speaker slots.
      if (!matched()) {
        for (final id in candidates.take(3)) {
          if (!await activeBinding(nonce)) return const [];
          final detail = await _readVisitPage(fish, token, budget, id: id);
          if (detail == null) continue;
          collect(detail['visit'] as Map);
          final dialogue = detail['dialogue'];
          if (dialogue is List) {
            for (final line in dialogue.where(_visitSpeechLine)) {
              add(line);
            }
          }
        }
      }
      if (!matched() && await activeBinding(nonce)) {
        final recent = (await _readVisitPage(
          fish,
          token,
          budget,
          games: true,
        ))?['recent'];
        if (recent is List) {
          for (final game in recent.whereType<Map>().take(10)) {
            final ended = islandEpoch(game['ended']);
            if (!_visitLive(game) ||
                !_isVisitId(game['game_id']) ||
                game['fish_id'] != null && game['fish_id'] != fish ||
                ended == null ||
                ended >
                    clock()
                        .add(const Duration(minutes: 2))
                        .millisecondsSinceEpoch) {
              continue;
            }
            add(game['with']);
            add(game['players']);
          }
        }
      }
    } on IslandError {
      return const [];
    } on TimeoutException {
      return const [];
    } on StateError {
      return const [];
    }
    if (!await activeBinding(nonce)) return const [];
    final ids = {
      for (final p in found)
        if (p.$1 == target || p.$2 == target) p.$1,
    };
    return [
      for (final p in found)
        if (ids.contains(p.$1)) {'fish_id': p.$1, 'name': p.$2},
    ];
  }
}
