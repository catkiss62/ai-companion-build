import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../ai/chat_api_provider.dart';
import '../illustration/illustration_client.dart';
import '../ai/third_channel_config.dart';

typedef StoredModelProfile = ({String apiKey, String endpoint, String model});

class SecureConfig {
  SecureConfig._()
    : _storage = const FlutterSecureStorage(aOptions: AndroidOptions());
  SecureConfig.forTesting(FlutterSecureStorage storage) : _storage = storage;
  static final SecureConfig instance = SecureConfig._();

  static const _apiKeyName = 'deepseek_api_key';
  static const _endpointName = 'deepseek_chat_endpoint';
  static const _chatProviderName = 'chat_api_provider';
  static const _aiWangYouApiKeyName = 'aiwangyou_gemini_api_key';
  static const _aiWangYouEndpointName = 'aiwangyou_final_reply_endpoint';
  static const _aiWangYouModelName = 'aiwangyou_final_reply_model';
  static const defaultEndpoint = 'https://api.deepseek.com/chat/completions';
  static const _visionApiKeyName = 'qwen_vision_api_key';
  static const _visionEndpointName = 'qwen_vision_endpoint';
  static const _visionModelName = 'qwen_vision_model';
  static const defaultVisionEndpoint =
      'https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions';
  static const defaultVisionModel = 'qwen3-vl-plus';
  static const _tavilyApiKeyName = 'tavily_api_key';
  static const _baiduSearchApiKeyName = 'baidu_search_api_key';
  static const _agnesApiKeyName = 'agnes_api_key';
  static const _agnesEndpointName = 'agnes_chat_endpoint';
  static const _agnesModelName = 'agnes_model';
  static const _cedarToyTokenName = 'cedar_toy_token';
  static const _openRouterApiKeyName = 'openrouter_jev_api_key';
  static const _jevEnabledName = 'openrouter_jev_short_judgments_enabled';
  static const _weatherApiKeyName = 'qweather_api_key';
  static const _weatherBinding = 'qweather_confirmed_origin_v1';
  static const defaultAgnesEndpoint =
      'https://apihub.agnes-ai.com/v1/chat/completions';
  static const defaultAgnesModel = 'agnes-3.0-flash';

  final FlutterSecureStorage _storage;

  // Keep the subscription credentials and routing choice in one device-local
  // value. Neither this profile nor its cooldowns belongs in portableKeys.
  static const _firstPlanName = 'minimax_first_plan_v1';
  static const _planCooldowns = {
    'account': 'minimax_backoff_v1:account',
    'first': 'minimax_backoff_v1:first',
    'work': 'minimax_backoff_v1:work',
    'flash': 'minimax_backoff_v1:flash',
  };

  Future<String?> readFirstPlanRaw() => _storage.read(key: _firstPlanName);

  Future<void> writeFirstPlanRaw(String? raw) async {
    if (raw != null && raw == await readFirstPlanRaw()) return;
    for (final key in _planCooldowns.values) {
      await _storage.delete(key: key);
    }
    await _writeRaw(_firstPlanName, raw);
  }

  static String _planSlot(String slot) =>
      _planCooldowns[slot] ?? (throw ArgumentError('无效的订阅冷却范围'));

  Future<String?> readPlanBackoff(String fingerprint) =>
      _storage.read(key: _planSlot(fingerprint));

  Future<void> writePlanBackoff(String fingerprint, String? raw) =>
      _writeRaw(_planSlot(fingerprint), raw);

  Future<void> _writeRaw(String key, String? value) => value == null
      ? _storage.delete(key: key)
      : _storage.write(key: key, value: value);

  // Bind each device key to its intended HTTP origin *before* changing
  // either legacy field. The digest lives only in secure storage. A concurrent
  // engine or a restart during a partial save cannot use a mixed pair.
  static String _bindingKey(String field) => 'model_origin_v1:$field';

