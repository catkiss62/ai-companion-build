import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'vision_result.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';
import '../diagnostics/daily_spend.dart';
import '../diagnostics/model_usage_telemetry.dart';
import '../database/app_database.dart';
import '../models/message_attachment.dart';
import '../storage/secure_config.dart';
import 'deepseek_client.dart' show DeepSeekClient;
import 'first_channel_model.dart';
import 'first_channel_route.dart';
import 'generation_cancellation.dart';
import 'model_profile.dart';
import 'qwen_vision_client.dart';

/// Optional local accounting for callers that own a dedicated spend lane.
typedef FirstVisionReceipt = Future<void> Function({
  required DateTime at,
  required String model,
  required String endpoint,
  required Object? usage,
});

/// Called once per outbound attempt, including retries and official fallback.
typedef FirstVisionTargetCheck = Future<bool> Function(FirstChannelTarget target);

/// Retains the canonical pixel input, observation parser and content hash.
/// The transport changes only the provider, never the image or business fields.
class RoutedVisionClient extends QwenVisionClient {
  factory RoutedVisionClient({SecureConfig? secure, AppDatabase? db, bool qq = false, ImageVisionRoute? route,
    FirstVisionReceipt? onFirstReceipt, FirstVisionTargetCheck? firstTargetCurrent, String? usageLane,
    bool preferOfficialFlash = false,
    Duration requestTimeout = const Duration(seconds: 120),
    Future<DeepSeekModelProfile> Function()? firstModel,
    http.Client Function()? clientFactory,
    Future<bool> Function()? current}) => RoutedVisionClient._(VisionRoutingTransport(
      secure: secure ?? SecureConfig.instance, db: db ?? (qq ? null : AppDatabase.instance),
      qq: qq, route: route, firstModel: firstModel, clientFactory: clientFactory, onFirstReceipt: onFirstReceipt,
      preferOfficialFlash: preferOfficialFlash,
      firstTargetCurrent: firstTargetCurrent, usageLane: usageLane, current: current, requestTimeout: requestTimeout));
  RoutedVisionClient._(this.routing, {bool chat=false, bool detailed=false,
      List<Uint8List> tiles=const []}) : super(client: routing, requiresApiKey: false,
      qqObservation: routing.qq, chatImage:chat, detailed:detailed, detailTiles:tiles);
  final VisionRoutingTransport routing;

  /// A chat request owns its route and validity check for its whole lifetime.
  RoutedVisionClient forAttachment({
    required ImageVisionRoute? route,
    List<Uint8List> detailTiles=const [], bool detailed=false,
    required Future<bool> Function() current,
  }) => RoutedVisionClient._(VisionRoutingTransport(
    secure: routing.secure,
    db: routing.db,
    qq: routing.qq,
    firstModel: routing.firstModel,
    onFirstReceipt: routing.onFirstReceipt,
    firstTargetCurrent: routing.firstTargetCurrent,
    usageLane: routing.usageLane,
    requestTimeout: routing.requestTimeout,
    clientFactory: routing.clientFactory,
    current: current,
    route: route,
  ), chat:true, detailed:detailed, tiles:detailTiles);

  set sourceGuard(Future<bool> Function()? guard) => routing.current = guard;
  static const qwenEnabledKey = 'app_qwen_vision_enabled_v1';
  static Future<bool> configured(SecureConfig secure, {AppDatabase? db, bool qq = false}) async {
    if ((await secure.readFirstProfile()).apiKey.trim().isNotEmpty) return true;
    return !qq && await (db ?? AppDatabase.instance).getSetting(qwenEnabledKey) != '0' &&
      (await secure.readVisionProfile()).apiKey.trim().isNotEmpty;
  }
}

class VisionRoutingTransport extends http.BaseClient {
  VisionRoutingTransport({required this.secure, this.db, required this.qq,
    this.firstModel, http.Client Function()? clientFactory, this.current, this.route, this.onFirstReceipt,
    this.firstTargetCurrent, this.usageLane, this.onFirstAttempt,
    this.preferOfficialFlash = false,
    this.requestTimeout = const Duration(seconds: 120)})
    : clientFactory = clientFactory ?? http.Client.new;
  final SecureConfig secure;
  final AppDatabase? db;
  final bool qq;
  final ImageVisionRoute? route;
  // Opt-in for a verified ordinary island photo. Chat attachments get their
  // own transport and never inherit this preference.
  final bool preferOfficialFlash;
  final Future<DeepSeekModelProfile> Function()? firstModel;
  final FirstVisionReceipt? onFirstReceipt;
  // A local view of each attempt, not a replacement for either ledger.
  final void Function(bool plan, bool official, Object? usage)? onFirstAttempt;
  final FirstVisionTargetCheck? firstTargetCurrent;
  final String? usageLane;
  final Duration requestTimeout;
  final http.Client Function() clientFactory;
  Future<bool> Function()? current;
  final Set<http.Client> _active = {};
  bool _closed = false;
  Future<bool> _valid() async => !_closed && (current == null || await current!()) &&
      (db == null || await db!.brainWorkAllowed());
  Future<void> _check() async {
    if (!await _valid()) throw const GenerationSuspendedByRuntimeGateException();
  }

