part of 'lens_session.dart';

/// This object lives only for the current route. A camera capture never writes
/// a message, attachment or memory. Only an explicit exit choice calls save.
class LensMemory {
  final sessionId = const Uuid().v4();
  final openedAt = DateTime.now();
  Future<BrainWorkFence?>? _owner;
  bool _openingRecallDone = false;
  final _moments = <({int index, DateTime at, LensTurn turn})>[];
  int _sequence = 0;
  ({int index, DateTime at, LensTurn turn})? _lastInteraction;

  Future<BrainWorkFence?> bind(AppDatabase db) => _owner ??= _captureOwner(db);
  Future<BrainWorkFence?> _captureOwner(AppDatabase db) async {
    try {
      return await db.captureBrainWorkFence(settingKeys: const [
        'conversation_context_reset_at', 'conversation_context_reset_count',
      ]);
    } catch (_) {
      return null;
    }
  }

  static String _short(String text, int n) =>
      text.runes.length <= n ? text : '${String.fromCharCodes(text.runes.take(n))}…';

  Future<Map<String,Object?>> background(AppDatabase db, String question) async {
    final fence = await bind(db);
    if (fence == null) return {};
    final recent = await db.readSourceSnapshot(workFence: fence, read: (txn) async {
      final now = DateTime.now();
      final reset = int.tryParse(fence.expectedSettings['conversation_context_reset_at'] ?? '') ?? 0;
      final since = now.subtract(const Duration(hours: 24)).millisecondsSinceEpoch;
      final rows = await ConversationSourceStore.recentMaterials(txn, limit: 12,
        notBefore: DateTime.fromMillisecondsSinceEpoch(reset > since ? reset : since), notAfter: now);
      final qualified = rows.where((row) => row.source.mayGrow &&
          row.message.content.trim().isNotEmpty).toList();
      return qualified.reversed.take(6).toList().reversed.map((row) => {
        '说话者': row.message.isUser ? '用户' : '小鲸鱼',
        '时间': row.message.createdAt.toLocal().toIso8601String(),
        '原话': _short(row.message.content.trim(), 180),
      }).toList();
    });
    if (recent == null) throw const BrainWorkInvalidated();
    final topic = question.isNotEmpty ? question : _openingRecallDone ? '' :
        (recent.where((row) => row['说话者'] == '用户').lastOrNull?['原话'] ?? '');
    final memories = topic.trim().isEmpty ? <String>[] :
        (await db.relevantMemories(topic, limit: 3, recordRecall: false, promptAdmission: true))
            .take(3).map((m) => _short(m.content,220)).toList();
    if (!await fence.matches(await db.database)) throw const BrainWorkInvalidated();
    _openingRecallDone = true;
    return {
      if(recent.isNotEmpty) '进入镜头前后的普通聊天（背景）': recent,
      if(memories.isNotEmpty) '相关旧记忆（过去发生）': memories,
    };
  }

  void remember(LensTurn turn) {
    final moment = (index: _sequence++, at: DateTime.now(), turn: turn);
    final spoken = turn.reply.isNotEmpty || turn.question.isNotEmpty;
    if (spoken) _lastInteraction = moment;
    if (turn.keep || (turn.question.isNotEmpty && RegExp(r'记住|记一下|别忘').hasMatch(turn.question))) {
      _moments.add(moment);
    }
  }

  bool get hasMaterial => _moments.isNotEmpty || _lastInteraction != null;

  Future<void> save(AppDatabase db, {required bool travel}) async {
    if (!hasMaterial) return;
    final fence = await bind(db);
    if (fence == null) throw const BrainWorkInvalidated();
    final material = _moments.isEmpty ? [_lastInteraction!] : _moments.toList();
    final handle = await db.database;
    await handle.transaction((txn) async {
      if (!await fence.matches(txn)) throw const BrainWorkInvalidated();
      for (final moment in material) {
        final sourceKey = 'lens:$sessionId:${moment.index}';
        final prior = await txn.query('memory_items',columns: ['id'],
          where:'source = ? AND subject_key = ?',whereArgs:['lens',sourceKey],limit:1);
        if (prior.isNotEmpty) continue;
        final t = moment.turn;
        final content = [
          '手机镜头里，小鲸鱼当时辨认到：${_short(t.observation,220)}',
          if(t.question.isNotEmpty) '用户说「${_short(t.question,160)}」',
          if(t.reply.isNotEmpty) '小鲸鱼说「${_short(t.reply,160)}」',
        ].join('\n');
        final saved = await db.insertMemory(kind:'shared_experience', semanticType:'shared_experience',
          content:content, importance:.68, confidence:.85, source:'lens', tags:['镜头',travel?'随行':'观察'],
          actorKey:'shared', temporalScope:'event', subjectKey:sourceKey,
          evidenceMode:'append', isolateSourceIdentity:true, sourceObservedAt:moment.at,
          sourceContextJson:jsonEncode({'source':'lens','session_id':sessionId,
            'mode':travel?'travel':'observe','opened_at':openedAt.toIso8601String(),
            'observed_at':moment.at.toIso8601String(),...t.history}),transaction:txn);
        if (!saved) throw StateError('镜头记忆未写入');
      }
    });
  }
}