  static String _binding(String key, String endpoint) {
    // No origin is owned by an explicitly empty profile. A normal archive
    // may replace its address without adding a key.
    if (key.trim().isEmpty) return 'empty';
    final uri = Uri.parse(endpoint.trim());
    return sha256.convert(utf8.encode(jsonEncode([
      uri.scheme, uri.host, uri.port, key.trim(),
    ]))).toString();
  }

  Future<String?> _bindingFor(String field) async {
    try {
      return await _storage.read(key:_bindingKey(field));
    } on MissingPluginException {
      // A fixture may implement all credential getters without a platform.
      if (identical(this, instance)) rethrow;
      return null;
    }
  }

  Future<StoredModelProfile> _profile(
    String field,
    Future<String?> Function() keyReader,
    Future<String> Function() endpointReader, {
    Future<String?> Function()? modelReader,
    bool forExport = false,
  }) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      final stamp = await _bindingFor(field);
      final apiKey = (await keyReader() ?? '').trim();
      final endpoint = (await endpointReader()).trim();
      final model = (await modelReader?.call()) ?? '';
      if (stamp != await _bindingFor(field)) continue;
      // Old installations have no stamp until their first explicit save.
      if ((!forExport && apiKey.isEmpty) || stamp == null || stamp == _binding(apiKey, endpoint)) {
        return (apiKey: apiKey, endpoint: endpoint, model: model);
      }
    }
    // Requests can safely skip an unavailable service. Exporting that fallback
    // as a real empty key would clear the recipient's credentials on import.
    if (forExport) throw const FormatException('接口地址与密钥绑定不一致，请重新保存');
    return (apiKey:'', endpoint:_portableServices[field]!.fallback, model:'');
  }

  Future<({String apiKey, String endpoint})> readFirstProfile() async {
    final p = await _profile(_endpointName, readApiKey, readEndpoint);
    return (apiKey:p.apiKey, endpoint:p.endpoint);
  }

  Future<({String apiKey, String endpoint, String model})>
      readSecondProfile({bool configuredOnly = false}) => _profile(
          _aiWangYouEndpointName, readAiWangYouApiKey, readAiWangYouEndpoint,
          modelReader: configuredOnly ? readConfiguredAiWangYouModel : readAiWangYouModel);

  Future<({String apiKey, String endpoint, String model})> readVisionProfile() =>
      _profile(_visionEndpointName, readVisionApiKey, readVisionEndpoint, modelReader: readVisionModel);

  Future<({String apiKey, String endpoint, String model})> readAgnesProfile() =>
      _profile(_agnesEndpointName, readAgnesApiKey, readAgnesEndpoint, modelReader: readAgnesModel);

  // Keep model IDs inside the same guarded read as their address and key.
  // Empty saved IDs must stay empty instead of materializing display defaults.
  Future<({
    StoredModelProfile first,
    StoredModelProfile second,
    StoredModelProfile vision,
    StoredModelProfile agnes,
  })> readProfilesForExport() async => (
    first: await _profile(_endpointName, readApiKey, readEndpoint, forExport: true),
    second: await _profile(
      _aiWangYouEndpointName, readAiWangYouApiKey, readAiWangYouEndpoint,
      modelReader: readConfiguredAiWangYouModel, forExport: true,
    ),
    vision: await _profile(
      _visionEndpointName, readVisionApiKey, readVisionEndpoint,
      modelReader: () => _storage.read(key: _visionModelName), forExport: true,
    ),
    agnes: await _profile(
      _agnesEndpointName, readAgnesApiKey, readAgnesEndpoint,
      modelReader: () => _storage.read(key: _agnesModelName), forExport: true,
    ),
  );

  Future<({ChatApiProvider provider, String apiKey, String endpoint, String model})>
      readReplyProfile() async {
    // Read the switch once. Every field then comes from that specific lane.
    final provider = await readChatProvider();
    if (provider.isGeminiRelay) {
      final p = await readSecondProfile();
      return (provider:provider, apiKey:p.apiKey, endpoint:p.endpoint, model:p.model);
    }
    final p = await readFirstProfile();
    return (provider:provider, apiKey:p.apiKey, endpoint:p.endpoint, model:'');
  }

  Future<void> _bind(String field, String key, String endpoint) async {
    final url = endpoint.trim().isEmpty ? _portableServices[field]!.fallback : endpoint;
    await _storage.write(key:_bindingKey(field), value:_binding(key, url));
  }

  Future<void> saveFirstProfile(String key, String endpoint) async {
    await _bind(_endpointName, key, endpoint);
    await writeEndpoint(endpoint);
    await writeApiKey(key);
  }

  Future<void> saveSecondProfile(String key, String endpoint, String model) async {
    await _bind(_aiWangYouEndpointName, key, endpoint);
    await writeAiWangYouEndpoint(endpoint);
    await writeAiWangYouModel(model);
    await writeAiWangYouApiKey(key);
  }

  Future<void> saveVisionProfile(String key, String endpoint, String model) async {
    await _bind(_visionEndpointName, key, endpoint);
    await writeVisionEndpoint(endpoint);
    await writeVisionModel(model);
    await writeVisionApiKey(key);
  }

  Future<void> saveAgnesProfile(String key, String endpoint, String model) async {
    await _bind(_agnesEndpointName, key, endpoint);
    await writeAgnesEndpoint(endpoint);
    await writeAgnesModel(model);
    await writeAgnesApiKey(key);
  }

  // The settings page writes secure values first, and commits all SQLite
  // settings in a single transaction last. Restore the original *raw* values
  // (including absence), never computed defaults from the display getters.
  static bool _modelWriteBusy = false;
  Future<void> withModelConfigRollback(Future<void> Function() operation) async {
    if (_modelWriteBusy) throw StateError('模型配置正在保存，请稍后再试。');
    _modelWriteBusy = true;
    try {
      final owned = <String>{
        // Restore guards last, after both key and address are back in place.
        for (final field in _portableServices.keys) _bindingKey(field),
        ...portableKeys, _apiKeyName, _aiWangYouApiKeyName, _visionApiKeyName,
        _thirdChannelName, _tavilyApiKeyName, _baiduSearchApiKeyName, _agnesApiKeyName,
        _openRouterApiKeyName, _weatherBinding, _weatherApiKeyName, _firstPlanName,
        ..._planCooldowns.values,
      };
      final before = <String, String?>{
        for (final key in owned) key: await _storage.read(key: key),
      };
      try {
        await operation();
      } catch (_) {
        var incomplete = false;
        for (final key in before.keys.toList().reversed) {
          if (key.startsWith('model_origin_v1:')) continue;
          try {
            if (await _storage.read(key: key) != before[key]) {
              await _writeRaw(key, before[key]);
            }
          } catch (_) {
            // A single damaged entry must not block restoring the others.
            incomplete = true;
          }
        }
        for (final entry in _portableServices.entries) {
          final field = entry.key;
          final key = entry.value.secret;
          final guard = _bindingKey(field);
          try {
            if (await _storage.read(key: guard) == before[guard]) continue;
            if (await _storage.read(key: field) != before[field] ||
                await _storage.read(key: key) != before[key]) {
              // Never remove the only binding check from a half-rolled-back pair.
              incomplete = true;
              continue;
            }
            final old = before[guard];
            if (old != null) {
              await _writeRaw(guard, old);
            } else {
              // Keep a verified stamp for legacy data: concurrent readers must
              // detect the write even if they started before this first save.
              await _bind(field, before[key] ?? '', before[field] ?? '');
            }
          } catch (_) {
            incomplete = true;
          }
        }
        if (incomplete) throw StateError('保存失败，部分原配置未能恢复，请检查模型设置。');
        rethrow;
      }
    } finally {
      _modelWriteBusy = false;
    }
  }

  // One atomic device-local connection.
  // Backup snapshots never contain this JSON because it includes credentials.
  static const _thirdChannelName = 'third_channel_connection_v1';
  Future<ThirdChannelConfig> readThirdChannel() async =>
      ThirdChannelConfig.decode(await _storage.read(key: _thirdChannelName));
  Future<void> writeThirdChannel(ThirdChannelConfig config) async {
    if (config.baseUrl.trim().isNotEmpty) config.endpoint;
    if (config.enabled && !config.configured) {
      throw const FormatException('启用第三通道前请填写网关地址和 Key');
    }
    await _storage.write(key: _thirdChannelName, value: config.encode());
  }

  static const _illustrationName = 'illustration_connection_v1';
  Future<IllustrationConnection> readIllustration() async {
    try {
      return IllustrationConnection.decode(await _storage.read(key: _illustrationName));
    } catch (_) {
      return const IllustrationConnection();
    }
  }

  Future<void> writeIllustration(IllustrationConnection connection) =>
      _storage.write(key: _illustrationName, value: connection.encode());

  /// Explicit allowlist: never enumerate secure storage, which also owns keys,
  /// Cedar tokens and other credentials. Null preserves an unset/default value.
  static const portableKeys = <String>{
    _endpointName,
    _chatProviderName,
    _aiWangYouEndpointName,
    _aiWangYouModelName,
    _visionEndpointName,
    _visionModelName,
    _agnesEndpointName,
    _agnesModelName,
    _jevEnabledName,
  };
  Future<Map<String, String?>> readPortableSettings() async => {
    for (final key in portableKeys) key: await _storage.read(key: key),
  };

  static Map<String, String?> validatePortableSettings(Object? raw) {
    if (raw is! Map ||
        raw.length != portableKeys.length ||
        !raw.keys.toSet().containsAll(portableKeys)) {
      throw const FormatException('存档的非密钥 API 配置清单不完整');
    }
    final values = <String, String?>{};
    for (final key in portableKeys) {
      final value = raw[key];
      if (value != null && (value is! String || value.length > 8192)) {
        throw const FormatException('存档的 API 配置格式无效');
      }
      if (value is String && value.isNotEmpty) {
        if (key.endsWith('_endpoint')) {
          final uri = Uri.tryParse(value);
          if (uri == null ||
              !uri.hasAuthority ||
              uri.host.isEmpty ||
              !const {'http', 'https'}.contains(uri.scheme) ||
              uri.userInfo.isNotEmpty ||
              uri.queryParameters.keys.any(_credentialParameter)) {
            throw const FormatException('存档 API 地址无效或包含凭据');
          }
        }
        if (key == _chatProviderName &&
            !const {
              'deepseek',
              'aiwangyou_gemini',
              'shuaiapi_gemini',
            }.contains(value)) {
          throw const FormatException('存档的回复模型提供方无效');
        }
        if (key == _jevEnabledName && value != '0' && value != '1') {
          throw const FormatException('存档的 Jev 开关无效');
        }
      }
      values[key] = value as String?;
    }
    return values;
  }

  static bool _credentialParameter(String key) => RegExp(
    r'api.?key|token|secret|password|authorization',
    caseSensitive: false,
  ).hasMatch(key);

  // Do not guess every possible credential name. Only a short scalar
  // region label is portable. The live address is never edited here.
  static bool _safeRegion(MapEntry<String, List<String>> param) =>
      param.key == 'region' && param.value.length == 1 &&
      RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_-]{0,31}$').hasMatch(param.value.single);

  static bool _privateUrl(Uri uri) => uri.userInfo.isNotEmpty || uri.hasFragment ||
      (uri.hasQuery && (uri.queryParametersAll.isEmpty ||
        !uri.queryParametersAll.entries.every(_safeRegion)));

  static Set<String> localOnlyEndpoints(Map? state) {
    final raw = state?['local_only_endpoints'];
    if (raw == null) return const {};
    if (raw is! List || raw.length > _portableServices.length ||
        !raw.every(_portableServices.containsKey)) {
      throw const FormatException('存档中的本机接口标记无效');
    }
    return raw.cast<String>().toSet();
  }

  Future<Map<String, String?>> exportPortableSettings({Set<String>? localOnly}) async {
    final values = await readPortableSettings();
    for (final key in _portableServices.keys) {
      final value = values[key];
      if (value == null || value.isEmpty) continue;
      final uri = Uri.parse(value);
      if (!_privateUrl(uri)) continue;
      // Transfer archives skip the complete connection instead of treating a
      // sanitized endpoint as usable. A redacted preview is safe for display.
      if (localOnly != null) {
        localOnly.add(key);
        values[key] = null;
        for (final entry in _modelEndpoints.entries) {
          if (entry.value == key) values[entry.key] = null;
        }
        continue;
      }
      final query = Map.fromEntries(uri.queryParametersAll.entries.where(_safeRegion));
      values[key] = Uri(scheme: uri.scheme, host: uri.host,
          port: uri.hasPort ? uri.port : null, path: uri.path,
          queryParameters: query.isEmpty ? null : query).toString();
    }
    return validatePortableSettings(values);
  }

  // Ordinary archives carry addresses but never the corresponding keys.
  // Compare effective origins, including defaults when the stored URL is
  // empty. A missing URL in an archive must not reset a keyed custom relay.
  static const _portableServices = {
    _endpointName: (secret: _apiKeyName, fallback: defaultEndpoint),
    _aiWangYouEndpointName: (
      secret: _aiWangYouApiKeyName, fallback: ChatApiProvider.aiWangYouEndpoint,
    ),
    _visionEndpointName: (secret: _visionApiKeyName, fallback: defaultVisionEndpoint),
    _agnesEndpointName: (secret: _agnesApiKeyName, fallback: defaultAgnesEndpoint),
  };

  // Model IDs can be private to a given relay. Apply the same live origin
  // check to each ID, even during recovery or if the address write was skipped.
  static const _modelEndpoints = {
    _aiWangYouModelName: _aiWangYouEndpointName,
    _visionModelName: _visionEndpointName,
    _agnesModelName: _agnesEndpointName,
  };

  Future<bool> _keepLocalEndpoint(String key, String? incoming,
      {bool restoringArchive = false}) async {
    final service = _portableServices[key];
    if (service == null) return false;
    final secret = await _storage.read(key: service.secret);
    Uri? effective(String? raw) {
      final url = raw?.trim() ?? '';
      return Uri.tryParse(url.isEmpty ? service.fallback : url);
    }

    final local = effective(await _storage.read(key: key));
    final next = effective(incoming);
    // Older archives may still contain session/signature parameters. Do
    // not accept any such URL or replace a signed local URL with a bare path.
    if (next == null || _privateUrl(next)) return true;
    if (local != null && _privateUrl(local) &&
        (restoringArchive || (secret ?? '').trim().isNotEmpty)) return true;
    if ((secret ?? '').trim().isEmpty) return false;
    return local == null || local.scheme != next.scheme ||
        local.host != next.host || local.port != next.port;
  }

  Future<bool> keepLocalFirstModels(Map? state) async {
    if (localOnlyEndpoints(state).contains(_endpointName)) return true;
    final raw = state?['secure_config'];
    if (raw is! Map) return (await readApiKey() ?? '').trim().isNotEmpty;
    return _keepLocalEndpoint(_endpointName, raw[_endpointName] as String?,
        restoringArchive: true);
  }

  Future<void> replacePortableSettings(
    Map<String, String?> values, {
    bool restoringLocal = false,
    Map<String, String?>? beforeRestore,
    Set<String> localOnly = const {},
    bool recovering = false,
  }) async {
    // Local rollback may contain an endpoint with credentials. It remains local
    // and must be restored byte-for-byte, rather than exported or sanitized.
    if (!restoringLocal) validatePortableSettings(values);
    for (final key in portableKeys) {
      final value = values[key];
      // Only the initial activation may skip a write. Recheck the live value
      // because the snapshot predates the journal and media directory swaps.
      // Recovery checks the live binding too. Only exact local rollback
      // restores the pre-transaction values without the origin guard.
      if (!restoringLocal && beforeRestore != null &&
          beforeRestore.containsKey(key) && beforeRestore[key] == value &&
          await _storage.read(key: key) == value) {
        continue;
      }
      final endpoint = _modelEndpoints[key] ?? key;
      if (!restoringLocal && (localOnly.contains(endpoint) ||
          await _keepLocalEndpoint(endpoint, values[endpoint],
              restoringArchive: beforeRestore != null || recovering))) {
        continue;
      }
      if (value == null) {
        await _storage.delete(key: key);
      } else {
        await _storage.write(key: key, value: value);
      }
    }
  }

  Future<ChatApiProvider> readChatProvider() async {
    return ChatApiProvider.fromStorage(
      await _storage.read(key: _chatProviderName),
    );
  }

  Future<void> writeChatProvider(ChatApiProvider provider) => _storage.write(
        key: _chatProviderName,
        value: provider.storageValue,
      );

  // Keep the old follow-mode hash so an existing job can still verify its
  // account, but never persist or read a second copy of the actual key.
  static String _workId(String mode, String endpoint, String key) =>
      sha256.convert(utf8.encode(jsonEncode([mode, endpoint, key]))).toString();

  Future<({String apiKey, String endpoint, String id})?> workConnection(
      {String profileId = ''}) async {
    final first = await readFirstProfile();
    if (first.apiKey.isEmpty) return null;
    final id = _workId('follow', first.endpoint, first.apiKey);
    if (profileId.isNotEmpty && profileId != id) return null;
    return (apiKey: first.apiKey, endpoint: first.endpoint, id: id);
  }

  static const _oldWorkKey = 'creative_work_connection_v1';
  static const _oldWorkPrefix = 'creative_work_connection_snapshot_v1:';
  static const _retiredWork = 'retired-independent-v1';

  static bool _verifiedIndependent(String id, String? raw) {
    if (raw == null || !RegExp(r'^[0-9a-f]{64}$').hasMatch(id)) return false;
    if (raw == _retiredWork) return true;
    try {
      final entry = jsonDecode(raw);
      if (entry is! Map || entry['mode'] != 'independent') return false;
      final key = entry['key'], endpoint = entry['endpoint'];
      return key is String && key.isNotEmpty && endpoint is String &&
          id == _workId('independent', endpoint, key);
    } on FormatException {
      return false;
    }
  }

  // A job may reach its next model step before or after maintenance. Never
  // infer the source of a legacy profile from a changed URL or a missing key.
  Future<bool> retiredIndependentWork(String id) async {
    if (!_profileId.hasMatch(id)) return false;
    return _verifiedIndependent(id, await _storage.read(key: '$_oldWorkPrefix$id'));
  }

  static final _profileId = RegExp(r'^[0-9a-f]{64}$');

  /// The former settings entry and the job metadata provide the only indices.
  /// Never enumerate secure storage or copy a key to the works database.
  Future<void> retireWorkCredentials({
    Iterable<String> profileIds = const [],
  }) async {
    final ids = profileIds.where(_profileId.hasMatch).toSet();
    final old = await _storage.read(key: _oldWorkKey);
    if (old != null) {
      try {
        final raw = jsonDecode(old);
        if (raw is Map && raw['mode'] == 'independent' &&
            raw['key'] is String && raw['endpoint'] is String) {
          ids.add(_workId('independent', raw['endpoint'] as String, raw['key'] as String));
        }
      } on FormatException {
        // An invalid configuration must never become a binding or a URL.
      }
    }
    for (final id in ids) {
      final name = '$_oldWorkPrefix$id';
      final value = await _storage.read(key: name);
      if (value == null || value == _retiredWork) continue;
      if (_verifiedIndependent(id, value)) {
        // A device-local marker permits a future resume without keeping the key.
        await _storage.write(key: name, value: _retiredWork);
      } else {
        await _storage.delete(key: name);
      }
    }
    if (old != null) await _storage.delete(key: _oldWorkKey);
  }

  // Island authority belongs to this device and is excluded from portableKeys.
  Future<String?> readIslandBinding() => _storage.read(key: 'fishbowl_binding_v1');
  Future<void> writeIslandBinding(String value) => _storage.write(key: 'fishbowl_binding_v1', value: value);
  Future<void> clearIslandBinding() => _storage.delete(key: 'fishbowl_binding_v1');

  Future<String?> readApiKey() => readDeepSeekApiKey();

  Future<String?> readDeepSeekApiKey() => _storage.read(key: _apiKeyName);

  // Legacy weather keys have no trustworthy host binding. Only an explicit
  // save or model-configuration import may confirm the pair for network use.
  Future<void> saveWeatherProfile(String key, Uri? host) async {
    await _writeRaw(_weatherBinding, host == null || key.trim().isEmpty
        ? null : _binding(key, host.origin));
    await writeWeatherApiKey(key);
  }

  Future<String?> verifiedWeatherApiKey(Uri? host) async {
    if (host == null || host.scheme != 'https') return null;
    final proof = await _storage.read(key: _weatherBinding);
    if (proof == null) return null;
    final key = (await readWeatherApiKey() ?? '').trim();
    if (key.isEmpty || proof != _binding(key, host.origin) ||
        proof != await _storage.read(key: _weatherBinding)) return null;
    return key;
  }

  Future<String?> readWeatherApiKey() => _storage.read(key: _weatherApiKeyName);

  Future<void> writeWeatherApiKey(String value) =>
      _writeOptionalSecret(_weatherApiKeyName, value);

  Future<String?> readAiWangYouApiKey() =>
      _storage.read(key: _aiWangYouApiKeyName);

  Future<String?> readFinalReplyApiKey() async =>
      (await readChatProvider()).isGeminiRelay
          ? readAiWangYouApiKey()
          : readDeepSeekApiKey();

  Future<void> writeApiKey(String value) async {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      await _storage.delete(key: _apiKeyName);
    } else {
      await _storage.write(key: _apiKeyName, value: trimmed);
    }
  }

  Future<void> writeAiWangYouApiKey(String value) =>
      _writeOptionalSecret(_aiWangYouApiKeyName, value);

  /// Internal model lane. See [readApiKey].
  Future<String> readEndpoint() => readDeepSeekEndpoint();

  Future<String> readFinalReplyEndpoint() async =>
      (await readChatProvider()).isGeminiRelay
          ? readAiWangYouEndpoint()
          : readDeepSeekEndpoint();

  Future<String> readFinalReplyModel() async {
    if ((await readChatProvider()).isGeminiRelay) {
      return readAiWangYouModel();
    }
    return '';
  }

  Future<String> readAiWangYouEndpoint() async {
    final value =
        (await _storage.read(key: _aiWangYouEndpointName))?.trim();
    return value == null || value.isEmpty
        ? ChatApiProvider.aiWangYouEndpoint
        : value;
  }

  Future<void> writeAiWangYouEndpoint(String value) =>
      _writeUrl(_aiWangYouEndpointName, value);

  Future<String> readConfiguredAiWangYouModel() async =>
      (await _storage.read(key: _aiWangYouModelName))?.trim() ?? '';

  Future<String> readAiWangYouModel() async {
    final value = await readConfiguredAiWangYouModel();
    return value.isEmpty ? ChatApiProvider.aiWangYouModel : value;
  }

  Future<void> writeAiWangYouModel(String value) async {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      await _storage.delete(key: _aiWangYouModelName);
    } else {
      await _storage.write(key: _aiWangYouModelName, value: trimmed);
    }
  }

  Future<String> readDeepSeekEndpoint() async {
    final value = (await _storage.read(key: _endpointName))?.trim();
    return value == null || value.isEmpty ? defaultEndpoint : value;
  }

  Future<void> writeEndpoint(String value) async {
    final trimmed = value.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        !uri.hasAuthority ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      throw const FormatException('API 地址必须是完整的 http(s) URL');
    }
    await _storage.write(key: _endpointName, value: trimmed);
  }

  Future<String?> readVisionApiKey() =>
      _storage.read(key: _visionApiKeyName);

  Future<void> writeVisionApiKey(String value) async {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      await _storage.delete(key: _visionApiKeyName);
    } else {
      await _storage.write(key: _visionApiKeyName, value: trimmed);
    }
  }

  Future<String> readVisionEndpoint() async {
    final value = (await _storage.read(key: _visionEndpointName))?.trim();
    return value == null || value.isEmpty ? defaultVisionEndpoint : value;
  }

  Future<void> writeVisionEndpoint(String value) =>
      _writeUrl(_visionEndpointName, value);

  Future<String> readVisionModel() async {
    final value = (await _storage.read(key: _visionModelName))?.trim();
    return value == null || value.isEmpty ? defaultVisionModel : value;
  }

  Future<void> writeVisionModel(String value) async {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      await _storage.delete(key: _visionModelName);
    } else {
      await _storage.write(key: _visionModelName, value: trimmed);
    }
  }

  Future<String?> readBaiduSearchApiKey() =>
      _storage.read(key: _baiduSearchApiKeyName);

  Future<void> writeBaiduSearchApiKey(String value) =>
      _writeOptionalSecret(_baiduSearchApiKeyName, value);

  Future<String?> readTavilyApiKey() =>
      _storage.read(key: _tavilyApiKeyName);

  Future<void> writeTavilyApiKey(String value) =>
      _writeOptionalSecret(_tavilyApiKeyName, value);

  Future<String?> readAgnesApiKey() =>
      _storage.read(key: _agnesApiKeyName);

  Future<void> writeAgnesApiKey(String value) =>
      _writeOptionalSecret(_agnesApiKeyName, value);

  Future<String?> readCedarToyToken() =>
      _storage.read(key: _cedarToyTokenName);

  Future<void> writeCedarToyToken(String value) =>
      _writeOptionalSecret(_cedarToyTokenName, value);

  Future<void> clearCedarToyToken() =>
      _storage.delete(key: _cedarToyTokenName);

  /// Short judgment lane only; never reuse the Gemini final-reply key.
  Future<String?> readOpenRouterApiKey() =>
      _storage.read(key: _openRouterApiKeyName);

  Future<void> writeOpenRouterApiKey(String value) =>
      _writeOptionalSecret(_openRouterApiKeyName, value);

  Future<bool> readJevEnabled() async =>
      (await _storage.read(key: _jevEnabledName)) == '1';

  Future<void> writeJevEnabled(bool enabled) => _storage.write(
        key: _jevEnabledName,
        value: enabled ? '1' : '0',
      );

  Future<String> readAgnesEndpoint() async {
    final value = (await _storage.read(key: _agnesEndpointName))?.trim();
    return value == null || value.isEmpty ? defaultAgnesEndpoint : value;
  }

  Future<void> writeAgnesEndpoint(String value) =>
      _writeUrl(_agnesEndpointName, value);

  Future<String> readAgnesModel() async {
    final value = (await _storage.read(key: _agnesModelName))?.trim();
    return value == null || value.isEmpty ? defaultAgnesModel : value;
  }

  Future<void> writeAgnesModel(String value) async {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      await _storage.delete(key: _agnesModelName);
    } else {
      await _storage.write(key: _agnesModelName, value: trimmed);
    }
  }

  Future<void> _writeOptionalSecret(String key, String value) async {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      await _storage.delete(key: key);
    } else {
      await _storage.write(key: key, value: trimmed);
    }
  }

  Future<void> _writeUrl(String key, String value) async {
    final trimmed = value.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        !uri.hasAuthority ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      throw const FormatException('API 地址必须是完整的 http(s) URL');
    }
    await _storage.write(key: key, value: trimmed);
  }

  Future<void> clearApiKey() async {
    await _bind(_endpointName, '', '');
    await _storage.delete(key: _apiKeyName);
  }
}
