import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/perception/notification_activity.dart';
import 'package:ai_companion_localfirst/core/perception/perception_interpreter.dart';
import 'package:ai_companion_localfirst/core/platform/android_bridge.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void registerR04DeviceEventCases() {
  late AppDatabase db;
  late DateTime now;
  const secret = 'PRIVATE_EVENT_88432';
  final digest = sha256.convert(utf8.encode(secret)).toString();
  int at(int seconds) => now.subtract(Duration(seconds: seconds)).millisecondsSinceEpoch;
  Future<List<Map<String, Object?>>> events() async =>
      (await db.database).query('device_events', orderBy: 'occurred_at');
  List<Map<String, Object?>> archived(Map<String, Object?> state) =>
      ((state['tables'] as Map)['device_events'] as List).cast<Map<String, Object?>>();

  setUp(() async {
    sqfliteFfiInit();
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    now = DateTime.now();
  });
  tearDown(() async => db.closeForTesting());

  test('R04 chat reposts, grouped summaries and distinct notification times', () async {
    Future<void> post(int seconds, {Map<String, Object?> flags = const {}}) =>
        db.addDeviceEvent(
          source: 'notification', eventType: 'notification_posted',
          appPackage: 'com.tencent.mobileqq', summary: secret,
          occurredAt: now.subtract(const Duration(seconds: 1)),
          metadata: {
            'category': 'msg', 'message_time': at(seconds), 'notification_id': 20,
            'message_digest': digest, 'title': secret, 'body': secret, ...flags,
          },
        );
    await post(60);
    await post(60);
    await post(15);
    await post(8, flags: {'group_summary': true});
    await post(7, flags: {'category': secret});
    await post(6, flags: {'category': 'transport'});
    final rows = await events();
    expect(rows, hasLength(6));
    expect(jsonEncode(rows), isNot(contains(secret)));
    expect(rows.every((row) => row['summary'] == null), isTrue);
    final activity = NotificationActivity.collect(rows, now);
    expect(activity.messageTimes, [at(60), at(15)]);
    expect(activity.unknownCount, 1);
    expect(activity.ignoredCount, 3);
    expect(rows.where((row) => NotificationActivity.metadata(row['metadata_json'])
        .containsKey('message_digest')), hasLength(3));
    final snapshot = await db.exportPortableState();
    expect(jsonEncode(snapshot), isNot(contains(secret)));
    expect(NotificationActivity.collect(archived(snapshot), now).messageTimes,
        activity.messageTimes);
  });

  test('R04 legacy summaries become digests on copy, with no in-place cleanup', () async {
    final sql = await db.database;
    for (var i = 0; i < 5; i++) {
      await sql.insert('device_events', {
        'id': 'old-$i', 'source': i == 4 ? 'accessibility' : 'notification',
        'event_type': i == 4 ? 'TYPE_WINDOW_STATE_CHANGED' : 'notification_posted',
        'app_package': 'com.tencent.mm',
        'summary': i < 2 ? secret : '$secret-$i',
        'occurred_at': at(40 - i),
        'metadata_json': i == 3 ? '{bad-json' : jsonEncode({
          'notification_id': 55, 'class': secret, 'opaque': {'text': secret},
        }),
      });
    }
    final original = await events();
    expect(NotificationActivity.collect(original, now).count30m, 3);
    final old = await db.exportAll();
    final projected = await db.exportPortableState();
    expect(jsonEncode(projected), isNot(contains(secret)));
    final safe = archived(projected);
    expect(safe, hasLength(5));
    expect(NotificationActivity.collect(safe, now).count30m, 3);
    expect(await events(), original);
    await db.importAll(Map<String, dynamic>.from(old));
    final migrated = await events();
    expect(migrated, hasLength(5));
    expect(jsonEncode(migrated), isNot(contains(secret)));
    expect(NotificationActivity.collect(migrated, now).count30m, 3);
    expect(jsonEncode(old), contains(secret));
  });

  test('R04 browser window activity is retained, never a chat notification', () async {
    await db.addDeviceEvent(
      source: 'accessibility', eventType: 'TYPE_WINDOW_STATE_CHANGED',
      appPackage: 'com.microsoft.emmx', summary: secret,
      metadata: {'class': secret}, occurredAt: now.subtract(const Duration(seconds: 3)),
    );
    await db.addDeviceEvent(
      source: 'system', eventType: 'screen_on', summary: 'screen event',
      occurredAt: now.subtract(const Duration(seconds: 8)),
    );
    final signals = await events();
    expect(jsonEncode(signals), isNot(contains(secret)));
    expect(signals.first['summary'], 'screen event');
    expect(signals.last['app_package'], isNull);
    final result = const PerceptionInterpreter().interpret(
      usage: [UsageEventInfo(
        packageName: 'com.microsoft.emmx', appLabel: 'Edge', appCategory: 'browser',
        timestamp: now.subtract(const Duration(minutes: 2)), eventType: 'foreground',
      )],
      recentSignals: signals, now: now, deviceStateEvents: const [],
      deviceState: const DevicePerceptionState(
        usageAccess: true, screenInteractive: true, deviceLocked: false,
        notificationListenerConnected: true, accessibilityConnected: true,
      ),
    );
    expect(result.currentAppLabel, 'Edge');
    expect(result.accessibilityEventCount, 1);
    expect(result.notificationCount, 0);
    expect(result.observations.any((x) => x.kind == 'notification_pressure'), isFalse);
  });
}
