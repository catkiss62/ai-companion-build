import '../database/app_database.dart';
import 'notification_activity.dart';

/// Keep the existing mixed window for screen and accessibility evidence.
/// Only a full window can have crowded recent messages out of the sample.
Future<List<Map<String, Object?>>> recentActivitySignals(
  AppDatabase db,
  DateTime now,
) async {
  const limit = 240;
  final events = await db.recentDeviceEvents(
    minutes: 30, activityOnly: true, limit: limit,
  );
  if (events.length < limit) return events;
  final cutoff = now.subtract(const Duration(minutes: 5)).millisecondsSinceEpoch;
  if ((events.last['occurred_at'] as int) <= cutoff) return events;

  // Filter *before* LIMIT. Newer download progress and accessibility events
  // must not consume the communication window. NotificationActivity still
  // checks the content timestamp and deduplicates notification reposts.
  const legacy = NotificationActivity.legacyPackages;
  const ignored = NotificationActivity.ignoredCategories;
  String slots(Set<String> values) => List.filled(values.length, '?').join(',');
  final sql = await db.database;
  final messages = await sql.rawQuery('''
    SELECT id, source, app_package, summary, occurred_at, metadata_json FROM (
      SELECT id, source, app_package, summary, occurred_at, metadata_json,
        CASE WHEN json_valid(metadata_json) THEN metadata_json ELSE '{}' END AS meta
      FROM device_events
      WHERE source = 'notification' AND occurred_at > ? AND occurred_at <= ?
    )
    WHERE COALESCE(app_package,'') != 'com.aicompanion.localfirst'
      AND COALESCE(json_extract(meta,'\$.ongoing'),0) = 0
      AND COALESCE(json_extract(meta,'\$.foreground_service'),0) = 0
      AND COALESCE(json_extract(meta,'\$.group_summary'),0) = 0
      AND COALESCE(json_extract(meta,'\$.category'),'') NOT IN (${slots(ignored)})
      AND (json_extract(meta,'\$.category') = 'msg'
        OR json_extract(meta,'\$.messaging_style') = 1
        OR (COALESCE(json_extract(meta,'\$.category'),'') = ''
          AND app_package IN (${slots(legacy)})))
    ORDER BY occurred_at DESC LIMIT ?
  ''', [cutoff, now.millisecondsSinceEpoch, ...ignored, ...legacy, limit]);
  final ids = events.map((row) => row['id']).toSet();
  return [...events, ...messages.where((row) => ids.add(row['id']))];
}
