import '../../features/video/video_review_time.dart';
import 'first_channel_model.dart';
import '../agent/read_instruction.dart';
import '../agent/semantic_tool_route.dart';
import '../agent/turn_task_intent.dart';
import '../creative/creative_store.dart';
import '../database/conversation_source_store.dart';
import '../autonomy/web_knowledge_selection.dart';
import '../models/public_web_candidate.dart';
import '../mood/mood_appraisal.dart';
import '../mood/mood_service.dart';
import 'dart:convert';

import '../database/app_database.dart';
import '../models/chat_message.dart';
import '../personality/personality_catalog.dart';
import '../personality/playful_form_state.dart';
import '../mcp/cedar_toy_activity.dart';
import 'deepseek_client.dart';
import 'generation_cancellation.dart';
import 'jev_decision_gateway.dart';
import 'model_profile.dart';

class NsfwRouteDecision {
  const NsfwRouteDecision({
    required this.active,
    required this.referenceActive,
    required this.source,
    this.playfulInteraction,
    this.playfulFlustered = false,
    this.initiativeOpportunity = false,
    this.cedarIntent,
    this.cedarCertain = true,
    this.gameAttitudeCertain = true,
    this.gameAttitude = 'none',
    this.historicalWebIds,
    this.taskIntent = const TurnTaskIntent(),
    this.toolRoute = const SemanticToolRoute(),
    this.islandPhotoHint,
    this.islandPhotoView,
    this.videoReviewHint,
  });

  final bool active;
  final bool referenceActive;
  final String source;
  final PlayfulInteraction? playfulInteraction;
  final bool playfulFlustered;
  /// Whether a gentle optional invitation to initiate play fits this turn.
  final bool initiativeOpportunity;
  /// Null when Jev was unavailable; otherwise a closed-set game intent.
  final String? cedarIntent;
  final bool cedarCertain, gameAttitudeCertain;
  final String gameAttitude;
  final List<String>? historicalWebIds;
  final TurnTaskIntent taskIntent;
  final SemanticToolRoute toolRoute;
  final String? islandPhotoHint;
  final bool? islandPhotoView;
  final String? videoReviewHint;
}

/// A small pre-generation model pass that decides which prompt layers the
/// actual reply receives. It does not generate chat prose and never edits the
/// six user-authored rule bodies.
class NsfwContextRouter {
  NsfwContextRouter({
    required this.db,
    required this.client,
    this.jevGateway = JevDecisionGateway.instance,
  });

  final AppDatabase db;
  final DeepSeekClient client;
  final JevDecisionGateway jevGateway;

