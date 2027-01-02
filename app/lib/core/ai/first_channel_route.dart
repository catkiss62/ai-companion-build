import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../storage/secure_config.dart';
import 'background_cost_policy.dart';
import 'generation_cancellation.dart';
import 'm_plan_quota.dart';

part 'first_channel_trace.dart';

/// A role describes who owns a call, independent of the wire protocol.
/// Direct includes the dialogue participants and explicit connection tests.
enum FirstChannelRole { first, work, direct, planTest, flash }

class FirstChannelPlan {
  const FirstChannelPlan({
    this.enabled = false,
    this.apiKey = '',
    this.model = flashModel,
    this.workModel = '',
    this.allowCredits = true,
  });

  static const flashModel = 'DeepSeek-Flash';
  static const endpoint = 'https://api.minimax.cn/v1/chat/completions';
  static const provider = 'minimax_plan';
  final bool enabled, allowCredits;
  final String apiKey, model, workModel;
  bool get active => enabled && apiKey.trim().isNotEmpty && model.trim().isNotEmpty;
  String get fingerprint => sha256.convert(utf8.encode(encode())).toString();

  String encode() => jsonEncode({
    'enabled': enabled, 'api_key': apiKey.trim(), 'model': model.trim(),
    'work_model': workModel.trim(), 'allow_credits': allowCredits,
  });

  factory FirstChannelPlan.decode(String? raw) {
    if (raw == null || raw.trim().isEmpty) return const FirstChannelPlan();
    final data = jsonDecode(raw);
    if (data is! Map || data.length != 5 || data['enabled'] is! bool ||
        data['allow_credits'] is! bool) {
      throw const FormatException('订阅配置格式有误');
    }
    String field(String name) {
      final value = data[name];
      if (value is! String || value.length > 4096 ||
          RegExp(r'[\x00-\x1f\x7f]').hasMatch(value)) {
        throw const FormatException('订阅配置内容有误');
      }
      return value.trim();
    }
    final plan = FirstChannelPlan(
      enabled: data['enabled'] as bool, apiKey: field('api_key'),
      model: field('model'), workModel: field('work_model'),
      allowCredits: data['allow_credits'] as bool,
    );
    if (plan.enabled && !plan.active) throw const FormatException('请填写订阅 Key 和模型名称');
    return plan;
  }

  static Future<FirstChannelPlan> read(SecureConfig secure) async {
    try {
      return FirstChannelPlan.decode(await secure.readFirstPlanRaw());
    } catch (_) {
      // The optional profile cannot take down an existing official connection.
      return const FirstChannelPlan();
    }
  }

  Future<void> save(SecureConfig secure) async {
    final value = encode();
    FirstChannelPlan.decode(value);
    await secure.writeFirstPlanRaw(value);
    MPlanQuota.invalidate(apiKey);
  }
}

class FirstChannelTarget {
  const FirstChannelTarget(this.apiKey, this.endpoint, this.model, {this.isPlan = false, this.trace});
  final FirstChannelTrace? trace;
  final String apiKey, endpoint, model;
  final bool isPlan;

  /// Abort the underlying POST before another provider can be attempted.
  Future<http.Response> postPlan(http.Client client, String body, Duration timeout) async {
    if (!isPlan || endpoint != FirstChannelPlan.endpoint) {
      throw const FormatException('订阅请求地址不正确');
    }
    if (timeout <= Duration.zero) throw TimeoutException('订阅请求超时');
    final abort = Completer<void>();
    final request = http.AbortableRequest('POST', Uri.parse(endpoint), abortTrigger: abort.future)
      ..followRedirects = false
      ..headers.addAll({'Content-Type':'application/json', 'Authorization':'Bearer ${apiKey.trim()}'})
      ..body = body;
    try {
      return await client.send(request).then(http.Response.fromStream).timeout(timeout);
    } finally {
      abort.complete();
    }
  }
}

