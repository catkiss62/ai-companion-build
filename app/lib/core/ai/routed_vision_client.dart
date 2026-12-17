import 'dart:async';
import 'dart:convert';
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
    Duration requestTimeout = const Duration(seconds: 120),
    Future<DeepSeekModelProfile> Function()? firstModel,
    http.Client Function()? clientFactory,
    Future<bool> Function()? current}) => RoutedVisionClient._(VisionRoutingTransport(
      secure: secure ?? SecureConfig.instance, db: db ?? (qq ? null : AppDatabase.instance),
      qq: qq, route: route, firstModel: firstModel, clientFactory: clientFactory, onFirstReceipt: onFirstReceipt,
      firstTargetCurrent: firstTargetCurrent, usageLane: usageLane, current: current, requestTimeout: requestTimeout));
  RoutedVisionClient._(this.routing) : super(client: routing, requiresApiKey: false, qqObservation: routing.qq);
  final VisionRoutingTransport routing;

  /// A chat request owns its route and validity check for its whole lifetime.
  RoutedVisionClient forAttachment({
    required ImageVisionRoute? route,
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
  ));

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
    this.firstTargetCurrent, this.usageLane, this.requestTimeout = const Duration(seconds: 120)})
    : clientFactory = clientFactory ?? http.Client.new;
  final SecureConfig secure;
  final AppDatabase? db;
  final bool qq;
  final ImageVisionRoute? route;
  final Future<DeepSeekModelProfile> Function()? firstModel;
  final FirstVisionReceipt? onFirstReceipt;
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
    final useQwen = !qq && switch (route) {
      ImageVisionRoute.first => false,
      ImageVisionRoute.qwen => true,
      null => await (db ?? AppDatabase.instance)
              .getSetting(RoutedVisionClient.qwenEnabledKey) != '0',
    };
    final first = await secure.readFirstProfile();
    if (useQwen) {
      try {
        final qwen = await secure.readVisionProfile();
        if (qwen.apiKey.trim().isNotEmpty) {
          // Keep time for the first channel even if Qwen never responds.
          // Qwen-only installations retain their entire original timeout.
          final left = remaining();
          final budget = first.apiKey.trim().isEmpty ? left :
              Duration(microseconds: left.inMicroseconds * 3 ~/ 5);
          return await _post(body, sourceCurrent: sourceCurrent, apiKey: qwen.apiKey,
            endpoint: qwen.endpoint, model: qwen.model,
            first: false, plan: false, timeout: budget);
        }
      } on GenerationSuspendedByRuntimeGateException { rethrow; }
      on GenerationCancelledByUserException { rethrow; }
      catch (_) { await checkSource(); }
    }
    await checkSource();
    final key = first.apiKey.trim();
    if (key.isEmpty) throw const QwenVisionException(0, '未配置可用的图片识别接口');
    // Recheck the pair if a slow Qwen request overlapped a settings change.
    if (useQwen && first != await secure.readFirstProfile()) {
      throw const GenerationSuspendedByRuntimeGateException();
    }
    final endpoint = first.endpoint;
    final model = await (firstModel?.call() ?? FirstChannelModel.read(db ?? AppDatabase.instance));
    await checkSource();
    final response = await FirstChannelSession().request<http.StreamedResponse>(
      secure: secure, apiKey: key, endpoint: endpoint, model: model.apiName,
      current: sourceCurrent, timeout: remaining(),
      usageLane: usageLane ?? (qq ? 'qq_vision' : 'vision'),
      send: (target, budget) async {
        final left = remaining();
        return _post(body, sourceCurrent: sourceCurrent, apiKey: target.apiKey,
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
    FirstChannelTrace? trace,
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
      final result = jsonDecode(utf8.decode(response.bodyBytes));
      if (result is! Map<String, dynamic>) throw const FormatException('vision_response_shape');
      usage = result['usage'];
      attempt?.usage(usage);
      _validate(result);
      attempt?.output();
      attempt?.complete();
      return _response(jsonEncode({...result,
        '_client_model': model,
        '_client_provider': plan ? FirstChannelPlan.provider : first ? 'deepseek' : 'qwen_vision'}), response.statusCode);
    } catch (error) {
      attempt?.failed(error, suspended: invalid || _closed);
      await check();
      rethrow;
    } finally {
      attempt?.finish(suspended: invalid || _closed);
      timer.cancel(); _active.remove(client); client.close();
      if (first && attempted && await sourceCurrent()) {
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

  static void _validate(Map<String, Object?> root) {
    if (root['error'] != null) throw const FormatException('vision_error');
    final choices = root['choices'];
    if (choices is! List || choices.isEmpty || choices.first is! Map) {
      throw const FormatException('vision_choices_missing');
    }
    final choice = choices.first as Map;
    final finish = choice['finish_reason'];
    if (finish != null && finish != '' && finish != 'stop') throw const FormatException('vision_incomplete');
    final message = choice['message'];
    if (message is! Map || message['content'] is! String) {
      throw const FormatException('vision_content_missing');
    }
    var content = (message['content'] as String).trim();
    if (content.startsWith('```')) content = content.replaceFirst(RegExp(r'^```(?:json)?\s*'), '').replaceFirst(RegExp(r'\s*```$'), '');
    final parsed = jsonDecode(content);
    if (parsed is! Map || parsed['summary'] is! String || (parsed['summary'] as String).trim().isEmpty) {
      throw const FormatException('vision_summary_missing');
    }
  }
  static http.StreamedResponse _response(String body, int status) => http.StreamedResponse(
    Stream.value(utf8.encode(body)), status, headers: {'content-type': 'application/json; charset=utf-8'});
  @override void close() {
    _closed = true;
    for (final client in _active.toList()) { client.close(); }
  }
}
