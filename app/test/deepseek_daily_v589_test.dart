import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/diagnostics/daily_spend.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late Database sql;
  late DateTime now;
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    sql = await db.database;
    now = DateTime.now();
  });

  Future<void> entry(String id, Object value, {DateTime? day}) async {
    await sql.insert('settings', {
      'key': '${DailySpend.prefix}${DailySpend.day(day ?? now)}:private-id-$id',
      'value': value is String ? value : jsonEncode(value),
    });
  }

  test(
    'a diagnostic reads one local day without rewriting the ledger',
    () async {
      const labels = {
        'qq_archive_memory': 'qq',
        'agent_tool_planning': 'planning',
        'final_reply': 'chat',
        'memory_extraction': 'memory',
        'cedar_background_plan': 'cedar',
        'fishbowl_agency': 'fishbowl',
        'creative_build': 'creative',
        'vision': 'images',
        'private-lane': 'other',
      };
      for (final row in labels.entries) {
        await entry(row.value, {
          'known': true,
          'amount': 0.125,
          'lane': row.key,
          'prompt': 'private-prompt',
          'endpoint': 'private-endpoint',
        });
      }
      await entry('yesterday', {
        'known': true,
        'amount': 25,
      }, day: DateTime(now.year, now.month, now.day - 1));
      final before = await sql.rawQuery('SELECT total_changes()');
      final summary = await DailySpend.diagnostics(db, now: now);
      expect(await sql.rawQuery('SELECT total_changes()'), before);
      expect(jsonEncode(summary), isNot(contains('private-')));
      expect(summary['localDay'], DailySpend.day(now));
      final groups = summary['byCategory'] as Map;
      expect(groups.keys, unorderedEquals(labels.values));
      for (final row in groups.values) {
        expect(row['attempts'], 1);
        expect(row['knownEstimateCny'], 0.125);
        expect(row['tokenSamples'], 0);
        expect(row['hitRatio'], isNull);
      }
      final total = summary['total'] as Map;
      expect(total['attempts'], 9);
      expect(total['knownEstimateCny'], 1.125);
      expect(total['unpriced'], 0);
      expect((await DailySpend.today(db, now: now)).detail, contains('1.1250'));
    },
  );

  test(
    'usage settles one pending attempt; hit ratio is token-weighted',
    () async {
      final attempt = {
        'id': 'test-attempt',
        'at': now.millisecondsSinceEpoch,
        'endpoint': 'https://api.deepseek.com/chat/completions',
        'model': 'deepseek-flash',
        'lane': 'qq_group_participation',
      };
      await DailySpend.record(db, attempt);
      final pending =
          (await DailySpend.diagnostics(db, now: now))['total'] as Map;
      expect(pending['unpriced'], 1);
      expect(pending['hitRatio'], isNull);
      final settled = {
        ...attempt,
        'usage': {
          'prompt_cache_hit_tokens': 128,
          'prompt_cache_miss_tokens': 0,
          'completion_tokens': 24,
        },
      };
      await DailySpend.record(db, settled);
      await DailySpend.record(db, settled);
      await entry('second', {
        'lane': 'qq_group_reply',
        'amount': 0.01,
        'known': true,
        'tokens': {
          'prompt_cache_hit_tokens': 0,
          'prompt_cache_miss_tokens': 384,
          'completion_tokens': 16,
        },
      });
      final summary = await DailySpend.diagnostics(db, now: now);
      expect(summary['total'], (summary['byCategory'] as Map)['qq']);
      expect(summary['total'], {
        'attempts': 2,
        'unpriced': 0,
        'tokenSamples': 2,
        'knownEstimateCny': DailySpend.estimate(settled)! + 0.01,
        'hitTokens': 128,
        'missTokens': 384,
        'completionTokens': 40,
        'hitRatio': 0.25,
      });
    },
  );

  test(
    'no samples, partial usage and damaged rows remain distinguishable',
    () async {
      final empty = await DailySpend.diagnostics(db, now: now);
      expect((empty['total'] as Map)['attempts'], 0);
      expect((empty['total'] as Map)['hitRatio'], isNull);
      await entry('broken', '{not json');
      await entry('null', 'null');
      await entry('partial', {
        'lane': 'qq_group_reply',
        'known': false,
        'amount': 0.99,
        'tokens': {'prompt_cache_hit_tokens': 2, 'prompt_cache_miss_tokens': 3},
      });
      await entry('known', {'known': true, 'amount': 0.1});
      final data = await DailySpend.diagnostics(db, now: now);
      expect(data['invalidRows'], 2);
      expect((data['total'] as Map)['unpriced'], 1);
      expect((data['total'] as Map)['knownEstimateCny'], 0.1);
      expect((data['total'] as Map)['tokenSamples'], 0);
      expect((data['total'] as Map)['hitRatio'], isNull);
    },
  );
}
