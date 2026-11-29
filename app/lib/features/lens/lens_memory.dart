part of 'lens_session.dart';

/// This object lives only for the current route. A camera capture never writes
/// a message, attachment or memory. Only an explicit exit choice calls save.
class LensMemory {
  final sessionId = const Uuid().v4();
  final openedAt = DateTime.now();
  Future<BrainWorkFence?>? _owner;
  bool _openingRead = false;
  String _entryTopic = '';
  Future<String>? _identity;

  Future<String> identity(AppDatabase db) async {
    try {
      return await (_identity ??= _readIdentity(db));
    } catch (_) {
      _identity = null;
      rethrow;
    }
  }

  Future<String> _readIdentity(AppDatabase db) async {
    const keys = {'01_core', '01_relationship', '03_personality_seed', '03_behavior'};
    if (await db.getSetting('rule_layers_enabled') != '0') {
      final layers = await db.listRuleLayers();
      final identity = layers.where((layer) =>
          keys.contains(layer.key) && (layer.enabled || layer.locked))
          .map((layer) => layer.content.trim()).where((text) => text.isNotEmpty).join('\n');
      if (identity.isNotEmpty) return identity;
    }
    return '你是用户的 AI 伴侣小鲸鱼。';
  }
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
    final background = <String, Object?>{};
    String entryTopic = _entryTopic;
    if (!_openingRead) {
      final recent = await db.readSourceSnapshot(workFence: fence, read: (txn) async {
        final reset = int.tryParse(fence.expectedSettings['conversation_context_reset_at'] ?? '') ?? 0;
        final since = openedAt.subtract(const Duration(hours: 24)).millisecondsSinceEpoch;
        final rows = await ConversationSourceStore.recentMaterials(txn, limit: 12,
          notBefore: DateTime.fromMillisecondsSinceEpoch(reset > since ? reset : since), notAfter: openedAt);
        return rows.where((row) => row.source.mayGrow && row.message.content.trim().isNotEmpty)
            .toList().reversed.take(4).toList().reversed.map((row) => {
              '说话者': row.message.isUser ? '用户' : '小鲸鱼',
              '原话': _short(row.message.content.trim(), 100),
            }).toList();
      });
      if (recent == null) throw const BrainWorkInvalidated();
      if (recent.isNotEmpty) background['入场前普通聊天（背景）'] = recent;
      entryTopic = recent.where((row) => row['说话者'] == '用户').lastOrNull?['原话'] ?? '';
    } else if (_sequence < 3 && entryTopic.isNotEmpty &&
        DateTime.now().difference(openedAt) < const Duration(minutes: 3)) {
      background['入场前用户提过'] = entryTopic;
    }
    if (question.isNotEmpty) {
      final memories = await db.relevantMemories(question, limit: 3, recordRecall: false, promptAdmission: true);
      final facts = memories.where((m) => !m.tags.contains('特殊风格体验'))
          .take(2).map((m) => _short(m.content, 140)).toList();
      if (facts.isNotEmpty) background['相关旧记忆（过去发生）'] = facts;

      final learning = PersonalityLearningPromptPolicy.select(
        candidates: await db.establishedPersonalityLearningCandidates(), query: question,
        allowAmbient: false,
      );
      if (!learning.isEmpty) background['相关相处倾向（仅供参考）'] =
          learning.candidates.map((c) => _short(c.proposition, 120)).toList();
    }
    if (!await fence.matches(await db.database)) throw const BrainWorkInvalidated();
    _openingRead = true;
    _entryTopic = entryTopic;
    return background;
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
