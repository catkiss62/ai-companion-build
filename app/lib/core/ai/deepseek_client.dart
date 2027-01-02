import 'package:uuid/uuid.dart';
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import 'chat_api_provider.dart';
import 'cedar_plan_messages.dart';
import 'first_channel_route.dart';
import 'generation_cancellation.dart';
import 'model_profile.dart';
import 'final_reply_route.dart';
import 'thinking_tool_history.dart';
import 'relay_text_tail_guard.dart';
import 'optional_tool_compatibility.dart';
import '../storage/secure_config.dart';
import 'third_channel_client.dart';
import 'third_channel_config.dart';
import 'web_answer_evidence.dart';

class DeepSeekToolCallDelta {
  const DeepSeekToolCallDelta({
    required this.index,
    this.id = '',
    this.name = '',
    this.argumentsFragment = '',
  });

  final int index;
  final String id;
  final String name;
  final String argumentsFragment;
}

class DeepSeekToolCall {
  const DeepSeekToolCall({
    required this.id,
    required this.name,
    required this.arguments,
  });

  final String id;
  final String name;
  final String arguments;

  Map<String, Object?> toAssistantMap() => <String, Object?>{
        'id': id,
        'type': 'function',
        'function': <String, Object?>{
          'name': name,
          'arguments': arguments,
        },
      };
}

class DeepSeekDelta {
  const DeepSeekDelta({
    this.reasoning = '',
    this.content = '',
    this.done = false,
    this.finishReason,
    this.toolCallDeltas = const <DeepSeekToolCallDelta>[],
    this.streamEndReason = '',
  });

  final String reasoning;
  final String content;
  final bool done;
  final String? finishReason;
  final List<DeepSeekToolCallDelta> toolCallDeltas;
  final String streamEndReason;
}

class DeepSeekUsageEvent {
  const DeepSeekUsageEvent({
    required this.lane,
    required this.executionId,
    required this.inputTokens,
    required this.outputTokens,
    required this.cacheHitTokens,
    required this.cacheMissTokens,
    required this.streaming,
    required this.promptShape,
    this.provider = 'unknown',
    this.modelHash = '',
    this.endpointHash = '',
    this.usageLatencyMs = -1,
    this.cacheUsageAvailable = false,
    this.attemptId = '',
    this.reasoningTokens = 0,
  });

  final String lane;
  final String executionId;
  final int inputTokens;
  final int outputTokens;
  final int cacheHitTokens;
  final int cacheMissTokens;
  final bool streaming;
  final DeepSeekPromptShape promptShape;
  final String provider;
  final String modelHash;
  final String endpointHash;
  /// Request start to provider usage report; not first-token latency.
  final int usageLatencyMs;
  final bool cacheUsageAvailable;
  /// One physical request. An execution can include several billed requests.
  final String attemptId;
  final int reasoningTokens;
}

/// Body-free prompt layout telemetry. Hashes make repeated stable segments
/// comparable without persisting prompt text, model output or tool fields.
class DeepSeekPromptShape {
  const DeepSeekPromptShape({
    required this.messages,
    required this.toolCount,
    required this.toolCharacters,
    required this.toolHash,
  });

  static const int version = 2;

  final List<DeepSeekPromptSegmentShape> messages;
  final int toolCount;
  final int toolCharacters;
  final String toolHash;
}

class DeepSeekPromptSegmentShape {
  const DeepSeekPromptSegmentShape({
    required this.index,
    required this.role,
    required this.characters,
    required this.hash,
    this.requestHash = '',
  });

  final int index;
  final String role;
  final int characters;
  final String hash;
  final String requestHash;
}

/// Recheck private, mutable sources for every JSON transport attempt,
/// including subscription retries and an official fallback.
class SourceCheckedSession extends FirstChannelSession {
  SourceCheckedSession(this.sourceCurrent);
  final Future<bool> Function() sourceCurrent;
}

/// A final writer may switch providers. Keep original sources on this one
/// attempt only. Planning, unrelated calls and explicit dialogue are unchanged.
class WebAnswerSession extends FirstChannelSession {
  WebAnswerSession(this.evidence);
  final WebAnswerEvidence evidence;
}

class DeepSeekClient {
  static Future<void> Function(Map<String, Object?> attempt)? planCostRecorder;
  Future<void> _planCost(Map<String, Object?> attempt) async {
    try { await planCostRecorder?.call(attempt); } catch (_) { /* Best effort. */ }
  }

  static Future<void> Function(Map<String, Object?> attempt)? costRecorder;
  final Future<void> Function(Map<String,Object?> attempt)? runCostRecorder;
  Future<void> _cost(Map<String, Object?> attempt) async {
    try { await (runCostRecorder ?? costRecorder)?.call(attempt); } catch (_) { /* Never fail a reply. */ }
  }

  DeepSeekClient({
    this.runCostRecorder,
    this.onMissingJsonUsage,
    this.retryMalformedJson = false,
    http.Client? client,
    http.Client Function()? streamClientFactory,
    http.Client Function()? jsonClientFactory,
    Future<bool> Function()? abortWhen,
    Future<void> Function(DeepSeekUsageEvent event)? onUsage,
    SecureConfig? secureConfig,
    ThirdChannelClient Function()? thirdClientFactory,
    this.relayTailGrace = const Duration(seconds: 2),
  })  : _client = client ?? http.Client(),
        _streamClientFactory = streamClientFactory ?? http.Client.new,
        _jsonClientFactory = jsonClientFactory ?? http.Client.new,
        _abortWhen = abortWhen,
        _onUsage = onUsage,
        _secureConfig = secureConfig ?? SecureConfig.instance,
        _thirdClientFactory = thirdClientFactory;

  static const String defaultEndpoint = 'https://api.deepseek.com/chat/completions';
  static bool isOfficialEndpoint(String url) =>
      Uri.tryParse(url)?.host == Uri.parse(defaultEndpoint).host;

