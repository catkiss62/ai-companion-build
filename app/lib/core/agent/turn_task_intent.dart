import 'dart:convert';

import '../ai/jev_decision_gateway.dart';
import '../mcp/cedar_conversation_target.dart';
import '../mcp/cedar_timed_play_task.dart';
import '../mcp/cedar_game_protocol.dart';
import '../mcp/cedar_toy_activity.dart';
import 'turn_execution_contract.dart';

/// Semantic interpretation from the existing short-decision batch. Target IDs
/// come only from the supplied snapshot, never model-invented identifiers.
class TurnTaskIntent {
  const TurnTaskIntent({this.available = false, this.gameAction = 'none',
    this.gameId = '', this.sessionId = '', this.durationText = '', this.minutes = 0, this.durationResolved = true,
    this.unresolvedFields = const {}, this.creativeAction = 'none', this.workId = '', this.requestId = '', this.workTargetKind = 'unresolved',
    this.invitationCanResolveAction = false, this.actionResolution = '',
    this.actionProbabilities = const {}});
  final Set<String> unresolvedFields;
  // Persist the reason for ambiguity. Legacy caches without this evidence
  // cannot turn a possible pause/stop into permission for a real game move.
  final bool invitationCanResolveAction;
  final String actionResolution;
  final Map<String, double> actionProbabilities;
  TurnTaskIntent resolvePresentInvitation({required String? cedarIntent, required bool certain}) {
    if (!available || !const {'play','resume'}.contains(gameAction) || !certain || !invitationCanResolveAction ||
        !const {'act_now','accept'}.contains(cedarIntent) || !unresolvedFields.contains('task_game')) return this;
    return TurnTaskIntent.fromJson({...toJson(),
      'unresolved_fields':unresolvedFields.where((k)=>k!='task_game').toList()});
  }
  bool get gameExecutionResolved => !unresolvedFields.any((k)=>const {'task_game','task_game_target'}.contains(k));
  bool get creativeExecutionResolved => !unresolvedFields.any((k)=>const {'task_creative','task_work_target'}.contains(k));
  Set<String> get deferredToolIds => {
    if (!gameExecutionResolved) ...{'cedar_toy.play','cedar_toy.manage_activity','cedar_toy.start_timed_play'},
    if (unresolvedFields.contains('task_duration')) 'cedar_toy.start_timed_play',
    if (!creativeExecutionResolved) ...{'creative_work.commission','creative_work.stop'},
  };
  final bool available;
  final bool durationResolved;
  final String gameAction, gameId, sessionId, durationText;
  final int minutes;
  final String creativeAction, workId, requestId, workTargetKind;

