import 'package:http/testing.dart';
import 'package:http/http.dart' as http;
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/chat_api_provider.dart';
import 'package:ai_companion_localfirst/core/ai/app_delivery_writer.dart';
import 'dart:async';
import 'dart:convert';
import 'package:ai_companion_localfirst/core/perception/weather_context.dart';

import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/features/settings/model_network_config_transfer.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _InterruptedConfig extends SecureConfig {
  _InterruptedConfig(FlutterSecureStorage storage) : super.forTesting(storage);

  @override
  Future<void> writeFirstPlanRaw(String? raw) async {
    await super.writeFirstPlanRaw(raw);
    throw StateError('interrupted after the secure write');
  }
}

class _PausedProfileSave extends SecureConfig {
  _PausedProfileSave(FlutterSecureStorage storage, this.beforeKey)
      : super.forTesting(storage);
  final Future<void> Function() beforeKey;

  @override
  Future<void> writeApiKey(String value) async {
    await beforeKey();
    await super.writeApiKey(value);
  }

  @override
  Future<void> writeAiWangYouApiKey(String value) async {
    await beforeKey();
    await super.writeAiWangYouApiKey(value);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const storage = FlutterSecureStorage();
  const plan = FirstChannelPlan(
    enabled: true, apiKey: 'test-subscription', workModel: 'custom-work',
    allowCredits: false,
  );
  late SecureConfig secure;
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    secure = SecureConfig.forTesting(storage);
  });

  test('subscription and bounded cooldowns remain device-only', () async {
    await plan.save(secure);
    const slots = ['account', 'first', 'work', 'flash'];
    for (final slot in slots) {
      await secure.writePlanBackoff(slot, 'private-$slot');
    }
    expect(() => secure.readPlanBackoff('other'), throwsArgumentError);
    final portable = await secure.exportPortableSettings();
    expect(jsonEncode(portable), isNot(contains(plan.apiKey)));
    expect(jsonEncode(portable), isNot(contains('private-')));
    await secure.replacePortableSettings(portable);
    final reopened = SecureConfig.forTesting(storage);
    expect((await FirstChannelPlan.read(reopened)).encode(), plan.encode());
    await plan.save(reopened);
    for (final slot in slots) {
      expect(await reopened.readPlanBackoff(slot), 'private-$slot');
    }
    await const FirstChannelPlan(enabled: true, apiKey: 'new-key').save(reopened);
    for (final slot in slots) {
      expect(await reopened.readPlanBackoff(slot), isNull);
    }
  });

  test('work verifies current first profile and never reads credentials out of a snapshot', () async {
    const endpoint = 'https://work.test/v1/chat/completions';
    const key = 'work-key';
    await secure.saveFirstProfile(key, endpoint);
    final follow = (await secure.workConnection())!;
    String id(List<String> fields) => sha256.convert(utf8.encode(jsonEncode(fields))).toString();
    expect(follow.id, id(['follow',endpoint,key]));
    const prefix = 'creative_work_connection_snapshot_v1:';
    final independent = id(['independent',endpoint,key]);
    final legacy = id([endpoint,key]);
    await storage.write(key: '$prefix$independent',
        value: jsonEncode({'mode':'independent','key':key,'endpoint':endpoint}));
    await storage.write(key: '$prefix$legacy', value: jsonEncode({'key':key,'endpoint':endpoint}));
    await storage.write(key: '$prefix${follow.id}',
        value: jsonEncode({'mode':'follow','key':key,'endpoint':endpoint}));
    expect(await secure.workConnection(profileId: independent), isNull);
    expect(await secure.workConnection(profileId: legacy), isNull);
    expect(await secure.retiredIndependentWork(legacy), isFalse);
    expect(await secure.retiredIndependentWork(independent), isTrue);
    const unrelated = 'another_feature_private_entry';
    await storage.write(key: unrelated, value: 'untouched');
    await storage.write(key: 'creative_work_connection_v1',
        value: jsonEncode({'mode':'independent','key':key,'endpoint':endpoint}));
    // Legacy and follow are metadata references. The old settings entry alone
    // identifies independent. None requires an inventory of secure storage.
    await secure.retireWorkCredentials(profileIds: [legacy, follow.id, 'invalid']);
    await secure.retireWorkCredentials(profileIds: [legacy, independent, follow.id]);
    expect(await storage.read(key: unrelated), 'untouched');
    expect(await storage.read(key:'creative_work_connection_v1'), isNull);
    expect(await storage.read(key:'$prefix$legacy'),isNull);
    expect(await storage.read(key:'$prefix${follow.id}'),isNull);
    expect(await storage.read(key:'$prefix$independent'),isNot(contains(key)));
    expect(await secure.retiredIndependentWork(independent), isTrue);
    expect(await secure.workConnection(profileId: independent), isNull);
    expect(await secure.workConnection(profileId: follow.id), follow);
    await secure.saveFirstProfile('other-account', endpoint);
    expect(await secure.workConnection(profileId: follow.id), isNull);
    await secure.saveFirstProfile(key, 'https://other.test/v1/chat/completions');
    expect(await secure.workConnection(profileId: follow.id), isNull);
  });

  for (final second in [false, true]) {
    final lane = second ? 'second' : 'first';
    final endpointField = second ? 'aiwangyou_final_reply_endpoint' : 'deepseek_chat_endpoint';
    final keyField = second ? 'aiwangyou_gemini_api_key' : 'deepseek_api_key';
    const oldUrl = 'https://old.invalid/v1/chat/completions';
    const newUrl = 'https://new.invalid/v1/chat/completions';

    Future<({String apiKey, String endpoint})> readOtherEngine() async {
      final other = SecureConfig.forTesting(storage);
      if (!second) return other.readFirstProfile();
      final p = await other.readSecondProfile();
      return (apiKey: p.apiKey, endpoint: p.endpoint);
    }

    Future<void> save(SecureConfig writer, String key, String url, String model) =>
        writer.withModelConfigRollback(() => second
            ? writer.saveSecondProfile(key, url, model)
            : writer.saveFirstProfile(key, url));

    for (final legacy in [true, false]) {
      for (final fail in [true, false]) {
        test('$lane client never combines endpoints and keys during save '
            '(legacy=$legacy, rollback=$fail)', () async {
          if (legacy) {
            await storage.write(key: endpointField, value: oldUrl);
            await storage.write(key: keyField, value: 'old-key');
            if (second) await secure.writeAiWangYouModel('old-model');
          } else {
            await save(secure, 'old-key', oldUrl, 'old-model');
          }
          expect(await readOtherEngine(), (apiKey: 'old-key', endpoint: oldUrl));
          var probes = 0;
          final writer = _PausedProfileSave(storage, () async {
            probes++;
            // The two underlying rows really do disagree at this instant.
            expect(await storage.read(key: endpointField), newUrl);
            expect(await storage.read(key: keyField), 'old-key');
            final live = await readOtherEngine();
            expect(live.apiKey.isEmpty || live == (apiKey: 'old-key', endpoint: oldUrl),
                isTrue, reason: 'an in-flight reader may wait or use the previous pair only');
            if (fail) throw StateError('interrupted before the key write');
          });
          final operation = save(writer, 'new-key', newUrl, 'new-model');
          if (fail) {
            await expectLater(operation, throwsStateError);
          } else {
            await operation;
          }
          expect(probes, 1);
          final expectedKey = fail ? 'old-key' : 'new-key';
          final expectedUrl = fail ? oldUrl : newUrl;
          expect(await readOtherEngine(), (apiKey: expectedKey, endpoint: expectedUrl));
          if (second) {
            expect((await secure.readSecondProfile()).model, fail ? 'old-model' : 'new-model');
          }
          // A same-origin archive can change the path without losing the
          // binding, whereas a different origin must keep the device URL.
          final archive = await secure.readPortableSettings();
          final changedPath = expectedUrl.replaceFirst('/v1/', '/v2/');
          await secure.replacePortableSettings({...archive, endpointField: changedPath});
          await secure.replacePortableSettings({...archive,
            endpointField: 'https://archive.invalid/v1/chat/completions',
          });
          expect(await readOtherEngine(), (apiKey: expectedKey, endpoint: changedPath));
          if (!fail || !legacy) {
            // Losing an existing stamp on rollback could look successful
            // until the next restart in the middle of a partial write.
            await storage.write(key: endpointField, value: fail ? newUrl : oldUrl);
            expect((await readOtherEngine()).apiKey, isEmpty);
          }
        });
      }
    }
  }

  group('ordinary archive addresses', () {
    const models = {
      'aiwangyou_final_reply_endpoint': 'aiwangyou_final_reply_model',
      'qwen_vision_endpoint': 'qwen_vision_model',
      'agnes_chat_endpoint': 'agnes_model',
    };
    const keys = {
      'deepseek_chat_endpoint': 'deepseek_api_key',
      'aiwangyou_final_reply_endpoint': 'aiwangyou_gemini_api_key',
      'qwen_vision_endpoint': 'qwen_vision_api_key',
      'agnes_chat_endpoint': 'agnes_api_key',
    };
    for (final entry in keys.entries) {
      test('${entry.key} keeps its key on the same origin through restore and recovery', () async {
        const bound = 'https://local.invalid/chat/completions';
        final model = models[entry.key];
        final archive = await secure.readPortableSettings();
        if (model != null) {
          archive[model] = 'archive-model';
          await storage.write(key: model, value: 'local-model');
        }
        await storage.write(key: entry.value, value: 'device-fixture');
        // The implicit default is the current origin too.
        await secure.replacePortableSettings({...archive, entry.key: bound});
        expect(await storage.read(key: entry.key), isNull);
        if (model != null) expect(await storage.read(key: model), 'local-model');

        await storage.write(key: entry.key, value: bound);
        for (final other in [
          'https://before.invalid/chat/completions',
          'http://local.invalid/chat/completions',
          'https://local.invalid:444/chat/completions',
          null, '',
        ]) {
          final imported = {
            ...archive, entry.key: other,
            if (model != null && other == null) model: null,
          };
          // Even an identical prepared value may have changed at activation.
          await secure.replacePortableSettings(imported, beforeRestore: imported);
          if (model != null) expect(await storage.read(key: model), 'local-model');
          await secure.replacePortableSettings(imported);
          expect(await storage.read(key: entry.key), bound);
          expect(await storage.read(key: entry.value), 'device-fixture');
          if (model != null) expect(await storage.read(key: model), 'local-model');
        }
        const same = 'https://LOCAL.invalid:443/v2/chat/completions';
        await secure.replacePortableSettings({...archive, entry.key: same});
        expect(await storage.read(key: entry.key), same);
        if (model != null) expect(await storage.read(key: model), 'archive-model');
        const previous = 'https://original.invalid/v1?token=private-fixture';
        await secure.replacePortableSettings({
          ...archive, entry.key: previous,
          if (model != null) model: 'rollback-model',
        }, restoringLocal: true);
        expect(await storage.read(key: entry.key), previous);
        expect(await storage.read(key: entry.value), 'device-fixture');
        if (model != null) expect(await storage.read(key: model), 'rollback-model');

        await storage.delete(key: entry.value);
        await secure.replacePortableSettings({...archive, entry.key: bound});
        expect(await storage.read(key: entry.key), bound);
        if (model != null) expect(await storage.read(key: model), 'archive-model');
        await secure.replacePortableSettings(archive);
        expect(await storage.read(key: entry.key), isNull);
      });
    }
  });

  group('transfer', () {
    late AppDatabase db;
    late ModelNetworkConfigTransfer transfer;
    setUp(() async {
      db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      transfer = ModelNetworkConfigTransfer(db, secure);
    });


    test('R04 legacy weather credentials require confirmation and mismatches never send', () async {
      await db.setSettingsAtomically({
        'weather_api_host': 'https://legacy.invalid', 'weather_city': 'a', 'weather_enabled': '1',
      });
      await secure.writeWeatherApiKey('legacy-fixture');
      var requests = 0;
      Future<String?> refresh() => WeatherContext.refresh(db, force: true,
          secure: SecureConfig.forTesting(storage),
          clientFactory: () => MockClient((request) async {
            requests++;
            expect(request.url.host, 'trusted.invalid');
            expect(request.headers['X-QW-Api-Key'], 'trusted-fixture');
            expect(request.followRedirects, isFalse);
            return http.Response(request.url.path.startsWith('/geo/')
                ? '{"code":"200","location":[{"lat":"12","lon":"34"}]}'
                : '{"condition":{"text":"Sunny"},"temperature":{"value":20}}', 200);
          }));
      expect(await refresh(), isNull);
      expect(requests, 0);
      await expectLater(transfer.exportSaved(), throwsFormatException);
      await WeatherContext.save(db, secure, host: 'trusted.invalid', city: 'a',
          apiKey: 'trusted-fixture', enabled: true);
      expect(await refresh(), contains('Sunny'));
      expect(requests, 2);
      await db.setSetting('weather_api_host', 'https://other.invalid');
      expect(await refresh(), isNull);
      expect(requests, 2);
      await db.setSetting('weather_api_host', 'https://trusted.invalid');
      await secure.writeWeatherApiKey('unconfirmed');
      expect(await refresh(), isNull);
      expect(requests, 2);
    });

    for (final change in ['new-profile', 'restore']) {
      test('R04 late weather responses cannot cross $change', () async {
        await WeatherContext.save(db, secure, host: 'old.invalid',
            city: 'a', apiKey: 'old-key', enabled: true);
        final asked = Completer<void>();
        final response = Completer<http.Response>();
        final fetch = WeatherContext.refresh(db, force: true, secure: secure,
            clientFactory: () => MockClient((request) async {
              if (request.url.path.startsWith('/geo/')) {
                return http.Response('{"code":"200","location":[{"lat":"12","lon":"34"}]}', 200);
              }
              asked.complete();
              return response.future;
            }));
        await asked.future.timeout(const Duration(seconds: 5));
        if (change == 'restore') {
          await db.setSetting('runtime_state_epoch_v1', 'another-archive');
        } else {
          await WeatherContext.save(db, secure, host: 'new.invalid',
              city: 'a', apiKey: 'new-key', enabled: true);
        }
        response.complete(http.Response('{"condition":{"text":"old"},"temperature":{"value":20}}', 200));
        expect(await fetch, isNull);
        expect(await db.getSetting('weather_observation'), '');
      });
    }

    test('R04 explicit configuration imports a whole signed URL and weather pair or rolls back', () async {
      const signed = 'https://example.invalid/v1?session=fixture&region=cn';
      await secure.saveFirstProfile('incoming-key', signed);
      await WeatherContext.save(db, secure, host: 'incoming.invalid',
          city: 'sender', apiKey: 'incoming-weather', enabled: true);
      final incoming = await transfer.exportSaved();
      expect(ModelNetworkConfigTransfer.parse(incoming).secure['deepseek_endpoint'], signed);
      await secure.saveFirstProfile('local-key', 'https://local.invalid');
      await WeatherContext.save(db, secure, host: 'local.invalid',
          city: 'local', apiKey: 'local-weather', enabled: true);
      final sql = await db.database;
      await sql.execute('''CREATE TRIGGER reject_weather BEFORE INSERT ON settings
          WHEN NEW.key='weather_city' AND NEW.value='sender'
          BEGIN SELECT RAISE(ABORT, 'interrupted import'); END''');
      await expectLater(transfer.importSaved(incoming), throwsA(anything));
      expect(await db.getSetting('weather_city'), 'local');
      expect(await secure.verifiedWeatherApiKey(Uri.parse('https://local.invalid')), 'local-weather');
      expect((await secure.readFirstProfile()).apiKey, 'local-key');
      await sql.execute('DROP TRIGGER reject_weather');
      await transfer.importSaved(incoming);
      expect(await db.getSetting('weather_city'), 'sender');
      expect(await secure.verifiedWeatherApiKey(Uri.parse('https://incoming.invalid')), 'incoming-weather');
      expect((await secure.readFirstProfile()).endpoint, signed);
    });

    test('R04 ordinary settings restrict query names while allowing region and exact rollback', () async {
      const local = 'https://host.invalid/api?signature=local';
      await secure.saveFirstProfile('local-key', local);
      final saved = await secure.readPortableSettings();
      for (final key in ['key', 'signature', 'AUTH', 'session', 'access', 'unknown', '%6bey']) {
        await secure.writeEndpoint('https://other.invalid/v1?$key=private&region=cn');
        final exported = await secure.exportPortableSettings();
        expect(exported['deepseek_chat_endpoint'], 'https://other.invalid/v1?region=cn');
        await secure.replacePortableSettings(saved, restoringLocal: true);
        await secure.replacePortableSettings(exported);
        expect((await secure.readFirstProfile()).endpoint, local);
      }
      await secure.replacePortableSettings({...saved, 'deepseek_chat_endpoint': 'https://host.invalid/v1'});
      expect((await secure.readFirstProfile()).endpoint, local);
      await secure.saveFirstProfile('local-key', 'https://host.invalid/local');
      await secure.replacePortableSettings({...saved, 'deepseek_chat_endpoint': 'https://host.invalid/v1?key=legacy'});
      expect((await secure.readFirstProfile()).endpoint, 'https://host.invalid/local');
    });

    test('review provider switch while a delivery is being prepared', () async {
      await secure.writeChatProvider(ChatApiProvider.aiWangYouGemini);
      await secure.writeAiWangYouApiKey('relay-fixture');
      await secure.writeAiWangYouEndpoint('https://second.invalid/v1/chat/completions');
      await secure.writeAiWangYouModel('relay-model');
      await secure.writeEndpoint('https://first.invalid/v1/chat/completions');
      await secure.writeApiKey('first-fixture');
      final targets = <String>[];
      final ai = DeepSeekClient(secureConfig:secure,streamClientFactory:()=>MockClient((r) async {
        final usingSecond = r.headers['authorization'] == 'Bearer relay-fixture';
        targets.add(r.url.host == (usingSecond ? 'second.invalid' : 'first.invalid') ? 'matched' : 'mixed');
        return http.Response('data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n',200);
      }));
      addTearDown(ai.close);
      await writeAppDelivery(db:db, client:ai, model:DeepSeekModelProfile.flash,
          messages: const [{'role':'user','content':'fixture'}], current:() async => true,
          lane:'creative_delivery', executionId:'review',
          onAttempt:()=>secure.writeChatProvider(ChatApiProvider.deepSeek));
      expect(targets,['matched']);
    });

    test('review restoring another endpoint with a key already on the device', () async {
      await secure.writeAiWangYouEndpoint('https://before.invalid/v1/chat/completions');
      final old = await secure.exportPortableSettings();
      await secure.writeAiWangYouEndpoint('https://now.invalid/v1/chat/completions');
      await secure.writeAiWangYouApiKey('local-fixture');
      await secure.replacePortableSettings(old);
      final mixed = (await secure.readAiWangYouEndpoint()).contains('before.invalid') &&
          await secure.readAiWangYouApiKey() == 'local-fixture';
      expect(mixed,isFalse);
      expect(await secure.readAiWangYouEndpoint(), 'https://now.invalid/v1/chat/completions');
      expect(await secure.readAiWangYouApiKey(), 'local-fixture');
    });

    test('interrupted first profile save cannot export an unusable V2 file', () async {
      const endpoint = 'https://original.invalid/chat/completions';
      await secure.saveFirstProfile('local-fixture', endpoint);
      await plan.save(secure);
      await storage.write(key:'deepseek_chat_endpoint',
          value:'https://changed.invalid/chat/completions');
      await expectLater(transfer.exportSaved(), throwsFormatException);
      expect(await secure.readApiKey(),'local-fixture');
      await secure.saveFirstProfile('local-fixture', endpoint);
      final parsed = ModelNetworkConfigTransfer.parse(await transfer.exportSaved());
      expect(parsed.secure['deepseek_endpoint'],endpoint);
    });

    for (final lane in const {
      'deepseek_chat_endpoint': 'deepseek',
      'aiwangyou_final_reply_endpoint': 'final',
      'qwen_vision_endpoint': 'vision',
      'agnes_chat_endpoint': 'agnes',
    }.entries) {
      test('${lane.value} binding conflict blocks export with subscription off', () async {
        const endpoint = 'https://local.invalid/chat/completions';
        const key = 'device-fixture';
        const model = 'device-model';
        final prefix = lane.value;
        final keyField = '${prefix}_api_key';
        final empty = ModelNetworkConfigTransfer.parse(await transfer.exportSaved());
        expect(empty.secure[keyField], isEmpty);
        await secure.saveFirstProfile(key, endpoint);
        await secure.saveSecondProfile(key, endpoint, model);
        await secure.saveVisionProfile(key, endpoint, model);
        await secure.saveAgnesProfile(key, endpoint, model);
        await storage.write(key: lane.key, value: 'https://changed.invalid/v1');
        await expectLater(transfer.exportSaved(), throwsFormatException);

        // A path-only change still matches the binding; the failed export
        // must not have cleared the saved key or its model.
        const same = 'https://LOCAL.invalid:443/v2/chat/completions';
        await storage.write(key: lane.key, value: same);
        final parsed = ModelNetworkConfigTransfer.parse(await transfer.exportSaved());
        expect(parsed.secure[keyField], key);
        expect(parsed.secure['${prefix}_endpoint'], same);
        if (prefix != 'deepseek') expect(parsed.secure['${prefix}_model'], model);
      });
    }

    test('missing first key write is different from an intentionally empty profile', () async {
      const url = 'https://vision.invalid/v1';
      await secure.saveVisionProfile('expected-key', url, 'vision-model');
      // Simulate process death between saving the binding and the first key.
      await storage.delete(key: 'qwen_vision_api_key');
      await expectLater(transfer.exportSaved(), throwsFormatException);
      await secure.saveVisionProfile('', url, '');
      const replacement = 'https://other.invalid/v1';
      final archive = await secure.readPortableSettings();
      await secure.replacePortableSettings({...archive, 'qwen_vision_endpoint': replacement});
      final file = ModelNetworkConfigTransfer.parse(await transfer.exportSaved());
      expect(file.secure['vision_api_key'], isEmpty);
      expect(file.secure['vision_endpoint'], replacement);
    });

    test('review incomplete v2 import preserves existing official access', () async {
      await plan.save(secure);
      await secure.writeApiKey('local-fixture');
      final data = jsonDecode(await transfer.exportSaved()) as Map;
      await db.setSetting('deepseek_model', 'existing-model');
      await secure.writePlanBackoff('account', 'existing-cooldown');
      for (final missing in ['', '  ']) {
        (data['secure'] as Map)['deepseek_api_key'] = missing;
        await expectLater(transfer.importSaved(jsonEncode(data)), throwsFormatException);
        expect(await secure.readApiKey(), 'local-fixture');
        expect(await secure.readFirstPlanRaw(), plan.encode());
        expect(await secure.readPlanBackoff('account'), 'existing-cooldown');
        expect(await db.getSetting('deepseek_model'), 'existing-model');
      }
    });

    test('v2 and v3 carry a subscription and keep empty models empty', () async {
      await secure.writeApiKey('official-fixture');
      await plan.save(secure);
      await secure.writeAiWangYouApiKey('reply-key');
      await db.setSetting('creative_work_model', '');
      final saved = await transfer.exportSaved();
      final data = jsonDecode(saved) as Map;
      expect(data['version'], 3);
      final values = data['secure'] as Map;
      expect(values['first_plan'], plan.encode());
      for (final name in ['final_model', 'vision_model', 'agnes_model']) {
        expect(values[name], isEmpty);
      }
      await secure.writeFirstPlanRaw(null);
      await secure.writeApiKey('other-account');
      await secure.writeAiWangYouModel('must-not-survive');
      await transfer.importSaved(saved);
      expect(await secure.readApiKey(), 'official-fixture');
      expect(await secure.readFirstPlanRaw(), plan.encode());
      expect(await secure.readConfiguredAiWangYouModel(), isEmpty);
      expect(await db.getSetting('creative_work_model'), isEmpty);

      await secure.writePlanBackoff('account', 'cooldown');
      data['version'] = 2;
      values.remove('baidu_search_api_key');
      expect(ModelNetworkConfigTransfer.parse(jsonEncode(data)).secure['first_plan'], plan.encode());
      data['version'] = 1;
      await expectLater(transfer.importSaved(jsonEncode(data)), throwsFormatException);
      expect(await secure.readFirstPlanRaw(), plan.encode());
      values.remove('first_plan');
      await transfer.importSaved(jsonEncode(data));
      expect(await secure.readFirstPlanRaw(), isNull);
      expect(await secure.readPlanBackoff('account'), isNull);
      expect((await FirstChannelPlan.read(secure)).enabled, isFalse);
    });

    test('invalid or incomplete plans never replace an existing account', () async {
      final data = jsonDecode(await transfer.exportSaved()) as Map;
      final values = data['secure'] as Map;
      final fields = jsonDecode(plan.encode()) as Map;
      await secure.writeApiKey('original');
      await plan.save(secure);
      for (final bad in [
        '',
        '{"api_key":"unsafe-fragment"',
        jsonEncode({...fields, 'model': ''}),
        jsonEncode({...fields, 'api_key': ''}),
        jsonEncode({...fields, 'endpoint': 'extra'}),
      ]) {
        values['first_plan'] = bad;
        await expectLater(transfer.importSaved(jsonEncode(data)),
            throwsA(isA<FormatException>().having(
              (error) => error.toString(), 'error', isNot(contains('unsafe-fragment')))));
        expect(await secure.readApiKey(), 'original');
        expect(await secure.readFirstPlanRaw(), plan.encode());
      }
      values.remove('first_plan');
      await expectLater(transfer.importSaved(jsonEncode(data)), throwsFormatException);
    });

    for (final failInSqlite in [false, true]) {
      test('raw model rollback after ${failInSqlite ? "database" : "secure"} failure', () async {
        await db.setSetting('model', 'incoming-model');
        await db.setSetting('deepseek_model', 'incoming-first');
        final incoming = await transfer.exportSaved();
        await db.setSetting('model', 'original-model');
        await db.setSetting('deepseek_model', 'original-first');
        await secure.writeApiKey('original');
        await plan.save(secure);
        await secure.writePlanBackoff('work', 'original-backoff');
        final previous = await secure.readPortableSettings();
        if (failInSqlite) {
          await (await db.database).execute('''
            CREATE TRIGGER reject_import BEFORE INSERT ON settings
            WHEN NEW.key = 'deepseek_model' AND NEW.value = 'incoming-first'
            BEGIN SELECT RAISE(ABORT, 'interrupted model transaction'); END
          ''');
        } else {
          transfer = ModelNetworkConfigTransfer(db, _InterruptedConfig(storage));
        }
        await expectLater(transfer.importSaved(incoming),
            failInSqlite ? throwsA(isA<DatabaseException>()) : throwsStateError);
        expect(await secure.readPortableSettings(), previous);
        expect(await secure.readApiKey(), 'original');
        expect(await secure.readFirstPlanRaw(), plan.encode());
        expect(await secure.readPlanBackoff('work'), 'original-backoff');
        expect(await storage.read(key: 'creative_work_connection_v1'), isNull);
        expect(await db.getSetting('model'), 'original-model');
        expect(await db.getSetting('deepseek_model'), 'original-first');
      });
    }

    test('ordinary restore keeps local attempts and ignores incoming ones', () async {
      const local = '${AppDatabase.planAttemptPrefix}local';
      const other = '${AppDatabase.planAttemptPrefix}other';
      await db.setSetting(local, 'original');
      final snapshot = await db.exportAll();
      final tables = snapshot['tables'] as Map;
      final rows = tables['settings'] as List;
      expect(rows.map((row) => row['key']), isNot(contains(local)));
      tables['settings'] = [
        ...rows,
        {'key': local, 'value': 'foreign'},
        {'key': other, 'value': 'other'},
      ];
      await db.importAll(Map<String, dynamic>.from(snapshot));
      expect(await db.getSetting(local), 'original');
      expect(await db.getSetting(other), isNull);
    });
  });
}
