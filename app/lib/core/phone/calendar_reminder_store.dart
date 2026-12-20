import 'dart:convert';
import 'package:flutter/services.dart';

import '../database/app_database.dart';
import '../database/sqlite_settings_reader.dart';
import '../platform/android_bridge.dart';

class CalendarReminder {
  const CalendarReminder({
    required this.id,
    required this.title,
    required this.year,
    required this.month,
    required this.day,
    required this.yearly,
    this.hour,
    this.minute,
    this.recurrence,
    this.weekdays = const [],
    this.enabled = true,
  });

  final String id;
  final String title;
  final int year;
  final int month;
  final int day;
  final bool yearly;
  final int? hour;
  final int? minute;
  final String? recurrence;
  final List<int> weekdays;
  final bool enabled;
  String get repeat => recurrence ?? (yearly ? 'yearly' : 'once');
  String get repeatLabel => switch (repeat) {
    'daily' => '每天',
    'weekly' => weekdays.where((d) => d >= 1 && d <= 7).map((d) => '周${'一二三四五六日'[d - 1]}').join('、'),
    'yearly' => '每年',
    _ => '仅一次',
  };

  bool get timed => hour != null && minute != null;
  String get dateLabel => '$year-${month.toString().padLeft(2, '0')}-'
      '${day.toString().padLeft(2, '0')}';

  bool occursOn(DateTime local) => enabled && switch (repeat) {
    'daily' => true,
    'weekly' => weekdays.contains(local.weekday),
    'yearly' => month == local.month && day == local.day,
    _ => month == local.month && day == local.day && year == local.year,
  };

  DateTime? nextOccurrence(DateTime after) {
    if (!enabled || !timed || hour! < 0 || hour! > 23 || minute! < 0 || minute! > 59) return null;
    final local = after.toLocal();
    final candidates = <DateTime>[];
    if (repeat == 'daily' || repeat == 'weekly') {
      for (var offset = 0; offset <= 7; offset++) {
        candidates.add(DateTime(local.year, local.month, local.day + offset, hour!, minute!));
      }
    } else {
      final first = repeat == 'yearly' ? local.year : year;
      for (var y = first; y <= (repeat == 'yearly' ? first + 8 : first); y++) {
        final date = DateTime(y, month, day, hour!, minute!);
        if (date.month == month && date.day == day) candidates.add(date);
      }
    }
    return candidates.where((date) => date.isAfter(after) && occursOn(date)).firstOrNull;
  }

  CalendarReminder withEnabled(bool value) => CalendarReminder(id: id, title: title,
      year: year, month: month, day: day, yearly: yearly, hour: hour, minute: minute,
      recurrence: recurrence, weekdays: weekdays, enabled: value);

  DateTime? occurrenceTime(String occurrence) {
    final split = occurrence.lastIndexOf(':');
    if (!timed || split < 0 || occurrence.substring(0, split) != id) return null;
    final millis = int.tryParse(occurrence.substring(split + 1));
    if (millis == null || millis <= 0) return null;
    final local = DateTime.fromMillisecondsSinceEpoch(millis).toLocal();
    return occursOn(local) && local.hour == hour && local.minute == minute
        ? local : null;
  }

  Map<String, Object?> toJson() => {
        'id': id,
        'title': title,
        'year': year,
        'month': month,
        'day': day,
        'yearly': repeat == 'yearly',
        'repeat': repeat,
        'weekdays': weekdays,
        'enabled': enabled,
        if (timed) 'hour': hour,
        if (timed) 'minute': minute,
      };

  factory CalendarReminder.fromJson(Map<String, Object?> json) =>
      CalendarReminder(
        id: json['id']?.toString() ?? '',
        title: json['title']?.toString() ?? '',
        year: (json['year'] as num?)?.toInt() ?? 0,
        month: (json['month'] as num?)?.toInt() ?? 0,
        day: (json['day'] as num?)?.toInt() ?? 0,
        yearly: json['yearly'] == true,
        recurrence: const ['once', 'daily', 'weekly', 'yearly'].contains(json['repeat']) ? json['repeat'] as String : null,
        weekdays: (json['weekdays'] as List?)?.whereType<num>().map((d) => d.toInt()).where((d) => d >= 1 && d <= 7).toSet().toList() ?? const [],
        enabled: json['enabled'] != false,
        hour: (json['hour'] as num?)?.toInt(),
        minute: (json['minute'] as num?)?.toInt(),
      );
}

