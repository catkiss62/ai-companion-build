import 'valley_memory_origin.dart';
import '../models/memory_item.dart';

class MemoryLifecycleProfile {
  const MemoryLifecycleProfile({
    required this.factState,
    required this.attentionState,
    required this.recallPolicy,
    required this.spontaneousSalience,
    required this.source,
  });

  final String factState;
  final String attentionState;
  final String recallPolicy;
  final double spontaneousSalience;
  final String source;
}

/// Only the first two states can settle a fact. "Not finished yet" keeps a
/// follow-up open without claiming the user chose to postpone it.
enum LifecycleSignal { completed, cancelled, unfinished, deferred, uncertain, none }

/// Keeps durable truth, current attention and permission to speak separate.
///
/// The model may propose a profile for new evidence, but these local enums and
/// conservative fallbacks remain authoritative. In particular, a stale
/// `ongoing` memory is never enough to manufacture a follow-up; only a live
/// unfinished thread grants that lane.
class MemoryLifecyclePolicy {
  const MemoryLifecyclePolicy._();

  static const factStates = <String>{
    'stable',
    'ongoing',
    'completed',
    'cancelled',
    'unknown',
  };
  static const attentionStates = <String>{
    'active',
    'snoozed',
    'closed',
  };
  static const recallPolicies = <String>{
    'contextual',
    'reminiscence',
    'identity',
    'followup',
  };

  static final _clauses = RegExp(r'[，,。！!；;\n]+');
  static final _question = RegExp(
    r'[?？]|什么时候|什么时间|几点|多久|有没有|能不能|可不可以|要不要|是否|是不是|怎么|为何|为什么|'
    r'吗|么$|(?:做完|做好|完成|改好|弄完|搞定|取消|放弃)(?:了)?(?:没|没有|呢)$',
  );
  static final _reported = RegExp(
    r'[“”「」『』‘’">]|群友|网友|别人|听说|据说|转述|引用|转发|'
    r'(?:室友|同事|朋友|家人|同学|老板|同桌|我[爸妈哥姐弟妹])(?!一起)|'
    r'^(?:他|她|小鲸鱼)(?!的|交代的|让我|要求的|提到的)|(?:他|她|你)(?:刚才|刚刚|之前)?(?:说|表示|提到)|'
    r'^你.{0,20}(?:看完|追完|刷完|弃剧|不看了)',
  );
  // “你现在信了吧” can resolve a disagreement without asserting task status.
  static final _secondPersonStatus = RegExp(r'^你(?!的|交代的|让我|要求的|提到的)');
  static final _conditional = RegExp(r'如果|假如|假设|要是|一旦|只要|除非');
  static final _possibility = RegExp(
    // A wait-for condition may end at a comma, before its consequence.
    // Keep "等了半天终于做完了" available as a real result.
    r'^(?:先)?等(?!了)|等我|等到|等你|倘若|比如|举例|要不要|能否|可能|也许',
  );
  static final _hypothetical = RegExp(
    r'打算|准备|计划要|希望|争取|预计|预定|明天|后天|下周|下星期|下个月|先帮|帮我|麻烦你|请你|请把|'
    r'想要?|快要|马上就|差点|才会|就会|还要|还得|还差|还在|正在|刚开始|才开始|只做了',
  );
  static final _negative = RegExp(r'没|未|不|别|无法|并非|无须|禁止|莫');
  static final _correction = RegExp(r'^(?:不过|但|后来|现在|改口|更正|其实)');
  static final _decline = RegExp(
    r'(?:不想|不用|别|无需|不要|不必).{0,6}(?:说|讨论|问|聊|提|提醒|催|管)|'
    r'又是这个话题|到此为止',
  );
  static final _unfinished = RegExp(
    r'(?:还没|尚未|未能|没(?:有)?)(?:能|完全|全部|彻底|来得及)?(?:做完|做好|完成|改好|弄完|搞定|收尾)|'
    r'^(?:我)?(?:还没|还没有|没做完|未完成)(?:呢|啊|呀)?$',
  );
  static final _postponed = RegExp(
    r'先放放|暂时搁置|先搁置|(?:先|暂时|今天)不(?:做|弄|去)了|(?:推迟|延期|改期)(?:了|到)|'
    r'(?:以后|之后|晚点|明天|改天|有空|等会)再(?:做|弄|说|看|聊|处理|改|写|去|办|安排|试|决定|继续|谈|联系|补|来|约|通知|告诉|答复|回|$)',
  );
  static final _statusWord = RegExp(
    r'做完|做好|完成|改好|弄完|搞定|收尾|实现|上线|可用|结束|取消|放弃|不做了|不弄了|不去了|不用再(?:做|弄|继续)',
  );
  static final _completed = RegExp(
    r'(?:做完|做好|完成|改好|弄完|搞定|收尾)(?:了|啦|咯|喽|了哟)|'
    r'(?:已|已经|早就|终于|刚刚|刚|总算|算是)(?:做完|做好|完成|改好|弄完|搞定|收尾|实现|上线|可用|结束)|'
    r'^(?:做完|做好|完成|改好|弄完|搞定|收尾)$',
  );
  static final _cancelled = RegExp(
    r'取消了|放弃了|(?:已|已经|决定|终于|刚)(?:取消|放弃)|'
    r'^(?:我|我们|用户)?(?:就|都|也)?(?:取消|放弃)$|'
    r'(?:不做了|不弄了|不去了|算了不(?:做|弄)|不用再(?:做|弄|继续)了?)$',
  );
  static final _conditionalTail = RegExp(
    r'^了?(?:之后|以后|后|以前|之前|前|的时候|时|的话|才|就|再|要|得|可以|能|算|怎么办|没有|没|也|还是)',
  );
  static final RegExp _meaningCue = RegExp(
    r'(第一次|终于|特别|重要|感动|生气|愤怒|难忘|纪念|一起|共同|惊喜|喜欢|爱好|形象|Live2D|呆毛|表情包|鲸鱼)',
    caseSensitive: false,
  );
  static final RegExp _interestCue = RegExp(
    r'(爱好|兴趣|最喜欢|喜欢.{0,8}(?:音乐|歌曲|歌手|电影|动画|漫画|游戏|书|小说|角色|动物|食物|运动|活动))',
  );

