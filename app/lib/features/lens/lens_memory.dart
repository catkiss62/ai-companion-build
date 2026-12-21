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
          .take(2).map((m) => LensSession._excerpt(m.content, MemoryRetrievalPolicy.tokensFor(question), 140)).toList();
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

  // Consume the complete verb. A leftover 来 must never become a topic
  // filter and erase an unrelated observation such as “风筝飞起来了”.
  static final _omit = RegExp(
    r'(?:别|不要|不用|不需要|不想让你)(?:再|帮我|给我)?'
    r'(?:记(?:住|下(?:来)?|录|入)?|存(?:下(?:来)?|进|入|档)?|保存)'
    r'|不(?:保存|存(?:下(?:来)?|进|入|档)?|记录|记下(?:来)?)|(?:不|别)留(?:作)?记忆',
  );
  // A short “不记” needs a segment pointer, not a recall question (“记不记得”).
  static final _shortOmit = RegExp(r'(?<!记)不记(?=[了吧哦哈啊吗么]?\s*(?:[，。！？、,.!?；;]|$))');
  static final _pointer = RegExp(r'刚才|刚刚|上(?:一|个)[段个幕次]?|前面那|[这那](?:一)?(?:[段幕次个帧]|画面)');
  static final _framePointer = RegExp(r'^(?:[这那上](?:一)?)?(?:帧|画面)$');
  static final _separators = RegExp(r'[，。！？、,.!?；;]');
  final _excludedSubjects = <String>{};
  final _blocked = Expando<bool>();
  LensTurn? _lastObserved;
  LensTurn? _lastVisible;
  bool hasExclusions = false;
  final _recallSources = Expando<List<LensTurn>>();
  void linkRecall(LensTurn turn, List<LensTurn> sources) {
    _recallSources[turn] = sources.where((t) => !identical(t, turn)).toList();
  }

  bool allowsHistory(LensTurn turn) {
    if (!hasExclusions) return true;
    final pending = [turn], visited = <LensTurn>{};
    while (pending.isNotEmpty) {
      final current = pending.removeLast();
      if (!visited.add(current)) continue;
      if (_blocked[current] == true ||
          _excludedSubjects.any(current.history.values.join(' ').contains)) return false;
      pending.addAll(_recallSources[current] ?? const <LensTurn>[]);
    }
    return true;
  }

  bool applyExclusion(String question) {
    final match = _omit.firstMatch(question) ??
        (_pointer.hasMatch(question) ? _shortOmit.firstMatch(question) : null);
    // “不要把门牌号记下来” puts the subject between the two halves.
    final objectFirst = RegExp(r'(?:别|不要|不用|不需要)把([^，。！？,!?]{1,32}?)(?:记住|记下|记录|保存|存下)').firstMatch(question);
    if (match == null && objectFirst == null) return false;
    String subject;
    if (objectFirst != null) {
      subject = objectFirst[1]!;
    } else {
      final after = question.substring(match!.end).split(_separators).first.trim();
      final before = question.substring(0, match.start).trim()
          .replaceFirst(RegExp(r'[，,：:\s]+$'), '').split(_separators).last.trim();
      subject = after.replaceFirst(RegExp(r'^(?:下来|起来|一下|着|了)'), '');
      subject = subject.replaceFirst(RegExp(r'^(?:到|进|入|在)?(?:长期)?记忆(?:库|里|中)?(?:去|面)?[了吧哦啊]?$'), '');
      if (subject.isEmpty || RegExp(r'^[了哦吧哈啊吗么]$').hasMatch(subject)) {
        subject = before.replaceFirst(RegExp(r'(?:就|先|也|请|可以|能不能)$'), '');
      }
    }
    subject = subject.trim().replaceFirst(RegExp(r'^(?:(?:刚才|刚刚|之前|前面)(?:的)?|[这那上](?:个|段|一段|一幕|一次|一个)|把)+'), '').trim();
    hasExclusions = true;
    final frame = _framePointer.hasMatch(subject);
    if (_pointer.hasMatch(question) && (subject.isEmpty || frame)) {
      // The page applies this before I/O and remember applies it again.
      // Keep the pointer stable even after removing the save candidate.
      final target = frame ? _lastObserved : (_lastVisible ?? _lastObserved);
      if (target != null) _blocked[target] = true;
    } else if (subject.isNotEmpty && subject.length <= 32) {
      _excludedSubjects.add(subject);
    }
    _moments.removeWhere((m) => !allowsHistory(m.turn));
    final last = _lastInteraction;
    if (last != null && !allowsHistory(last.turn)) _lastInteraction = null;
    return true;
  }

  void remember(LensTurn turn) {
    final excluded = applyExclusion(turn.question);
    final moment = (index: _sequence++, at: DateTime.now(), turn: turn);
    _lastObserved = turn;
    final spoken = turn.reply.isNotEmpty || turn.question.isNotEmpty;
    if (spoken) _lastVisible = turn;
    if (excluded || !allowsHistory(turn)) {
      _blocked[turn] = true;
      return;
    }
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