/// A failed alarm request can still have replaced the previous mirror.
/// Standby intentionally has no scheduled alarms.
class CalendarMirrorResult {
  const CalendarMirrorResult(this.active, this.replaced, this.scheduled);

  final bool active;
  final bool replaced;
  final bool? scheduled;
  bool get ok => replaced && (!active || scheduled == true);

  String get warning => !replaced
      ? 'alarm_mirror_unconfirmed'
      : scheduled == false ? 'alarm_schedule_unavailable' : '';
}

/// The SQLite setting is the backed-up source of truth. Android keeps an
/// independently restorable scheduling mirror for process death and reboot.
class CalendarReminderStore {
  CalendarReminderStore(this.db, {AndroidBridge? android})
      : android = android ?? AndroidBridge.instance;

  static const settingKey = 'calendar_reminders_v1';
  final AppDatabase db;
  final AndroidBridge android;

  Future<List<CalendarReminder>> load() async =>
      _decode(await db.getSetting(settingKey));

  static List<CalendarReminder> _decode(String? raw) {
    try {
      final decoded = jsonDecode(raw ?? '[]');
      if (decoded is! List) return const [];
      return decoded.whereType<Map>().map((item) => CalendarReminder.fromJson(
            Map<String, Object?>.from(item),
          )).where((item) => item.id.isNotEmpty && item.title.isNotEmpty &&
              item.month >= 1 && item.month <= 12 && item.day >= 1 &&
              item.day <= 31).toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  Future<bool> save(List<CalendarReminder> entries) async {
    await db.setSetting(settingKey, jsonEncode(entries.map((e) => e.toJson()).toList()));
    return sync();
  }

  Future<bool> sync() async => (await _sync())?.ok ?? false;

  /// Only the owner of a committed restore may update alarms while ordinary
  /// work remains blocked. Recovery replays the same operation after a crash.
  Future<CalendarMirrorResult?> syncAfterCommit(String id) => _sync(restore: id);

  Future<CalendarMirrorResult?> _sync({String? restore}) async {
    final sql = await db.database;
    Future<CalendarMirrorResult>? dispatched;
    await sql.transaction((txn) async {
      final rows = await txn.query(
        'settings',
        columns: const ['key', 'value'],
        where: 'key IN (?, ?, ?, ?, ?)',
        whereArgs: const [
          'snapshot_recovery_pending_v1', 'snapshot_restore_commit_v1',
          'runtime_state_epoch_v1', 'state_lineage_id', 'active_brain',
        ],
      );
      final state = {for (final item in rows) item['key']: item['value']};
      final pending = state['snapshot_recovery_pending_v1'] ?? '';
      final epoch = state['runtime_state_epoch_v1'] ?? '';
      if (restore == null) {
        if (pending != '') return;
      } else if (restore.isEmpty || pending != restore || epoch != restore ||
          state['snapshot_restore_commit_v1'] != restore) {
        return;
      }
      final active = state['active_brain'] != '0';
      // Never pair a delayed page load from the old database with a new
      // revision. Standby clears Android only, retaining the calendar in SQL.
      final entries = active
          ? _decode(await SqliteSettingsReader.read(txn, settingKey))
          : const <CalendarReminder>[];
      final revision = "${state['state_lineage_id'] ?? ''}:$epoch";
      // Enqueue before releasing the SQLite snapshot. Do not hold the DB
      // transaction while waiting for AlarmManager or a platform callback.
      dispatched = _replace(entries, revision, active);
    });
    return await dispatched;
  }

  Future<CalendarMirrorResult> _replace(
    List<CalendarReminder> entries, String revision, bool active,
  ) async {
    try {
      final success = await android.syncCalendarReminders(
        entries.map((entry) => entry.toJson()).toList(), revision: revision,
      );
      // Android commits the replacement before attempting to set any alarm.
      return CalendarMirrorResult(active, active || success, active ? success : null);
    } on MissingPluginException {
      return CalendarMirrorResult(active, false, null);
    } on PlatformException {
      return CalendarMirrorResult(active, false, null);
    }
  }

  Future<List<CalendarReminder>> today([DateTime? now]) async {
    final local = (now ?? DateTime.now()).toLocal();
    return (await load()).where((entry) => entry.occursOn(local)).toList();
  }
}