  static bool _officialHttps(String endpoint) {
    final uri = Uri.tryParse(endpoint);
    return uri != null && uri.scheme == 'https' && uri.port == 443 &&
        uri.userInfo.isEmpty && DeepSeekClient.isOfficialEndpoint(endpoint);
  }

  Future<bool> _qwenEnabled() async => await (db ?? AppDatabase.instance)
      .getSetting(RoutedVisionClient.qwenEnabledKey) != '0';

  @override Future<http.StreamedResponse> send(http.BaseRequest request) async {
    // Qwen, subscription attempts and the official fallback share one
    // deadline. A caller may additionally expire its own source sooner.
    final clock = Stopwatch()..start();
    Duration remaining() {
      final left = requestTimeout - clock.elapsed;
      if (left <= Duration.zero) throw TimeoutException('vision_timeout');
      return left;
    }
    await _check();
    final ownerGuard = current;
    final fence = await db?.captureBrainWorkFence();
    var sourceLost = false;
    Future<bool> sourceCurrent() async {
      if (sourceLost) return false;
      var valid = false;
      try {
        valid = !_closed && (ownerGuard == null || await ownerGuard()) &&
          (db == null || fence != null && await db!.brainWorkFenceCurrent(fence));
      } catch (_) { /* Failure to verify ownership is not provider failure. */ }
      if (!valid) sourceLost = true;
      return valid;
    }
    Future<void> checkSource() async {
      if (!await sourceCurrent()) throw const GenerationSuspendedByRuntimeGateException();
    }
    await checkSource();
    if (request is! http.Request) throw const FormatException('vision_request_shape');
    final body = Map<String, Object?>.from(jsonDecode(request.body) as Map);
    // These fields exist only between the local request builder and this
    // transport. They must not become vendor API parameters.
    final task = body.remove('_vision_task') as String? ?? 'image';
    final minute = body.remove('_minute') as int?;
    var corrected = false;
    Future<http.StreamedResponse> submit({required String apiKey, required String endpoint,
        required String model, required bool first, required bool plan, required Duration timeout,
        FirstChannelTrace? trace, Future<bool> Function()? targetCurrent}) async {
      final timer = Stopwatch()..start();
      final tracker = first ? trace : FirstChannelTrace.qwenTrace();
      Future<http.StreamedResponse> once(Map<String,Object?> payload) =>
          _post(payload, apiKey:apiKey, endpoint:endpoint, model:model, first:first, plan:plan,
            sourceCurrent:sourceCurrent, trace:tracker, task:task, minute:minute,
            targetCurrent:targetCurrent, timeout:timeout-timer.elapsed);
      try {
        return await once(body);
      } on VisionIssue catch (e) {
        // Keep the usual provider fallback for legacy image tasks. Only one
        // extra request across all providers; no expansion for refusals.
        final limit = body['max_tokens'];
        final length = e.kind == 'length';
        final repair = first && !plan && (e.kind=='json' || e.kind=='fields');
        if (corrected || task=='image' || limit is! int || (!length && !repair) ||
            timeout-timer.elapsed < const Duration(seconds:2)) rethrow;
        await checkSource();
        // A retry must never reuse obsolete plan credentials or change
        // the provider selected for this picture mid-request.
        if (plan) {
          final active = await FirstChannelPlan.read(secure);
          if (!active.active || apiKey.trim()!=active.apiKey.trim() ||
              model.trim()!=active.model.trim()) {
            throw const GenerationSuspendedByRuntimeGateException();
          }
        }
        corrected = true;
        final retry = {...body};
        if (length) {
          retry['max_tokens'] = (limit*2).clamp(1,16384);
        } else {
          retry['messages'] = [
            {'role':'system','content':'仅输出一个完整的合法 JSON 对象，按要求包含所有必填字段。不要附加解释或代码围栏。'},
            ...(body['messages'] as List),
          ];
        }
        return once(retry);
      }
    }
    final first = await secure.readFirstProfile();
    final ordinaryPhoto = preferOfficialFlash && !qq && route == null && task == 'image';
    final directFlash = ordinaryPhoto && first.apiKey.trim().isNotEmpty &&
        _officialHttps(first.endpoint);
    final useQwen = !qq && !directFlash && switch (route) {
      ImageVisionRoute.first => false,
      ImageVisionRoute.qwen => true,
      null => await _qwenEnabled(),
    };
    if (useQwen) {
      try {
        final qwen = await secure.readVisionProfile();
        if (qwen.apiKey.trim().isNotEmpty) {
          // Keep time for the first channel even if Qwen never responds.
          // Qwen-only installations retain their entire original timeout.
          final left = remaining();
          final budget = ordinaryPhoto || first.apiKey.trim().isEmpty ? left :
              Duration(microseconds: left.inMicroseconds * 3 ~/ 5);
          return await submit(apiKey: qwen.apiKey,
            targetCurrent: () async => qwen == await secure.readVisionProfile() &&
                (!ordinaryPhoto || await _qwenEnabled()),
            endpoint: qwen.endpoint, model: qwen.model,
            first: false, plan: false, timeout: budget);
        }
      } on GenerationSuspendedByRuntimeGateException { rethrow; }
      on GenerationCancelledByUserException { rethrow; }
      catch (_) {
        await checkSource();
        if (ordinaryPhoto) rethrow;
      }
    }
    await checkSource();
    final key = first.apiKey.trim();
    // A missing official pair can use enabled Qwen once. Never move a relay
    // key to the official host, or retry this photo on a plan or proxy.
    if (key.isEmpty || ordinaryPhoto && !directFlash) {
      throw const QwenVisionException(0, '未配置可用的图片识别接口');
    }
    // Recheck the pair if a slow Qwen request overlapped a settings change.
    if (useQwen && first != await secure.readFirstProfile()) {
      throw const GenerationSuspendedByRuntimeGateException();
    }
    final endpoint = first.endpoint;
    final model = directFlash ? DeepSeekModelProfile.flash
        : await (firstModel?.call() ?? FirstChannelModel.read(db ?? AppDatabase.instance));
    await checkSource();
    final response = await FirstChannelSession().request<http.StreamedResponse>(
      secure: secure, apiKey: key, endpoint: endpoint, model: model.apiName,
      role: directFlash ? FirstChannelRole.direct : FirstChannelRole.first,
      current: sourceCurrent, timeout: remaining(),
      usageLane: usageLane ?? (qq ? 'qq_vision' : 'vision'),
      send: (target, budget) async {
        final left = remaining();
        return submit(apiKey: target.apiKey,
          endpoint: target.endpoint, model: target.model, first: true, plan: target.isPlan, trace: target.trace,
          targetCurrent: () async {
            final guard = firstTargetCurrent;
            if (guard != null && !await guard(target)) return false;
            // Cooldown, quota and direct mode can all skip the plan POST.
            return target.isPlan || first == await secure.readFirstProfile();
          },
          timeout: budget < left ? budget : left);
      },
    );
    // A receipt can wait for storage after the HTTP response completes.
    await checkSource();
    return response;
  }

