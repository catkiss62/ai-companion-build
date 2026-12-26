import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/deepseek_balance.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/diagnostics/daily_balance_spend.dart';
import 'package:ai_companion_localfirst/core/models/proactive_notification_settings.dart';
import 'package:ai_companion_localfirst/core/perception/notification_activity.dart';
import 'package:ai_companion_localfirst/core/perception/recent_activity_signals.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
  });
  tearDown(() async => db.closeForTesting());

  test('five-minute communication evidence survives a saturated mixed window', () async {
    final now = DateTime.now();
    final sql = await db.database;
    final batch = sql.batch();
    void event(String id, int seconds, String source, String package, String meta) {
      batch.insert('device_events', {
        'id': id,
        'source': source,
        'event_type': 'synthetic',
        'app_package': package,
        'summary': 'test-$id',
        'metadata_json': meta,
        'occurred_at': now.subtract(Duration(seconds: seconds)).millisecondsSinceEpoch,
      });
    }
    const qq = 'com.tencent.mobileqq';
    for (var i = 0; i < 5; i++) {
      event('qq$i', 120 + i, 'notification', qq, jsonEncode({
        'category': 'msg', 'message_digest': 'msg$i',
      }));
    }
    event('duplicate', 110, 'notification', qq, '{"category":"msg","message_digest":"msg0"}');
    event('old', 301, 'notification', qq, '{}');
    event('legacy', 106, 'notification', qq, 'malformed legacy metadata');
    event('browser', 90, 'notification', 'com.microsoft.emmx', '{}');
    event('group', 105, 'notification', qq, '{"category":"msg","group_summary":true}');
    for (var i = 0; i < 300; i++) {
      event('edge$i', 40, 'accessibility', 'com.microsoft.emmx', '{}');
      event('download$i', 20, 'notification', 'com.android.providers.downloads',
          '{"category":"progress","ongoing":true}');
    }
    event('new', 1, 'notification', 'example.chat', '{"messaging_style":true}');
    await batch.commit(noResult: true);
    final signals = await recentActivitySignals(db, now);
    expect(signals.length, lessThanOrEqualTo(480));
    expect(signals.where((row) => row['id'] == 'new'), hasLength(1));
    final activity = NotificationActivity.collect(signals, now);
    expect(activity.recentCount(now), 7);
    expect(activity.countSince(now.subtract(const Duration(minutes: 1))), 1);
    expect(await sql.query('device_events', columns: ['id']), hasLength(611));
  });

  for (final status in [401, 403]) {
    test('HTTP $status pauses only automatic balance reads for the same key', () async {
      var time = DateTime(2026, 12, 27, 8);
      var key = 'bad-$status';
      var calls = 0;
      var response = status;
      http.Client client() => MockClient((request) async {
        calls++;
        return http.Response('{"balance_infos":[{"currency":"CNY","total_balance":"3.25"}]}', response);
      });
      Future<void> tick() => DeepSeekBalance.sampleMissingDay(db,
          clientFactory: client, keyReader: () async => key, clock: () => time);
      await tick();
      for (var i = 0; i < 59; i++) {
        time = time.add(const Duration(minutes: 1));
        await tick();
      }
      expect(calls, 1);
      expect(await DailyBalanceSpend.hasBaseline(db, DailyBalanceSpend.account(key), now: time), isFalse);
      time = time.add(const Duration(minutes: 1));
      await tick();
      expect(calls, 2);
      response = 200;
      key = 'new-$status';
      await tick();
      expect(calls, 3);
      await tick();
      expect(calls, 3);
      key = 'bad-$status';
      final value = await DeepSeekBalance.display(db: db, clientFactory: client,
          keyReader: () async => key, clock: () => time);
      expect(value, contains('3.25'));
      expect(calls, 4);
      await tick();
      expect(calls, 4);
    });
  }

  test('ordinary failures retry, transfer lock prevents even a missing-day check', () async {
    var calls = 0;
    Future<void> tick() => DeepSeekBalance.sampleMissingDay(db,
        keyReader: () async => 'unavailable',
        clientFactory: () => MockClient((_) async {
          calls++;
          return http.Response('', 503);
        }));
    await tick();
    await tick();
    expect(calls, 2);
    await db.setSetting('transfer_lock', '1');
    await tick();
    expect(calls, 2);
  });

  test('a failed status bundle does not leave a partially completed cycle', () async {
    final sql = await db.database;
    await db.setSetting('recovery_orchestrator_state', 'running');
    await sql.execute('''CREATE TRIGGER reject_cycle BEFORE INSERT ON settings
      WHEN NEW.key = 'recovery_orchestrator_last_completed_at'
      BEGIN SELECT RAISE(ABORT, 'forced failure'); END''');
    await expectLater(db.setSettingsAtomically({
      'recovery_orchestrator_state': 'idle',
      'recovery_orchestrator_last_completed_at': '123',
    }), throwsA(isA<DatabaseException>()));
    expect(await db.getSetting('recovery_orchestrator_state'), 'running');
  });

  test('notification report names the blocked scope and never guarantees a banner', () {
    expect(delayedNotificationOutcome(false, 'notifications_disabled'), '应用通知已关闭');
    expect(delayedNotificationOutcome(false, 'channel_disabled'), '该通知频道已关闭');
    expect(delayedNotificationOutcome(false, 'channel_group_disabled'), '通知频道组已关闭');
    expect(delayedNotificationOutcome(true, 'posted'), '已提交通知');
  });
}
