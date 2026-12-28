import 'dart:convert';

import '../database/app_database.dart';
import '../database/turn_context_source.dart';
import '../models/daily_continuity.dart';
import '../models/unfinished_thread.dart';
import '../relationship/relationship_presentation.dart';

class DailyContinuityRunResult {
  const DailyContinuityRunResult({
    required this.changedDays,
    required this.finalizedDays,
  });

  final int changedDays;
  final int finalizedDays;
}

/// Deterministic, local-only bridge between day-sized slices of real history.
///
/// It deliberately does not call a model. AI Self reflection remains private
/// and independent; this record only compresses factual local sources that are
/// already durable elsewhere. One UNIQUE local_day row makes retries exactly
/// once from the user's perspective.
class DailyContinuityEngine {
  DailyContinuityEngine(this.db);

  final AppDatabase db;

  static const _leaseKey = 'daily_continuity_lease_until';

  Future<DailyContinuityRunResult> maybeRefresh({
    DateTime? now,
    bool force = false,
  }) async {
    if ((await db.getSetting('daily_continuity_enabled')) == '0') {
      return const DailyContinuityRunResult(changedDays: 0, finalizedDays: 0);
    }
    if (!await db.brainWorkAllowed()) {
      return const DailyContinuityRunResult(changedDays: 0, finalizedDays: 0);
    }

    final current = (now ?? DateTime.now()).toLocal();
    final lastRaw = int.tryParse(
          await db.getSetting('last_daily_continuity_refresh_at') ?? '',
        ) ??
        0;
    if (!force && lastRaw > 0) {
      final last = DateTime.fromMillisecondsSinceEpoch(lastRaw);
      if (current.difference(last) < const Duration(minutes: 24)) {
        return const DailyContinuityRunResult(changedDays: 0, finalizedDays: 0);
      }
    }

    final acquired = await db.tryAcquireLocalLease(
      _leaseKey,
      holdFor: const Duration(minutes: 4),
    );
    if (!acquired) {
      return const DailyContinuityRunResult(changedDays: 0, finalizedDays: 0);
    }

    var changed = 0;
    var finalized = 0;
    try {
      if (!await _stillOwn()) {
        return const DailyContinuityRunResult(changedDays: 0, finalizedDays: 0);
      }
      final today = DateTime(current.year, current.month, current.day);
      final yesterday = DateTime(today.year, today.month, today.day - 1);

      final yesterdayResult = await _refreshDay(
        yesterday,
        finalized: true,
        now: current,
      );
      if (yesterdayResult.changed) changed += 1;
      if (yesterdayResult.finalizedNow) finalized += 1;

      if (!await _stillOwn()) {
        return DailyContinuityRunResult(
          changedDays: changed,
          finalizedDays: finalized,
        );
      }
      final todayResult = await _refreshDay(
        today,
        finalized: false,
        now: current,
      );
      if (todayResult.changed) changed += 1;

      // Skipping an entire day can strand a provisional snapshot forever.
      // Seal at most one recent gap locally; this never runs the diary model.
      final gap = await _unfinishedDay(yesterday);
      if (gap != null && await _stillOwn()) {
        final sealed = await _refreshDay(gap, finalized: true, now: current);
        if (sealed.changed) changed += 1;
        if (sealed.finalizedNow) finalized += 1;
      }

      if (await _stillOwn()) {
        await db.setSetting(
          'last_daily_continuity_refresh_at',
          current.millisecondsSinceEpoch.toString(),
        );
        await db.setSetting('last_daily_continuity_error', '');
      }
      return DailyContinuityRunResult(
        changedDays: changed,
        finalizedDays: finalized,
      );
    } catch (error) {
      if (await _stillOwn()) {
        final text = error.toString();
        await db.setSetting(
          'last_daily_continuity_error',
          text.length <= 320 ? text : text.substring(0, 320),
        );
      }
      rethrow;
    } finally {
      await db.releaseLocalLease(_leaseKey);
    }
  }

