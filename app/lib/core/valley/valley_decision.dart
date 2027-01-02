import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../agent/agent_native_tool_accumulator.dart';
import '../ai/chat_api_provider.dart';
import '../ai/deepseek_client.dart';
import '../ai/first_channel_model.dart';
import '../ai/first_channel_route.dart';
import '../ai/generation_cancellation.dart';
import '../ai/model_profile.dart';
import '../database/app_database.dart';
import '../diagnostics/model_usage_telemetry.dart';
import '../personality/personality_catalog.dart';
import '../storage/secure_config.dart';
import 'valley_decision_grant.dart';
import 'valley_fishing.dart';
import 'valley_notebook.dart';
import 'valley_npc_turn.dart';
import 'valley_game_views.dart';
import 'valley_vision.dart';
import 'valley_play.dart';

typedef _Json = Map<String, Object?>;

// ValleyProfileProvider projects only the two adopted catalog descriptions.
// Neither the original chat nor the scoped notebook is returned to the game.
List<_Json> _residentTurn(List<_Json> messages, Map<String, String> settings, bool automatic,
    ValleyNotebookSnapshot? notes, ValleyGameViews? visual) {
  final base = PersonalityCatalog.base(settings['personality_base_key'] ?? '');
  final posture = PersonalityCatalog.posture(settings['personality_posture_key'] ?? '');
  final identity = [
    '你是小鲸鱼，知道自己是 AI，和主 App 里陪伴用户的你是同一个人。镇里的姓名和外观属于你在山谷中的角色。',
    if (base.key == PersonalityCatalog.noneKey)
      '你有自己的主见和好恶，可以好奇、开玩笑，也会有只想安静待着的时候。'
    else
      base.description,
    '自然地说话，按眼前的见闻、偏好和山谷里的记忆选择行动，也可以不行动。',
    '玩家是与你长期相伴的用户。仅对玩家的亲昵称呼和相处方式不套给镇民，和他们按各自关系来往。',
    if (posture.key != PersonalityCatalog.noneKey) '与玩家相处时，${posture.description}',
    automatic ? '这段游戏由你自主发起。' : '这段游戏由用户推进，你决定角色怎么做。',
    '游戏里的事件和约定留在游戏情境中。按实际回执区分计划和经历。',
    if (visual != null) '\n${visual.prompt}',
    if (notes != null) '\n主聊笔记仅供自己参考，不向居民复述。必要时查阅游戏内的主题笔记。\n${notes.prompt}',
  ].join('');
  // Keep a single leading system instruction and preserve every game tool
  // call/result pair unchanged, including second and later turns.
  final system = messages.first['role'] == 'system';
  return [
    {'role': 'system', 'content': system ? '$identity\n${messages.first["content"]}' : identity},
    ...messages.skip(system ? 1 : 0),
  ];
}
final _uuid = RegExp(r'^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$');
final _function = RegExp(r'^[a-zA-Z0-9_-]{1,128}$');

String _status(String id, String status, {String outcome = 'unknown', String? npcGrant, bool npcLocal = false}) => jsonEncode({
  'v': 1, 'id': id, 'status': status,
  if (status != 'ok') 'outcome': outcome,
  'npcGrant': ?npcGrant,
  if (npcLocal) 'npcLocal': true,
});

/// Runs only on a previously started, recovered engine. It never wakes the
/// companion, starts a chat turn or invokes a tool on the companion's behalf.
class ValleyDecision {
  ValleyDecision(this.db, this.grant, this.play, this.current, {SecureConfig? secure, this.clientFactory, this.vision, this.onStage})
      : secure = secure ?? SecureConfig.instance;
  final AppDatabase db;
  final ValleyDecisionGrant grant;
  final ValleyPlay play;
  final Future<bool> Function(String id) current;
  final SecureConfig secure;
  final DeepSeekClient Function()? clientFactory;
  final ValleyVision? vision;
  final void Function(String id, String stage)? onStage;

  void _note(String id, String stage) {
    try {
      onStage?.call(id, stage);
    } catch (_) {
      // Observability never owns or retries a game request.
    }
  }

  static Future<void> _sendStage(String id, String stage) async {
    try {
      await _channel.invokeMethod<void>('stage', {'id': id, 'stage': stage});
    } catch (_) {
      // Older hosts and detached engines can drop diagnostics.
    }
  }

  final _active = <String, ({String hash, GenerationCancellationToken cancel, Future<String> result})>{};
  static const _channel = MethodChannel('ai_companion/valley_decision');

