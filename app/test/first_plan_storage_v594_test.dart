import 'package:http/testing.dart';
import 'package:http/http.dart' as http;
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/chat_api_provider.dart';
import 'package:ai_companion_localfirst/core/ai/app_delivery_writer.dart';
import 'dart:convert';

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
    const slots = ['account', 'first', 'work'];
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

  test('work archives distinguish identical independent and follow pairs', () async {
    const endpoint = 'https://work.test/v1/chat/completions';
    const key = 'work-key';
    await secure.writeApiKey(key);
    await secure.writeEndpoint(endpoint);
    await secure.writeWorkConfiguration(independent: false);
    final follow = (await secure.workConnection())!;
    expect(follow.followsFirst, isTrue);
    await secure.writeWorkConfiguration(
      independent: true, apiKey: key, endpoint: endpoint,
    );
    final pinned = (await secure.workConnection())!;
    expect(pinned.id, isNot(follow.id));
    expect(pinned.followsFirst, isFalse);
    expect(await secure.workConnection(profileId: pinned.id), pinned);
    expect(await secure.workConnection(profileId: follow.id), follow);

    const prefix = 'creative_work_connection_snapshot_v1:';
    final oldId = sha256.convert(utf8.encode(jsonEncode([endpoint, key]))).toString();
    await storage.write(key: '$prefix$oldId',
        value: jsonEncode({'key': key, 'endpoint': endpoint}));
    final old = (await secure.workConnection(profileId: oldId))!;
    expect(old.followsFirst, isFalse);
    await storage.write(key: '$prefix$oldId',
        value: jsonEncode({'key': key, 'endpoint': endpoint, 'mode': 'follow'}));
    expect(await secure.workConnection(profileId: oldId), isNull);

    await secure.writeApiKey('other-account');
    final recovered = (await secure.workConnection(profileId: follow.id))!;
    expect(recovered.followsFirst, isFalse);
    expect(recovered.apiKey, key);
    expect(recovered.endpoint, endpoint);
    await secure.writeApiKey(key);
    await secure.writeEndpoint('https://other.test/v1/chat/completions');
    expect((await secure.workConnection(profileId: follow.id))!.followsFirst, isFalse);
  });

  group('transfer', () {
    late AppDatabase db;
    late ModelNetworkConfigTransfer transfer;
    setUp(() async {
      db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      transfer = ModelNetworkConfigTransfer(db, secure);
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
    });

    test('review incomplete v2 import preserves existing official access', () async {
      await plan.save(secure);
      await secure.writeApiKey('local-fixture');
      final data = jsonDecode(await transfer.exportSaved()) as Map;
      (data['secure'] as Map)['deepseek_api_key'] = '';
      try { await transfer.importSaved(jsonEncode(data)); } on FormatException { /* expected */ }
      expect((await secure.readApiKey() ?? '').isNotEmpty, isTrue);
    });

    test('only v2 carries a subscription and keeps empty models empty', () async {
      await plan.save(secure);
      await secure.writeAiWangYouApiKey('reply-key');
      await db.setSetting('creative_work_model', '');
      final saved = await transfer.exportSaved();
      final data = jsonDecode(saved) as Map;
      expect(data['version'], 2);
      final values = data['secure'] as Map;
      expect(values['first_plan'], plan.encode());
      for (final name in ['final_model', 'vision_model', 'agnes_model']) {
        expect(values[name], isEmpty);
      }
      await secure.writeFirstPlanRaw(null);
      await secure.writeAiWangYouModel('must-not-survive');
      await transfer.importSaved(saved);
      expect(await secure.readFirstPlanRaw(), plan.encode());
      expect(await secure.readConfiguredAiWangYouModel(), isEmpty);
      expect(await db.getSetting('creative_work_model'), isEmpty);

      await secure.writePlanBackoff('account', 'cooldown');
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
        expect(await storage.read(key: SecureConfig.workConnectionKey), isNull);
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
