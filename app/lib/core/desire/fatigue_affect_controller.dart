import '../mood/mood_store.dart';
import '../database/app_database.dart';
import 'fatigue_affect_policy.dart';

/// Persists only bounded sleep-debt telemetry. Emotion activation is derived
/// from existing evidence-grounded episodes and is never a second mood engine.
class FatigueAffectController {
  FatigueAffectController(this.db);

  static const debtKey = 'fatigue_sleep_debt_v1';
  static const updatedAtKey = 'fatigue_sleep_debt_updated_at_v1';
  static const lastExertionAtKey = 'fatigue_last_exertion_at_v1';
  static const lastExertionSourceKey = 'fatigue_last_exertion_source_v1';
  static const exertionCountKey = 'fatigue_exertion_count_v1';

  final AppDatabase db;

  Future<FatigueAffectSnapshot> snapshot({
    DateTime? now,
    double activityActivation = 0,
    bool persistRecovery = true,
  }) async {
    final instant = now ?? DateTime.now();
    final storedDebt = double.tryParse(await db.getSetting(debtKey) ?? '') ?? 0;
    final storedUpdatedAt = _date(await db.getSetting(updatedAtKey));
    final lastExertionAt = _date(await db.getSetting(lastExertionAtKey));
    final lastSource = await db.getSetting(lastExertionSourceKey) ?? '';
    final repaid = await _recoverQuietIntervals(
      debt: storedDebt,
      updatedAt: storedUpdatedAt ?? instant,
      now: instant,
      lastExertionAt: lastExertionAt,
    );
    if (persistRecovery &&
        ((repaid - storedDebt).abs() >= 0.0001 || storedUpdatedAt == null)) {
      await db.setSettingsAtomically({
        debtKey: repaid.toStringAsFixed(6),
        updatedAtKey: instant.millisecondsSinceEpoch.toString(),
      });
    }
    final episodes = await db.activeEmotionEpisodes(now: instant, limit: 6);
    return FatigueAffectPolicy.evaluate(
      episodes: await db.getSetting(MoodStore.enabledKey) == '0' ? episodes
          : episodes.where((e) => e.evidenceType == 'drive_snapshot'),
      now: instant,
      sleepDebt: repaid,
      updatedAt: storedUpdatedAt ?? instant,
      lastExertionAt: lastExertionAt,
      lastExertionSource: lastSource,
      activityActivation: activityActivation,
    );
  }

  Future<double> _recoverQuietIntervals({
    required double debt,
    required DateTime updatedAt,
    required DateTime now,
    required DateTime? lastExertionAt,
  }) async {
    if (debt <= 0 || !now.isAfter(updatedAt)) return debt;
    final latestHeaders = await db.recentMessageHeaders(limit: 1);
    final lastMessageAt =
        latestHeaders.isEmpty ? null : latestHeaders.last.createdAt;
    var wakefulAt = _latest(lastExertionAt, lastMessageAt);
    if (lastMessageAt != null && lastMessageAt.isAfter(updatedAt)) {
      // A first message after waking must end the overnight interval, not
      // discard it. Read a single predecessor and a bounded timestamp prefix
      // from the created_at index. Never infer quiet across omitted messages.
      final start = updatedAt.millisecondsSinceEpoch;
      final rows = await (await db.database).rawQuery('''
        SELECT MAX(created_at) AS created_at FROM messages WHERE created_at <= ?
        UNION ALL
        SELECT created_at FROM (
          SELECT created_at FROM messages
          WHERE created_at > ? AND created_at <= ?
          ORDER BY created_at LIMIT 128
        )
        ORDER BY created_at
      ''', [start, start, now.millisecondsSinceEpoch]);
      var previous = lastExertionAt;
      for (final row in rows) {
        final stamp = row['created_at'] as int?;
        if (stamp == null) continue;
        final at = DateTime.fromMillisecondsSinceEpoch(stamp);
        if (previous != null && !at.isAfter(previous)) continue;
        if (at.isAfter(updatedAt)) {
          debt = FatigueAffectPolicy.repaySleepDebt(
            sleepDebt: debt,
            updatedAt: updatedAt,
            now: at,
            lastWakefulAt: previous,
          );
          if (debt <= 0) return 0;
        }
        previous = at;
      }
      // A message may have been committed since the header read.
      wakefulAt = _latest(wakefulAt, previous);
    }
    return FatigueAffectPolicy.repaySleepDebt(
      sleepDebt: debt,
      updatedAt: updatedAt,
      now: now,
      lastWakefulAt: wakefulAt,
    );
  }

  Future<double> recordAutonomousExertion({
    required double bodyFatigue,
    required String source,
    DateTime? now,
    double weight = 1,
  }) async {
    final addition = FatigueAffectPolicy.exertionDebt(
      bodyFatigue: bodyFatigue,
      weight: weight,
    );
    if (addition <= 0) return 0;
    final instant = now ?? DateTime.now();
    final current = await snapshot(now: instant);
    final next = (current.sleepDebt + addition)
        .clamp(0.0, FatigueAffectPolicy.maxSleepDebt)
        .toDouble();
    final count = int.tryParse(await db.getSetting(exertionCountKey) ?? '') ?? 0;
    await db.setSettingsAtomically({
      debtKey: next.toStringAsFixed(6),
      updatedAtKey: instant.millisecondsSinceEpoch.toString(),
      lastExertionAtKey: instant.millisecondsSinceEpoch.toString(),
      lastExertionSourceKey: source,
      exertionCountKey: '${count + 1}',
    });
    return next;
  }

  static DateTime? _date(String? value) {
    final millis = int.tryParse(value ?? '');
    return millis == null || millis <= 0
        ? null
        : DateTime.fromMillisecondsSinceEpoch(millis);
  }

  static DateTime? _latest(DateTime? a, DateTime? b) {
    if (a == null) return b;
    if (b == null) return a;
    return a.isAfter(b) ? a : b;
  }
}
