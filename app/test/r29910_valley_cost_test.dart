import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/diagnostics/daily_spend.dart';
import 'package:ai_companion_localfirst/core/diagnostics/model_usage_telemetry.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/core/valley/valley_share_choice.dart';
import 'package:ai_companion_localfirst/core/valley/valley_vision_client.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _lanes = ['valley_decision', 'valley_share', ValleyVisionClient.lane];
const _usage = {
  'prompt_tokens': 11, 'completion_tokens': 3,
  'prompt_cache_hit_tokens': 4, 'prompt_cache_miss_tokens': 7,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late DateTime now;
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    now = DateTime.now();
  });
  tearDown(() async { await db.closeForTesting(); });

  test('plan totals recover old categories without inventing detail or counting receipts twice', () async {
    final prefix = '${ModelUsageTelemetry.planPrefix}${DailySpend.day(now)}:';
    final handle = await db.database;
    Future<void> seed(String id, Map<String, Object?> value) async {
      await handle.rawInsert('INSERT INTO settings (key,value) VALUES (?,?)',
          ['$prefix$id', jsonEncode(value)]);
    }
    await seed('legacy', {'category':'valley', 'input':6, 'output':2});
    await seed('photo', {'category':'images'});
    await seed('private', {'category':'valley', 'valleyUse':'private-note'});
    await seed('wrong', {'category':'images', 'valleyUse':'valley_decision'});
    await seed('invalid', {'category':'private-note'});
    for (final lane in _lanes) {
      final row = {'lane':lane, 'id':lane, 'at':now.millisecondsSinceEpoch};
      await ModelUsageTelemetry.recordPlanAttempt(db, row);
      await ModelUsageTelemetry.recordPlanAttempt(db, {...row, 'usage':_usage});
      await ModelUsageTelemetry.recordPlanAttempt(db, row);
    }
    final plan = await ModelUsageTelemetry.planDaily(db, now:now);
    expect(plan['total'], {'attempts':7, 'reported':4, 'inputTokens':39, 'outputTokens':11});
    final groups = plan['byCategory'] as Map;
    expect(groups['valley']['attempts'], 4);
    expect(groups['images']['attempts'], 3);
    final uses = plan['byValleyUse'] as Map;
    expect(uses.keys, unorderedEquals(_lanes));
    for (final lane in _lanes) {
      expect(uses[lane], {'attempts':1, 'reported':1, 'inputTokens':11, 'outputTokens':3});
    }
    expect(jsonEncode(plan), isNot(contains('private-note')));
  });

  test('official breakdown is a subset of existing categories, including actual screenshot lane', () async {
    for (final lane in [..._lanes, 'vision', 'valley_private-note']) {
      final row = {'lane':lane, 'id':lane, 'at':now.millisecondsSinceEpoch,
        'endpoint':DeepSeekClient.defaultEndpoint, 'model':'deepseek-v4-flash'};
      await DailySpend.record(db, row);
      await DailySpend.record(db, {...row, 'usage':_usage});
      await DailySpend.record(db, row);
    }
    final spend = await DailySpend.diagnostics(db, now:now);
    final total = spend['total'] as Map;
    expect(total['attempts'], 5);
    expect(total['tokenSamples'], 5);
    expect(total['unpriced'], 0);
    final groups = spend['byCategory'] as Map;
    expect(groups['valley']['attempts'], 2);
    expect(groups['images']['attempts'], 2);
    expect(groups['other']['attempts'], 1);
    final uses = spend['byValleyUse'] as Map;
    expect(uses.keys, unorderedEquals(_lanes));
    for (final lane in _lanes) {
      expect(uses[lane]['attempts'], 1);
      expect(uses[lane]['knownEstimateCny'], closeTo(total['knownEstimateCny'] / 5, 1e-12));
    }
    expect(jsonEncode(spend), isNot(contains('private-note')));
  });

  test('share nomination records the failed plan and official fallback once each', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final secure = SecureConfig.forTesting(const FlutterSecureStorage());
    await secure.writeApiKey('official-fixture');
    const plan = FirstChannelPlan(enabled:true, apiKey:'plan-fixture');
    await secure.writeFirstPlanRaw(plan.encode());
    final oldPlan = DeepSeekClient.planCostRecorder;
    final oldOfficial = DeepSeekClient.costRecorder;
    addTearDown(() {
      DeepSeekClient.planCostRecorder = oldPlan;
      DeepSeekClient.costRecorder = oldOfficial;
    });
    DeepSeekClient.planCostRecorder = (row) => ModelUsageTelemetry.recordPlanAttempt(db, row);
    DeepSeekClient.costRecorder = (row) => DailySpend.record(db, row);
    var calls = 0;
    final choice = await chooseValleyShare(db, facts:'private-note', episodes:const ['开场'],
      secure:secure, current:() async => true, clientFactory:() => MockClient((request) async {
        if (++calls == 1) return http.Response('{"base_resp":{"status_code":2053}}', 200);
        return http.Response(jsonEncode({
          'choices':[
            {'message':{'content':'{"action":"text"}'}, 'finish_reason':'stop'},
          ],
          'usage':_usage,
        }), 200, headers:{'content-type':'application/json; charset=utf-8'});
      }));
    expect(choice?.wait, false);
    expect(calls, 2);
    final subscription = await ModelUsageTelemetry.planDaily(db);
    final official = await DailySpend.diagnostics(db);
    for (final report in [subscription, official]) {
      expect((report['total'] as Map)['attempts'], 1);
      expect((report['byValleyUse'] as Map)['valley_share']['attempts'], 1);
      expect(jsonEncode(report), isNot(contains('private-note')));
    }
    expect((subscription['total'] as Map)['reported'], 0);
  });

  test('route projection keeps only approved valley labels', () {
    Map<String, Object?>? route(String lane) => FirstChannelTrace.project({
      'request_id':'11111111-1111-4111-8111-111111111111', 'at':1, 'attempt':1,
      'lane':lane, 'provider':'official', 'stage':'initial', 'reason':'initial',
      'mode':lane == ValleyVisionClient.lane ? 'vision' : 'json', 'outcome':'ok',
      'note':'private-note',
    });
    for (final lane in _lanes) {
      expect(route(lane)?['lane'], lane);
      expect(route(lane)!.containsKey('note'), false);
    }
    expect(route('valley_private-note'), isNull);
  });
}