  // A follow-up timer can touch updated_at without any new conversation.
  // Prefer dated evidence over activity metadata. Older, source-less rows
  // can contribute on the day they were created, never on a later touch.
  Future<List<UnfinishedThread>> _datedThreads(
    DateTime start, DateTime end,
  ) async {
    final sql = await db.database;
    final from = start.millisecondsSinceEpoch, until = end.millisecondsSinceEpoch;
    final rows = await sql.rawQuery('''
      SELECT t.* FROM unfinished_threads t
      WHERE t.status = 'active' AND ${TurnContextSource.threadWhere('t')} AND t.created_at < ?
        AND t.updated_at >= ? AND t.updated_at < ?
        AND (t.created_at >= ? OR EXISTS (
          SELECT 1 FROM messages m
          WHERE m.id IN (t.source_message_id, t.proactive_outcome_message_id)
            AND m.created_at >= ? AND m.created_at < ?
        ))
      ORDER BY t.importance DESC, t.updated_at DESC, t.id ASC LIMIT 1
    ''', [until, from, until, from, from, until]);
    return rows.map(UnfinishedThread.fromDb).toList();
  }

  Future<_DayRefreshResult> _refreshDay(
    DateTime dayStart, {
    required bool finalized,
    required DateTime now,
  }) async {
    final dayEnd = DateTime(dayStart.year, dayStart.month, dayStart.day + 1);
    final existing = await db.dailyContinuityForDay(_dayKey(dayStart));
    if (existing?.isFinalized == true) {
      return const _DayRefreshResult(changed: false, finalizedNow: false);
    }

    final events = await db.relationshipEventsBetween(
      dayStart,
      dayEnd,
      limit: 24,
    );
    final moments = RelationshipPresentation.sharedMoments(events, limit: 2)
        .map(
          (e) => DailyContinuityMoment(
            id: e.id,
            label: e.label,
            summary: e.summary,
            createdAt: e.createdAt,
          ),
        )
        .toList(growable: false);

    // The database applies the evidence window before ranking and projects
    // the source timestamp for chat thoughts, not a later maintenance tick.
    final dayCares = RelationshipPresentation.currentCares(
      await db.currentThoughtsForPresentation(limit: 40, start: dayStart, end: dayEnd),
      limit: 2,
    );

    // The card and diary use the same day-bounded selection. Rank only
    // after filtering, so old high-importance promises cannot crowd it out.
    final carriedThreads = [
      for (final thread in await _datedThreads(dayStart, dayEnd))
        DailyContinuityThread(
          id: thread.id,
          title: thread.title,
          detail: DailyContinuityRecord.compact(thread.detail, 220),
          topicKey: thread.topicKey,
          updatedOnDay: true,
        ),
    ];
    final storedThreads = [for (final thread in carriedThreads) thread.toJson()];
    final careTopic = carriedThreads.firstOrNull?.topicKey.trim().toLowerCase() ?? '';
    final cares = dayCares
        .where(
          (care) => careTopic.isEmpty ||
              care.topicKey.trim().toLowerCase() != careTopic,
        )
        .take(1)
        .map(
          (care) => DailyContinuityCare(
            id: care.id,
            label: care.label,
            text: DailyContinuityRecord.compact(care.text, 240),
            updatedAt: care.updatedAt,
            topicKey: care.topicKey,
          ),
        )
        .toList(growable: false);

    final awareness = await db.awarenessObservationsBetween(
      dayStart,
      dayEnd,
      limit: 12,
      minConfidence: 0.62,
    );
    final awarenessSummaries = <String>[];
    final awarenessSeen = <String>{};
    for (final observation in awareness) {
      final key = observation.kind.trim().toLowerCase();
      if (!awarenessSeen.add(key)) continue;
      final summary = observation.summary.trim();
      if (summary.isEmpty) continue;
      awarenessSummaries.add(DailyContinuityRecord.compact(summary, 160));
      if (awarenessSummaries.length >= 2) break;
    }

    final messageCount = await db.messageCountBetween(dayStart, dayEnd);
    final quietDay = moments.isEmpty && carriedThreads.isEmpty && cares.isEmpty;
    final payload = <String, Object?>{
      'day': _dayKey(dayStart),
      'moments': moments.map((e) => e.toJson()).toList(),
      'threads': storedThreads,
      'cares': cares.map((e) => e.toJson()).toList(),
      'awareness': awarenessSummaries,
      'message_count': messageCount,
      'relationship_event_count': events.length,
      'quiet_day': quietDay,
    };
    final fingerprint = _fingerprint(payload);

    if (!await _stillOwn()) {
      return const _DayRefreshResult(changed: false, finalizedNow: false);
    }
    final saved = await db.upsertDailyContinuityIfBrainOwned(
      localDay: _dayKey(dayStart),
      windowStart: dayStart,
      windowEnd: dayEnd,
      sharedMomentsJson: jsonEncode(moments.map((e) => e.toJson()).toList()),
      carriedThreadsJson: jsonEncode(storedThreads),
      caresJson: jsonEncode(cares.map((e) => e.toJson()).toList()),
      awarenessJson: jsonEncode(awarenessSummaries),
      messageCount: messageCount,
      relationshipEventCount: events.length,
      quietDay: quietDay,
      sourceFingerprint: fingerprint,
      finalizedAt: finalized ? now : null,
    );
    return _DayRefreshResult(
      changed: saved.changed,
      finalizedNow: saved.finalizedNow,
    );
  }