/// Do not propagate provider response bodies (which may echo a credential).
class FirstChannelFailure implements Exception {
  const FirstChannelFailure(this.status, [this.code = 0, this.structuredCode = true]);
  // A number in free text (e.g. a token count) is not a billing receipt.
  final bool structuredCode;
  bool get fundsExhausted => structuredCode && (code == 2053 || code == 2067);
  bool get invalidProfile => status == 401 || status == 403 || status == 404 ||
      const {1004, 2022, 2049, 2057, 2061, 2068, 2069}.contains(code);

  bool get temporaryRestriction => transient || const {1000, 1001, 1002, 1024, 1033,
      1041, 1045, 2045, 2046, 2047, 2056, 2062}.contains(code);
  bool get invalidRequest => const {1008, 1026, 1027, 1039, 1042, 1046, 2013, 2014}.contains(code) ||
      (status >= 400 && status < 500 && !const {408, 409, 425, 429}.contains(status));
  final int status, code;
  static const _quotaCodes = {2053, 2056, 2067};
  bool get quotaDenied => _quotaCodes.contains(code);

  /// A strict decoder rejects invalid bytes immediately, but reports a
  /// truncated final character only when the byte stream closes. Preserve
  /// that distinction without matching a Dart runtime error message.
  static Stream<String> decodeSse(Stream<List<int>> bytes) {
    var eof = false;
    return bytes.transform(StreamTransformer<List<int>, List<int>>.fromHandlers(
      handleDone: (sink) {
        eof = true;
        sink.close();
      },
    )).transform(utf8.decoder).handleError(
      (Object error) => throw const _EarlyDisconnect(),
      test: (error) => eof && error is FormatException,
    );
  }

  /// Only a cut-off transport envelope is retryable. An invalid JSON answer
  /// inside a complete message is a model result, not a broken connection.
  static Object? decodeEnvelope(String body) {
    try {
      return jsonDecode(body);
    } on FormatException catch (error) {
      if (body.trim().isEmpty || (error.offset ?? -1) >= body.length ||
          error.message.contains('Unterminated') ||
          error.message.contains('Unexpected end')) {
        throw const _EarlyDisconnect();
      }
      throw const FormatException('订阅接口响应格式有误');
    }
  }

  static void check(int status, String body) {
    if (status >= 200 && status < 300) {
      checkFrame(status, decodeEnvelope(body));
      return;
    }
    // Even an empty 401 or 429 is an explicit refusal, never an early EOF.
    Object? root;
    try { root = jsonDecode(body); } on FormatException { /* Retain HTTP status. */ }
    checkFrame(status, root);
  }

  /// A provider may report a failure *inside* a successful HTTP response.
  /// Read structured fields only. Numbers in prose are not status codes.
  static int? embeddedStatus(Map frame) {
    final error = frame['error'];
    final base = frame['base_resp'];
    if (error == null && base == null && frame['status_code'] == null &&
        frame['status'] == null && frame['code'] == null) return null;
    final codes = [
      if (error is Map) ...[error['status_code'], error['status'], error['code'], error['type']],
      if (base is Map) base['status_code'],
      frame['status_code'], frame['status'], frame['code'],
    ];
    for (final raw in codes) {
      if (raw == null) continue;
      final n = raw is int ? raw : int.tryParse('$raw');
      if (n != null && n >= 400 && n <= 599) return n;
    }
    for (final raw in codes) {
      switch (raw) {
        case 'invalid_api_key' || 'authentication_error' || 'UNAUTHENTICATED': return 401;
        case 'permission_denied' || 'permission_error' || 'PERMISSION_DENIED': return 403;
        case 'rate_limit_exceeded' || 'rate_limit_error' || 'RESOURCE_EXHAUSTED': return 429;
      }
    }
    return null;
  }

