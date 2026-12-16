import '../ai/chat_api_provider.dart';
import '../ai/first_channel_model.dart';
import '../ai/model_profile.dart';
import '../ai/third_channel_config.dart';
import '../database/app_database.dart';
import '../storage/secure_config.dart';

enum ImmersiveModelSource {
  first('first', '第一通道'),
  second('second', '第二通道'),
  third('third', '第三通道'),
  work('work', '作品模型');

  const ImmersiveModelSource(this.key, this.label);
  final String key, label;
}

/// Credentials stay in this transient object, never in the saved selection.
class ImmersiveModelChoice {
  const ImmersiveModelChoice({required this.source, required this.model,
    required this.apiKey, required this.endpoint, required this.effort,
    this.unavailableReason = '', this.thirdConfig});
  final ImmersiveModelSource source;
  final String model, apiKey, endpoint, unavailableReason;
  final ReasoningEffort effort;
  final ThirdChannelConfig? thirdConfig;

  bool get available => unavailableReason.isEmpty;

  // Third-channel requests have their own transport and never enter streamChat.
  ChatApiProvider get provider => switch (source) {
    ImmersiveModelSource.second => ChatApiProvider.aiWangYouGemini,
    ImmersiveModelSource.third => throw StateError('第三通道使用独立连接'),
    _ => ChatApiProvider.deepSeek,
  };

  Map<String, String> get route => {
    'source': source.key,
    'model': model,
    'provider': source == ImmersiveModelSource.third ? 'third_channel' : provider.storageValue,
    'reason': 'selected',
  };
}

abstract final class ImmersiveModelSelection {
  static const settingKey = 'immersive_model_source_v1';

  static Future<ImmersiveModelChoice> _third(SecureConfig secure) async {
    try {
      final config = await secure.readThirdChannel();
      final unavailable = !config.configured ? '请先配置第三通道'
          : !config.enabled ? '请先在模型设置中启用第三通道' : '';
      return ImmersiveModelChoice(
        source: ImmersiveModelSource.third,
        model: config.configured ? config.requestedModel : '',
        apiKey: config.apiKey,
        endpoint: unavailable.isEmpty ? config.endpoint.toString() : '',
        effort: ReasoningEffort.fromApiName(config.reasoningEffort),
        thirdConfig: config,
        unavailableReason: unavailable,
      );
    } catch (_) {
      // A damaged optional profile must not disable the other three choices.
      return const ImmersiveModelChoice(source: ImmersiveModelSource.third,
        model: '', apiKey: '', endpoint: '', effort: ReasoningEffort.high,
        unavailableReason: '请检查第三通道配置');
    }
  }

  static Future<List<ImmersiveModelChoice>> options(AppDatabase db,
      {SecureConfig? secureConfig}) async {
    final secure = secureConfig ?? SecureConfig.instance;
    final firstKey = (await secure.readDeepSeekApiKey())?.trim() ?? '';
    final secondKey = (await secure.readAiWangYouApiKey())?.trim() ?? '';
    final raw = await secure.readPortableSettings();
    final secondModel = raw['aiwangyou_final_reply_model']?.trim() ?? '';
    // The work settings page and commission store already use these defaults
    // before the user saves a separate configuration. Keep that source visible.
    final savedWorkModel = (await db.getSetting('creative_work_model'))?.trim() ?? '';
    final workModel = savedWorkModel.isEmpty ? 'deepseek-flash' : savedWorkModel;
    final savedWorkEffort = (await db.getSetting('creative_work_effort'))?.trim() ?? '';
    final firstModel = await FirstChannelModel.read(db);
    final effort = ReasoningEffort.fromApiName(await db.getSetting('reasoning_effort'));
    final firstEndpoint = await secure.readDeepSeekEndpoint();
    final needFirst = firstKey.isEmpty ? '请先配置第一通道' : '';
    return [
      ImmersiveModelChoice(source: ImmersiveModelSource.first,
        model: firstModel.apiName, apiKey: firstKey, endpoint: firstEndpoint,
        effort: await FirstChannelModel.readEffort(db), unavailableReason: needFirst),
      ImmersiveModelChoice(source: ImmersiveModelSource.second, model: secondModel,
        apiKey: secondKey, endpoint: await secure.readAiWangYouEndpoint(), effort: effort,
        unavailableReason: secondKey.isEmpty || secondModel.isEmpty ? '请先配置第二通道' : ''),
      await _third(secure),
      ImmersiveModelChoice(source: ImmersiveModelSource.work, model: workModel,
        apiKey: firstKey, endpoint: firstEndpoint,
        effort: ReasoningEffort.fromApiName(savedWorkEffort.isEmpty ? 'max' : savedWorkEffort),
        unavailableReason: workModel == '__custom__' ? '请先填写作品模型名称' : needFirst),
    ];
  }

  static Future<ImmersiveModelChoice> resolve(AppDatabase db,
      {SecureConfig? secureConfig}) async {
    final choices = await options(db, secureConfig: secureConfig);
    final source = await db.getSetting(settingKey) ?? ImmersiveModelSource.first.key;
    for (final choice in choices) {
      if (choice.source.key != source) continue;
      if (!choice.available) throw FormatException(choice.unavailableReason);
      return choice;
    }
    throw const FormatException('所选沉浸模型尚未配置，请在沉浸房间首页重新选择或补全模型设置。');
  }
}