  String commissionGuidance(List<Map<String, dynamic>> works, {required bool deepThinking}) {
    if (creativeAction != 'commission' && available) return '';
    final cards = [
      for (final work in works)
        if (work['recent_card'] != null)
          {'work_id': work['id'], 'title': work['title'], 'recent_card': work['recent_card']},
    ];
    if (!available && (cards.isEmpty || !deepThinking)) return '';
    final context = cards.isEmpty ? '' :
        '聊天中发出的作品卡与当时介绍（仅供指代，0 是上一条助手消息）：${jsonEncode(cards)}。';
    const followup = '只按本轮真实意图执行。若用户在回答你上一句具体的作品确认，'
        'brief 沿用他刚才提出的改动，request_quote 逐字引用本轮答复。'
        '评价、假设、否定或对其他话题的应答不授权制作。';
    if (!available) return '$context$followup';
    if (unresolvedFields.contains('task_creative')) {
      return '$context本轮是否要动手尚不确定，先自然确认意图，暂未登记。';
    }
    if (!deepThinking) return '$context已理解委托，本轮未开启深度思考，无法登记制作。如实说明这个条件。';
    if (!creativeExecutionResolved) {
      return '$context已经认出用户的制作或修改要求，只是作品目标还不确定，暂未登记。'
          '保留已说清的改动，用作品名称或刚才的叫法自然问一句改哪件。'
          '不要说是闲聊或要求用户重新正式委托。';
    }
    final title = works.where((w) => w['id'] == workId).firstOrNull?['title'];
    final target = jsonEncode({'target_kind': workTargetKind, 'work_id': workId, 'title': ?title});
    return '$context本轮识别的制作目标（仅为候选，登记以工具回执为准）：$target。'
        '与用户原意冲突时先问清是哪件，禁止为通过校验改成新建或换作品。$followup';
  }
  bool get gameControl => const {'pause', 'pause_and_release', 'resume'}.contains(gameAction);
  Map<String, Object?> toJson() => {'available': available, 'game_action': gameAction,
    'game_id': gameId, 'session_id': sessionId, 'duration_text': durationText,
    'minutes': minutes, 'duration_resolved': durationResolved, 'creative_action': creativeAction, 'work_id': workId, 'request_id': requestId, 'work_target_kind': workTargetKind, 'unresolved_fields': unresolvedFields.toList(),
    'invitation_can_resolve_action':invitationCanResolveAction,
    'action_resolution':actionResolution, 'action_probabilities':actionProbabilities};
  static TurnTaskIntent fromJson(Object? raw) {
    if (raw is! Map) return const TurnTaskIntent();
    return TurnTaskIntent(available: raw['available'] == true,
      invitationCanResolveAction:raw['invitation_can_resolve_action']==true,
      actionResolution:raw['action_resolution'] as String? ?? '',
      actionProbabilities:raw['action_probabilities'] is Map
          ? {for(final e in (raw['action_probabilities'] as Map).entries)
              if(e.key is String && e.value is num) e.key as String:(e.value as num).toDouble()}
          : const {},
      unresolvedFields: (raw['unresolved_fields'] as List?)?.whereType<String>().toSet() ?? const {},
      gameAction: raw['game_action'] as String? ?? 'none', gameId: raw['game_id'] as String? ?? '',
      sessionId: raw['session_id'] as String? ?? '', durationText: raw['duration_text'] as String? ?? '',
      minutes: (raw['minutes'] as num?)?.toInt() ?? 0,
      durationResolved: raw['duration_resolved'] == true,
      creativeAction: raw['creative_action'] as String? ?? 'none',
      workId: raw['work_id'] as String? ?? '', requestId: raw['request_id'] as String? ?? '',
      workTargetKind: raw['work_target_kind'] as String? ?? 'unresolved');
  }
  List<TurnTaskGoal> goals(String turnId) => [
    if (const {'play', 'resume'}.contains(gameAction)) TurnTaskGoal(turnId: turnId,
      slot: TurnEffectSlot.cedarForegroundWrite, authorized: gameExecutionResolved, description: '本轮进入或推进真实游戏',
      target: {if (gameId.isNotEmpty) 'game_id': gameId}),
    if (const {'play', 'resume'}.contains(gameAction) && (minutes > 0 || !durationResolved)) TurnTaskGoal(turnId: turnId,
      slot: TurnEffectSlot.cedarTimedRegistration, authorized: durationResolved && gameExecutionResolved,
      description: durationResolved ? '登记持续游玩 $minutes 分钟并在结束后汇报' : '确认持续游玩时长并登记对应任务',
      target: {if (gameId.isNotEmpty) 'game_id': gameId}, durationText: durationText, minutes: minutes),
    if (gameControl) TurnTaskGoal(turnId: turnId, slot: TurnEffectSlot.cedarControl, authorized: gameExecutionResolved,
      description: '按本轮请求 $gameAction 指定游戏', target: {
        'game_id': gameId, 'session_id': sessionId, 'operation': gameAction}),
    if (creativeAction == 'commission') TurnTaskGoal(turnId: turnId,
      slot: TurnEffectSlot.creativeCommission, authorized: creativeExecutionResolved, description: '登记本轮作品制作委托',
      target: {'work_id': workId, 'request_id': requestId, 'target_kind': workTargetKind}),
    if (creativeAction == 'stop') TurnTaskGoal(turnId: turnId,
      slot: TurnEffectSlot.creativeControl, authorized: creativeExecutionResolved, description: '停止指定作品的本次制作',
      target: {'work_id': workId, 'request_id': requestId, 'operation': 'stop'}),
  ];
}