  final http.Client _client;
  final Duration relayTailGrace;
  final bool retryMalformedJson;
  final http.Client Function() _streamClientFactory;
  final http.Client Function() _jsonClientFactory;
  final Future<bool> Function()? _abortWhen;
  final Future<void> Function(DeepSeekUsageEvent event)? _onUsage;
  final Future<void> Function()? onMissingJsonUsage;
  final SecureConfig _secureConfig;
  final ThirdChannelClient Function()? _thirdClientFactory;
  final Set<ThirdChannelClient> _thirdClients = {};

  Future<ThirdChannelResponse?> tryThirdChannel({
    required List<Map<String, Object?>> messages,
    required FinalReplyRoute route,
    WebAnswerEvidence? webEvidence,
    SecureConfig? secure,
    List<Map<String, Object?>> tools = const [], String? toolChoice,
    int? maxTokens,
    GenerationCancellationToken? cancellationToken,
    Future<bool> Function()? current,
    Future<bool> Function()? sourceCurrent,
    String usageLane = 'final_reply', String usageExecutionId = '',
  }) async {
    route.usedThirdChannel = false;
    route.thirdChannelIncomplete = false;
    if (!route.thirdChannelAvailable) return null;
    final configStore = secure ?? _secureConfig;
    ThirdChannelConfig config;
    try { config = await configStore.readThirdChannel(); }
    catch (_) { return null; } // Optional, absent on an unconfigured device.
    if (!config.enabled) return null;
    route.thirdAttempted = true;
    route.currentProvider = 'third_channel';
    final prepared = FinalReplyRoute.prepareMessages(messages);
    final prompt = webEvidence?.prepare(prepared, model: config.requestedModel,
        tools: tools, outputTokens: maxTokens ?? 8192) ?? prepared;
    final shape = _promptShape(prompt, tools);
    Future<bool> valid() async =>
      (current == null || await current()) &&
      (_abortWhen == null || !await _abortWhen!()) &&
      (await configStore.readThirdChannel()).encode() == config.encode();
    final requestId = const Uuid().v4();
    final client = _thirdClientFactory?.call() ?? ThirdChannelClient(onUsage: (usage, attempt, elapsed) async {
      await _onUsage?.call(DeepSeekUsageEvent(lane: usageLane, executionId: usageExecutionId,
        attemptId: '$requestId:$attempt',
        inputTokens: usage.input, outputTokens: usage.output, reasoningTokens: usage.reasoning,
        cacheHitTokens: 0, cacheMissTokens: 0, streaming: true, promptShape: shape,
        provider: 'third_channel', modelHash: sha256.convert(utf8.encode(config.requestedModel)).toString(),
        endpointHash: sha256.convert(utf8.encode(config.endpoint.toString())).toString(), usageLatencyMs: elapsed));
    });
    _thirdClients.add(client);
    try {
      final result = await client.complete(config: config, messages: prompt, tools: tools,
        toolChoice: toolChoice, maxTokens: maxTokens ?? 8192,
        cancellation: cancellationToken, current: valid, sourceCurrent: sourceCurrent,
        onDiagnostic: route.onThirdDiagnostic);
      route.thirdModelName = config.requestedModel;
      route.usedThirdChannel = true;
      route.thirdChannelIncomplete = result.incomplete;
      return result;
    } on GenerationCancelledByUserException { rethrow; }
    on GenerationSuspendedByRuntimeGateException { rethrow; }
    catch (error) { route.recordThirdFailure(error, code: error is ThirdChannelFailure ? error.code : 'unknown'); return null; }
    finally { _thirdClients.remove(client); client.close(); }
  }
  final Set<http.Client> _streamClients = <http.Client>{};

  Stream<DeepSeekDelta> streamChat({
    required String apiKey,
    required DeepSeekModelProfile model,
    required ReasoningEffort effort,
    required List<Map<String, Object?>> messages,
    String endpoint = defaultEndpoint,
    ChatApiProvider? requestProvider,
    String? modelName,
    bool thinking = true,
    int? maxTokens,
    List<Map<String, Object?>> tools = const <Map<String, Object?>>[],
    String? toolChoice,
    GenerationCancellationToken? cancellationToken,
    Duration requestTimeout = const Duration(seconds: 120),
    String usageLane = 'unclassified',
    String usageExecutionId = '',
    bool useLatestUsageReport = false,
    FinalReplyRoute? finalReplyRoute,
    SecureConfig? thirdChannelSecure,
    GenerationCancellationToken? thirdCancellationToken,
    Future<bool> Function()? thirdChannelCurrent,
    Future<bool> Function()? sourceCurrent,
    FirstChannelRole firstChannelRole = FirstChannelRole.first,
    FirstChannelSession? firstChannelSession,
  }) async* {
    final webEvidence = firstChannelSession is WebAnswerSession ? firstChannelSession.evidence : null;
    if (finalReplyRoute != null) {
      final third = await tryThirdChannel(messages: messages, route: finalReplyRoute,
        webEvidence: webEvidence,
        secure: thirdChannelSecure, current: thirdChannelCurrent, sourceCurrent: sourceCurrent,
        tools: tools, toolChoice: toolChoice, maxTokens: maxTokens,
        cancellationToken: thirdCancellationToken ?? cancellationToken, usageLane: usageLane, usageExecutionId: usageExecutionId);
      if (third != null) {
        yield DeepSeekDelta(reasoning: third.reasoning, content: third.content,
          finishReason: third.finishReason, done: true, streamEndReason: 'third_channel_done',
          toolCallDeltas: [for (var i = 0; i < third.toolCalls.length; i++)
            DeepSeekToolCallDelta(index: i, id: third.toolCalls[i]['id'] as String,
              name: (third.toolCalls[i]['function'] as Map)['name'] as String,
              argumentsFragment: (third.toolCalls[i]['function'] as Map)['arguments'] as String)]);
        return;
      }
    }
    final provider = requestProvider ?? ChatApiProvider.fromEndpoint(endpoint);
    // Explicit second, independent and pinned calls can never enter the plan.
    final role = provider.isGeminiRelay ? FirstChannelRole.direct : firstChannelRole;
    final session = firstChannelSession ?? FirstChannelSession();
    final modelId = provider.effectiveModel(model, configuredModel: modelName);
    yield* session.stream<DeepSeekDelta>(
      secure: thirdChannelSecure ?? _secureConfig,
      apiKey: apiKey, endpoint: endpoint, model: modelId, role: role,
      usageLane: usageLane, timeout: requestTimeout, cancellationToken: cancellationToken,
      current: () async => !_closed && !((await _abortWhen?.call()) ?? false) &&
          (thirdChannelCurrent == null || await thirdChannelCurrent()),
      send: (target, remaining) {
        if (finalReplyRoute != null) {
          if (!provider.isGeminiRelay) {
            finalReplyRoute.firstModelName = target.model;
            finalReplyRoute.firstFallbackReason = session.fallbackReason;
          }
          finalReplyRoute.currentProvider = target.isPlan ? FirstChannelPlan.provider : provider.name;
        }
        final grounded = webEvidence?.prepare(messages, model: target.model,
            tools: tools, outputTokens: maxTokens ?? 8192, plan: target.isPlan,
            official: !provider.isGeminiRelay && isOfficialEndpoint(target.endpoint));
        return _streamOnce(target: target, provider: provider, messages: grounded ?? messages,
          sourceCurrent: sourceCurrent,
          effort: effort, thinking: thinking, maxTokens: maxTokens,
          tools: tools, toolChoice: toolChoice, cancellationToken: cancellationToken,
          requestTimeout: remaining, usageLane: usageLane, usageExecutionId: usageExecutionId,
          useLatestUsageReport: target.isPlan || useLatestUsageReport);
      },
    );
  }

