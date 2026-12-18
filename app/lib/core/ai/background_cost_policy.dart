import 'dart:async';
import 'dart:convert';
import 'package:crypto/crypto.dart';

import 'first_channel_model.dart';
import 'first_channel_route.dart';
import 'm_plan_quota.dart';
import 'model_profile.dart';
import '../database/app_database.dart';
import '../storage/secure_config.dart';

/// A scheduled official fallback is still pending. Never count it as a failed
/// attempt or silently turn a background job into a peak-price request.
class BackgroundCostDeferred implements Exception {
  const BackgroundCostDeferred(this.until);
  final DateTime until;
  @override
  String toString() => 'background_offpeak_deferred';
}

/// Price scheduling only for work that can safely remain pending. Call before
/// taking a lease/cursor or recording an attempt. Never wrap interactive work.
class BackgroundCostPolicy {
  static const enabledKey = 'background_offpeak_enabled';

  // Official Beijing workday windows, independent of the device timezone.
  // Without an authoritative holiday calendar we conservatively also defer on
  // weekday holidays. This can delay optional work, never overcharge it.
  static DateTime? peakEnd(DateTime now) {
    final utc = now.toUtc();
    final beijing = utc.add(const Duration(hours: 8));
    if (beijing.weekday > DateTime.friday) return null;
    final end = beijing.hour >= 9 && beijing.hour < 12 ? 12 :
        beijing.hour >= 14 && beijing.hour < 18 ? 18 : null;
    return end == null ? null : DateTime.utc(beijing.year, beijing.month,
        beijing.day, end).subtract(const Duration(hours: 8));
  }

  static bool paidOfficial(String endpoint, String model) =>
      Uri.tryParse(endpoint.trim())?.host == 'api.deepseek.com' &&
      {'deepseek-flash', 'deepseek-v4-flash', 'deepseek-v4-flash-vision-exp',
        'deepseek-v4-pro'}.contains(model);

  // Only this model on the subscription endpoint shares the Flash window.
  // Do not infer a tariff from a provider name or a partial model match.
  static bool planFlash(String endpoint,String model) =>
      endpoint.trim()==FirstChannelPlan.endpoint && model.trim().toLowerCase()=='deepseek-flash';

  // A failed subscription followed by a deferred official request must not
  // restart on every heartbeat. Only the same review, account and peak window
  // can reuse the wait. The receipt contains an opaque digest, never a key.
  static Future<({String? scope, bool waiting})> reviewDelay(
      AppDatabase db, DateTime now, String receiptKey, String material) async {
    const ready = (scope: null, waiting: false);
    final end = peakEnd(now);
    if (end == null || await db.getSetting(enabledKey) == '0') return ready;
    try {
      final secure = SecureConfig.instance;
      final plan = await FirstChannelPlan.read(secure);
      if (!plan.active) return ready;
      final scope = sha256.convert(utf8.encode(jsonEncode([
        end.millisecondsSinceEpoch, material, plan.fingerprint,
        await secure.readApiKey(), await secure.readEndpoint(),
        (await FirstChannelModel.read(db)).apiName,
      ]))).toString();
      final receipt = jsonDecode(await db.getSetting(receiptKey) ?? '{}');
      final waiting = receipt is Map && receipt['offpeak_scope'] == scope &&
          receipt['next_eligible_at'] is int &&
          now.millisecondsSinceEpoch < (receipt['next_eligible_at'] as int);
      return (scope: scope, waiting: waiting);
    } catch (_) {
      return ready;
    }
  }

  // A lane alone is not sufficient: manual creations, manual reviews and
  // interactive wishes can have the same lane as optional work. Keep the
  // opt-in local to each async job even when several jobs run concurrently.
  static final _zoneKey = Object();
  static const _lanes = {
    'creative_build', 'creative_inspiration', 'conversation_summary',
    'nightly_dream', 'deep_reflection', 'companion_wish',
    'qq_archive_memory', 'qq_group_expression_learning',
  };

  static Future<T> deferrable<T>(AppDatabase db, Future<T> Function() run,
      {bool enabled = true}) =>
      runZoned(run, zoneValues: {_zoneKey: enabled ? db : null});

  static Future<DateTime?> officialDelay(String usageLane, {
    required String endpoint,
    required String model,
    DateTime? now,
  }) async {
    final db = Zone.current[_zoneKey];
    if (db is! AppDatabase || !_lanes.contains(usageLane) ||
        !(paidOfficial(endpoint, model) || planFlash(endpoint,model))) return null;
    final end = peakEnd(now ?? DateTime.now());
    if (end == null || await db.getSetting(enabledKey) == '0') return null;
    return end;
  }

  static Future<DateTime?> deferredUntil(AppDatabase db, DateTime now,
      {String? endpoint, String? model, SecureConfig? config,
      FirstChannelRole role = FirstChannelRole.first}) async {
    final end = peakEnd(now);
    if (end == null || await db.getSetting(enabledKey) == '0') return null;
    try {
      final secure = config ?? SecureConfig.instance;
      // No configured model call (e.g. a local/injected reviewer) has no price.
      if (endpoint == null && ((await secure.readApiKey())?.trim() ?? '').isEmpty) return null;
      if (role == FirstChannelRole.first || role == FirstChannelRole.work) {
        final plan = await FirstChannelPlan.read(secure);
        final modelId = role == FirstChannelRole.work ? plan.workModel : plan.model;
        // The heartbeat must not contact the quota service just to decide
        // whether there is work. Recheck pricing at actual official fallback.
        if (plan.active && modelId.trim().isNotEmpty &&
            (plan.allowCredits || MPlanQuota.cached(plan.apiKey)?.exhausted != true)) {
          final delays = await Future.wait([
            FirstChannelSession.backoff(secure, plan, 'account'),
            FirstChannelSession.backoff(secure, plan, role.name),
          ]);
          if (delays.every((reason) => reason == null)) {
            return planFlash(FirstChannelPlan.endpoint,modelId) ? end : null;
          }
        }
      }
      final official=paidOfficial(endpoint ?? await secure.readEndpoint(),
          DeepSeekModelProfile.fromApiName(model ?? await db.getSetting('deepseek_model')).apiName);
      return official ? end : null;
    } catch (_) {
      // Pricing is optional; a configuration read failure must not lose work.
      return null;
    }
  }
}