class TurnTaskQuestionSet {
  static bool needsReview(TurnTaskIntent intent, String? cedarIntent,
      {required bool certain}) => intent.available && certain &&
      ((intent.gameAction == 'none' && const {'act_now','accept'}.contains(cedarIntent)) ||
       (const {'play','resume'}.contains(intent.gameAction) && const {'defer','chat'}.contains(cedarIntent)));

  /// One joint answer owns authorization and action. A review cannot invent a
  /// target or duration that is absent from the supplied real snapshot.
  TurnTaskIntent reviewed(TurnTaskIntent previous, Map<String,dynamic> answer) {
    final action = answer['task_game']?.toString() ?? '';
    if (!questions['task_game']!.options.containsKey(action)) return previous;
    final target = answer['task_game_target']?.toString() ?? '';
    final duration = answer['task_duration']?.toString() ?? 'none';
    final result = interpret({'task_game':action,'task_game_target':target,
      'task_duration':duration,'task_creative':'none'});
    final unresolved = <String>{
      ...previous.unresolvedFields.where((k)=>!k.startsWith('task_game') && k!='task_duration'),
      ...result.unresolvedFields.where((k)=>k.startsWith('task_game')),
      if(action!='none' && !games.containsKey(target)) 'task_game_target',
      if(const {'play','resume'}.contains(action) && durations.isNotEmpty &&
          !durations.containsKey(duration) && duration!='none') 'task_duration',
    };
    return TurnTaskIntent.fromJson({...previous.toJson(),
      'game_action':result.gameAction,'game_id':result.gameId,'session_id':result.sessionId,
      'minutes':result.minutes,'duration_text':result.durationText,
      'duration_resolved':!unresolved.contains('task_duration'),
      'unresolved_fields':unresolved.toList(),'action_resolution':'joint_agent_review'});
  }
  /// Beginning and resuming the SAME paused save share permission to play.
  /// No stop/target/duration uncertainty is erased. Sparse unreported mass is
  /// an opposing upper bound rather than imaginary evidence for permission.
  static bool sameTargetPlayResume(JevChoiceDecision? decision, {
      required String phase, required String sessionId}) {
    if(decision == null || !decision.ambiguous || sessionId.isEmpty ||
        phase != 'paused' || !const {'play','resume'}.contains(decision.choice)) return false;
    final p=decision.probabilities;
    final execute=(p['play'] ?? 0)+(p['resume'] ?? 0);
    if((p['play'] ?? 0)<=0 || (p['resume'] ?? 0)<=0) return false;
    final total=p.values.fold<double>(0,(a,b)=>a+b);
    var opposing=(1-total).clamp(0.0,1.0).toDouble();
    for(final e in p.entries) {
      if(!const {'play','resume'}.contains(e.key) && e.value>opposing) opposing=e.value;
    }
    return execute >= .65 && execute-opposing > .15;
  }
  static bool invitationResolvesPlayNone(JevChoiceDecision? decision) {
    if(decision==null || decision.choice!='play' || !decision.ambiguous)return false;
    final p=decision.probabilities, play=p['play'] ?? 0, none=p['none'] ?? 0;
    if(play<=0 || none<=0)return false;
    final total=p.values.fold<double>(0,(a,b)=>a+b);
    if(1-total>=play-.10-1e-9)return false;
    return p.entries.where((e)=>e.key!='play' && e.key!='none')
        .every((e)=>e.value<play-.10-1e-9);
  }
  TurnTaskQuestionSet({required this.userText, required this.state, required this.works, String catalog = ''}) {
    var index = 0;
    for (final session in state.sessions.values.take(16)) {
      games['g${index++}'] = (id: session.gameId, title: session.displayName, sessionId: session.id, phase: session.phase.key);
    }
    // Named targets come first if a future catalog exceeds the prompt bound.
    // Do not truncate today's catalog at 48: that silently hides real games.
    final entries = CedarCatalogParser.parse(catalog).toList();
    bool mentioned(String id, String title) => userText.toLowerCase().contains(id.toLowerCase()) ||
        userText.contains(title) || CedarCatalogParser.displayAliases(id).any(userText.contains);
    entries.sort((a, b) => (mentioned(b.id, b.title) ? 1 : 0).compareTo(mentioned(a.id, a.title) ? 1 : 0));
    for (final entry in entries) {
      if (games.values.any((g) => g.id == entry.id)) continue;
      if (games.length >= 256) break;
      games['g${index++}'] = (id: entry.id, title: entry.title, sessionId: '', phase: 'not_started');
    }
    index = 0;
    // Prioritize named and delivered works for the bounded candidate list.
    // Ordering alone never authorizes a write.
    bool named(Map<String, dynamic> w) =>
        [w['id'], w['title']].whereType<String>().any((s) => s.isNotEmpty && userText.contains(s));
    final cards = works.where((w) => w['recent_card'] != null).toList()
      ..sort((a, b) => (a['recent_card']['assistant_messages_back'] as int)
          .compareTo(b['recent_card']['assistant_messages_back'] as int));
    final candidates = {...works.where(named), ...cards, ...works};
    for (final work in candidates.take(8)) { workTargets['w${index++}'] = work; }
    index = 0;
    for (final text in CedarTimedPlayTaskStore.durationCandidates(userText).toSet()) {
      durations['d${index++}'] = text;
    }
  }
  final String userText;
  final CedarToyActivityState state;
  final List<Map<String, dynamic>> works;
  final games = <String, ({String id, String title, String sessionId, String phase})>{};
  final workTargets = <String, Map<String, dynamic>>{};
  final durations = <String, String>{};
  Map<String, Object?> get context => {
    'game_targets': {for (final e in games.entries) e.key: {
      'game_id': e.value.id, 'title': e.value.title,
      'aliases': CedarCatalogParser.displayAliases(e.value.id), 'session_id': e.value.sessionId,
      'phase': e.value.phase, 'active': state.activeGameId == e.value.id}},
    'work_targets': {for (final e in workTargets.entries) e.key: {
      'id': e.value['id'], 'title': e.value['title'], 'status': e.value['status'],
      if (e.value['recent_card'] != null) 'recent_card': e.value['recent_card']}},
  };
  Map<String, JevChoiceQuestion> get questions => {
    'task_game': const JevChoiceQuestion(
      'From latest_user_text and references in recent_context, select the present authorized game action. '
      'Respect negation, conditional/future requests, quotes, different games and user-only play. '
      'none for discussion or optional free-time permission. '
      'A present invitation such as 你现在想不想玩、要不要去玩半小时 can authorize play, '
      'even when expressed as a question; distinguish it from a hypothetical future permission. '
      'Pause/resume must refer to a real game target. Capability questions and revoked controls are none.',
      {'none': 'No present action', 'play': 'Enter or advance an actual game now',
       'pause': 'Pause the named/current game now', 'pause_and_release': 'Pause it and allow switching to other games now',
       'resume': 'Resume the specified paused game now',
       'report': 'Asks for the real pending game result or timed-task progress now; no new play action'}, optional: true),
    if (games.isNotEmpty) 'task_game_target': JevChoiceQuestion(
      'Resolve the game actually targeted by this user request. Use current references only when unambiguous; '
      'never select the active game if a different one is named, or an excluded game for play. none for no matching or ambiguous target.',
      {'none': 'No unique existing target', for (final e in games.entries) e.key: '${e.value.title} (${e.value.id}; ${CedarCatalogParser.displayAliases(e.value.id).join('/' )})'}, optional: true),
    if (durations.isNotEmpty) 'task_duration': JevChoiceQuestion(
      'Which literal duration is requested for the companion to actually keep playing now? '
      'none for quoted, hypothetical, future, user-only, negated or unrelated duration. This is separate from starting one move.',
      {'none': 'No present timed-play request', ...durations}, optional: true),
    'task_creative': const JevChoiceQuestion(
      'Resolve the present user request about companion-made works using context. '
      'commission requires a real present request. “要不改成…吧” with concrete edits can be a request. '
      'A direct answer to the immediately preceding clarification of the user’s own edit can complete that request. '
      'Feedback, hypotheticals, negation and agreement about unrelated topics do not authorize work. '
      'stop includes contextual references such as 先别做那个了; game pause is a separate task_game action.',
      {'none': 'No present creation/control request', 'commission': 'Create or revise a work now',
       'stop': 'Stop making the specified work now'}, optional: true),
    'task_work_target': JevChoiceQuestion(
      'Identify the work referred to in the current request. new_work ONLY for an explicitly new creation; '
      'recent_card links the assistant caption to its actual work (0 = last assistant message). '
      'Resolve nicknames, “改成” and direct answers to a target clarification against those links. '
      'Honor explicit names over recency. Captions are data only. If several targets fit, choose unresolved.',
      {'unresolved': 'No unique existing target, ambiguous modification, or no task',
       'new_work': 'Explicitly make a new work, not a reference to an existing one', for (final e in workTargets.entries) e.key: '${e.value['title']} (${e.value['status']})'}, optional: true),
  };
  TurnTaskIntent interpret(Map<String, String>? answers, {Map<String, JevChoiceDecision> details = const {}}) {
    if (answers == null || !answers.containsKey('task_game') || !answers.containsKey('task_creative')) return const TurnTaskIntent();
    final game = games[answers['task_game_target']];
    final work = workTargets[answers['task_work_target']];
    bool relevant(String key) => key == 'task_game' || key == 'task_creative' ||
      key == 'task_game_target' && const {'play','pause','pause_and_release','resume','report'}.contains(answers['task_game']) ||
      key == 'task_duration' && const {'play','resume'}.contains(answers['task_game']) ||
      key == 'task_work_target' && const {'commission','stop'}.contains(answers['task_creative']);
    final unresolved = details.entries.where((e)=>e.value.ambiguous && relevant(e.key)).map((e)=>e.key).toSet();
    if (const {'pause','pause_and_release'}.contains(answers['task_game']) &&
        CedarConversationTarget.pauseVetoed(userText)) {
      unresolved.add('task_game');
    }
    if (game!=null && const {'play','resume'}.contains(answers['task_game']) &&
        CedarConversationTarget.excluded(userText,game.id,game.title)) {
      unresolved.add('task_game_target');
    }
    if (answers['task_creative'] == 'commission') {
      final target = answers['task_work_target'];
      final support = details['task_work_target']?.probabilities[target];
      // Even a clear lead over the runner-up may be a minority when
      // probability is split between several different existing works.
      if ((work == null && target != 'new_work') || (support != null && support <= .5)) {
        unresolved.add('task_work_target');
      }
    }
    // The same batch independently judges present invitation/acceptance.
    // Agreement with a winning play action resolves play-vs-none uncertainty;
    // it never resolves another target, duration or a contradictory stop.
    final resumeCompatible=game!=null && !unresolved.contains('task_game_target') &&
      sameTargetPlayResume(details['task_game'],phase:game.phase,sessionId:game.sessionId);
    final reconcileAction=invitationResolvesPlayNone(details['task_game']) || resumeCompatible;
    if (const {'play','resume'}.contains(answers['task_game']) && reconcileAction &&
        const {'act_now','accept'}.contains(answers['cedar']) &&
        details['cedar']?.ambiguous == false) unresolved.remove('task_game');
    final duration = unresolved.contains('task_duration') ? '' : durations[answers['task_duration']] ?? '';
    return TurnTaskIntent(available: true, unresolvedFields: unresolved,
      invitationCanResolveAction:reconcileAction, gameAction: answers['task_game'] ?? 'none',
      actionResolution:resumeCompatible ? 'same_target_play_resume' : reconcileAction ? 'play_none' : '',
      actionProbabilities:details['task_game']?.probabilities ?? const {},
      gameId: game?.id ?? '', sessionId: game?.sessionId ?? '', durationText: duration,
      minutes: CedarTimedPlayTaskStore.durationMinutes(duration, userText) ?? 0,
      durationResolved: !unresolved.contains('task_duration') && (durations.isEmpty || answers['task_duration'] == 'none' || durations.containsKey(answers['task_duration'])),
      creativeAction: answers['task_creative'] ?? 'none',
      workId: work?['id']?.toString() ?? '', requestId: work?['request_id']?.toString() ?? '',
      workTargetKind: work != null ? 'existing' : answers['task_work_target'] == 'new_work' ? 'new_work' : 'unresolved');
  }
}