  static void checkFrame(int status, Object? root) {
    if (root is Map && status >= 200 && status < 300) {
      status = embeddedStatus(root) ?? status;
    }
    final base = root is Map ? root['base_resp'] : null;
    final error = root is Map ? root['error'] : null;
    var code = 0;
    for (final raw in [
      if (base is Map) base['status_code'],
      if (error is Map) error['code'],
      if (root is Map) root['status_code'] ?? root['code'],
    ]) {
      final n = int.tryParse('$raw') ?? 0;
      if (n >= 2000) { code = n; break; }
      if (code == 0) code = n;
    }
    final structured = code >= 2000 || code == 1004;
    if (!structured && error is Map && error['message'] is String) {
      final m = RegExp(r'\b(2053|2056|2057|2061|2062|2064|2066|2067|2068|2069)\b')
          .firstMatch(error['message'] as String);
      code = int.tryParse(m?[1] ?? '') ?? code;
    }
    if (status < 200 || status >= 300 || error != null || code != 0) {
      throw FirstChannelFailure(status, code, structured);
    }
  }

  bool get transient => code == 2064 || code == 2066 ||
      (code < 2000 && (status == 408 || status >= 500 ||
          code == 408 || (code >= 500 && code < 600)));
  String get category => switch (code) {
    2053 => '积分不足',
    2056 => '订阅资源受限',
    2057 => '请使用订阅 Key',
    2061 || 2068 => '当前套餐不支持该模型',
    2062 => '订阅限速',
    2064 => '服务繁忙',
    2066 => '处理超时',
    2067 => '额度已用尽且未开启平台积分扣除',
    2069 => '模型已下线',
    _ => switch (status) {
      401 || 403 => '订阅认证失败',
      429 => '订阅限速',
      _ => '订阅接口响应异常',
    },
  };
  @override
  String toString() => 'M Plan $category（${code == 0 ? 'HTTP $status' : code}）';
}

/// The server explicitly rejected the sole optional entry. The next request
/// uses the cached plain-chat capability and the normal shared retry budget.
class PlanOptionalToolRejected extends FirstChannelFailure {
  const PlanOptionalToolRejected(super.status);
  @override
  String get category => '订阅模型不支持可选工具';
}

class PinnedPlanQuotaExhausted implements Exception {
  const PinnedPlanQuotaExhausted([this.reason = '周额度已用尽']);
  final String reason;
  @override
  String toString() => 'M Plan $reason，已停止同一模型的续写。';
}

/// No paid fallback is allowed for this operation. The worker either waits
/// with its last checkpoint or asks for a corrected profile on manual resume.
class CreativePlanBlocked implements Exception {
  const CreativePlanBlocked(this.reason, {this.pause = false, this.unknownResponse = false,
      this.retryAfter = const Duration(minutes: 1)});
  final String reason;
  final bool pause, unknownResponse;
  final Duration retryAfter;
  @override
  String toString() => reason;
}

/// One model step. A caller may reuse the session for a continuation to lock
/// the actual author after the first useful delta, including an official retry.
class FirstChannelSession {
  FirstChannelSession({this.retryDelay = const Duration(milliseconds: 350), this.expectedPlanFingerprint,
      this.expectedWorkProfile, this.onAttempt});
  // A receipt from a failed subscription attempt never belongs to a later POST.
  final void Function()? onAttempt;
  static const _creativeLanes = {'creative_build', 'creative_inspiration',
      'creative_illustration_planning', 'creative_visual_review'};
  final String? expectedPlanFingerprint;
  final String? expectedWorkProfile;
  final Duration retryDelay;
  FirstChannelTarget? _pinned;
  String? _fingerprint;
  bool get usedPlan => _pinned?.isPlan ?? false;
  String? get modelName => _pinned?.model;
  String? get provider => _pinned == null ? null : usedPlan ? FirstChannelPlan.provider : 'deepseek';
  String? fallbackReason;
  int planAttempts = 0, officialAttempts = 0;
  String? routeProvider, routeModel, routeDecision, routeReason;

  Never _block(String reason, String code, {bool pause = false, bool unknown = false}) {
    routeDecision = pause ? 'paused' : 'deferred';
    routeReason = code;
    throw CreativePlanBlocked(reason, pause: pause, unknownResponse: unknown);
  }

