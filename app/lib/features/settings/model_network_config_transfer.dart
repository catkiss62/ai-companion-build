import 'dart:convert';

import '../../core/ai/chat_api_provider.dart';
import '../../core/ai/first_channel_route.dart';
import '../../core/ai/third_channel_config.dart';
import '../../core/database/app_database.dart';
import '../../core/perception/weather_context.dart';
import '../../core/storage/secure_config.dart';

enum ModelNetworkImport { complete, retainedLocalBaidu }

/// The settings owned by the Model & Network page only. No chat, Cedar token,
/// media, memories or other device state enters this portable JSON file.
class ModelNetworkConfigTransfer {
  const ModelNetworkConfigTransfer(this.db, this.secure);

  final AppDatabase db;
  final SecureConfig secure;

  static const settingKeys = <String>[
    'model', 'deepseek_model', 'reasoning_effort', 'deepseek_reasoning_effort',
    'creative_work_model', 'creative_work_effort',
    'public_web_discovery_enabled', 'public_web_extra_sources',
    'agnes_web_compaction_enabled', 'weather_api_host', 'weather_city',
    'weather_enabled', 'app_qwen_vision_enabled_v1',
  ];
  // Keep the original v1 schema closed. A v1 file cannot opt into a new
  // subscription by smuggling additional values into the credentials map.
  static const secureKeys = <String>[
    'third_connection', 'chat_provider', 'deepseek_api_key', 'deepseek_endpoint', 'work_connection',
    'final_api_key', 'final_endpoint', 'final_model',
    'vision_api_key', 'vision_endpoint', 'vision_model',
    'tavily_api_key', 'agnes_api_key', 'agnes_endpoint', 'agnes_model',
    'jev_api_key', 'jev_enabled', 'weather_api_key',
  ];
  static const secureKeysV2 = <String>[...secureKeys, 'first_plan'];
  static const secureKeysV3 = <String>[...secureKeysV2, 'baidu_search_api_key'];

  Future<Map<String, String>> _readSecure() async {
    final (:first, :second, :vision, :agnes) = await secure.readProfilesForExport();
    return <String, String>{
      'first_plan': FirstChannelPlan.decode(await secure.readFirstPlanRaw()).encode(),
      // Keep the v2 slot for older readers. A file never carries a second work key.
      'work_connection': jsonEncode({'mode': 'follow'}),
      'third_connection': (await secure.readThirdChannel()).encode(),
      'chat_provider': (await secure.readChatProvider()).storageValue,
      'deepseek_api_key': first.apiKey,
      'deepseek_endpoint': first.endpoint,
      'final_api_key': second.apiKey,
      'final_endpoint': second.endpoint,
      // A prefilled hint is not a saved model. In particular, importing the
      // second channel must not make an unconfigured immersive option usable.
      'final_model': second.model,
      'vision_api_key': vision.apiKey,
      'vision_endpoint': vision.endpoint,
      'vision_model': vision.model,
      'tavily_api_key': await secure.readTavilyApiKey() ?? '',
      'baidu_search_api_key': await secure.readBaiduSearchApiKey() ?? '',
      'agnes_api_key': agnes.apiKey,
      'agnes_endpoint': agnes.endpoint,
      'agnes_model': agnes.model,
      'jev_api_key': await secure.readOpenRouterApiKey() ?? '',
      'jev_enabled': (await secure.readJevEnabled()) ? '1' : '0',
      'weather_api_key': await secure.readWeatherApiKey() ?? '',
    };
  }

  Future<Map<String, String>> _readSettings() async => <String, String>{
    for (final key in settingKeys) key: await db.getSetting(key) ?? '',
  };

