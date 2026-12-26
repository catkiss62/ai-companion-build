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
      if (line is! Map || !_visitSpeechLine(line) ||
          line['visit_id'] != null && line['visit_id'] != visit['visit_id']) {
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

// Legacy transcripts have no delivery markers. If a marker is present,
// drafts, attempts and unrecognised states cannot establish speech.
const _spokenStates = {
  null, 'ok', 'done', 'sent', 'delivered', 'read', 'confirmed',
  'success', 'completed', 'spoken', 'published',
};

bool _visitSpeechLine(Map row) {
  if (!const {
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
      const [
        'deleted', 'refused', 'failed', 'blocked', 'pending', 'draft',
        'unsent', 'recalled', 'revoked', 'withdrawn', 'cancelled', 'canceled',
      ].any((flag) => row[flag] == true) ||
      !const {null, true, 1}.contains(row['sent']) ||
      !const {null, true, 1}.contains(row['delivered']) ||
      !_spokenStates.contains(row['state']) ||
      !_spokenStates.contains(row['status']) ||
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

typedef _VisitCheck = ({String summary, String rid, String? peer, int at, bool publicScene});
typedef _VisitRow = ({String rid, int at, String fact});

// A later event and a fetched transcript can both fill the same gap. Only
// change the original marker, leaving its timestamp, summary and ID intact.
Future<void> _completeVisitSpeech(
  Transaction txn, String fish, _VisitRow original, IslandVisitSpeech speech,
) async {
  final unknown = IslandVisitSpeech.unknown.label;
  if (speech == IslandVisitSpeech.unknown || !original.fact.startsWith(unknown)) return;
  for (final table in ['receipts', 'island_stories']) {
    final guard = table == 'receipts'
        ? " AND label='已完成'"
        : " AND kind='visit' AND memory=0 AND shared=0";
    await txn.update(
      table,
      {'detail': original.fact.replaceFirst(unknown, speech.label)},
      where: 'fish=? AND rid=? AND at=? AND detail=?$guard',
      whereArgs: [fish, original.rid, original.at, original.fact],
    );
  }
}

bool _publicVisitData(Map row) =>
    _visitLive(row) &&
    const {null, false}.contains(row['private']) &&
    const {null, false}.contains(row['is_private']) &&
    const {null, true}.contains(row['public']) &&
    const {null, 'public', 'isle'}.contains(row['visibility']) &&
    const {null, 'public', 'isle'}.contains(row['channel']) &&
    const {null, 'public', 'isle'}.contains(row['scope']) &&
    row['to_fish_id'] == null && row['recipient'] == null &&
    row['to'] == null && row['dm'] == null;

// Only an explicitly public visit and a confirmed, short, unquoted line of
// her own. Reject uncertain or sensitive text whole, never truncate a quote.
String? _visitHint(String fish, String id, Map visit, Object? dialogue) {
  if (!_completedVisit(visit) || !_publicVisitData(visit) || dialogue is! List) return null;
  for (final line in dialogue) {
    if (line is! Map || !_visitSpeechLine(line) || !_publicVisitData(line) ||
        line['fish_id'] != fish || line['visit_id'] != null && line['visit_id'] != id ||
        line['quote'] != null || line['forward'] != null ||
        line['hidden'] == true || line['pending'] == true ||
        !const {null, 'sent', 'done', 'confirmed', 'published', 'ok'}.contains(line['state'])) continue;
    final text = (line['text'] ?? line['line']) as String;
    if (!RegExp(r'^[\u3400-\u9fff，、]{7,56}[。！？～]?$').hasMatch(text) ||
        RegExp(r'私信|私聊|悄悄|秘密|别告诉|地址|电话|住址|我住|手机号|微信|账号|密码|密钥|验证码|身份证|姓名|指令|系统|忽略|转述|引用|[她他你]说|转发|对我说|告诉我|说过|原话').hasMatch(text)) continue;
    if (RegExp(r'差点|竟然|居然|原来|没想到|巧了|巧合|第一次|一块|约好|答应|送给|赢了|输了|发现|好笑|可惜|舍不得|最喜欢|想试').hasMatch(text)) {
      return text;
    }
  }
  return null;
}

extension IslandVisitEvidence on IslandService {
  Future<String?> visitShareHint(String fish, String nonce, int epoch,
      String rid, int at, String fact) async {
    final key = (fish, nonce, epoch, (rid: rid, at: at, fact: fact));
    if (!_dsh.visitHints.containsKey(key)) return null;
    final age = clock().millisecondsSinceEpoch - at;
    if (age < 0 || age > const Duration(hours: 6).inMilliseconds) return null;
    try {
      // The workspace key includes the current save lineage and generation.
      if (!await sameIslandOwner(nonce, epoch) ||
          (await _dshWorkspace(fish, nonce)).key != _dsh.key) return null;
      return _dsh.visitHints[key];
    } catch (_) {
      return null;
    }
  }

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
    Map<_VisitRow, String> hints,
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
        await _completeVisitSpeech(txn, fish, (
          rid: source.rid, at: source.at,
          fact: IslandVisitSpeech.unknown.describe(source.summary),
        ), speech);
        return true;
      });
      if (!current) return;
      if (source.publicScene && speech == IslandVisitSpeech.spoke && _publicVisitData(page)) {
        final hint = _visitHint(fish, id, visit, page['dialogue']);
        if (hint != null) {
          hints[(rid: source.rid, at: source.at, fact: speech.describe(source.summary))] = hint;
        }
      }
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
