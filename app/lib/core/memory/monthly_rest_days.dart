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

  String _monthSummary(String label) {
    final rest = days;
    final schedule = rest == null
        ? '用户尚未确认${label}排班，工作日和休息日都未知。'
        : rest.isEmpty
        ? '用户已确认${label}没有排定的休息日。'
        : '用户已确认${label}排班，休息日为 ${rest.join("、")} 日，其余日期按工作日理解。';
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
    final current = await read(db, today);
    final nextMonth = DateTime(today.year, today.month + 1);
    final next = await read(db, nextMonth);
    DateTime day(int offset) => DateTime(today.year, today.month, today.day + offset);
    MonthlyRestDays roster(DateTime d) => d.month == today.month ? current : next;
    String dated(String label, DateTime d) => roster(d)._datedStatus(label, d);

    final lines = <String>[
      '【用户手动登记的月度排班】${current._monthSummary("本月")}',
      next._monthSummary('下月'),
      '${dated("今天", day(0))}；${dated("明天", day(1))}；${dated("后天", day(2))}。',
    ];
    if (current.days != null) {
      for (var i = 1; i <= current.length - today.day + next.length; i++) {
        final candidate = day(i);
        final days = roster(candidate).days;
        if (days == null) break;
        if (!days.contains(candidate.day)) continue;
        if (!current.days!.contains(today.day)) {
          lines.add('${dated("休息前最后一个工作日是", day(i - 1))}。');
        }
        lines.add('${dated("下一休息日是", candidate)}。');
        break;
      }
    }
    lines.add('两个月以外排班未知。周六、周日也可能上班，不按星期推断双休或最后一个工作日。'
        '今天、明天按上面的自然日计算。凌晨尚未入睡时，睡醒后可能仍是今天。'
        '谈到具体日期，以用户针对那一天明确说过的临时调班或请假为先，其次按已确认的月表。'
        '以前的周末习惯只作背景；起床时间以用户另外说过的安排为准。仅在相关时参考。');
    return lines.join('\n');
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

  // Only the live calendar may expire settings. Prompt construction can be
  // replayed for another date and must not modify the actual schedule.
  static final _rosterKey = RegExp(r'^user_rest_days_v1_[0-9]{4}_([1-9]|1[0-2])$');

  static Set<String> _windowKeys(DateTime date) {
    final local = date.toLocal();
    return {
      MonthlyRestDays(local, null).key,
      MonthlyRestDays(DateTime(local.year, local.month + 1), null).key,
    };
  }

  static Future<void> retainWindow(AppDatabase db, DateTime Function() clock) async {
    final sql = await db.database;
    await sql.transaction((txn) async {
      final rows = await txn.query('settings', columns: ['key'],
          where: "key GLOB 'user_rest_days_v1_*'");
      final keep = _windowKeys(clock());
      for (final row in rows) {
        final key = row['key'] as String;
        if (_rosterKey.hasMatch(key) && !keep.contains(key)) {
          await txn.delete('settings', where: 'key = ?', whereArgs: [key]);
        }
      }
    });
  }

  Future<void> save(AppDatabase db, {DateTime Function()? clock}) async {
    if (days?.any((d) => d < 1 || d > length) == true) {
      throw ArgumentError('日期超出所选月份范围');
    }
    final value = days == null ? '' : jsonEncode(days);
    if (clock == null) return db.setSetting(key, value);
    // An editor waiting on the database lock may have crossed midnight.
    final committed = await db.setSettingsAtomically(
      {key: value},
      sourceGuard: (_) async => _windowKeys(clock()).contains(key),
    );
    if (!committed) throw StateError('该月已不在可编辑范围内');
  }
}
