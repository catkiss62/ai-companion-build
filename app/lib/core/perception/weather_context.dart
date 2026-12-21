import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../database/brain_work_fence.dart';

import '../database/app_database.dart';
import '../storage/secure_config.dart';

/// A cached observation for dialogue. Fetching weather never owns or advances
/// an autonomous heartbeat; failure simply omits this optional context.
class WeatherContext {
  WeatherContext._();

  static const interval = Duration(minutes: 10);
  static const maxAge = Duration(minutes: 40);
  static const revisionKey = 'weather_config_revision_v1';
  static const _requestFields = ['weather_enabled', 'weather_city', 'weather_api_host', revisionKey];
  static final _refreshing = <String, Future<String?>>{};

  static Map<String, String> resetCache() => {
    revisionKey: const Uuid().v4(),
    'weather_cached_city': '', 'weather_updated_at': '', 'weather_observation': '',
    'weather_lat': '', 'weather_lon': '',
  };

  static Future<void> save(AppDatabase db, SecureConfig secure, {
    required String apiKey, required String host, required String city, required bool enabled,
  }) async {
    final origin = parseApiHost(host);
    if (enabled && (origin == null || apiKey.trim().isEmpty || city.trim().isEmpty)) {
      throw const FormatException('请核对和风天气 API Host、Key 和城市');
    }
    await secure.withModelConfigRollback(() async {
      // The manual refresh button saves first. Re-saving the very same
      // confirmed profile must not erase recent dialogue context on an outage.
      if (enabled && origin != null) {
        final prior = await db.captureBrainWorkFence(settingKeys: _requestFields);
        final config = prior?.expectedSettings;
        if (prior != null && config != null && config[revisionKey]!.isNotEmpty &&
            config['weather_enabled'] == '1' && config['weather_city'] == city.trim() &&
            config['weather_api_host'] == origin.origin &&
            await secure.verifiedWeatherApiKey(origin) == apiKey.trim() &&
            await db.brainWorkFenceCurrent(prior)) return;
      }
      await secure.saveWeatherProfile(apiKey, origin);
      if (!await db.setSettingsAtomically({
        'weather_api_host': origin?.origin ?? host.trim(),
        'weather_city': city.trim(), 'weather_enabled': enabled ? '1' : '0',
        ...resetCache(),
      })) throw StateError('天气设置未保存');
    });
  }

