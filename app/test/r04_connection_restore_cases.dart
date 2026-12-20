import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/ai/first_channel_model.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/perception/weather_context.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/core/sync/snapshot_service.dart';
import 'package:archive/archive_io.dart';
import 'package:flutter_test/flutter_test.dart';

void registerR04ConnectionCases(
  AppDatabase Function() database,
  SnapshotService Function() snapshots,
  SecureConfig Function() config,
) {
  Future<String> stateText(SnapshotBundle bundle) async {
    final data = await File(bundle.filePath).readAsBytes();
    final entry = ZipDecoder().decodeBytes(data).findFile('state.json')!;
    return utf8.decode(entry.content as List<int>);
  }

  test('R04 ordinary restore keeps weather origin, first and work model ownership twice', () async {
    final db = database();
    final service = snapshots();
    final secure = config();
    await secure.saveFirstProfile('source-key', 'https://source.invalid/v1');
    await WeatherContext.save(db, secure, apiKey: 'source-weather-secret',
        host: 'source-weather.invalid', city: 'city-a', enabled: true);
    await db.setSettingsAtomically({
      'model': 'old-inherited', 'deepseek_model': 'old-first',
      'creative_work_model': 'old-work', 'weather_observation': 'old-observation',
    });
    final bundle = await service.exportBackupBundle();
    final text = await stateText(bundle);
    for (final local in ['source-key', 'source-weather-secret', 'source-weather.invalid',
      'old-observation', 'weather_config_revision_v1']) {
      expect(text, isNot(contains(local)));
    }
    await secure.saveFirstProfile('local-key', 'https://local.invalid/v1');
    await WeatherContext.save(db, secure, apiKey: 'local-weather-secret',
        host: 'local-weather.invalid', city: 'city-b', enabled: true);
    const plan = FirstChannelPlan(enabled: true, apiKey: 'sub-local',
        model: 'sub-first', workModel: 'sub-work');
    await plan.save(secure);
    await db.setSettingsAtomically({
      'model': 'local-inherited', 'deepseek_model': 'local-first',
      'creative_work_model': 'local-work', 'weather_observation': 'wrong-city',
    });
    for (var count = 0; count < 2; count++) {
      await db.setSetting('transfer_lock', '1');
      final result = await service.restoreBackupBundle(bundle.filePath);
      expect(result!.imported, isTrue);
      expect(await db.getSetting('weather_city'), 'city-a');
      expect(await db.getSetting('weather_enabled'), '1');
      expect(await db.getSetting('weather_api_host'), 'https://local-weather.invalid');
      expect(await db.getSetting('weather_observation'), isNull);
      expect(await secure.verifiedWeatherApiKey(Uri.parse('https://local-weather.invalid')),
          'local-weather-secret');
      expect(await secure.verifiedWeatherApiKey(Uri.parse('https://source-weather.invalid')), isNull);
      expect(await secure.readFirstProfile(),
          (apiKey: 'local-key', endpoint: 'https://local.invalid/v1'));
      expect((await FirstChannelModel.read(db)).apiName, 'local-first');
      expect((await FirstChannelModel.work(db)).apiName, 'local-work');
      expect(await db.getSetting('model'), 'local-inherited');
      expect(await secure.readFirstPlanRaw(), plan.encode());
    }
  });

  test('R04 same-origin ordinary first and work selections still restore', () async {
    final db = database();
    final secure = config();
    await secure.saveFirstProfile('same-key', 'https://host.invalid/v1');
    await db.setSettingsAtomically({'deepseek_model': 'preferred-first', 'creative_work_model': 'preferred-work'});
    final bundle = await snapshots().exportBackupBundle();
    await secure.saveFirstProfile('different-key', 'https://HOST.invalid:443/v2');
    await db.setSettingsAtomically({'deepseek_model': 'other-first', 'creative_work_model': 'other-work'});
    await snapshots().restoreBackupBundle(bundle.filePath);
    expect((await FirstChannelModel.read(db)).apiName, 'preferred-first');
    expect((await FirstChannelModel.work(db)).apiName, 'preferred-work');
    expect((await secure.readFirstProfile()).apiKey, 'different-key');
  });

  test('R04 signed API URLs stay on device across transfer and ordinary backups', () async {
    final db = database();
    final secure = config();
    final service = snapshots();
    const signed = 'https://source.invalid/v1?region=cn&signature=sensitive-a';
    await secure.saveFirstProfile('first', signed);
    await secure.saveSecondProfile('second', 'https://source.invalid/v2?key=sensitive-b', 'second-id');
    await secure.saveVisionProfile('vision', 'https://source.invalid/v3?auth=sensitive-c', 'vision-id');
    await secure.saveAgnesProfile('web', 'https://source.invalid/v4?session=sensitive-d', 'web-id');
    final manual = await service.exportBundle();
    expect(await stateText(manual), isNot(contains('sensitive-')));
    expect(await db.cancelPreparedTransferSnapshot(manual.metadata.snapshotId), isTrue);
    await db.setSetting('transfer_lock', '1');
    final ordinary = await service.exportBackupBundle();
    final text = await stateText(ordinary);
    expect(text, isNot(contains('sensitive-')));
    expect(text, contains('local_only_endpoints'));
    expect((await secure.readFirstProfile()).endpoint, signed);
    await secure.saveFirstProfile('target-key', 'https://source.invalid/local?region=hk');
    await secure.saveVisionProfile('target-vision', 'https://source.invalid/local', 'target-model');
    await service.restoreBackupBundle(ordinary.filePath);
    expect((await secure.readFirstProfile()).endpoint, 'https://source.invalid/local?region=hk');
    expect((await secure.readVisionProfile()).model, 'target-model');
    expect((await secure.readSecondProfile()).endpoint, contains('key=sensitive-b'));
    expect((await secure.readAgnesProfile()).endpoint, contains('session=sensitive-d'));
  });
}
