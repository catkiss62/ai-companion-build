import 'dart:convert';

import '../database/app_database.dart';

class MonthlyRestDays {
  MonthlyRestDays(DateTime date, Iterable<int>? selected)
    : month = DateTime(date.toLocal().year, date.toLocal().month),
      days = selected == null
          ? null
          : List.unmodifiable(selected.toSet().toList()..sort());

  final DateTime month;

  /// Null means the user has not confirmed the month's roster.
  final List<int>? days;
  int get length => DateTime(month.year, month.month + 1, 0).day;
  String get monthLabel => '${month.year}年${month.month}月';
  String get key => 'user_rest_days_v1_${month.year}_${month.month}';

  String get _monthSummary {
    final rest = days;
    final schedule = rest == null
        ? '用户尚未确认本月排班；工作日和休息日都未知，星期几不能确定用户是否休息。'
        : rest.isEmpty
        ? '用户已确认本月没有排定的休息日。'
        : '用户已确认本月排班，休息日为 ${rest.join("、")} 日，其余日期按工作日理解。';
    return '$monthLabel：$schedule';
  }

  static const _enabledKey = 'user_rest_days_enabled_v1';
  static Future<bool> enabled(AppDatabase db) async =>
      await db.getSetting(_enabledKey) != '0';

  static Future<void> setEnabled(AppDatabase db, bool value) =>
      db.setSetting(_enabledKey, value ? '1' : '0');

  String _datedStatus(String label, DateTime local) {
    final month = local.month.toString().padLeft(2, '0');
    final day = local.day.toString().padLeft(2, '0');
    final weekday = '一二三四五六日'[local.weekday - 1];
    final status = switch (days?.contains(local.day)) {
      true => '休息日',
      false => '工作日',
      null => '排班未确认',
    };
    return '$label ${local.year}-$month-$day（周$weekday）：$status';
  }

  static Future<String?> forPrompt(AppDatabase db, DateTime date) async {
    if (!await enabled(db)) return null;
    final today = date.toLocal();
    // Construct the next calendar date even across a clock change or New Year.
    final tomorrow = DateTime(today.year, today.month, today.day + 1);
    final currentMonth = await read(db, today);
    final nextDayRoster = tomorrow.month == today.month
        ? currentMonth
        : await read(db, tomorrow);
    return '【用户手动登记的月度排班】${currentMonth._monthSummary}\n'
        '${currentMonth._datedStatus("今天", today)}；'
        '${nextDayRoster._datedStatus("明天", tomorrow)}。\n'
        '谈到具体日期，以用户针对那一天明确说过的临时调班或请假为先，其次按已确认的月表。'
        '以前的周末习惯只作背景；起床时间以用户另外说过的安排为准。仅在相关时参考。';
  }

  static Future<MonthlyRestDays> read(AppDatabase db, DateTime date) async {
    final unknown = MonthlyRestDays(date, null);
    final raw = await db.getSetting(unknown.key);
    if (raw == null || raw.isEmpty) return unknown;
    try {
      final list = jsonDecode(raw);
      if (list is List &&
          list.every((v) => v is int && v >= 1 && v <= unknown.length)) {
        return MonthlyRestDays(date, list.cast<int>());
      }
    } on FormatException {
      /* Unreadable data cannot establish a work schedule. */
    }
    return unknown;
  }

  Future<void> save(AppDatabase db) {
    if (days?.any((d) => d < 1 || d > length) == true) {
      throw ArgumentError('日期超出本月范围');
    }
    return db.setSetting(key, days == null ? '' : jsonEncode(days));
  }
}