  Future<DateTime?> _unfinishedDay(DateTime yesterday) async {
    if (await db.getSetting('simulated_phone_enabled') == '0') return null;
    final since = int.tryParse(await db.getSetting('simulated_phone_switch_changed_at') ?? '') ?? 0;
    // Calendar boundaries are computed in Dart, including DST. The indexed
    // EXISTS covers a missed first snapshot without scanning old messages.
    final bounds = <Object>[];
    for (var i = 1; i <= 13; i++) {
      final start = DateTime(yesterday.year, yesterday.month, yesterday.day - i);
      if (start.millisecondsSinceEpoch < since) break;
      final end = DateTime(start.year, start.month, start.day + 1);
      bounds.addAll([_dayKey(start), start.millisecondsSinceEpoch, end.millisecondsSinceEpoch]);
    }
    if (bounds.isEmpty) return null;
    final slots = List.filled(bounds.length ~/ 3, '(?,?,?)').join(',');
    final rows = await (await db.database).rawQuery('''
      WITH days(day,lo,hi) AS (VALUES $slots)
      SELECT d.day FROM days d LEFT JOIN daily_continuity c ON c.local_day=d.day
      WHERE c.finalized_at IS NULL AND (c.id IS NOT NULL OR EXISTS (
        SELECT 1 FROM messages WHERE created_at>=d.lo AND created_at<d.hi AND role='user'))
      ORDER BY d.day DESC LIMIT 1
    ''', bounds);
    return rows.isEmpty ? null : DateTime.parse(rows.single['day'] as String);
  }

  Future<bool> _stillOwn() async {
    if (!await db.brainWorkAllowed()) return false;
    return db.renewLocalLease(
      _leaseKey,
      holdFor: const Duration(minutes: 4),
    );
  }

  String _dayKey(DateTime local) {
    final month = local.month.toString().padLeft(2, '0');
    final day = local.day.toString().padLeft(2, '0');
    return '${local.year}-$month-$day';
  }

  String _fingerprint(Object payload) {
    final bytes = utf8.encode(jsonEncode(payload));
    var hash = 0xcbf29ce484222325;
    const prime = 0x100000001b3;
    const mask = 0xffffffffffffffff;
    for (final byte in bytes) {
      hash ^= byte;
      hash = (hash * prime) & mask;
    }
    return hash.toRadixString(16).padLeft(16, '0');
  }
}

class _DayRefreshResult {
  const _DayRefreshResult({required this.changed, required this.finalizedNow});
  final bool changed;
  final bool finalizedNow;
}