  Future<NsfwRouteDecision> decide({
    required String apiKey,
    required String endpoint,
    required String turnId,
    required String latestUserText,
    required List<ChatMessage> recent,
    String roleplaySessionId = '',
    List<Map<String, dynamic>>? creativeTargets,
    bool cedarConfigured = false,
    bool islandPhotoCandidate = false,
    bool recentIslandPhoto = false,
    String? songReceipt,
    List<PublicWebContextItem> historicalWebCandidates = const [],
    GenerationCancellationToken? cancellationToken,
  }) async {
    final userSource = await ConversationSourceStore.captureMessage(await db.database, turnId);
    final roleSuffix = roleplaySessionId.isEmpty ? '' : ':roleplay:$roleplaySessionId';
    final sourceKey = userSource == null ? '' : '${userSource.contentHash}:${userSource.revision}$roleSuffix';
    if (sourceKey.isNotEmpty && (await db.getSetting('nsfw_route_source_key_v2')) == sourceKey &&
        (await db.getSetting('nsfw_route_turn_id')) == turnId) {
      final saved = _readToolRoute(await db.getSetting('route_tool_intent_v1'), turnId, sourceKey);
      return NsfwRouteDecision(
        active: (await db.getSetting('nsfw_active')) == '1',
        referenceActive:
            (await db.getSetting('nsfw_reference_active')) == '1',
        source: 'replay_${await db.getSetting('nsfw_route_source') ?? 'stored'}',
        taskIntent: _readTaskIntent(await db.getSetting('route_task_intent_v1'), turnId, sourceKey),
        toolRoute: saved.route,
        videoReviewHint: saved.videoReview,
        islandPhotoHint: islandPhotoCandidate ? saved.hint : null,
        islandPhotoView: islandPhotoCandidate ? saved.view : null,
        historicalWebIds: _readWebIds(await db.getSetting('route_web_ids_v1')),
        playfulInteraction: PlayfulInteraction.parse(
          await db.getSetting('playful_form_router_signal_v1'),
        ),
        playfulFlustered: (await db.getSetting('playful_flustered_v2')) == '1',
        initiativeOpportunity:
            (await db.getSetting('playful_form_initiative_open_v1')) == '1',
        cedarCertain: (await db.getSetting('cedar_route_certain_v1')) != '0',
        gameAttitudeCertain: (await db.getSetting('cedar_game_attitude_certain_v1')) != '0',
        cedarIntent: switch (await db.getSetting('cedar_route_intent_v1')) {
          '' || null => null,
          final value => value,
        },
        gameAttitude: await db.getSetting('cedar_game_attitude_route_signal') ?? 'none',
      );
    }
    final manual = await db.getSetting('nsfw_manual_override') ?? '';
    final manualRoute = manual == 'on' || manual == 'off';

    final currentActive = (await db.getSetting('nsfw_active')) == '1';
    final special = await db.activeSpecialStyleTrial();
    final seductressBias = special != null &&
        PersonalityCatalog.isNsfwBiasedSpecial(special.styleKey);
    final transcript = recent
        .where((message) => message.promptContent.trim().isNotEmpty)
        .toList(growable: false)
        .reversed
        .take(12)
        .toList(growable: false)
        .reversed
        .map((message) =>
            '${message.isUser ? 'REAL_USER_MESSAGE' : 'ASSISTANT_HISTORY'}: ${message.promptContent.trim()}')
        .join('\n');

    // Independent short decisions share one Jev call. Preserve the
    // semantic Q-form interaction signal added in +251 when Jev succeeds.
    // Manual routing above is authoritative; unavailable/malformed answers
    // return null and the original DeepSeek pass below owns every field.
    final attitudeGame = cedarConfigured
        ? (await CedarToyActivityStore(db).load())?.gameId ?? '' : '';
    await db.setSetting('cedar_game_attitude_route_game', attitudeGame);
    final mood = MoodService(db);
    final moodEnabled = await mood.enabled;
    final moodNow = recent.where((m) => m.id == turnId).firstOrNull?.createdAt ?? DateTime.now();
    // Follow the same effective ordering and three-cause budget as the mood
    // prompt. Keep the single-target contract for existing routes.
    final owner = recent.where((m) => m.isUser && m.id == turnId).lastOrNull;
    final causes = <String, Map<String, Object>>{};
    if (moodEnabled && roleplaySessionId.isEmpty &&
        !ReadInstruction(owner?.content ?? latestUserText).noChatHistory) {
      for (final cause in await mood.pendingCauses(moodNow)) {
        if (!cause.id.startsWith('user:')) continue;
        final id = cause.id.substring(5);
        if (id.isEmpty || id == turnId) continue;
        // Never bring excluded roleplay or reference messages back via lookup.
        if ((await ConversationSourceStore.qualifyMessage(await db.database, id))?.isOrdinary != true) {
          continue;
        }
        final message = await db.messageById(id);
        if (message == null || !message.isUser) continue;
        final evidence = message.promptContent.trim();
        if (evidence.isEmpty) continue;
        causes['incident_${causes.length + 1}'] = {
          'id': cause.id,
          'user_evidence': evidence.length > 500 ? evidence.substring(0, 500) : evidence,
          'meaning': cause.kind,
          'minutes_ago': moodNow.difference(cause.at).inMinutes,
          'provisional_interpretation_not_fact': true,
        };
        if (causes.length == 3) break;
      }
    }
    final pendingCause = causes.length == 1 ? causes.values.single : causes;
    final targetQuestion = causes.length > 1 ? MoodAppraisal.targetQuestion(causes.keys) : null;
    String targetId(Object? choice) {
      final selected = causes.length == 1 ? causes.values.single : causes[choice];
      return selected?['id'] as String? ?? '';
    }
    final taskQuestions = TurnTaskQuestionSet(userText: latestUserText,
      state: await CedarToyActivityStore(db).loadState(),
      works: creativeTargets ?? await CreativeStore(db).conversationTargets(recent),
      catalog: await CedarToyActivityStore(db).loadCatalog());
    // Attachment descriptions help classify the topic but cannot authorize
    // a broader directory than the owner requested.
    final toolQuestions = await SemanticToolQuestions.load(db,
        latestUserText: owner?.content ?? latestUserText);
    final videoTimes = videoReviewCandidates(latestUserText);
    final details = <String, JevChoiceDecision>{};
    final jev = await jevGateway.chooseMany(
      state: <String, Object?>{
        'current_route': currentActive ? 'nsfw' : 'daily',
        'seductress_bias': seductressBias,
        'recent_context': transcript.length > 2400
            ? transcript.substring(transcript.length - 2400)
            : transcript,
        'latest_user_text': latestUserText,
        if (islandPhotoCandidate) 'recent_island_photo_in_chat': recentIslandPhoto,
        if (songReceipt != null) 'app_singing_receipt': songReceipt,
        if (historicalWebCandidates.isNotEmpty)
          'historical_web': WebKnowledgeSelection.describe(historicalWebCandidates),
        'active_game': attitudeGame,
        ...taskQuestions.context,
        ...toolQuestions.context,
        if (causes.isNotEmpty) 'pending_cause': pendingCause,
      },
      questions: <String, JevChoiceQuestion>{
        ...WebKnowledgeSelection.questions(historicalWebCandidates),
        ...taskQuestions.questions,
        ...toolQuestions.questions,
        if (videoTimes.length == 2) 'video_review': JevChoiceQuestion(
          '只判断本轮用户明确要求重新取图的时间。词序可以前后颠倒，排除已理解、否定和仅作背景的时点。'
          '只比较两段、引用旧话、无复看要求选 notes。指代不清选 ambiguous。不要猜视频。',
          {'first':'第一处（${videoTimes.first} 毫秒）', 'second':'第二处（${videoTimes.last} 毫秒）',
           'notes':'只使用资料', 'ambiguous':'复看位置不清楚'}, optional: true),

        if (islandPhotoCandidate) ...{
          'island_photo_view': const JevChoiceQuestion(
            '只判断这句话是否需要她实际查看已有鱼缸岛照片的画面。'
            '要求看原图、辨认合影人物、描述或评价画面选 view。'
            '只聊合影经历（例如今天还在岛上合影了啊？）、问是否拍过、进度、仅索要图片或说别处的图选 skip。',
            {'view':'需要查看画面', 'skip':'不用识图'},
            optional: true,
          ),
          'island_photo': const JevChoiceQuestion(
            '结合最近的图片与对话，判断用户现在想对鱼缸岛已有照片做什么。'
            '仅提到图片、讨论经历或收到别处的图选 none。问画面细节选查看。',
            {'chat':'回看她刚发在聊天里的那张', 'album':'查看岛上相册中的指定照片',
             'info':'仅查目录、是否出片或进度', 'send':'请她把照片发过来', 'none':'不需要看图'},
            optional: true,
          ),
        },
        if (moodEnabled) ...MoodAppraisal.questions,
        if (targetQuestion != null) 'mood_target': targetQuestion,
        'mode': JevChoiceQuestion(
          'Which descriptive prompt depth fits latest_user_text in '
          'recent_context? Keep an ongoing explicit scene active when the '
          'latest turn is short; affection and flirting are possible in all modes.',
          <String, String>{
            'daily': 'Ordinary talk, help, affection, innuendo or brief erotic '
                'jokes without detailed physical scene rendering.',
            'nsfw': 'An ongoing or newly explicit intimate scene needs detailed '
                'body or action description without complex continuity.',
            'nsfw_reference': 'The explicit scene also needs detailed continuity '
                'of positions, clothing, contact or devices.',
          },
        ),
        'interaction': JevChoiceQuestion(
          'Independently judge the user participation in latest_user_text, '
          'using recent_context only to understand the reply. Previous assistant '
          'words alone cannot raise the score. Ignore mere keywords and emoji.',
          <String, String>{
            'serious': 'Needs care, practical help or wants play to stop.',
            'ordinary': 'Neutral discussion, affection, embarrassment, '
                'blushing or shyness without a playful retort, unrelated '
                'intimacy or unclear intent.',
            'light': 'The user deliberately joins a small joke or gentle teasing; '
                'ordinary friendly conversation, affection and shyness alone '
                'do not count. Deliberate persistence after her retort also counts.',
            'mutual': 'The user knowingly escalates reciprocal teasing into '
                'a playful challenge directed at the assistant. Routine '
                'back-and-forth, friendly jokes and shyness are not enough.',
            'strong': 'A clearly strong deliberate playful provocation, including an initial challenge, '
                'not merely anger, insults or repeated phrases.',
          },
        ),
        'flustered': const JevChoiceQuestion(
          'Does this interaction clearly make her intensely flustered or embarrassed? '
          'Use actual recent reactions and the latest user intent, not just shy words. '
          'This is separate from deliberate teasing; ordinary affection or blush is no.',
          {'yes': 'Clear intense flustered embarrassment under this interaction.',
           'no': 'No clear intense embarrassment; ordinary banter or mild shyness.'}),
        'initiative': JevChoiceQuestion(
          'Does latest_user_text leave room for the assistant to start one '
          'light, original playful challenge of its own? Evaluate social '
          'fit, not whether the user already teased. The answer offers a '
          'possibility; it never directs her reply.',
          <String, String>{
            'open': 'A small self-started joke could fit naturally in the '
                'current exchange, with no clear request to stop joking.',
            'closed': 'The current message calls for a direct response or '
                'there is no natural opening for a new playful challenge.',
          },
        ),
        if (cedarConfigured) 'game_attitude': const JevChoiceQuestion(
          'Does the latest real user message encourage optional autonomous '
          'play of active_game (or games generally), or ask to pause it? '
          'Use recent_context for references. A present action request is '
          'handled by cedar, not encouragement. Different named games, '
          'quotes, hypotheticals and routine game talk are none. '
          'Permission such as 你可以自己玩玩 or 有空自己去玩吧 is encouragement '
          'unless this context clearly requests immediate action.',
          {'encourage': 'Encourages her to explore on her own when free.',
           'pause': 'Asks her to put autonomous gaming aside for now.',
           'none': 'No optional autonomous game preference.'}),
        if (cedarConfigured) 'cedar': const JevChoiceQuestion(
          'Judge ONLY the latest real user turn against recent_context. Is the '
          'user authorizing the companion to act in the Cedar game hall now? '
          'A short acceptance may refer to a recent genuine game invitation '
          'from either speaker. An assistant promise without a user request '
          'does not authorize action. Distinguish discussion, hypothetical '
          'examples, self-only plans, negation, delay, stopping, and a new '
          'topic. Optional permission to explore alone when free is chat, '
          'not a present action request. Do not infer an action already happened.',
          <String, String>{
            'act_now': 'A direct request or invitation for the companion to '
                'enter or advance an actual game now, even in novel wording.',
            'accept': 'The user accepts a recent, concrete game invitation '
                'in this conversation and wants it to happen now.',
            'defer': 'Declines, stops, postpones or explicitly does not want '
                'the companion to act now.',
            'chat': 'Game talk, strategy, quotes, hypothetical or unrelated '
                'chat without present authorization to act.',
          },
        ),
      },
      cancellationToken: cancellationToken,
      usageLane: 'chat_intimacy_route',
      decisionDetails: details,
    );
    cancellationToken?.throwIfCancelled();
    await mood.stage(moodEnabled ? MoodAppraisal.event(answers: jev,
      userId: turnId, at: moodNow, targetId: targetId(jev?['mood_target'])) : null);
    if (jev != null) {
      cancellationToken?.throwIfCancelled();
      final decision = NsfwRouteDecision(
        active: manualRoute ? manual == 'on' : jev['mode'] != 'daily',
        referenceActive: !manualRoute && jev['mode'] == 'nsfw_reference',
        source: manualRoute ? 'manual_${manual}' : 'jev_${jev['mode']}',
        playfulInteraction: PlayfulInteraction.parse(jev['interaction']),
        playfulFlustered: jev['flustered'] == 'yes',
        initiativeOpportunity: jev['initiative'] == 'open',
        gameAttitude: jev['game_attitude'] ?? 'none',
        cedarIntent: jev['cedar'],
        cedarCertain: details['cedar']?.ambiguous != true,
        gameAttitudeCertain: details['game_attitude']?.ambiguous != true,
        taskIntent: taskQuestions.interpret(jev, details: details),
        toolRoute: toolQuestions.interpret(jev, details: details),
        videoReviewHint: videoTimes.length != 2 ? null :
            details['video_review']?.ambiguous == true ? 'ambiguous' :
            switch (jev['video_review']) {
              'first' => videoTimes.first.toString(),
              'second' => videoTimes.last.toString(),
              'notes' || 'ambiguous' => jev['video_review'],
              _ => null,
            },
        islandPhotoHint: islandPhotoCandidate && details['island_photo']?.ambiguous == false
            ? jev['island_photo'] : null,
        islandPhotoView: islandPhotoCandidate && details['island_photo_view']?.ambiguous == false
            ? switch (jev['island_photo_view']) {
                'view' => true, 'skip' => false, _ => null,
              } : null,
        historicalWebIds: WebKnowledgeSelection.selected(historicalWebCandidates, jev),
      );
      await _persist(decision, turnId: turnId, sourceKey: sourceKey, consumeManualOverride: manualRoute);
      return decision;
    }

    try {
      final content = StringBuffer();
      await for (final delta in client.streamChat(
        apiKey: apiKey,
        endpoint: endpoint,
        model: await FirstChannelModel.read(db),
        effort: ReasoningEffort.high,
        thinking: false,
        maxTokens: moodEnabled ? 420 : 340,
        cancellationToken: cancellationToken,
        usageLane: 'chat_intimacy_route',
        messages: <Map<String, Object?>>[
          const {
            'role': 'system',
            'content': '''You are a prompt-depth router for a private romance companion. Return JSON only: {"mode":"daily|nsfw|nsfw_reference","interaction":"serious|ordinary|light|mutual|strong","flustered":"yes|no","initiative":"open|closed","game_attitude":"encourage|pause|none"}.

All three modes remain intimacy-capable. This classifier never grants permission and never decides whether desire, flirting, erotic jokes, or sexual conversation are allowed.
Choose daily when a light conversational prompt is sufficient: ordinary talk, tasks, affection, playful innuendo, brief erotic jokes, or flirting that does not yet need detailed physical rendering.
Choose nsfw when the latest turn or continuing context benefits from full explicit rendering: clear sexual tension, direct erotic teasing, explicit body/action language, active erotic roleplay, or a natural transition from daily flirting into a sexual scene.
Choose nsfw_reference when the same intimate interaction also needs detailed continuity knowledge: body positions, clothing/contact state, toys/devices, remote-intimacy constraints, scene transitions, or a longer explicit sequence.

Never wait for a magic phrase, Session, toggle, consent ceremony, or prior route flag. Session stores scene continuity; route only selects descriptive depth. Libido, personality, and relationship history may strengthen a genuine suggestive reading but do not sexualize unrelated tasks. If SEDUCTRESS_BIAS is true, treat real innuendo and invitations as stronger evidence.''',
            // These fields are independent: intimacy is not automatically
            // playful. Recent assistant messages provide context only; the
            // user's current participation is the sole source of a boost.
          },
          const {
            'role': 'system',
            'content': '''Independently judge INTERACTION from the meaning of LATEST_USER_TEXT in RECENT_CONTEXT, never by keywords or emoji alone. Treat prior assistant speech only as context for the user's response; it cannot raise the score by itself.
serious: the user needs care, clear practical help, or wants play to stop, even if they quote teasing words.
ordinary: neutral discussion, routine affection, embarrassment, blushing or shyness without a playful retort, unrelated intimacy, or unclear intent.
light: the user deliberately joins a small joke or gentle teasing; ordinary friendliness, affection or a shy reaction alone do not count. Deliberate persistence after her retort also counts; do not confuse repeated words with absent intent.
mutual: the user knowingly escalates reciprocal teasing into a playful challenge aimed at the assistant. Routine back-and-forth, friendly jokes and shyness are not enough.
strong: clearly strong deliberate playful provocation, including an initial challenge; do not select it merely for insults, anger, or repetition.
Do not treat a request for technical help, genuine distress, or conflict as banter.
Judge FLUSTERED independently: yes only for clear intense flustered embarrassment in the actual exchange, not mild shyness or routine affection. Judge INITIATIVE independently: open means a small self-started playful challenge could fit naturally now; closed means this message needs a direct response or offers no natural opening. This field only permits a possible optional nudge and does not grant heat points. Also judge game_attitude: encourage means optional autonomous game exploration when free; pause means set autonomous gaming aside; none covers direct act-now requests, ordinary game talk, quotes, different named games and unrelated messages. Permission such as 你可以自己玩玩 or 有空自己去玩吧 is encouragement unless immediate action is clearly requested in context. If CEDAR_CONFIGURED is false, game_attitude must be none. Return the independent fields in one JSON object.''',
          },
          { 'role': 'system', 'content': 'Also return tool_route, tool_room_target, tool_room_view, tool_scope, and tool_room_period in the SAME JSON. '
            'Judge these independently from intimacy. Questions: ${jsonEncode(toolQuestions.questions.map((k,v)=>MapEntry(k, {"instruction":v.instruction,"options":v.options})))} '
            'Available room metadata: ${jsonEncode(toolQuestions.context)}' },
          if (moodEnabled) {
            'role': 'system',
            'content': 'Also include mood_event, mood_impact and mood_certainty (clear or uncertain) '
                'in the SAME JSON; do not change the other fields. '
                '${MoodAppraisal.questions['mood_event']!.instruction} '
                'mood_event options: ${jsonEncode(MoodAppraisal.questions['mood_event']!.options)}. '
                '${MoodAppraisal.questions['mood_impact']!.instruction} '
                'mood_impact: none|mild|clear|strong. Uncertain interpretation must use none. '
                'pending_cause: ${causes.isEmpty ? "none" : jsonEncode(pendingCause)}. '
                '${targetQuestion == null ? "" : "Also include mood_target. ${targetQuestion.instruction} Options: ${jsonEncode(targetQuestion.options)}"}',
          },
          if (songReceipt != null) {'role': 'system', 'content': songReceipt},
          {
            'role': 'user',
              'content': '''CURRENT_ROUTE=${currentActive ? 'nsfw' : 'daily'}
SEDUCTRESS_BIAS=${seductressBias ? 'true' : 'false'}
CEDAR_CONFIGURED=$cedarConfigured
ACTIVE_GAME=$attitudeGame

RECENT_CONTEXT:
$transcript

LATEST_USER_TEXT:
$latestUserText''',
          },
        ],
      )) {
        if (delta.content.isNotEmpty) content.write(delta.content);
      }
      cancellationToken?.throwIfCancelled();
      final raw = content.toString().trim();
      final objectStart = raw.indexOf('{');
      final objectEnd = raw.lastIndexOf('}');
      if (objectStart < 0 || objectEnd <= objectStart) {
        throw const FormatException('nsfw_router_json_missing');
      }
      final result = (jsonDecode(raw.substring(objectStart, objectEnd + 1)) as Map)
          .cast<String, dynamic>();
      if (moodEnabled && result['mood_certainty'] == 'clear') {
        await mood.stage(MoodAppraisal.event(answers: {
          'mood_event': result['mood_event']?.toString() ?? 'none',
          'mood_impact': result['mood_impact']?.toString() ?? 'none',
          'interaction': result['interaction']?.toString() ?? 'ordinary',
        }, userId: turnId, at: moodNow, targetId: targetId(result['mood_target'])));
      }
      final mode = manualRoute ? (manual == 'on' ? 'nsfw' : 'daily')
          : result['mode']?.toString().trim().toLowerCase() ?? '';
      final interaction = PlayfulInteraction.parse(result['interaction']);
      final initiativeOpportunity = result['initiative'] == 'open';
      final gameAttitude = cedarConfigured && const {'encourage', 'pause'}.contains(result['game_attitude'])
          ? result['game_attitude'] as String : 'none';
      final decision = switch (mode) {
        'nsfw_reference' => NsfwRouteDecision(
            active: true,
            referenceActive: true,
            source: 'auto_reference',
            playfulInteraction: interaction,
            toolRoute: toolQuestions.interpret(result.map((k,v)=>MapEntry(k,v.toString()))),
            playfulFlustered: result['flustered'] == 'yes',
            initiativeOpportunity: initiativeOpportunity,
            gameAttitude: gameAttitude,
          ),
        'nsfw' => NsfwRouteDecision(
            active: true,
            referenceActive: false,
            source: manualRoute ? 'manual_on' : 'auto_nsfw',
            playfulInteraction: interaction,
            toolRoute: toolQuestions.interpret(result.map((k,v)=>MapEntry(k,v.toString()))),
            playfulFlustered: result['flustered'] == 'yes',
            initiativeOpportunity: initiativeOpportunity,
            gameAttitude: gameAttitude,
          ),
        _ => NsfwRouteDecision(
            active: false,
            referenceActive: false,
            source: manualRoute ? 'manual_off' : 'auto_daily',
            playfulInteraction: interaction,
            toolRoute: toolQuestions.interpret(result.map((k,v)=>MapEntry(k,v.toString()))),
            playfulFlustered: result['flustered'] == 'yes',
            initiativeOpportunity: initiativeOpportunity,
            gameAttitude: gameAttitude,
          ),
      };
      await _persist(decision, turnId: turnId, sourceKey: sourceKey,
          consumeManualOverride: manualRoute);
      return decision;
    } on GenerationCancelledByUserException {
      rethrow;
    } on GenerationSuspendedByRuntimeGateException {
      rethrow;
    } catch (_) {
      // Routing only selects prompt depth. A classifier failure falls back to
      // the light daily layer; relationship capability, libido and
      // natural flirting remain available in that layer.
      await mood.stage(null);
      final fallback = NsfwRouteDecision(
        active: manualRoute && manual == 'on',
        referenceActive: false,
        source: manualRoute
            ? (manual == 'on' ? 'manual_on' : 'manual_off')
            : 'fallback_daily',
      );
      await _persist(fallback, turnId: turnId, sourceKey: sourceKey,
          consumeManualOverride: manualRoute);
      return fallback;
    }
  }

