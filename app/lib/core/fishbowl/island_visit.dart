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
    required String id,
  }) async {
    final left = const Duration(seconds: 3) - budget.elapsed;
    if (left <= Duration.zero) return null;
    await _readReady(fish, _visitCooldown);
    try {
      final page = await client.visitTranscript(token, id).timeout(left);
      _checkQueryBinding(page, fish, fresh: true);
      if (!_visitLive(page)) return null;
      {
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
}

void _checkQueryBinding(Map data, String fish, {bool fresh = false}) {
  if (data['fish_id'] != null && data['fish_id'] != fish) {
    throw const IslandError('岛服鱼号已变化，请核对绑定。');
  }
  if (fresh && data['_staleRead'] == true) {
    throw const IslandError('刚才读到的是缓存，暂时无法核实操作对象。');
  }
}
