import 'dart:convert';

import '../ai/first_channel_route.dart';
import '../database/app_database.dart';
import '../storage/secure_config.dart';
import 'creative_contract.dart';

/// A new request or an explicit resume may choose today's work settings.
/// An automatic retry must not opt an older project into a different account.
class CreativeModelBinding {
  const CreativeModelBinding._(this._profile, this._plan);
  final String _profile;
  final String _plan;

  static String _planId(FirstChannelPlan plan, {bool? credits}) {
    if (!plan.active || plan.workModel.trim().isEmpty) return '';
    // Changes to the unrelated chat model do not change a work pairing.
    return CreativeContract.hash(jsonEncode([
      plan.workModel.trim(), plan.apiKey.trim(), credits ?? plan.allowCredits,
    ]));
  }

  static Future<CreativeModelBinding> capture() async {
    final secure = SecureConfig.instance;
    var profile = '';
    try {
      final connection = await secure.workConnection();
      if (connection != null && connection.apiKey.isNotEmpty) {
        profile = connection.id;
        if (connection.followsFirst) {
          final plan = await FirstChannelPlan.read(secure);
          return CreativeModelBinding._(profile, _planId(plan));
        }
      }
    } catch (_) {
      // Keep the commission even on an unconfigured device. Never inherit
      // an earlier work's archived key, or infer a plan from a URL.
    }
    return CreativeModelBinding._(profile, '');
  }

  static String _pair(String profile, String model, String plan) =>
      plan.isEmpty ? '' : CreativeContract.hash(jsonEncode([profile, model, plan]));

  Map<String, String> fields(String model) => {
    'api_profile_id': _profile,
    'work_pair_v1': _pair(_profile, model, _plan),
  };

  static Future<({FirstChannelRole role, String? fingerprint})> resolve(
    AppDatabase db, Map work, {
    required bool followsFirst,
  }) async {
    const direct = (role: FirstChannelRole.direct, fingerprint: null);
    final profile = work['api_profile_id'];
    final pair = work['work_pair_v1'];
    if (!followsFirst || profile is! String || profile.isEmpty ||
        pair is! String || pair.isEmpty) return direct;
    final saved = (await db.getSetting('creative_work_model'))?.trim() ?? '';
    final model = saved.isEmpty ? 'deepseek-flash' : saved;
    if (work['model'] != model) return direct;
    try {
      final plan = await FirstChannelPlan.read(SecureConfig.instance);
      // +594 included a payment preference in the archived pairing. Accept
      // either value for the same account and model, then use today's policy.
      if (pair == _pair(profile, model, _planId(plan)) ||
          pair == _pair(profile, model, _planId(plan, credits: !plan.allowCredits))) {
        return (role: FirstChannelRole.work, fingerprint: plan.fingerprint);
      }
    } catch (_) {
      // The archived official connection remains usable without the plan.
    }
    return direct;
  }
}