  Future<http.StreamedResponse> _post(Map<String, Object?> original, {
    required Future<bool> Function() sourceCurrent,
    Future<bool> Function()? targetCurrent,
    required String apiKey, required String endpoint, required String model,
    required bool first, required bool plan, required Duration timeout,
    required String task, int? minute, FirstChannelTrace? trace,
  }) async {
    final clock = Stopwatch()..start();
    Future<void> check() async {
      if (!await sourceCurrent()) throw const GenerationSuspendedByRuntimeGateException();
    }
    await check();
    // Build each payload from the original image envelope. Do not leak
    // provider-specific fields, credentials or URL into another attempt.
    final body = {...original, 'model': model, if (first) 'thinking': {'type': 'disabled'}};
    if (plan) {
      body.remove('response_format');
      final limit = body.remove('max_tokens');
      if (limit != null) body['max_completion_tokens'] = limit;
    }
    final client = clientFactory(); _active.add(client);
    final lane = usageLane ?? (qq ? 'qq_vision' : 'vision');
    final id = const Uuid().v4();
    final at = DateTime.now();
    final database = db;
    Object? usage;
    var attempted = false;
    FirstChannelAttempt? attempt;
    var checking = false, invalid = false;
    final timer = Timer.periodic(const Duration(milliseconds: 200), (_) async {
      if (checking) return; checking = true;
      try { if (!await sourceCurrent()) { invalid = true; client.close(); } } finally { checking = false; }
    });
    Future<void> recordPlan() async {
      if (database == null) return;
      try {
        await ModelUsageTelemetry.recordPlanAttempt(database, {
          'id': id, 'at': at.millisecondsSinceEpoch, 'lane': lane, 'usage': usage,
        });
      } catch (_) { /* Local accounting never redirects or repeats a paid call. */ }
    }
    try {
      await check();
      // Do not poll secure storage with the 200 ms source timer. Recheck
      // after the last async source check and before recording any attempt.
      if (targetCurrent != null) {
        var allowed = false;
        try { allowed = await targetCurrent(); } catch (_) { /* No verified target. */ }
        if (!allowed || invalid || _closed) {
          throw const GenerationSuspendedByRuntimeGateException();
        }
      }
      final left = timeout - clock.elapsed;
      if (left <= Duration.zero) throw TimeoutException('vision_timeout');
      attempt = trace?.begin(plan: plan, official: DeepSeekClient.isOfficialEndpoint(endpoint), mode: 'vision',
          userMessage: body['messages'] is List && (body['messages'] as List).any((m) => m is Map && m['role'] == 'user'));
      attempt?.vision(task,original['max_tokens'],minute,qwen:!first);
      final pending = plan
          ? FirstChannelTarget(apiKey, endpoint, model, isPlan:true)
              .postPlan(client, jsonEncode(body), left)
          : client.post(Uri.parse(endpoint), headers: {
        'Content-Type': 'application/json', 'Authorization': 'Bearer ${apiKey.trim()}'}, body: jsonEncode(body))
        .timeout(left);
      attempted = true;
      final initial = plan ? recordPlan() : null;
      final http.Response response;
      try {
        response = await pending;
        attempt?.status(response.statusCode);
      } finally {
        if (initial != null) await initial;
      }
      await check();
      if (invalid) throw const GenerationSuspendedByRuntimeGateException();
      if (plan) FirstChannelFailure.check(response.statusCode, utf8.decode(response.bodyBytes, allowMalformed: true));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        if (first) return _response(response.body, response.statusCode);
        throw QwenVisionException(response.statusCode, 'vision_provider_failed');
      }
      final Object? result;
      try { result = jsonDecode(utf8.decode(response.bodyBytes)); }
      on FormatException { throw VisionIssue.envelope; }
      if (result is! Map<String, dynamic>) throw VisionIssue.envelope;
      usage = result['usage'];
      attempt?.usage(usage);
      attempt?.visionFinish(VisionResult.finish(result));
      VisionResult.check(result,task);
      attempt?.output();
      attempt?.complete();
      return _response(jsonEncode({...result,
        '_client_model': model,
        '_client_provider': plan ? FirstChannelPlan.provider : first ? 'deepseek' : 'qwen_vision'}), response.statusCode);
    } catch (error) {
      if (error is VisionIssue) attempt?.visionFailure(error.kind);
      attempt?.failed(error, suspended: invalid || _closed,
          incomplete: error is VisionIssue && error.kind=='length');
      await check();
      rethrow;
    } finally {
      attempt?.finish(suspended: invalid || _closed);
      timer.cancel(); _active.remove(client); client.close();
      if (first && attempted && await sourceCurrent()) {
        try {
          onFirstAttempt?.call(plan, DeepSeekClient.isOfficialEndpoint(endpoint), usage);
        } catch (_) { /* A display failure cannot suppress the billing receipt. */ }
        try {
          final receipt = onFirstReceipt;
          if (plan) {
            if (usage != null) await recordPlan();
          } else if (receipt != null) {
            await receipt(at: at, model: model, endpoint: endpoint, usage: usage);
          } else if (database != null) {
            await DailySpend.record(database, {
              'id': id, 'at': at.millisecondsSinceEpoch, 'lane': lane,
              'model': model, 'endpoint': endpoint, 'usage': usage,
            });
          }
        } catch (_) { /* Diagnostics must not retry a paid request. */ }
      }
    }
  }

  static http.StreamedResponse _response(String body, int status) => http.StreamedResponse(
    Stream.value(utf8.encode(body)), status, headers: {'content-type': 'application/json; charset=utf-8'});
  @override void close() {
    _closed = true;
    for (final client in _active.toList()) { client.close(); }
  }
}