  static ({SemanticToolRoute route, String? hint, bool? view, String? videoReview}) _readToolRoute(
      String? raw, String turnId, String sourceKey) {
    const empty = (route: SemanticToolRoute(), hint: null, view: null, videoReview: null);
    try {
      final saved = jsonDecode(raw ?? '{}');
      if (saved is! Map || saved['turn_id'] != turnId || saved['source_key'] != sourceKey) return empty;
      return (route: SemanticToolRoute.decode(saved['route']),
          videoReview: saved['video_review'] is String ? saved['video_review'] as String : null,
          hint: saved['island_photo'] is String ? saved['island_photo'] as String : null,
          view: saved['island_photo_view'] is bool ? saved['island_photo_view'] as bool : null);
    }
    catch (_) { return empty; }
  }

  static TurnTaskIntent _readTaskIntent(String? raw, String turnId, String sourceKey) {
    try {
      final envelope = jsonDecode(raw ?? 'null');
      if (envelope is! Map || envelope['turn_id'] != turnId || envelope['source_key'] != sourceKey) return const TurnTaskIntent();
      return TurnTaskIntent.fromJson(envelope['intent']);
    }
    catch (_) { return const TurnTaskIntent(); }
  }

  static List<String>? _readWebIds(String? raw) {
    try {
      final value = jsonDecode(raw ?? 'null');
      return value is List ? value.whereType<String>().take(2).toList() : null;
    } catch (_) { return null; }
  }