  static Uri? parseApiHost(String input) {
    final raw = input.trim();
    if (raw.isEmpty) return null;
    final uri = Uri.tryParse(raw.contains('://') ? raw : 'https://$raw');
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty ||
        uri.userInfo.isNotEmpty || (uri.path.isNotEmpty && uri.path != '/') ||
        uri.hasQuery || uri.hasFragment) return null;
    return Uri.parse(uri.origin);
  }

  // Read a single observation from one snapshot. The city may change
  // between any two awaits if settings are imported in another engine.
  static Future<String?> _cached(AppDatabase db, BrainWorkFence fence,
      DateTime time, Duration limit) =>
      db.readSourceSnapshot<String?>(workFence: fence, read: (txn) async {
        final city = fence.expectedSettings['weather_city']!;
        if (city.isEmpty || city != await BrainWorkFence.value(txn, 'weather_cached_city')) return null;
        final last = int.tryParse(await BrainWorkFence.value(txn, 'weather_updated_at'));
        if (last == null) return null;
        final age = time.difference(DateTime.fromMillisecondsSinceEpoch(last));
        if (age.isNegative || age >= limit) return null;
        final observation = await BrainWorkFence.value(txn, 'weather_observation');
        return observation.isEmpty ? null : observation;
      });

  static Future<String> forPrompt(AppDatabase db, DateTime now) async {
    try {
      final fence = await db.captureBrainWorkFence(settingKeys: _requestFields);
      if (fence == null || fence.expectedSettings['weather_enabled'] != '1' ||
          fence.expectedSettings[revisionKey]!.isEmpty) return '';
      // A weather HTTP timeout must never hold a user reply or autonomous
      // generation. Refresh for the next prompt and use only fresh cached data.
      unawaited(refresh(db, now: now).catchError((Object _) => null));
      final observation = await _cached(db, fence, now, maxAge);
      if (observation == null) return '';
      return '【现实天气 · 和风天气】$observation。'
          '这是带读取时间的外部天气资料，供你自行判断是否与当前话题有关；'
          '不要求谈论天气，也不产生主动联系任务。预报不是已发生的事实。';
    } catch (_) {
      return '';
    }
  }

  static Future<String?> refresh(AppDatabase db, {
    DateTime? now, bool force = false, SecureConfig? secure,
    http.Client Function()? clientFactory,
  }) async {
    final time = now ?? DateTime.now();
    final fence = await db.captureBrainWorkFence(settingKeys: _requestFields);
    if (fence == null || fence.expectedSettings['weather_enabled'] != '1') return null;
    final config = fence.expectedSettings;
    final city = config['weather_city']!.trim();
    if (city.isEmpty || config[revisionKey]!.isEmpty) return null;
    if (!force) {
      final recent = await _cached(db, fence, time, interval);
      if (recent != null) return recent;
    }
    // Share the network request only. A manual refresh joining an automatic
    // refresh must still fail explicitly, while dialogue may use a recent fact.
    final id = jsonEncode([identityHashCode(db), fence.identity, config]);
    final task = _refreshing.putIfAbsent(id,
        () => _fetch(db, city, time, fence, secure ?? SecureConfig.instance, clientFactory));
    try {
      return await task;
    } catch (_) {
      if (!await db.brainWorkFenceCurrent(fence)) return null;
      if (!force) {
        final recent = await _cached(db, fence, time, maxAge);
        if (recent != null) return recent;
      }
      rethrow;
    } finally {
      if (identical(_refreshing[id], task)) _refreshing.remove(id);
    }
  }

  static Future<String?> _fetch(AppDatabase db, String city, DateTime time,
      BrainWorkFence fence, SecureConfig secure, http.Client Function()? clientFactory) async {
    final host = parseApiHost(fence.expectedSettings['weather_api_host']!);
    final key = await secure.verifiedWeatherApiKey(host);
    if (key == null || host == null) {
      return null;
    }
    final client = clientFactory?.call() ?? http.Client();
    Future<Map<String, dynamic>> get(String path, Map<String, String> params,
        {bool geo = false}) async {
      if (!await db.brainWorkFenceCurrent(fence) ||
          await secure.verifiedWeatherApiKey(host) != key) {
        throw StateError('天气连接已更改');
      }
      // The key is scoped to this exact HTTPS origin, never to a redirect.
      final uri = host.replace(path: path, queryParameters: params);
      final request = http.Request('GET', uri)
        ..followRedirects = false
        ..headers['X-QW-Api-Key'] = key;
      final response = await client.send(request).then(http.Response.fromStream)
          .timeout(const Duration(seconds: 12));
      final value = jsonDecode(response.body);
      if (response.statusCode != 200 || value is! Map ||
          (geo && value['code'] != '200')) {
        throw StateError('和风天气 HTTP ${response.statusCode} / ${value is Map ? value['code'] : '无响应'}');
      }
      return Map<String, dynamic>.from(value);
    }
    try {
      var latitude = await db.getSetting('weather_lat') ?? '';
      var longitude = await db.getSetting('weather_lon') ?? '';
      if (await db.getSetting('weather_cached_city') != city ||
          latitude.isEmpty || longitude.isEmpty) {
        final locationResult = await get('/geo/v2/city/lookup',
            {'location': city, 'number': '1', 'lang': 'zh'}, geo: true);
        final places = locationResult['location'];
        if (places is! List || places.isEmpty || places.first is! Map) {
          throw StateError('未找到天气城市');
        }
        latitude = places.first['lat']?.toString() ?? '';
        longitude = places.first['lon']?.toString() ?? '';
        if (double.tryParse(latitude) == null || double.tryParse(longitude) == null) {
          throw StateError('天气城市缺少有效坐标');
        }
      }
      final current = await get('/weather/v1/current/$latitude/$longitude',
          {'lang': 'zh'});
      if (current['condition'] is! Map || current['temperature'] is! Map ||
          (current['condition']['text']?.toString().trim() ?? '').isEmpty &&
          (current['temperature']['value']?.toString().trim() ?? '').isEmpty) {
        throw StateError('天气实况缺少数据');
      }
      final result = describe(
        city: city,
        current: current,
        fetchedAt: time,
      );
      if (await secure.verifiedWeatherApiKey(host) != key) return null;
      final saved = await db.setSettingsAtomically({
        'weather_observation': result, 'weather_updated_at': time.millisecondsSinceEpoch.toString(),
        'weather_lat': latitude, 'weather_lon': longitude, 'weather_cached_city': city,
      }, workFence: fence);
      return saved ? result : null;
    } finally {
      client.close();
    }
  }

  static String describe({
    required String city,
    required Map<String, dynamic> current,
    required DateTime fetchedAt,
  }) {
    final observedAt = fetchedAt.toLocal();
    final stamp = '${observedAt.month}月${observedAt.day}日 ${observedAt.hour.toString().padLeft(2, '0')}:${observedAt.minute.toString().padLeft(2, '0')}';
    final parts = <String>['$city（读取于 $stamp）'];
    final condition = (current['condition'] as Map?)?['text']?.toString().trim() ?? '';
    if (condition.isNotEmpty) parts.add(condition);
    String measure(dynamic value) {
      if (value is! Map || value['value'] == null) return '';
      return '${value['value']}${value['unit'] ?? ''}';
    }
    final temperature = measure(current['temperature']);
    if (temperature.isNotEmpty) parts.add(temperature);
    final feels = measure(current['feelsLike']);
    if (feels.isNotEmpty) parts.add('体感 $feels');
    final wind = (current['wind'] as Map?)?['scale']?.toString().trim() ?? '';
    if (wind.isNotEmpty) parts.add('风力 $wind 级');
    return parts.join('，');
  }
}