  static String compact(String value) => value
      .replaceAll(RegExp(r'''[\s，。！？、,.!?：:；;“”"'（）()【】\[\]]+'''), '')
      .trim();

  /// Keep question marks until after classifying the clause. Avoid injecting
  /// a status for either task when the user describes conflicting outcomes.
  static LifecycleSignal signal(String text) {
    final raw = text.trim();
    if (raw.isEmpty) return LifecycleSignal.none;
    final hasCue = _statusWord.hasMatch(raw) || _postponed.hasMatch(raw) ||
        _unfinished.hasMatch(raw);
    if (!hasCue) return LifecycleSignal.none;
    if (_reported.hasMatch(raw) || _secondPersonStatus.hasMatch(raw) ||
        _conditional.hasMatch(raw)) {
      return LifecycleSignal.uncertain;
    }
    LifecycleSignal? result;
    for (final part in raw.split(_clauses)) {
      final clause = part.replaceAll(RegExp(r'\s+'), '');
      if (clause.isEmpty) continue;
      final unfinished = _unfinished.hasMatch(clause);
      final postponed = _postponed.firstMatch(clause);
      if (!unfinished && postponed == null && !_statusWord.hasMatch(clause)) continue;
      LifecycleSignal next = LifecycleSignal.uncertain;
      if (!_question.hasMatch(clause) && !_decline.hasMatch(clause)) {
        final done = _completed.firstMatch(clause);
        final cancel = _cancelled.firstMatch(clause);
        final action = cancel ?? done;
        if (unfinished && !RegExp(r'不是没|没有说|不是还没').hasMatch(clause)) {
          next = LifecycleSignal.unfinished;
        } else if (postponed != null &&
            !_negative.hasMatch(clause.substring(0, postponed.start))) {
          next = LifecycleSignal.deferred;
        } else if (action != null && (cancel == null || done == null)) {
          final prefix = clause.substring(0, action.start)
              .replaceFirst(RegExp(r'^(?:不过|但是|没想到)'), '');
          final suffix = clause.substring(action.end);
          if (!_negative.hasMatch(prefix) &&
              !_possibility.hasMatch(prefix) && !_hypothetical.hasMatch(prefix) &&
              !_conditionalTail.hasMatch(suffix) &&
              !RegExp(r'(?:等|待|要|将|想|会|能|快|得|再|让|请|去|请帮忙|需要|必须|应该|可以)$').hasMatch(prefix)) {
            next = cancel != null ? LifecycleSignal.cancelled : LifecycleSignal.completed;
          }
        }
      }
      if (result != null && result != next &&
          !_correction.hasMatch(clause)) {
        return LifecycleSignal.uncertain;
      }
      result = next;
    }
    return result ?? LifecycleSignal.none;
  }