  Stream<DeepSeekDelta> _streamOnce({
    required Future<bool> Function()? sourceCurrent,
    required FirstChannelTarget target, required ChatApiProvider provider,
    required List<Map<String, Object?>> messages, required ReasoningEffort effort,
    required bool thinking, int? maxTokens,
    List<Map<String, Object?>> tools = const [], String? toolChoice,
    GenerationCancellationToken? cancellationToken, required Duration requestTimeout,
    required String usageLane, required String usageExecutionId,
    required bool useLatestUsageReport,
  }) async* {
    final apiKey = target.apiKey;
    final endpoint = target.endpoint;
    // Historical validator token: provider.effectiveModel(model)
    final effectiveModel = target.model;
    final plan = target.isPlan;
    final offeredTools = _canonicalTools(tools);
    final optionalEntry = (toolChoice == null || toolChoice == 'auto') &&
        OptionalToolCompatibility.isOptionalEntry(offeredTools);
    // Hash configuration identity; API credentials never enter diagnostics.
    final capabilityKey=sha256.convert(utf8.encode('$endpoint\u0000$effectiveModel\u0000${apiKey.trim()}')).toString();
    final canonicalTools = optionalEntry && OptionalToolCompatibility.plainChat(capabilityKey)
        ? const <Map<String,Object?>>[] : offeredTools;
    // Keep prior assistant turns identical during first-channel work planning
    // and delivery. Relay and third-channel transports retain their own shapes.
    final workDelivery = usageLane == 'commission_final_reply' &&
        provider == ChatApiProvider.deepSeek;
    final prepared = ThinkingToolHistory.prepare(
      provider.isGeminiRelay ? FinalReplyRoute.prepareMessages(messages) : messages,
      thinking: thinking, toolsOffered: canonicalTools.isNotEmpty || workDelivery);
    final requestMessages = CedarPlanMessages.prepare(prepared, isPlan: plan, usageLane: usageLane);
    final promptShape = _promptShape(requestMessages, canonicalTools);
    FirstChannelAttempt? attempt;
    final request = http.Request('POST', Uri.parse(endpoint))
      ..followRedirects = !plan
      ..headers.addAll({
        'Content-Type': 'application/json',
        'Accept': 'text/event-stream',
        'Authorization': 'Bearer ${apiKey.trim()}',
      })
      ..body = jsonEncode({
        'model': effectiveModel,
        'messages': requestMessages,
        ...provider.thinkingRequestFields(
          thinking: thinking,
          effort: effort,
          modelName: effectiveModel,
        ),
        if (maxTokens != null) (plan ? 'max_completion_tokens' : 'max_tokens'): maxTokens,
        if (canonicalTools.isNotEmpty) 'tools': canonicalTools,
        if (canonicalTools.isNotEmpty && (!plan || (toolChoice != null && toolChoice != 'auto')))
          'tool_choice': toolChoice ?? 'auto',
        'stream': true,
        // DeepSeek documents this OpenAI-compatible accounting option. The
        // third-party Gemini relay is kept byte-for-byte compatible with its
        // established request shape; if it volunteers usage we still record
        // it, but diagnostics must never make the final reply fail.
        if (!provider.isGeminiRelay)
          'stream_options': const <String, Object?>{'include_usage': true},
      });

    // One client per stream lets a user cancellation close only this model
    // request. JSON maintenance calls and a later chat turn remain unaffected.
    final streamClient = _streamClientFactory();
    _streamClients.add(streamClient);
    final usageClock = Stopwatch()..start();
    final costAttempt = <String, Object?>{'id': const Uuid().v4(),
      'at': DateTime.now().millisecondsSinceEpoch, 'model': effectiveModel,
      'endpoint': endpoint, 'lane': usageLane};
    final billable = !plan && !provider.isGeminiRelay;
    Future<void> recordAttempt() async {
      if (plan) { await _planCost(costAttempt); }
      else if (billable || runCostRecorder != null) { await _cost(costAttempt); }
    }
    DeepSeekUsageEvent? latestUsage;
    Map? latestRawUsage;
    Future<void> recordUsage(DeepSeekUsageEvent? event, Object? raw) async {
      if (event != null) {
        try {
          await _onUsage?.call(event);
        } catch (_) {
          // Accounting is diagnostic-only and must never fail a reply.
        }
      }
      if (plan && raw is Map) {
        await _planCost({...costAttempt, 'usage':raw});
      } else if ((billable || runCostRecorder != null) && raw is Map) {
        await _cost({...costAttempt, 'usage': raw});
      }
    }
    Future<void> flushLatestUsage() async {
      final raw = latestRawUsage;
      if (raw == null) return;
      final event = latestUsage;
      latestUsage = null;
      latestRawUsage = null;
      await recordUsage(event, raw);
    }
    var runtimeGateAborted = false;
    var gateCheckRunning = false;
    Timer? runtimeGateTimer;
    if (cancellationToken != null) {
      unawaited(cancellationToken.whenCancelled.then((_) {
        if (useLatestUsageReport) unawaited(flushLatestUsage());
        streamClient.close();
      }));
    }
    final abortWhen = _abortWhen;
    if (abortWhen != null) {
      Future<void> checkRuntimeGate() async {
        if (gateCheckRunning || runtimeGateAborted) return;
        gateCheckRunning = true;
        try {
          if (await abortWhen()) {
            runtimeGateAborted = true;
            streamClient.close();
          }
        } catch (_) {
          // A diagnostic gate check must never break an otherwise valid call.
        } finally {
          gateCheckRunning = false;
        }
      }

      runtimeGateTimer = Timer.periodic(
        const Duration(milliseconds: 250),
        (_) => unawaited(checkRuntimeGate()),
      );
      unawaited(checkRuntimeGate());
    }

    try {
      cancellationToken?.throwIfCancelled();
      if (sourceCurrent == null) await recordAttempt();
      if (sourceCurrent != null) await requireCurrentSource(sourceCurrent);
      cancellationToken?.throwIfCancelled();
      if (_closed || runtimeGateAborted) throw const GenerationSuspendedByRuntimeGateException();
      Duration startupLeft() {
        if (!plan) return requestTimeout;
        final left = requestTimeout - usageClock.elapsed;
        if (left <= Duration.zero) throw TimeoutException('订阅首帧超时');
        return left;
      }
      final sendTimeout = startupLeft();
      attempt = target.trace?.begin(plan: plan, official: isOfficialEndpoint(endpoint),
        mode: 'stream', thinking: thinking, tools: canonicalTools.isNotEmpty,
        adapted: !identical(prepared, requestMessages),
        correction: messages.isNotEmpty && messages.last['role'] == 'user',
        gameStep: usageExecutionId,
        userMessage: requestMessages.any((m) => m['role'] == 'user'));
      final pending = cancelWithToken(
        streamClient.send(request).timeout(sendTimeout), cancellationToken,
      );
      // A revoked source must cost zero attempts. Keep the final check adjacent
      // to dispatch, then persist even if that request disconnects without usage.
      final recording = sourceCurrent == null ? null : recordAttempt();
      final response = await (recording == null
          ? pending
          : pending.whenComplete(() => recording));
      attempt?.status(response.statusCode);
      cancellationToken?.throwIfCancelled();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final body = await response.stream.bytesToString().timeout(startupLeft());
        final plainChat = optionalEntry && canonicalTools.isNotEmpty &&
            OptionalToolCompatibility.explicitlyUnsupported(response.statusCode,body);
        if (plan) {
          try {
            FirstChannelFailure.check(response.statusCode, body);
          } on FirstChannelFailure catch (failure) {
            // An explicit business denial takes precedence over message text.
            if (!plainChat || (failure.code != 0 && failure.code != response.statusCode)) rethrow;
          }
        }
        if (plainChat) {
          cancellationToken?.throwIfCancelled();
          if(runtimeGateAborted)throw const GenerationSuspendedByRuntimeGateException();
          OptionalToolCompatibility.remember(capabilityKey);
          // The session, not this transport, owns the plan's second attempt.
          if (plan) throw PlanOptionalToolRejected(response.statusCode);
          // No deltas have been published. One same-provider retry, with the
          // optional entry removed, cannot duplicate a response or tool action.
          attempt?.finish();
          yield* _streamOnce(target:target,provider:provider,effort:effort,messages:messages,
            sourceCurrent:sourceCurrent,
            thinking:thinking,maxTokens:maxTokens,cancellationToken:cancellationToken,
            requestTimeout:requestTimeout,usageLane:usageLane,usageExecutionId:usageExecutionId,
            useLatestUsageReport:useLatestUsageReport);
          return;
        }
        throw DeepSeekException(response.statusCode, _extractError(body));
      }

      // Transport keepalives are not model progress. Apply the deadline to
      // parsed deltas, otherwise comments/empty SSE frames can wait forever.
      // A transform can cancel its upstream immediately on timeout. An inner
      // async* generator filtering endless keepalives would delay cancellation
      // until its next yield, recreating the very hang this deadline prevents.
      var tailDeadline = false;
      final decoded = plan
          ? FirstChannelFailure.decodeSse(response.stream)
          : response.stream.transform(utf8.decoder);
      Stream<String> lines = decoded.transform(const LineSplitter());
      if (provider.isGeminiRelay && canonicalTools.isEmpty &&
          const {'final_reply', 'proactive_final_reply'}.contains(usageLane)) {
        lines = RelayTextTailGuard(grace: relayTailGrace).bind(lines, onDeadline: () {
          tailDeadline = true;
          streamClient.close();
        });
      }
      var received = false;
      var errorEvent = false;
      final deltas = lines
          .asyncMap<DeepSeekDelta?>((rawLine) async {
          cancellationToken?.throwIfCancelled();
          final line = rawLine.trim();
          if (line.startsWith('{')) {
            // Some OpenAI-compatible endpoints send a single JSON error
            // instead of SSE, still with HTTP 200.
            if (plan) FirstChannelFailure.check(200, line);
            final frame = jsonDecode(line);
            if (frame is Map) _checkResponseError(frame);
            throw const FormatException('接口未返回流式数据');
          }
          if (errorEvent && (line.isEmpty || line.startsWith('event:'))) {
            throw const FormatException('接口返回错误事件');
          }
          if (line.startsWith('event:')) {
            errorEvent = line.substring(6).trim() == 'error';
            return null;
          }
          if (line.isEmpty || !line.startsWith('data:')) return null;
          final payload = line.substring(5).trim();
          if (payload.isEmpty) return null;
          if (payload == '[DONE]') {
            if (errorEvent) throw const FormatException('接口返回错误事件');
            return DeepSeekDelta(done: true, streamEndReason:
                tailDeadline ? 'relay_tail_deadline' : 'done');
          }
          final json = plan ? FirstChannelFailure.decodeEnvelope(payload) : jsonDecode(payload);
          if (json is! Map<String,dynamic>) throw const FormatException('流式响应格式有误');
          if (plan) FirstChannelFailure.checkFrame(200, json);
          _checkResponseError(json, errorEvent: errorEvent);
          final usage = _usageEvent(
            json['usage'],
            lane: usageLane,
            executionId: usageExecutionId,
            attemptId: costAttempt['id'] as String,
            streaming: true,
            promptShape: promptShape,
            provider: plan ? FirstChannelPlan.provider : provider.storageValue,
            modelHash: _shortHash(effectiveModel),
            endpointHash: _endpointHash(endpoint),
            usageLatencyMs: usageClock.elapsedMilliseconds,
          );
          final rawUsage = json['usage'];
          attempt?.usage(rawUsage);
          if (useLatestUsageReport) {
            // Some relays send cumulative counts during generation or repeat the
            // finish frame's receipt in their tail. Keep the last real snapshot.
            if (rawUsage is Map && (usage != null || latestUsage == null)) {
              latestUsage = usage;
              latestRawUsage = rawUsage;
            }
          } else if (rawUsage is Map) {
            await recordUsage(usage, rawUsage);
          }
          final choices = json['choices'];
          if (choices == null || (choices is List && choices.isEmpty)) return null;
          if (choices is! List || choices.first is! Map<String,dynamic>) {
            throw const FormatException('流式结果格式有误');
          }
          final first = choices.first as Map<String, dynamic>;
          if (plan && first['delta'] != null && first['delta'] is! Map) {
            throw const FormatException('订阅增量格式有误');
          }
          final delta =
              (first['delta'] as Map?)?.cast<String, dynamic>() ?? const {};
          if (plan && ((delta['tool_calls'] != null && delta['tool_calls'] is! List) ||
              [delta['content'], delta['reasoning_content'], first['finish_reason']]
                  .any((v) => v != null && v is! String))) {
            throw const FormatException('订阅输出字段格式有误');
          }
          final reasoning = delta['reasoning_content'] as String? ?? '';
          final content = delta['content'] as String? ?? '';
          final finishReason = first['finish_reason'] as String?;
          final toolCallDeltas = <DeepSeekToolCallDelta>[];
          final rawToolCalls = delta['tool_calls'];
          if (rawToolCalls is List) {
            if (plan && rawToolCalls.any((c) => c is! Map)) {
              throw const FormatException('订阅工具调用格式有误');
            }
            for (final rawCall in rawToolCalls.whereType<Map>()) {
              final call = rawCall.cast<String, dynamic>();
              if (plan && ((call['function'] != null && call['function'] is! Map) ||
                  (call['index'] != null && call['index'] is! int))) {
                throw const FormatException('订阅工具结构有误');
              }
              final function =
                  (call['function'] as Map?)?.cast<String, dynamic>() ?? const {};
              if (plan && [call['id'], function['name'], function['arguments']]
                  .any((v) => v != null && v is! String)) {
                throw const FormatException('订阅工具参数格式有误');
              }
              toolCallDeltas.add(DeepSeekToolCallDelta(
                index: (call['index'] as num?)?.toInt() ?? 0,
                id: call['id'] as String? ?? '',
                name: function['name'] as String? ?? '',
                argumentsFragment: function['arguments'] as String? ?? '',
              ));
            }
          }
          if (reasoning.isNotEmpty ||
              content.isNotEmpty ||
              toolCallDeltas.isNotEmpty ||
              finishReason != null) {
            return DeepSeekDelta(
              reasoning: reasoning,
              content: content,
              finishReason: finishReason,
              toolCallDeltas: toolCallDeltas,
            );
          }
          return null;
        }).where((delta) => delta != null).cast<DeepSeekDelta>();
      // A slow header must not reset the entire first-output budget. Restore
      // the ordinary idle timeout as soon as useful output starts flowing.
      final iterator = StreamIterator(deltas);
      // Preserve a story's indentation, but never pin a provider solely on a
      // newline or a blank reasoning frame. The first-output timer keeps running.
      final leadingText = StringBuffer(), leadingReasoning = StringBuffer();
      try {
        while (true) {
          final wait = received ? requestTimeout : startupLeft();
          if (!await iterator.moveNext().timeout(wait)) {
            if (errorEvent) throw const FormatException('接口返回错误事件');
            break;
          }
          var delta = iterator.current;
          if (plan && !received) {
            if (delta.content.trim().isEmpty && delta.reasoning.trim().isEmpty &&
                delta.toolCallDeltas.isEmpty) {
              if (delta.done) break;
              if (delta.finishReason != null && delta.finishReason != 'stop') {
                throw IncompleteJsonCompletionException(delta.finishReason!);
              }
              leadingText.write(delta.content);
              leadingReasoning.write(delta.reasoning);
              continue;
            }
            if (leadingText.isNotEmpty || leadingReasoning.isNotEmpty) {
              delta = DeepSeekDelta(
                content: leadingText.toString() + delta.content,
                reasoning: leadingReasoning.toString() + delta.reasoning,
                toolCallDeltas: delta.toolCallDeltas,
                finishReason: delta.finishReason, done: delta.done,
                streamEndReason: delta.streamEndReason,
              );
            }
          }
          received = true;
          if (delta.content.trim().isNotEmpty || delta.reasoning.trim().isNotEmpty ||
              delta.toolCallDeltas.isNotEmpty) {
            attempt?.output();
          }
          final finish = delta.finishReason?.trim().toLowerCase() ?? '';
          if (finish.isNotEmpty && finish != 'stop' && finish != 'tool_calls') {
            attempt?.truncated();
          } else if (delta.done || finish.isNotEmpty) {
            attempt?.complete();
          }
          yield delta;
          if (delta.done) break;
        }
      } finally {
        await iterator.cancel();
      }
    } catch (error) {
      if (error is DeepSeekException) attempt?.status(error.statusCode);
      attempt?.failed(error, cancelled: cancellationToken?.isCancelled ?? false,
          suspended: runtimeGateAborted, incomplete: error is IncompleteJsonCompletionException);
      if (cancellationToken?.isCancelled ?? false) {
        throw const GenerationCancelledByUserException();
      }
      if (runtimeGateAborted) {
        throw const GenerationSuspendedByRuntimeGateException();
      }
      rethrow;
    } finally {
      runtimeGateTimer?.cancel();
      attempt?.finish(cancelled: cancellationToken?.isCancelled ?? false, suspended: runtimeGateAborted);
      _streamClients.remove(streamClient);
      streamClient.close();
      if (useLatestUsageReport) await flushLatestUsage();
    }
  }

  Future<Map<String, dynamic>> jsonCompletion({
    required String apiKey,
    required DeepSeekModelProfile model,
    required List<Map<String, Object?>> messages,
    String endpoint = defaultEndpoint,
    ChatApiProvider? requestProvider,
    String? modelName,
    bool thinking = false,
    ReasoningEffort effort = ReasoningEffort.high,
    // Short non-thinking JSON calls keep the existing default. Complex
    // reasoning or long translations may explicitly defer to the provider.
    int? maxTokens = 1400,
    GenerationCancellationToken? cancellationToken,
    Duration requestTimeout = const Duration(seconds: 120),
    String usageLane = 'unclassified',
    String usageExecutionId = '',
    FirstChannelRole firstChannelRole = FirstChannelRole.first,
    FirstChannelSession? firstChannelSession,
  }) async {
    final provider = requestProvider ?? ChatApiProvider.fromEndpoint(endpoint);
    final role = provider.isGeminiRelay ? FirstChannelRole.direct : firstChannelRole;
    final session = firstChannelSession ?? FirstChannelSession();
    Future<Map<String, dynamic>> request(FirstChannelTarget target, Duration requestTimeout) async {
      final effectiveModel = target.model;
      final apiKey = target.apiKey;
      final endpoint = target.endpoint;
      final plan = target.isPlan;
      final requestMessages = CedarPlanMessages.prepare(messages, isPlan: plan, usageLane: usageLane);
      FirstChannelAttempt? attempt;
      final promptShape = _promptShape(
        requestMessages,
        const <Map<String, Object?>>[],
      );
      final abortWhen = _abortWhen;
      final ownsClient = cancellationToken != null || abortWhen != null;
      final requestClient = ownsClient ? _jsonClientFactory() : _client;
      final usageClock = Stopwatch()..start();
      final costAttempt = <String, Object?>{'id': const Uuid().v4(),
        'at': DateTime.now().millisecondsSinceEpoch, 'model': effectiveModel,
        'endpoint': endpoint, 'lane': usageLane};
      final billable = !plan && !provider.isGeminiRelay;
      var runtimeGateAborted = false;
      var gateCheckRunning = false;
      Timer? runtimeGateTimer;
      if (cancellationToken != null) {
        unawaited(cancellationToken.whenCancelled.then((_) {
          requestClient.close();
        }));
      }
      if (abortWhen != null) {
        Future<void> checkRuntimeGate() async {
          if (gateCheckRunning || runtimeGateAborted) return;
          gateCheckRunning = true;
          try {
            if (await abortWhen()) {
              runtimeGateAborted = true;
              requestClient.close();
            }
          } catch (_) {
            // Gate probing is best effort; the provider timeout still applies.
          } finally {
            gateCheckRunning = false;
          }
        }

        runtimeGateTimer = Timer.periodic(
          const Duration(milliseconds: 250),
          (_) => unawaited(checkRuntimeGate()),
        );
        unawaited(checkRuntimeGate());
      }
      try {
        cancellationToken?.throwIfCancelled();
        if (plan) { await _planCost(costAttempt); }
        else if (billable || runCostRecorder != null) { await _cost(costAttempt); }
        cancellationToken?.throwIfCancelled();
        if (session is SourceCheckedSession) await requireCurrentSource(session.sourceCurrent);
        cancellationToken?.throwIfCancelled();
        if (_closed || runtimeGateAborted) throw const GenerationSuspendedByRuntimeGateException();
        final payload = jsonEncode({
          'model': effectiveModel,
          'messages': requestMessages,
          ...provider.thinkingRequestFields(
            thinking: thinking, effort: effort, modelName: effectiveModel,
          ),
          if (maxTokens != null) (plan ? 'max_completion_tokens' : 'max_tokens'): maxTokens,
          if (!plan) 'response_format': {'type': 'json_object'},
          'stream': false,
        });
        attempt = target.trace?.begin(plan: plan, official: isOfficialEndpoint(endpoint),
            mode: 'json', thinking: thinking, adapted: !identical(messages, requestMessages),
            userMessage: requestMessages.any((m) => m['role'] == 'user'));
        final response = plan
            ? await target.postPlan(requestClient, payload, requestTimeout - usageClock.elapsed)
            : await requestClient.post(Uri.parse(endpoint), headers: {
                'Content-Type': 'application/json',
                'Authorization': 'Bearer ${apiKey.trim()}',
              }, body: payload).timeout(requestTimeout);
        attempt?.status(response.statusCode);
        cancellationToken?.throwIfCancelled();
        if (runtimeGateAborted) {
          throw const GenerationSuspendedByRuntimeGateException();
        }
        if (plan) FirstChannelFailure.check(response.statusCode, utf8.decode(response.bodyBytes, allowMalformed:true));
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw DeepSeekException(
            response.statusCode,
            _extractError(response.body),
          );
        }
        Map<String, dynamic> root;
        try {
          final decoded = jsonDecode(plan ? utf8.decode(response.bodyBytes) : response.body);
          if (decoded is! Map) throw const FormatException();
          root = decoded.cast<String, dynamic>();
        } on FormatException {
          throw const MalformedJsonCompletionException();
        }
        _checkResponseError(root, streaming: false);
        if (plan) {
          if (root['usage'] is Map) await _planCost({...costAttempt, 'usage': root['usage']});
        } else if (billable || runCostRecorder != null) {
          await _cost({...costAttempt, 'usage': root['usage']});
        }
        attempt?.usage(root['usage']);
        final choices = root['choices'];
        final usage = _usageEvent(
          root['usage'],
          lane: usageLane,
          executionId: usageExecutionId,
          attemptId: costAttempt['id'] as String,
          streaming: false,
          promptShape: promptShape,
          provider: plan ? FirstChannelPlan.provider : provider.storageValue,
          modelHash: _shortHash(effectiveModel),
          endpointHash: _endpointHash(endpoint),
          usageLatencyMs: usageClock.elapsedMilliseconds,
        );
        try {
          if (usage != null) {
            await _onUsage?.call(usage);
          } else {
            await onMissingJsonUsage?.call();
          }
        } catch (_) {
          // Accounting is diagnostic-only and must never fail a reply.
        }
        if (choices is! List || choices.isEmpty) {
          throw const MalformedJsonCompletionException();
        }
        final firstRaw = choices.first;
        if (firstRaw is! Map) {
          throw const MalformedJsonCompletionException();
        }
        final first = firstRaw.cast<String, dynamic>();
        final finishReason = first['finish_reason']?.toString().trim() ?? '';
        // A syntactically valid object may still contain an incomplete result.
        // Some compatible endpoints omit finish_reason; keep those compatible,
        // but never cache or apply a result explicitly marked as interrupted.
        if (finishReason.isNotEmpty && finishReason.toLowerCase() != 'stop') {
          throw IncompleteJsonCompletionException(finishReason);
        }
        final messageRaw = first['message'];
        if (messageRaw is! Map) {
          throw const MalformedJsonCompletionException();
        }
        final message = messageRaw.cast<String, dynamic>();
        final content = message['content'];
        if (content is String && content.trim().isNotEmpty) attempt?.output();
        if (content is! String || content.trim().isEmpty) {
          throw const EmptyJsonCompletionException();
        }
        try {
          final decoded = jsonDecode(content.trim());
          if (decoded is! Map) throw const FormatException();
          attempt?.complete();
          return decoded.cast<String, dynamic>();
        } on FormatException {
          throw const MalformedJsonCompletionException();
        }
      } catch (error) {
        if (error is DeepSeekException) attempt?.status(error.statusCode);
        attempt?.failed(error, cancelled: cancellationToken?.isCancelled ?? false,
            suspended: runtimeGateAborted, empty: error is EmptyJsonCompletionException,
            incomplete: error is IncompleteJsonCompletionException);
        if (cancellationToken?.isCancelled ?? false) {
          throw const GenerationCancelledByUserException();
        }
        if (runtimeGateAborted) {
          throw const GenerationSuspendedByRuntimeGateException();
        }
        rethrow;
      } finally {
        runtimeGateTimer?.cancel();
        attempt?.finish(cancelled: cancellationToken?.isCancelled ?? false, suspended: runtimeGateAborted);
        if (ownsClient) requestClient.close();
      }
    }

    return session.request<Map<String,dynamic>>(
      secure: _secureConfig, apiKey:apiKey, endpoint:endpoint,
      model:provider.effectiveModel(model, configuredModel: modelName),
      role:role, usageLane:usageLane, timeout:requestTimeout,
      current:() async => !_closed && !((await _abortWhen?.call()) ?? false),
      cancellationToken:cancellationToken,
      send:(target,remaining) async {
        try {
          return await request(target,remaining);
        } on MalformedJsonCompletionException catch (error) {
          if (target.isPlan || error is IncompleteJsonCompletionException ||
              !retryMalformedJson || session.planAttempts != 0 ||
              (cancellationToken?.isCancelled ?? false) || (await _abortWhen?.call() ?? false)) rethrow;
          return request(target,remaining);
        }
      },
    );
  }

  // Fail before a same-frame stop, tool fragment or usage-only frame can
  // mask the error. The generation owner keeps any already displayed text.
  static void _checkResponseError(Map frame, {bool errorEvent = false, bool streaming = true}) {
    final choices = frame['choices'];
    final choice = choices is List && choices.isNotEmpty ? choices.first : null;
    final choiceError = choice is Map && choice['error'] != null;
    final failedFinish = choice is Map && choice['finish_reason'] == 'error';
    final status = FirstChannelFailure.embeddedStatus(frame) ??
        (choice is Map && (choiceError || failedFinish) ? FirstChannelFailure.embeddedStatus(choice) : null);
    if (status != null) throw DeepSeekException(status, '接口拒绝了本次请求');
    // Non-streaming JSON records usage and classifies all non-stop reasons
    // together as IncompleteJsonCompletionException before parsing content.
    if (errorEvent || frame['type'] == 'error' || frame['error'] != null ||
        choiceError || (streaming && failedFinish)) {
      throw const FormatException('接口返回错误事件');
    }
  }

  String _extractError(String body) {
    try {
      final parsed = jsonDecode(body) as Map<String, dynamic>;
      final error = parsed['error'];
      if (error is Map && error['message'] is String) {
        return error['message'] as String;
      }
    } catch (_) {
      // Return raw body below.
    }
    return body.length > 500 ? body.substring(0, 500) : body;
  }

  static DeepSeekUsageEvent? _usageEvent(
    Object? raw, {
    required String lane,
    required String executionId,
    required String attemptId,
    required bool streaming,
    required DeepSeekPromptShape promptShape,
    required String provider,
    required String modelHash,
    required String endpointHash,
    required int usageLatencyMs,
  }) {
    if (raw is! Map) return null;
    int value(String key) {
      final n = raw[key];
      return n is num && n.isFinite ? n.toInt() : int.tryParse('$n') ?? 0;
    }
    final prompt = value('prompt_tokens');
    final completion = value('completion_tokens');
    // Some OpenAI-compatible endpoints report only the cached subset of
    // prompt_tokens. Only infer the complement from a valid, inclusive total.
    int? tokens(Object? n) {
      final v = n is num && n.isFinite && n == n.toInt() ? n.toInt() : int.tryParse('$n');
      return v != null && v >= 0 ? v : null;
    }
    final details = raw['prompt_tokens_details'];
    final direct = raw['prompt_cache_hit_tokens'];
    final reportedHit = tokens(direct ?? (details is Map ? details['cached_tokens'] : null));
    final reportedMiss = tokens(raw['prompt_cache_miss_tokens']);
    final hit = reportedHit ?? (direct == null && reportedMiss != null && reportedMiss <= prompt
        ? prompt - reportedMiss : 0);
    final miss = reportedMiss ?? (reportedHit != null && reportedHit <= prompt ? prompt - hit : 0);
    final known = tokens(raw['prompt_tokens']) != null && hit + miss == prompt &&
        (reportedHit != null || reportedMiss != null) &&
        (direct == null || reportedHit != null) &&
        (raw['prompt_cache_miss_tokens'] == null || reportedMiss != null);
    if (prompt == 0 && completion == 0 && hit == 0 && miss == 0) return null;
    return DeepSeekUsageEvent(
      lane: lane.trim().isEmpty ? 'unclassified' : lane.trim(),
      executionId: executionId.trim(),
      attemptId: attemptId,
      inputTokens: prompt,
      outputTokens: completion,
      cacheHitTokens: hit,
      cacheMissTokens: miss,
      streaming: streaming,
      promptShape: promptShape,
      provider: provider,
      modelHash: modelHash,
      endpointHash: endpointHash,
      usageLatencyMs: usageLatencyMs,
      cacheUsageAvailable: known,
    );
  }

  static String _endpointHash(String endpoint) {
    final uri = Uri.tryParse(endpoint);
    if (uri == null) return '';
    // Keep query strings, credentials and fragments out of diagnostic identifiers.
    return _shortHash('${uri.scheme}://${uri.host}:${uri.port}${uri.path}');
  }

  static List<Map<String, Object?>> _canonicalTools(
    List<Map<String, Object?>> tools,
  ) =>
      tools
          .map((tool) => _canonicalValue(tool) as Map<String, Object?>)
          .toList(growable: false);

  static DeepSeekPromptShape _promptShape(
    List<Map<String, Object?>> messages,
    List<Map<String, Object?>> tools,
  ) {
    final segments = <DeepSeekPromptSegmentShape>[];
    for (var index = 0; index < messages.length; index++) {
      final message = messages[index];
      final encoded = _shapeValue(message['content']);
      segments.add(DeepSeekPromptSegmentShape(
        index: index,
        role: message['role']?.toString().trim() ?? '',
        characters: encoded.runes.length,
        hash: _shortHash(encoded),
        // Content alone cannot distinguish tool calls or reasoning continuation.
        requestHash: _shortHash(jsonEncode(_canonicalValue(message))),
      ));
    }
    final encodedTools = tools.isEmpty ? '' : jsonEncode(tools);
    return DeepSeekPromptShape(
      messages: List.unmodifiable(segments),
      toolCount: tools.length,
      toolCharacters: encodedTools.runes.length,
      toolHash: encodedTools.isEmpty ? '' : _shortHash(encodedTools),
    );
  }

  static String _shapeValue(Object? value) => value is String
      ? value
      : jsonEncode(_canonicalValue(value));

  static Object? _canonicalValue(Object? value) {
    if (value is Map) {
      final entries = value.entries
          .map((entry) => MapEntry(entry.key.toString(), entry.value))
          .toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      return <String, Object?>{
        for (final entry in entries)
          entry.key: _canonicalValue(entry.value),
      };
    }
    if (value is List) {
      return value.map(_canonicalValue).toList(growable: false);
    }
    return value;
  }

  static String _shortHash(String value) =>
      sha256.convert(utf8.encode(value)).toString().substring(0, 12);

  bool _closed = false;
  void close() {
    _closed = true;
    for (final client in _thirdClients.toList()) { client.close(); }
    _thirdClients.clear();
    for (final streamClient in _streamClients.toList(growable: false)) {
      streamClient.close();
    }
    _streamClients.clear();
    _client.close();
  }
}