  Future<String> exportSaved() async {
    await db.ensureReady();
    const encoder = JsonEncoder.withIndent('  ');
    final Map<String, String> credentials;
    try {
      credentials = await _readSecure();
    } on FormatException {
      // Never show a corrupt JSON fragment containing credentials in the UI.
      throw const FormatException('本机接口配置格式有误，请检查并重新保存');
    }
    final settings = await _readSettings();
    final weatherKey = credentials['weather_api_key']!;
    final host = WeatherContext.parseApiHost(settings['weather_api_host']!);
    if (weatherKey.isNotEmpty && host != null &&
        await secure.verifiedWeatherApiKey(host) != weatherKey.trim()) {
      throw const FormatException('请先在「天气认知」核对 API Host 和 Key，再保存本小节。');
    }
    final text = encoder.convert(<String, Object?>{
      'schema': 'ai_companion_model_network_settings',
      'version': 3,
      'exported_at': DateTime.now().toIso8601String(),
      'contains_api_keys': true,
      'secure': credentials,
      'settings': settings,
    });
    // A half-saved local profile must not produce a file we cannot restore.
    // Validate a decoded copy, preserving unset/default fields in the export.
    parse(text);
    return text;
  }

  static Map<String, String> _validatedMap(Object? raw, List<String> keys) {
    if (raw is! Map || raw.length != keys.length ||
        raw.keys.any((key) => key is! String || !keys.contains(key))) {
      throw const FormatException('文件中的设置项目不完整或包含未知项目');
    }
    final values = <String, String>{};
    for (final key in keys) {
      final value = raw[key];
      if (value is! String || value.length > 16000) {
        throw FormatException('设置 $key 格式无效');
      }
      values[key] = value;
    }
    return values;
  }

  static ({Map<String, String> secure, Map<String, String> settings}) parse(
      String text) {
    try {
      return _parse(text);
    } on FormatException catch (error) {
      // JSON decoder exceptions contain the nearby input, possibly a key.
      if (error.source != null) throw const FormatException('模型配置文件格式错误');
      rethrow;
    } on TypeError {
      throw const FormatException('模型配置字段类型错误');
    }
  }

  static ({Map<String, String> secure, Map<String, String> settings}) _parse(
      String text) {
    if (text.length > 200000) {
      throw const FormatException('配置文件过大');
    }
    final data = jsonDecode(text);
    if (data is! Map ||
        data['schema'] != 'ai_companion_model_network_settings' ||
        !const {1, 2, 3}.contains(data['version'])) {
      throw const FormatException('这不是受支持的模型与联网配置文件');
    }
    final legacy = data['version'] == 1;
    final rawSecure = data['secure'];
    final credentials = _validatedMap(
      legacy && rawSecure is Map ? {
        'third_connection': const ThirdChannelConfig().encode(),
        'work_connection': jsonEncode({'mode':'follow'}),
        ...rawSecure,
      } : rawSecure,
      legacy ? secureKeys : (data['version'] == 2 ? secureKeysV2 : secureKeysV3),
    );
    if (!legacy) {
      final raw = credentials['first_plan']!;
      if (raw.trim().isEmpty) throw const FormatException('缺少订阅接口配置');
      final plan = FirstChannelPlan.decode(raw);
      if (plan.enabled && credentials['deepseek_api_key']!.trim().isEmpty) {
        throw const FormatException('启用订阅需要同时配置 DeepSeek 官方 API Key');
      }
      credentials['first_plan'] = plan.encode();
    }
    final third = ThirdChannelConfig.decode(credentials['third_connection']);
    if (third.baseUrl.isNotEmpty) third.endpoint;
    if (third.enabled && !third.configured) throw const FormatException('第三通道配置不完整');
    // v1/v2 exports may contain a retired endpoint and key. Discard the
    // entire slot even if an old account or endpoint is no longer usable.
    credentials['work_connection'] = jsonEncode({'mode': 'follow'});
    final rawSettings = data['settings'];
    final settings = _validatedMap(legacy && rawSettings is Map ? {
      'app_qwen_vision_enabled_v1': '1',
      'deepseek_reasoning_effort': rawSettings['reasoning_effort'] ?? 'high',
      'creative_work_model': 'deepseek-flash', 'creative_work_effort': 'max',
      ...rawSettings,
    } : rawSettings, settingKeys);
    if (!ChatApiProvider.values.any((provider) =>
        provider.storageValue == credentials['chat_provider'])) {
      throw const FormatException('最终回复提供商无效');
    }
    for (final key in const <String>[
      'deepseek_endpoint', 'final_endpoint', 'vision_endpoint',
      'agnes_endpoint',
    ]) {
      final uri = Uri.tryParse(credentials[key]!);
      if (uri == null || !uri.hasAuthority ||
          (uri.scheme != 'https' && uri.scheme != 'http')) {
        throw FormatException('$key 地址无效');
      }
    }
    for (final key in const <String>[
      'app_qwen_vision_enabled_v1', 'jev_enabled', 'public_web_discovery_enabled',
      'agnes_web_compaction_enabled', 'weather_enabled',
    ]) {
      final value = credentials[key] ?? settings[key];
      // Older installations may not have stored default-on switches yet.
      if (value != '' && value != '0' && value != '1') {
        throw FormatException('$key 开关值无效');
      }
    }
    if (legacy && settings['creative_work_model']!.trim().isEmpty) settings['creative_work_model'] = 'deepseek-flash';
    if (settings['creative_work_effort']!.trim().isEmpty) settings['creative_work_effort'] = 'max';
    if (!const <String>['low', 'medium', 'high', 'max'].contains(settings['creative_work_effort'])) {
      throw const FormatException('工作思考档位无效');
    }
    final firstEffort = settings['deepseek_reasoning_effort']!;
    if (firstEffort.isNotEmpty && !const ['low','medium','high','max'].contains(firstEffort)) throw const FormatException('第一通道推理档位无效');
    final effort = settings['reasoning_effort']!;
    if (effort.isNotEmpty &&
        !const <String>['low', 'medium', 'high', 'max'].contains(effort)) {
      throw const FormatException('推理档位无效');
    }
    if (settings['weather_enabled'] == '1' &&
        (WeatherContext.parseApiHost(settings['weather_api_host']!) == null ||
            settings['weather_city']!.trim().isEmpty ||
            credentials['weather_api_key']!.trim().isEmpty)) {
      throw const FormatException('已开启天气，但 Host、城市或 Key 不完整');
    }
    return (secure: credentials, settings: settings);
  }