  static bool isExplicitCompletion(String text) => signal(text) == LifecycleSignal.completed;

  /// Apply to the candidate clause. A future date can be a definite change
  /// of plans and a request to stop reminders can be addressed to "you".
  static bool nonAssertion(String text) {
    final clause = text.trim();
    return _question.hasMatch(clause) || _reported.hasMatch(clause) ||
        _conditional.hasMatch(clause) || _possibility.hasMatch(clause);
  }

  // An apparent result can be withdrawn without repeating its object.
  // A different named task in the next clause has its own status.
  static bool retractsShortAnswer(String tail) {
    for (final part in tail.split(_clauses)) {
      final clause = part.trim().replaceFirst(_correction, '')
          .replaceFirst(RegExp(r'^(?:我)?还?'), '');
      if (_negative.matchAsPrefix(clause) != null) return true;
    }
    return false;
  }

  static bool isExplicitCancellation(String text) => signal(text) == LifecycleSignal.cancelled;
  static bool isExplicitDeferral(String text) => switch (signal(text)) {
    LifecycleSignal.deferred || LifecycleSignal.unfinished => true,
    _ => false,
  };

  /// A model's proposed closure cannot turn an inquiry, a refusal to keep
  /// discussing a topic or a future intention into a completed task.
  static bool blocksInferredClosure(String text) => switch (signal(text)) {
    LifecycleSignal.completed || LifecycleSignal.cancelled => false,
    LifecycleSignal.none => nonAssertion(text) ||
        _hypothetical.hasMatch(text) || _decline.hasMatch(text),
    _ => true,
  };

  static MemoryLifecycleProfile derive({
    required String kind,
    required String semanticType,
    required String temporalScope,
    required String content,
    required double importance,
    String? proposedFactState,
    String? proposedAttentionState,
    String? proposedRecallPolicy,
    double? proposedSpontaneousSalience,
    bool hasActiveThread = false,
    String source = 'local_default',
  }) {
    final normalizedFact = _factState(
      proposedFactState,
      semanticType: semanticType,
      temporalScope: temporalScope,
      content: content,
      kind: kind,
    );
    var attention = attentionStates.contains(proposedAttentionState)
        ? proposedAttentionState!
        : normalizedFact == 'ongoing'
            ? 'snoozed'
            : 'closed';
    var recall = recallPolicies.contains(proposedRecallPolicy)
        ? proposedRecallPolicy!
        : _defaultRecallPolicy(
            kind: kind,
            semanticType: semanticType,
            factState: normalizedFact,
            importance: importance,
            content: content,
          );

    // Suggested autonomous lanes are bounded by local meaning checks. A model
    // cannot turn a high-importance work item into a reminiscence merely by
    // assigning a generous score.
    if (recall == 'reminiscence' &&
        !_eligibleReminiscence(
          semanticType: semanticType,
          factState: normalizedFact,
          importance: importance,
          content: content,
        )) {
      recall = 'contextual';
    }
    if (recall == 'identity' &&
        !_eligibleIdentity(
          kind: kind,
          factState: normalizedFact,
          importance: importance,
          content: content,
        )) {
      recall = 'contextual';
    }

    // A model-written follow-up label is not authority. Only a currently live
    // thread may keep an item in the task lane.
    if (hasActiveThread && normalizedFact == 'ongoing') {
      attention = 'active';
      recall = 'followup';
    } else if (recall == 'followup') {
      attention = 'snoozed';
      recall = 'contextual';
    }
    if (normalizedFact == 'completed' || normalizedFact == 'cancelled') {
      attention = 'closed';
      if (recall == 'followup') recall = 'contextual';
    }

    final suggested = proposedSpontaneousSalience == null
        ? _defaultSalience(
            kind: kind,
            semanticType: semanticType,
            content: content,
            importance: importance,
            recallPolicy: recall,
          )
        : proposedSpontaneousSalience.clamp(0.0, 1.0).toDouble();
    final salience = recall == 'reminiscence' || recall == 'identity'
        ? suggested
        : 0.0;
    return MemoryLifecycleProfile(
      factState: normalizedFact,
      attentionState: attention,
      recallPolicy: recall,
      spontaneousSalience: salience,
      source: source,
    );
  }