/// A successful HTTP response that never produced the requested JSON body.
/// Keep this deliberately body-free: callers
/// may persist the exception category, so neither reasoning nor prompt data may
/// be carried by the error.
class EmptyJsonCompletionException implements Exception {
  const EmptyJsonCompletionException();

  @override
  String toString() => 'empty_json_completion_content';
}

class MalformedJsonCompletionException implements Exception {
  const MalformedJsonCompletionException();

  @override
  String toString() => 'malformed_json_completion_content';
}

class IncompleteJsonCompletionException extends MalformedJsonCompletionException {
  const IncompleteJsonCompletionException(this.finishReason);
  final String finishReason;

  @override
  String toString() => 'incomplete_json_completion:$finishReason';
}

/// Apply only after the route has exhausted its own fallbacks. A number
/// printed in provider prose is never a credential decision.
bool isModelAccessRejected(Object error) => switch (error) {
  DeepSeekException e => e.statusCode == 401 || e.statusCode == 403,
  FirstChannelFailure e => !e.temporaryRestriction && !e.quotaDenied &&
      (e.status == 401 || e.status == 403 || (e.structuredCode && e.code == 1004)),
  _ => false,
};

class DeepSeekException implements Exception {
  const DeepSeekException(this.statusCode, this.message);
  final int statusCode;
  final String message;

  @override
  String toString() => '聊天 API $statusCode: $message';
}
