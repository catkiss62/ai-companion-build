import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/prompt_builder.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/diagnostics/daily_spend.dart';
import 'package:ai_companion_localfirst/core/diagnostics/island_usage.dart';
import 'package:ai_companion_localfirst/core/diagnostics/model_usage_telemetry.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_model.dart';
import 'package:ai_companion_localfirst/core/models/world_book_turn_context.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  test('only trusted instructions can satisfy the JSON contract', () {
    const input = [
      {'role': 'system', 'content': '请回答'},
      {'role': 'user', 'content': 'JSON'},
    ];
    final messages = IslandModel.jsonMessages(input);
    expect(messages.first['content'], contains('JSON'));
    expect(messages.skip(1), input);
    expect(IslandModel.jsonMessages(messages), same(messages));
    expect(
      IslandUsage.category(const DeepSeekException(429, 'unsafe')),
      'http_429',
    );
    expect(
      IslandUsage.category(const MalformedJsonCompletionException()),
      'invalid_json',
    );
  });
  test(
    'island notices follow stable layers without altering ordinary or dynamic turns',
    () {
      const original = PromptBuildResult(
        worldBookContext: WorldBookTurnContext(),
        stablePrefixLength: 2,
        messages: [
          {'role': 'system', 'content': 'identity'},
          {'role': 'system', 'content': 'rules'},
          {'role': 'system', 'content': 'memory'},
          {'role': 'user', 'content': 'current'},
        ],
      );
      final reordered = original.islandAnswerWith([
        {'role': 'system', 'content': 'receipt'},
      ]);
      expect(reordered.map((m) => m['content']), [
        'identity',
        'rules',
        'receipt',
        'memory',
        'current',
      ]);
      expect(original.messages.length, 4);
      expect(original.islandAnswerWith([]), original.messages);
    },
  );
  test(
    'daily island summary separates unpriced calls and omits text, keys and other days',
    () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      final now = DateTime(2026, 12, 13, 9);
      final sql = await db.database;
      Future<void> add(int id, String lane, bool priced, {int days = 0}) async {
        await sql.insert('settings', {
          'key':
              '${DailySpend.prefix}${DailySpend.day(now.subtract(Duration(days: days)))}:sensitive$id',
          'value': jsonEncode({
            'lane': lane,
            'known': priced,
            'amount': 0.25,
            'prompt': 'sensitive',
            if (priced)
              'tokens': {
                'prompt_cache_hit_tokens': 120,
                'prompt_cache_miss_tokens': 32,
                'completion_tokens': 15,
              },
          }),
        });
      }

      const lane = 'fishbowl_chat_plan';
      await add(1, lane, true);
      await add(2, lane, false);
      await add(3, lane, true, days: 1);
      await add(4, 'agent_tool_planning', true);
      await add(5, 'fishbowl_sensitive', true);
      await add(6, 'fishbowl_chat_answer', true);
      await add(7, 'fishbowl_activity', true);
      await IslandUsage.failure(db, 'fishbowl_activity', 'timeout', at: now);
      for (var i = 0; i < 2; i++) {
        await IslandUsage.failure(db, lane, 'http_400', at: now);
      }
      await IslandUsage.failure(db, lane, 'sensitive', at: now);
      final summary = await IslandUsage.today(db, now: now);
      expect(jsonEncode(summary), isNot(contains('sensitive')));
      final byLane = summary['byLane'] as Map;
      expect(
        byLane.keys,
        unorderedEquals([lane, 'fishbowl_chat_answer', 'fishbowl_activity']),
      );
      expect(byLane['fishbowl_activity']['attempts'], 1);
      expect(byLane['fishbowl_activity']['modelFailures'], {'timeout': 1});
      expect(byLane['fishbowl_activity']['knownEstimateCny'], 0.25);
      expect(byLane[lane], {
        'attempts': 2,
        'unpriced': 1,
        'knownEstimateCny': 0.25,
        'tokenSamples': 1,
        'hitTokens': 120,
        'missTokens': 32,
        'completionTokens': 15,
        'modelFailures': {'http_400': 2},
      });
      expect(
        ModelUsageTelemetry.planningTasks(
          jsonEncode([
            {'execution_id': 'sensitive', 'provider': 'deepseek', 'lane': lane},
          ]),
        ),
        hasLength(1),
      );
    },
  );
}