  Never _unavailable(FirstChannelFailure? failure, {bool cooldown = false}) {
    if (failure != null) {
      final code = failure.code;
      if (!failure.structuredCode && failure.quotaDenied) {
        // The compatibility parser may have found a token count in prose.
        fallbackReason = '订阅额度状态未确认';
        _block('订阅额度状态未确认', cooldown ? 'cooldown' : 'unavailable', unknown: !cooldown);
      }
      if (failure.invalidProfile) {
        final model = failure.status == 404 || const {2022, 2061, 2068, 2069}.contains(code);
        _block(model ? '订阅模型不可用' : '订阅认证失败', model ? 'model' : 'auth', pause: true);
      }
      // A temporary business code can be wrapped by HTTP 400. Conversely,
      // MiniMax may report a permanent refusal in a successful HTTP envelope.
      if (!failure.temporaryRestriction) {
        if (failure.invalidRequest) {
          final reason = switch (code) {
            1008 => '订阅账户余额不足',
            1039 => '制作请求超出订阅模型的长度限制',
            1026 || 1027 || 1046 => '订阅模型拒绝了本次内容',
            _ => '订阅接口拒绝了本次请求',
          };
          _block(reason, 'request', pause: true);
        }
        if (!cooldown && !const {408, 409, 425, 429}.contains(failure.status)) {
          _block('订阅接口返回未知错误', 'unavailable', unknown: true);
        }
      }
    }
    _block(failure?.category ?? (cooldown ? '订阅暂时受限' : '订阅请求暂未完成'),
        cooldown ? 'cooldown' : failure == null ? 'interrupted' : 'temporary');
  }

  static bool _network(Object error) => error is SocketException || error is HttpException ||
      error is TimeoutException || error is http.ClientException ||
      error is HandshakeException || error is _EarlyDisconnect ||
      (error is FirstChannelFailure && error.transient);

  static Future<String?> backoff(SecureConfig secure, FirstChannelPlan plan, String slot,
      {bool quotaOnly = false}) async =>
      (await _cooldown(secure, plan, slot, quotaOnly: quotaOnly))?.reason;

  static Future<({String reason, FirstChannelFailure? failure})?> _cooldown(
      SecureConfig secure, FirstChannelPlan plan, String slot,
      {bool quotaOnly = false}) async {
    try {
      final encoded = await secure.readPlanBackoff(slot);
      if (encoded == null) return null;
      final cache = jsonDecode(encoded) as Map;
      if (cache['hash'] != plan.fingerprint ||
          (cache['until'] as int) <= DateTime.now().millisecondsSinceEpoch) return null;
      final reason = cache['reason'] as String;
      if (quotaOnly) {
        // Older cooldowns saved only the category. Never interpret a rate
        // limit or an authentication failure as exhausted subscription funds.
        final code = cache['code'];
        final denied = code != null
            ? FirstChannelFailure._quotaCodes.contains(code)
            : FirstChannelFailure._quotaCodes.any((c) => FirstChannelFailure(200, c).category == reason);
        if (!denied) return null;
      }
      final status = cache['status'];
      final code = cache['code'];
      // Old caches cannot prove whether a business code came from text.
      final failure = status is int && code is int
          ? FirstChannelFailure(status, code, cache['structured'] == true) : null;
      return (reason: reason, failure: failure);
    } catch (_) { return null; }
  }

  static Future<void> _remember(SecureConfig secure, FirstChannelPlan plan,
      FirstChannelRole role, FirstChannelFailure error) async {
    final code = error.code;
    final now = DateTime.now();
    final isModel = !error.quotaDenied &&
        (const {2061, 2068, 2069}.contains(code) || error.status == 404);
    DateTime until;
    if (error.quotaDenied) {
      final quota = MPlanQuota.cached(plan.apiKey);
      final resets = quota?.resetsAt;
      until = quota?.exhausted == true && resets != null &&
          !plan.allowCredits && resets.isAfter(now) ? resets : now.add(const Duration(minutes: 2));
      MPlanQuota.invalidate(plan.apiKey);
    } else if (isModel || code == 2057 || error.status == 401 || error.status == 403) {
      until = now.add(const Duration(minutes: 10));
    } else if (code == 2062 || code == 429 || error.status == 429) {
      until = now.add(const Duration(seconds: 20));
    } else {
      return;
    }
    try {
      await secure.writePlanBackoff(isModel ? role.name : 'account', jsonEncode({
        'hash': plan.fingerprint, 'until': until.millisecondsSinceEpoch,
        'reason': error.category, 'code': error.code,
        'status': error.status, 'structured': error.structuredCode,
      }));
    } catch (_) { /* A failed cache write must not consume a retry. */ }
  }