  static MemoryLifecycleProfile forLegacy(
    MemoryItem item, {
    bool hasActiveThread = false,
    DateTime? now,
  }) {
    final derived = derive(
        kind: item.kind,
        semanticType: item.semanticType,
        temporalScope: item.temporalScope,
        content: item.content,
        importance: item.importance,
        hasActiveThread: hasActiveThread,
        source: 'legacy_v49_backfill',
      );
    final instant = now ?? DateTime.now();
    final staleOngoing = derived.factState == 'ongoing' &&
        !hasActiveThread &&
        instant.difference(item.lastEvidenceAt).inDays >= 14;
    if (!staleOngoing) return derived;
    return const MemoryLifecycleProfile(
      factState: 'unknown',
      attentionState: 'snoozed',
      recallPolicy: 'contextual',
      spontaneousSalience: 0.0,
      source: 'legacy_v49_stale_ongoing',
    );
  }

  static bool eligibleForSpontaneousRecall(MemoryItem item) =>
      item.isActive && !ValleyMemoryOrigin.scoped(item) &&
      item.attentionState == 'closed' &&
      (item.recallPolicy == 'reminiscence' ||
          item.recallPolicy == 'identity') &&
      item.spontaneousSalience >= 0.68;

  static String _factState(
    String? proposed, {
    required String semanticType,
    required String temporalScope,
    required String content,
    required String kind,
  }) {
    final evidence = signal(content);
    if (evidence == LifecycleSignal.cancelled) return 'cancelled';
    if (evidence == LifecycleSignal.completed) return 'completed';
    final pending = temporalScope == 'scheduled' || temporalScope == 'ongoing';
    if (evidence != LifecycleSignal.none ||
        (pending && blocksInferredClosure(content))) {
      if (proposed == 'stable' || proposed == 'ongoing') return proposed!;
      if (pending || evidence == LifecycleSignal.unfinished || evidence == LifecycleSignal.deferred) {
        return 'ongoing';
      }
      return 'unknown';
    }
    if (factStates.contains(proposed)) return proposed!;
    if (semanticType == 'shared_experience' || temporalScope == 'event') {
      return 'completed';
    }
    if (temporalScope == 'ongoing' || temporalScope == 'scheduled') {
      return 'ongoing';
    }
    if (temporalScope == 'stable' || kind == 'preference' || kind == 'ai_self') {
      return 'stable';
    }
    return 'unknown';
  }

  static String _defaultRecallPolicy({
    required String kind,
    required String semanticType,
    required String factState,
    required double importance,
    required String content,
  }) {
    if (_eligibleIdentity(
      kind: kind,
      factState: factState,
      importance: importance,
      content: content,
    )) {
      return 'identity';
    }
    if (_eligibleReminiscence(
      semanticType: semanticType,
      factState: factState,
      importance: importance,
      content: content,
    )) {
      return 'reminiscence';
    }
    return 'contextual';
  }

  static bool _eligibleReminiscence({
    required String semanticType,
    required String factState,
    required double importance,
    required String content,
  }) =>
      (semanticType == 'shared_experience' || factState == 'completed') &&
      importance >= 0.72 &&
      _meaningCue.hasMatch(content);

  static bool _eligibleIdentity({
    required String kind,
    required String factState,
    required double importance,
    required String content,
  }) =>
      importance >= 0.72 &&
      ((kind == 'ai_self' && factState != 'ongoing') ||
          (kind == 'preference' && _interestCue.hasMatch(content)));

  static double _defaultSalience({
    required String kind,
    required String semanticType,
    required String content,
    required double importance,
    required String recallPolicy,
  }) {
    if (recallPolicy != 'reminiscence' && recallPolicy != 'identity') return 0;
    var score = importance * 0.78;
    if (semanticType == 'shared_experience') score += 0.08;
    if (_meaningCue.hasMatch(content)) score += 0.08;
    if (kind == 'ai_self') score += 0.04;
    return score.clamp(0.0, 1.0).toDouble();
  }
}