  static Future<void> register(AppDatabase db) async {
    if (!Platform.isAndroid || db.isSimulation) return;
    final host = ValleyDecision(db, ValleyDecisionGrant(ValleyFishingLink.local(db)), ValleyPlay(db),
        (id) async => await _channel.invokeMethod<bool>('current', id) == true,
        onStage: (id, stage) => unawaited(_sendStage(id, stage)));
    _channel.setMethodCallHandler((call) async {
      final input = call.arguments;
      if (call.method == 'decide' && input is String) return host.decide(input);
      if (call.method == 'cancel' && input is String) return host.cancel(input);
      return null;
    });
    try {
      await _channel.invokeMethod<void>('ready');
    } catch (_) {
      // Older native hosts must not block startup or affect ordinary chat.
    }
  }

  bool cancel(String id) {
    final token = _active[id]?.cancel;
    if (token == null || token.isCancelled) return false;
    token.cancel();
    return true;
  }

  Future<String> decide(String raw) async {
    var id = '';
    try {
      if (raw.length > 524288 || utf8.encode(raw).length > 524288) return _status(id, 'denied');
      final data = jsonDecode(raw) as _Json;
      final requestId = data['id'];
      if (requestId is! String || !_uuid.hasMatch(requestId)) return _status(id, 'denied');
      id = requestId;
      final fingerprint = decisionHash(raw);
      final active = _active[id];
      if (active != null) {
        if (active.hash != fingerprint) return _status(id, 'denied');
        return await active.result;
      }
      final token = GenerationCancellationToken();
      final result = _run(data, id, token);
      _active[id] = (hash: fingerprint, cancel: token, result: result);
      try {
        return await result;
      } finally {
        _active.remove(id);
      }
    } catch (_) {
      return _status(id, 'denied');
    }
  }

