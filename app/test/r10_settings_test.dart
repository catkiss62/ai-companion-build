import 'dart:async';
import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/perception/weather_context.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/features/settings/model_network_config_transfer.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FailAfterSearchWrite extends SecureConfig {
  _FailAfterSearchWrite(FlutterSecureStorage storage) : super.forTesting(storage);

  @override
  Future<void> writeBaiduSearchApiKey(String value) async {
    await super.writeBaiduSearchApiKey(value);
    throw StateError('simulated interrupted write');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const storage = FlutterSecureStorage();
  late AppDatabase db;
  late SecureConfig secure;
  late ModelNetworkConfigTransfer transfer;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    secure = SecureConfig.forTesting(storage);
    transfer = ModelNetworkConfigTransfer(db, secure);
  });
  tearDown(() => db.closeForTesting());

  Future<String> exported() async {
    await secure.writeTavilyApiKey('sender-tavily');
    await secure.writeBaiduSearchApiKey('sender-baidu');
    await db.setSetting('public_web_extra_sources', 'example.org');
    return transfer.exportSaved();
  }

  test('R10 dedicated file transfers both search keys and explicit empty values', () async {
    final empty = await transfer.exportSaved();
    final file = await exported();
    final data = jsonDecode(file) as Map;
    expect(data['version'], 3);
    expect(data['secure']['baidu_search_api_key'], 'sender-baidu');
    expect(data['secure']['tavily_api_key'], 'sender-tavily');
    final ordinary = jsonEncode([await secure.exportPortableSettings(), await db.exportAll()]);
    expect(ordinary, isNot(contains('sender-baidu')));
    expect(ordinary, isNot(contains('sender-tavily')));
    for (final old in ['', 'destination']) {
      await secure.writeBaiduSearchApiKey(old);
      await secure.writeTavilyApiKey(old);
      expect(await transfer.importSaved(file), ModelNetworkImport.complete);
      // App and authorized QQ searches acquire this pair from the device.
      for (final reader in [secure, SecureConfig.forTesting(storage)]) {
        expect(await reader.readBaiduSearchApiKey(), 'sender-baidu');
        expect(await reader.readTavilyApiKey(), 'sender-tavily');
      }
      await transfer.importSaved(empty);
      expect(await secure.readBaiduSearchApiKey(), isNull);
      expect(await secure.readTavilyApiKey(), isNull);
    }
  });

  for (final version in [1, 2]) {
    test('R10 version $version retains and reports local Baidu', () async {
      final data = jsonDecode(await exported()) as Map;
      data['version'] = version;
      final values = data['secure'] as Map;
      if (version == 1) values.remove('first_plan');
      await secure.writeBaiduSearchApiKey('destination');
      await expectLater(transfer.importSaved(jsonEncode(data)), throwsFormatException);
      values.remove('baidu_search_api_key');
      await secure.writeTavilyApiKey('old');
      expect(await transfer.importSaved(jsonEncode(data)), ModelNetworkImport.retainedLocalBaidu);
      expect(await secure.readBaiduSearchApiKey(), 'destination');
      expect(await secure.readTavilyApiKey(), 'sender-tavily');
    });
  }

  test('R10 invalid Baidu slots fail before any replacement', () async {
    final data = jsonDecode(await exported()) as Map;
    final values = data['secure'] as Map;
    await secure.writeBaiduSearchApiKey('destination');
    await secure.writeTavilyApiKey('old');
    for (final invalid in [null, true, List.filled(16001, 'x').join()]) {
      values['baidu_search_api_key'] = invalid;
      await expectLater(transfer.importSaved(jsonEncode(data)), throwsFormatException);
    }
    values.remove('baidu_search_api_key');
    await expectLater(transfer.importSaved(jsonEncode(data)), throwsFormatException);
    expect(await secure.readBaiduSearchApiKey(), 'destination');
    expect(await secure.readTavilyApiKey(), 'old');
  });

  for (final phase in ['SQLite', 'secure']) {
    test('R10 search settings roll back after $phase failure', () async {
      final file = await exported();
      await secure.writeBaiduSearchApiKey(phase == 'SQLite' ? 'destination' : '');
      await secure.writeTavilyApiKey('old');
      await db.setSetting('public_web_extra_sources', 'local.invalid');
      if (phase == 'SQLite') {
        await (await db.database).execute('''CREATE TRIGGER reject_source BEFORE INSERT ON settings
          WHEN NEW.key = 'public_web_extra_sources' AND NEW.value = 'example.org'
          BEGIN SELECT RAISE(ABORT, 'test'); END''');
      } else {
        transfer = ModelNetworkConfigTransfer(db, _FailAfterSearchWrite(storage));
      }
      await expectLater(transfer.importSaved(file), throwsA(anything));
      expect(await secure.readBaiduSearchApiKey(), phase == 'SQLite' ? 'destination' : null);
      expect(await secure.readTavilyApiKey(), 'old');
      expect(await db.getSetting('public_web_extra_sources'), 'local.invalid');
    });
  }

  final at = DateTime.utc(2026, 12, 21, 6);
  Future<void> profile({String city = 'alpha', String key = 'one', String host = 'a.invalid'}) =>
      WeatherContext.save(db, secure, apiKey: key, host: host, city: city, enabled: true);
  http.Response geo(String lat) => http.Response(jsonEncode({
    'code': '200', 'location': [{'lat': lat, 'lon': '110'}],
  }), 200);
  http.Response current(String fact) => http.Response(jsonEncode({
    'condition': {'text': fact}, 'temperature': {'value': 15},
  }), 200);
  Future<String?> refresh(Future<http.Response> Function(http.Request) handler,
      {bool force = true, int minutes = 0}) =>
      WeatherContext.refresh(db, now: at.add(Duration(minutes: minutes)), force: force,
          secure: secure, clientFactory: () => MockClient(handler));
  Future<String> seed() async {
    await profile();
    final fact = await refresh((request) async =>
        request.url.path.startsWith('/geo/') ? geo('22') : current('old'));
    expect(fact, contains('old'));
    return fact!;
  }

  test('R10 manual refresh never turns a recent observation into fresh success', () async {
    final old = await seed();
    final revision = await db.getSetting(WeatherContext.revisionKey);
    await profile(host: 'https://a.invalid/');
    expect(await db.getSetting(WeatherContext.revisionKey), revision);
    var calls = 0;
    Future<http.Response> outage(http.Request _) async {
      calls++;
      return http.Response('{}', 503);
    }
    expect(await refresh(outage, force: false, minutes: 5), old);
    expect(calls, 0);
    for (final age in [5, 10, 39]) {
      await expectLater(refresh(outage, minutes: age), throwsStateError);
      expect(await refresh(outage, force: false, minutes: age), old);
    }
    await expectLater(refresh(outage, force: false, minutes: 40), throwsStateError);
    await expectLater(refresh((_) async => http.Response('{"condition":{},"temperature":{}}', 200)),
        throwsStateError);
    expect(await db.getSetting('weather_observation'), old);
    expect(await db.getSetting('weather_updated_at'), at.millisecondsSinceEpoch.toString());
  });

  test('R10 one request, distinct cache policies for automatic and manual waiters', () async {
    final old = await seed();
    final started = Completer<void>();
    final release = Completer<http.Response>();
    var calls = 0;
    Future<http.Response> request(http.Request _) {
      if (++calls == 1) started.complete();
      return release.future;
    }
    final manual = expectLater(refresh(request, minutes: 12), throwsStateError);
    await started.future.timeout(const Duration(seconds: 5));
    final automatic = refresh(request, force: false, minutes: 12);
    // Wait for the second caller's configuration snapshot and cache read.
    await db.getSetting('weather_city');
    await db.getSetting('weather_city');
    await db.getSetting('weather_city');
    release.complete(http.Response('{}', 500));
    await manual;
    expect(await automatic, old);
    expect(calls, 1);
  });

  for (final change in ['city', 'account', 'host', 'restore']) {
    test('R10 a new $change never joins the old weather request or accepts its late write', () async {
      await profile();
      final started = Completer<void>();
      final late = Completer<http.Response>();
      final first = refresh((request) async {
        if (request.url.path.startsWith('/geo/')) return geo('22');
        started.complete();
        return late.future;
      });
      await started.future.timeout(const Duration(seconds: 5));
      final city = change == 'city' ? 'beta' : 'alpha';
      final key = change == 'account' ? 'two' : 'one';
      final host = change == 'host' ? 'b.invalid' : 'a.invalid';
      if (change == 'restore') {
        await db.setSetting('runtime_state_epoch_v1', 'other-state');
      } else {
        await profile(city: city, key: key, host: host);
      }
      final second = await refresh((request) async {
        expect(request.url.host, host);
        expect(request.headers['X-QW-Api-Key'], key);
        if (request.url.path.startsWith('/geo/')) {
          expect(request.url.queryParameters['location'], city);
          return geo('26');
        }
        expect(request.url.path, endsWith('/26/110'));
        return current('new');
      }, minutes: 1);
      late.complete(current('obsolete'));
      expect(await first, isNull);
      expect(second, contains('new'));
      expect(await db.getSetting('weather_observation'), second);
      expect(await db.getSetting('weather_cached_city'), city);
      expect(await db.getSetting('weather_lat'), '26');
      expect(await db.getSetting('weather_lon'), '110');
      expect(await db.getSetting('weather_updated_at'), at.add(const Duration(minutes: 1)).millisecondsSinceEpoch.toString());
    });
  }
}