  Future<void> _writeSecure(Map<String, String> values, String weatherHost) async {
    await secure.writeThirdChannel(ThirdChannelConfig.decode(values['third_connection']));
    await secure.saveFirstProfile(values['deepseek_api_key']!, values['deepseek_endpoint']!);
    await secure.saveSecondProfile(values['final_api_key']!, values['final_endpoint']!, values['final_model']!);
    await secure.saveVisionProfile(values['vision_api_key']!, values['vision_endpoint']!, values['vision_model']!);
    await secure.writeTavilyApiKey(values['tavily_api_key']!);
    // Versions 1 and 2 could not express a Baidu selection. Version 3
    // requires the field, including an explicit empty string to remove it.
    final baidu = values['baidu_search_api_key'];
    if (baidu != null) await secure.writeBaiduSearchApiKey(baidu);
    await secure.saveAgnesProfile(values['agnes_api_key']!, values['agnes_endpoint']!, values['agnes_model']!);
    await secure.writeOpenRouterApiKey(values['jev_api_key']!);
    await secure.writeJevEnabled(values['jev_enabled'] == '1');
    await secure.saveWeatherProfile(values['weather_api_key']!, WeatherContext.parseApiHost(weatherHost));
    await secure.writeChatProvider(
      ChatApiProvider.fromStorage(values['chat_provider']),
    );
    // A v1 import replaces this page, including any previous account's
    // subscription. Never keep using credentials from a different export.
    final plan = values['first_plan'];
    if (plan == null) {
      await secure.writeFirstPlanRaw(null);
    } else {
      await FirstChannelPlan.decode(plan).save(secure);
    }
  }

  Future<ModelNetworkImport> importSaved(String text) async {
    final incoming = parse(text); // Validate the whole file before any write.
    await db.ensureReady();
    await secure.withModelConfigRollback(() async {
      await _writeSecure(incoming.secure, incoming.settings['weather_api_host']!);
      // One SQLite transaction, last. A failed transaction already preserves
      // missing settings and must not be followed by a write of empty strings.
      if (!await db.setSettingsAtomically({...incoming.settings, ...WeatherContext.resetCache()})) {
        throw StateError('设置事务没有提交');
      }
    });
    return incoming.secure.containsKey('baidu_search_api_key')
        ? ModelNetworkImport.complete
        : ModelNetworkImport.retainedLocalBaidu;
  }
}