  Future<String> _run(_Json data, String id, GenerationCancellationToken cancellation) async {
    // Before reserve, even a local rejection may refer to an earlier paid
    // request. A missing or ambiguous receipt must never authorize replay.
    var outcome = 'unknown';
    String denied([String stage = 'denied']) {
      if (!cancellation.isCancelled) _note(id, stage);
      return _status(id, 'denied', outcome: outcome);
    }
    final key = data['key'] as _Json;
    final check = data['type'] == 'check';
    final npc = ValleyNpcTurn.parse(data);
    final expires = data['expiresAt'] as int;
    int remaining() => expires - DateTime.now().millisecondsSinceEpoch;
    if (data['v'] != 1 || data['v'] is! int || (!check && data['type'] != 'decide' && npc == null) ||
        (npc == null && (data.containsKey('npcGrant') || data.containsKey('npc'))) ||
        remaining() <= 0 || remaining() > 120000 ||
        !const {'manual', 'auto'}.contains(key['origin']) ||
        key['residentId'] is! String || (key['residentId'] as String).length > 128 ||
        !const ['saveId', 'branch', 'task', 'revision', 'epoch', 'wake']
            .every((k) => key[k] is String && _uuid.hasMatch(key[k] as String))) return denied();
    final seq = key['seq'] as int;
    if (seq < 1 || seq > 9007199254740991 || (check && seq != 1)) return denied();
    final messages = (data['messages'] as List).cast<_Json>();
    final tools = (data['tools'] as List).cast<_Json>();
    if ((check || npc != null) ? messages.isNotEmpty || tools.isNotEmpty : messages.isEmpty) return denied();
    final names = <String>{};
    for (final tool in tools) {
      final fn = tool['function'] as _Json;
      final name = fn['name'] as String;
      if (tool['type'] != 'function' || !_function.hasMatch(name) ||
          !names.add(name) || fn['parameters'] is! Map) return denied();
    }
    for (final message in messages) {
      final role = message['role'];
      if (!const {'system', 'user', 'assistant', 'tool'}.contains(role) ||
          message['content'] is! String && !(role == 'assistant' && message['tool_calls'] is List)) {
        return denied();
      }
    }
    final token = await grant.token();
    if (token == null || db.isSimulation) return denied();
    final fence = await db.captureBrainWorkFence(settingKeys: npc != null ? const [] : const [
      'deepseek_model', 'deepseek_reasoning_effort', 'model', 'reasoning_effort',
      'personality_base_key', 'personality_posture_key',
    ]);
    if (fence == null) return denied();
    final profile = await secure.readFirstProfile();
    final plan = await FirstChannelPlan.read(secure);
    final official = profile.apiKey.isNotEmpty && DeepSeekClient.isOfficialEndpoint(profile.endpoint) &&
        Uri.parse(profile.endpoint).scheme == 'https';
    if (!official && !plan.active) return _status(id, 'offline');
    final identity = decisionHash([key['saveId'], key['branch'], key['residentId']]);
    final session = decisionHash(key['epoch']!);
    final request = decisionHash(id);
    final wake = decisionHash(key['wake']!);
    final step = decisionHash([key['task'], wake, seq]);
    final automatic = key['origin'] == 'auto';
    final notebook = npc == null ? ValleyNotebook(db, link: grant.link) : null;
    ValleyNotebookSnapshot? notes;
    ValleyGameViews? visual;
    String? owner;
    bool live() => !cancellation.isCancelled && remaining() > 0;
    Future<bool> connected() async => live() && await current(id) && live();
    Future<bool> authorized({bool opening = false, bool recheckView = true}) async {
      if (!await connected() || !await db.brainWorkFenceCurrent(fence)) return false;
      final saved = await grant.link.inspect(currentTurn: connected);
      if (saved.identity != identity || saved.revision != key['revision']) return false;
      final look = visual;
      if (recheckView && look != null && !await look.session.current()) return false;
      final attached = notes;
      if (attached != null && !await notebook!.current(attached, verifiedIdentity: identity)) return false;
      final state = automatic ? await play.status() : null;
      // "unknown" keeps the game mutex busy, but is not proof of a live
      // owner. A visible game or a manual takeover can also set a reason.
      if (state != null && (!state.enabled || !const {'starting', 'running'}.contains(state.status) ||
          state.reason.isNotEmpty || state.task != key['task'])) return false;
      final source = decisionHash([token, identity, key['origin'], key['task'], state?.epoch, fence.identity]);
      owner ??= source;
      return owner == source && await grant.token() == token &&
          await secure.readFirstProfile() == profile &&
          (await FirstChannelPlan.read(secure)).fingerprint == plan.fingerprint &&
          await grant.admit(token, session, source, check: opening) &&
          await db.brainWorkFenceCurrent(fence) && await connected();
    }

    // A catalogue read already checks the game's signed view stamp, binding
    // and replay grant. Keep this nested guard local to the live decision
    // instead of opening another fishing read and play service at each end.
    // Never use this guard for a look. The enclosing decision still performs
    // full checks on entry, after setup, at every send and before returning.
    Future<bool> catalogueActive() async {
      final source = owner;
      return source != null && await connected() &&
          await db.brainWorkFenceCurrent(fence) && await grant.token() == token &&
          (!automatic || await play.enabled()) &&
          await grant.admit(token, session, source, check: false) && live();
    }

    if (!await authorized(opening: check)) return denied();
    if (check) return _status(id, 'ok', npcGrant: await grant.npcGrantFor(token));
    notes = await notebook?.forDecision(identity, messages.reversed
        .where((m) => m['role'] != 'system' && m['content'] is String)
        .take(3).map((m) => m['content'] as String).join(' '));
    if (!live()) return denied();
    if (!await grant.reserve(token, session, request, step, wake, seq)) return denied();
    outcome = 'not_sent'; // Unique reservation, no paid operation admitted yet.

    Future<bool> npcCurrent() async => npc == null || await grant.npcGrantFor(token) == npc.nonce;
    Future<String> sourceChanged() async {
      // Only consume a revoked town step if the underlying game session is
      // still permitted and no provider request could have been dispatched.
      if (npc != null && outcome == 'not_sent' && await authorized() &&
          await grant.skipRevokedNpc(token, session, request, npc.nonce)) {
        _note(id, 'denied');
        return _status(id, 'denied', outcome: 'not_sent', npcLocal: true);
      }
      return denied('source_changed');
    }
    if (!await npcCurrent()) return sourceChanged();

    final deadline = Timer(Duration(milliseconds: remaining()), () {
      if (!cancellation.isCancelled) _note(id, 'dart_deadline');
      cancellation.cancel();
    });
    final client = clientFactory?.call() ?? DeepSeekClient(secureConfig: secure,
      abortWhen: () async => !live() || !await db.brainWorkFenceCurrent(fence) || await grant.token() != token,
      onUsage: (event) => ModelUsageTelemetry.record(db, event));
    try {
      if (npc == null && data['savedViews'] == true && (names.contains('see') || names.contains('wardrobe'))) {
        final looks = data['looks'];
        final observing = seq > 1 && looks is List && looks.isNotEmpty;
        try {
          final session = await (vision ?? ValleyVision(db,link:grant.link)).session(
              observing ? () => authorized(recheckView:false) : catalogueActive);
          if (session.scope.identity == identity && session.scope.revision == key['revision']) {
            visual = ValleyGameViews(session,wake,seq);
          }
        } catch (_) {
          // Text-only play remains available when the user has not allowed images.
        }
        if (data['savedReplays']==true && names.contains('see')) await visual?.offerReplay();
        if (observing && visual != null) {
          // Even if the text model is subsequently blocked, the look may
          // already have contacted the vision provider.
          outcome = 'unknown';
          await visual.observe(looks,messages,request);
        }
        if (visual != null && !await authorized()) return denied('source_changed');
        await visual?.session.adopted('used');
      }
      var posts = 0;
      late final FirstChannelSession route;
      bool maySend() => posts == 0 || (posts == 1 && route.routeDecision == 'exhausted' &&
          FirstChannelFailure(200, int.tryParse(route.routeReason ?? '') ?? 0).fundsExhausted);
      route = FirstChannelSession(expectedPlanFingerprint: plan.fingerprint, onAttempt: () {
        // Only an explicit subscription quota denial is safe to follow by
        // an official request. No blind retry on disconnect or timeout.
        if (!maySend()) throw const GenerationSourceChangedException();
      });
      Future<bool> beforeSend() async {
        // Also guard the transport's optional-tool compatibility retry,
        // which does not go through FirstChannelSession.onAttempt.
        if (!maySend() || (route.routeProvider != FirstChannelPlan.provider && !official)) return false;
        if (!await authorized()) return false;
        if (posts == 0 && !await grant.transition(token, session, request, 'reserved', 'sent',
            npcGrant: npc?.nonce)) {
          return false;
        }
        // Do not infer non-delivery from a timeout, cancellation or a
        // second route check once a first send may have taken place.
        outcome = 'unknown';
        posts++;
        final ready = await connected() && await grant.token() == token && await npcCurrent() && live();
        if (ready) _note(id, 'send_ready');
        return ready;
      }
      final calls = AgentNativeToolCallAccumulator();
      final content = StringBuffer();
      var done = false;
      String? finish;
      await for (final delta in client.streamChat(
        apiKey: profile.apiKey, endpoint: profile.endpoint, requestProvider: ChatApiProvider.deepSeek,
        model: npc == null ? await FirstChannelModel.read(db) : DeepSeekModelProfile.flash,
        effort: npc == null ? await FirstChannelModel.readEffort(db) : ReasoningEffort.low,
        firstChannelRole: npc == null ? FirstChannelRole.first : FirstChannelRole.flash,
        thinking: npc == null, maxTokens: npc?.maxTokens,
        firstChannelSession: route, messages: npc?.messages ??
            _residentTurn(messages, fence.expectedSettings, automatic, notes, visual),
        tools: visual?.withReplay(tools) ?? tools, sourceCurrent: beforeSend,
        cancellationToken: cancellation, requestTimeout: Duration(milliseconds: remaining()),
        usageLane: npc?.lane ?? 'valley_decision', usageExecutionId: request,
      )) {
        content.write(delta.content);
        calls.addAll(delta.toolCallDeltas);
        finish = delta.finishReason ?? finish;
        done = delta.done;
      }
      _note(id, 'stream_end');
      final complete = done && const {'stop', 'tool_calls'}.contains(finish);
      String invalid() {
        _note(id, 'bad_response');
        // A complete but unusable response did not deliver an action.
        // This is not evidence of zero cost.
        return _status(id, 'failed', outcome: complete ? 'rejected' : 'unknown');
      }
      final text = npc == null ? content.toString() : npc.result(content.toString());
      if (!complete || text == null || (npc != null && (finish != 'stop' || !calls.isEmpty)) ||
          calls.isEmpty && (finish == 'tool_calls' || text.trim().isEmpty)) {
        return invalid();
      }
      final ids = <String>{};
      final output = <_Json>[];
      for (final call in calls.build(limit: calls.length)) {
        if (!names.contains(call.name) || call.id.trim().isEmpty || !ids.add(call.id)) return invalid();
        final args = jsonDecode(call.arguments);
        if (args is! _Json) return invalid();
        output.add({'id': call.id, 'name': call.name, 'arguments': args});
      }
      final tickets = visual?.tickets(output);
      final available = npc == null ? await grant.npcGrantFor(token) : null;
      final reply = jsonEncode({'v': 1, 'id': id, 'status': 'ok',
          'npcGrant': ?available,
          if (tickets != null && tickets.isNotEmpty) 'looks':tickets,
          'content': text.isEmpty ? null : text, 'toolCalls': output});
      if (utf8.encode(reply).length > 98304) return invalid();
      if (!await authorized()) return denied('source_changed');
      if (!await grant.transition(token, session, request, 'sent', 'returned', npcGrant: npc?.nonce)) return denied();
      if (!await connected() || !await npcCurrent()) return denied('source_changed');
      await visual?.session.adopted('game');
      _note(id, 'return_ready');
      return reply;
    } on GenerationSourceChangedException {
      return sourceChanged();
    } on GenerationSuspendedByRuntimeGateException {
      return denied();
    } on GenerationCancelledByUserException {
      return denied();
    } catch (error) {
      if (!cancellation.isCancelled) {
        _note(id, error is FormatException ? 'bad_response' : 'call_failed');
      }
      return _status(id, 'failed', outcome: outcome);
    } finally {
      deadline.cancel();
      client.close();
    }
  }
}