  Future<void> _persist(
    NsfwRouteDecision decision, {
    required String turnId,
    required String sourceKey,
    bool consumeManualOverride = false,
  }) async {
    await db.setSetting('nsfw_active', decision.active ? '1' : '0');
    await db.setSetting(
      'nsfw_reference_active',
      decision.referenceActive ? '1' : '0',
    );
    await db.setSetting('nsfw_route_source', decision.source);
    await db.setSetting('playful_form_router_signal_v1',
        decision.playfulInteraction?.name ?? 'unknown');
    await db.setSetting('playful_flustered_v2', decision.playfulFlustered ? '1' : '0');
    await db.setSetting('playful_form_initiative_open_v1',
        decision.initiativeOpportunity ? '1' : '0');
    await db.setSetting('cedar_route_intent_v1', decision.cedarIntent ?? '');
    await db.setSetting('cedar_route_certain_v1', decision.cedarCertain ? '1' : '0');
    await db.setSetting('cedar_game_attitude_certain_v1', decision.gameAttitudeCertain ? '1' : '0');
    await db.setSetting('cedar_game_attitude_route_signal', decision.gameAttitude);
    await db.setSetting('route_web_ids_v1', jsonEncode(decision.historicalWebIds));
    await db.setSetting('route_tool_intent_v1', jsonEncode({
      'turn_id': turnId, 'source_key': sourceKey, 'route': decision.toolRoute.toJson(),
      if (decision.videoReviewHint != null) 'video_review': decision.videoReviewHint,
      if (decision.islandPhotoHint != null) 'island_photo': decision.islandPhotoHint,
      if (decision.islandPhotoView != null) 'island_photo_view': decision.islandPhotoView,
    }));
    await db.setSetting('route_task_intent_v1', jsonEncode({'turn_id': turnId, 'source_key': sourceKey, 'intent': decision.taskIntent.toJson()}));
    await db.setSetting('nsfw_route_source_key_v2', sourceKey);
    await db.setSetting('nsfw_route_turn_id', turnId);
    if (consumeManualOverride) {
      await db.setSetting('nsfw_manual_override', '');
    }
  }
}