  Future<T> request<T>({
    required SecureConfig secure,
    required String apiKey, required String endpoint, required String model,
    required Duration timeout, Future<bool> Function()? current,
    GenerationCancellationToken? cancellationToken,
    FirstChannelRole role = FirstChannelRole.first, String usageLane = '',
    required Future<T> Function(FirstChannelTarget target, Duration remaining) send,
  }) async {
    return stream<T>(secure:secure, apiKey:apiKey, endpoint:endpoint, model:model,
      timeout:timeout, current:current, cancellationToken:cancellationToken,
      role:role, usageLane:usageLane,
      send:(target, remaining) async* { yield await send(target, remaining); },
    ).single;
  }

  Stream<T> stream<T>({
    required SecureConfig secure,
    required String apiKey, required String endpoint, required String model,
    required Duration timeout, Future<bool> Function()? current,
    GenerationCancellationToken? cancellationToken,
    FirstChannelRole role = FirstChannelRole.first, String usageLane = '',
    required Stream<T> Function(FirstChannelTarget target, Duration remaining) send,
  }) async* {
    final clock = Stopwatch()..start();
    final guarded = _creativeLanes.contains(usageLane);
    Future<FirstChannelPlan> readPlan() async {
      if (!guarded) return FirstChannelPlan.read(secure);
      try {
        return FirstChannelPlan.decode(await secure.readFirstPlanRaw());
      } catch (_) {
        _block('无法读取订阅配置', 'config', pause: true);
      }
    }
    final writer = FirstChannelTrace.writer;
    final trace = writer != null &&
        (role == FirstChannelRole.first || role == FirstChannelRole.work || role == FirstChannelRole.flash)
        ? FirstChannelTrace._(usageLane, writer) : null;
    Stream<T> route(FirstChannelTarget target, Duration budget, String reason) {
      if (trace == null) return send(target, budget);
      trace._nextReason = reason;
      // Never pin the attempt recorder with the author of a continuation.
      return send(FirstChannelTarget(target.apiKey, target.endpoint, target.model,
        isPlan: target.isPlan, trace: trace), budget);
    }
    Stream<T> dispatch(FirstChannelTarget target, Duration budget, String reason) {
      onAttempt?.call();
      routeModel = target.model;
      routeProvider = target.isPlan ? FirstChannelPlan.provider : 'deepseek';
      if (target.isPlan) {
        planAttempts++;
        routeDecision = 'subscription';
      } else {
        officialAttempts++;
      }
      return route(target, budget, reason);
    }
    Future<bool> exhausted(FirstChannelPlan plan) async {
      if (plan.allowCredits) return false;
      final left = timeout - clock.elapsed;
      final quota = MPlanQuota.cached(plan.apiKey) ?? await MPlanQuota.read(plan.apiKey)
          .timeout(Duration(milliseconds:(left.inMilliseconds ~/ 6).clamp(1, 3000).toInt()), onTimeout:()=>null);
      return quota != null && quota.fresh && quota.exhausted;
    }

    Future<void> valid() async {
      cancellationToken?.throwIfCancelled();
      if (current != null && !await current()) {
        throw const GenerationSuspendedByRuntimeGateException();
      }
      cancellationToken?.throwIfCancelled();
    }
    Future<void> checkPlan(FirstChannelPlan plan) async {
      await valid();
      final workProfile = expectedWorkProfile;
      if (usageLane == 'creative_build' && workProfile != null) {
        // Recheck the *current* paid account before each attempt, including
        // a delayed fallback after a quota denial. Never use an archived key.
        try {
          final first = await secure.workConnection(profileId: workProfile);
          if (first == null || first.apiKey != apiKey || first.endpoint != endpoint) {
            _block('第一通道配置已变化', 'config', pause: true);
          }
        } on CreativePlanBlocked {
          rethrow;
        } catch (_) {
          _block('无法读取第一通道配置', 'config', pause: true);
        }
      }
      if ((await readPlan()).fingerprint != plan.fingerprint) {
        if (guarded) _block('订阅配置已变化', 'config', pause: true);
        throw const GenerationSuspendedByRuntimeGateException();
      }
      cancellationToken?.throwIfCancelled();
    }

    final pinned = _pinned;
    if (pinned != null) {
      await valid();
      FirstChannelPlan? pinnedPlan;
      if (guarded && !pinned.isPlan) {
        // A creative step may never inherit a paid route from another step.
        _block('请从已保存的进度重新发起制作', 'config', pause: true);
      }
      if (pinned.isPlan) {
        final plan = await readPlan();
        if (plan.fingerprint != _fingerprint) {
          throw const GenerationSuspendedByRuntimeGateException();
        }
        // Another session may have received a hard denial between parts,
        // even when this account normally allows paying with credits.
        final denied = await backoff(secure, plan, 'account', quotaOnly: true);
        final empty = denied == null && await exhausted(plan);
        await checkPlan(plan);
        if (denied != null) throw PinnedPlanQuotaExhausted(denied);
        if (empty) throw const PinnedPlanQuotaExhausted();
        pinnedPlan = plan;
      }
      cancellationToken?.throwIfCancelled();
      final remaining = timeout - clock.elapsed;
      if (remaining <= Duration.zero) throw TimeoutException('本次模型请求已到截止时间');
      if (pinnedPlan == null) {
        yield* route(pinned, remaining, 'pinned');
        return;
      }
      // `yield*` would forward error events without allowing this session
      // to cache the denial. Never retry or switch writers after pinning.
      try {
        await for (final value in route(pinned, remaining, 'pinned')) {
          yield value;
        }
      } on FirstChannelFailure catch (error) {
        if (!error.quotaDenied) rethrow;
        await checkPlan(pinnedPlan);
        await _remember(secure, pinnedPlan, role, error);
        throw PinnedPlanQuotaExhausted(error.category);
      }
      return;
    }
    if (role == FirstChannelRole.planTest) {
      if (endpoint != FirstChannelPlan.endpoint) throw const FormatException('订阅测试地址不正确');
      _pinned = FirstChannelTarget(apiKey, endpoint, model, isPlan:true);
      yield* send(_pinned!, timeout);
      return;
    }
    final official = FirstChannelTarget(apiKey, endpoint, model);
    final plan = !guarded && role == FirstChannelRole.direct
        ? const FirstChannelPlan() : await readPlan();
    // Keep the subscription, quota and official fallback policy. A Flash-only
    // use should not inherit a Pro setting or its model-specific cooldown.
    final name = role == FirstChannelRole.work ? plan.workModel :
        role == FirstChannelRole.flash ? FirstChannelPlan.flashModel : plan.model;
    final changed = expectedPlanFingerprint != null && expectedPlanFingerprint != plan.fingerprint;
    if (guarded && changed) _block('订阅配置已变化', 'config', pause: true);
    if (guarded && plan.active) {
      if (name.trim().isEmpty) _block('未设置订阅作品模型', 'model', pause: true);
      if (role == FirstChannelRole.direct) {
        _block('作品与当前订阅配置不匹配', 'config', pause: true);
      }
    }
    if (!plan.active || name.trim().isEmpty || changed) {
      routeDecision = 'disabled';
      if (role != FirstChannelRole.direct) {
        final delay = await BackgroundCostPolicy.officialDelay(usageLane, endpoint:endpoint, model:model);
        if (delay != null) throw BackgroundCostDeferred(delay);
      }
      cancellationToken?.throwIfCancelled();
      if (guarded) await checkPlan(plan);
      _pinned = official;
      yield* dispatch(official, timeout, changed ? 'config_changed' : 'disabled');
      return;
    }
    await valid();
    final target = FirstChannelTarget(plan.apiKey, FirstChannelPlan.endpoint, name, isPlan:true);
    final cooldowns = await Future.wait([
      _cooldown(secure,plan,'account'), _cooldown(secure,plan,role.name),
    ]);
    final cooldown = cooldowns[0] ?? cooldowns[1];
    fallbackReason = cooldown?.reason;
    var depleted = false;
    if (guarded && cooldown != null) {
      await checkPlan(plan);
      final denial = cooldowns[0]?.failure;
      if (denial == null || !denial.fundsExhausted) {
        _unavailable(cooldown.failure, cooldown: true);
      }
      depleted = true;
      routeReason = denial.code.toString();
    }
    FirstChannelFailure? lastFailure;
    if (fallbackReason == null) {
      for (var attempt=0; attempt<2; attempt++) {
        if (attempt > 0) {
          if (timeout-clock.elapsed <= retryDelay + const Duration(milliseconds:200)) break;
          await cancelWithToken(Future<void>.delayed(retryDelay), cancellationToken);
        }
        if (!plan.allowCredits && await exhausted(plan)) {
          fallbackReason = '周额度已用尽';
          depleted = true;
          routeReason = 'quota';
          break;
        }
        await checkPlan(plan);
        // First attempt and early-disconnect retries can cross into peak
        // time. Never reprice a stream after a provider has been pinned.
        final hold=await BackgroundCostPolicy.officialDelay(usageLane,
            endpoint:FirstChannelPlan.endpoint,model:name);
        if(hold!=null) throw BackgroundCostDeferred(hold);
        final left = timeout - clock.elapsed;
        if (left <= Duration.zero) break;
        final budget = Duration(microseconds: left.inMicroseconds * (attempt==0 ? 65 : 55) ~/ 100);
        try {
          await for (final value in dispatch(target, budget, attempt == 0 ? 'initial' : 'retry')) {
            _fingerprint = plan.fingerprint;
            _pinned = target;
            fallbackReason = null;
            yield value;
          }
          if (_pinned != null) return;
          throw const _EarlyDisconnect();
        } catch (error) {
          // Partial text, reasoning or a tool fragment belongs to this author.
          // Never splice in another provider or replay a half-executed action.
          if (_pinned != null) {
            if (error is FirstChannelFailure && error.quotaDenied) {
              await checkPlan(plan);
              await _remember(secure, plan, role, error);
            }
            rethrow;
          }
          if (error is GenerationCancelledByUserException ||
              error is GenerationSuspendedByRuntimeGateException ||
              error is BackgroundCostDeferred || error is Error) rethrow;
          await valid();
          lastFailure = error is FirstChannelFailure ? error : null;
          if (error is FirstChannelFailure) {
            await _remember(secure,plan,role,error);
            if (error.fundsExhausted) {
              depleted = true;
              routeReason = error.code.toString();
            }
          }
          fallbackReason = error is FirstChannelFailure ? error.category :
              _network(error) ? '订阅连接中断' : '订阅响应格式异常';
          if (guarded && error is! FirstChannelFailure && !_network(error)) {
            // A completed but rejected/truncated output is not an early EOF.
            _block('订阅未返回可用的完整结果', 'response', pause: true);
          }
          if (attempt != 0 || (error is! PlanOptionalToolRejected && !_network(error))) break;
        }
      }
    }
    await valid();
    if (guarded && !depleted) _unavailable(lastFailure);
    routeDecision = depleted ? 'exhausted' : 'fallback';
    final deferred = await BackgroundCostPolicy.officialDelay(usageLane,
        endpoint:endpoint, model:model);
    if (deferred != null) throw BackgroundCostDeferred(deferred);
    await checkPlan(plan);
    final remaining = timeout-clock.elapsed;
    if (remaining <= Duration.zero) throw TimeoutException('本次模型请求已到截止时间');
    _pinned = official;
    yield* dispatch(official, remaining,
        cooldown != null ? 'cooldown' : depleted ? 'quota' : 'fallback');
  }
}

class _EarlyDisconnect implements Exception {
  const _EarlyDisconnect();
}
