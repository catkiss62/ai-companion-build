import 'dart:async';
import '../database/app_database.dart';
import '../desire/daily_wake_store.dart';
import '../desire/desire_core_policy.dart';
import '../models/desire_state.dart';
import 'island_client.dart';
import 'island_service.dart';
import 'island_stories.dart';

/// The Android companion background engine owns the poll. Opening settings,
/// chat or the activity window never claims a second subscription.
class IslandBackground {
  static Future<void> run(AppDatabase db) async {
    Duration backoff = const Duration(seconds: 3);
    Future<bool> awake() async {
      if (!await db.brainWorkAllowed()) return false;
      final now = DateTime.now();
      final wake = await DailyWakeStore.read(await db.database, now);
      if (wake.beforeWake(now)) return false;
      final desire = await db.loadDesire();
      return (desire.drives[DriveKey.fatigue] ?? 0) <
          DesireCorePolicy.fatigueRestGate;
    }

    Future<String> suggestion() async {
      final now = DateTime.now();
      final since = await db.conversationContextResetAt();
      final recent = await db.recentMessagesForPrompt(limit: 12);
      final hints = recent.where(
        (m) =>
            m.isUser &&
            (since == null || !m.createdAt.isBefore(since)) &&
            !m.createdAt.isAfter(now) &&
            now.difference(m.createdAt) < const Duration(hours: 24) &&
            RegExp('鱼缸岛|鲸鱼岛|岛上|岛内').hasMatch(m.content) &&
            RegExp('下次|想去|可以去|不想去|别去|试试|有空|建议').hasMatch(m.content),
      );
      final desire = await db.loadDesire();
      final preference =
          (desire.drives[DriveKey.social] ?? 0) >
              (desire.drives[DriveKey.curiosity] ?? 0)
          ? '现在比较想和朋友聊聊。'
          : '现在比较想探索。';
      if (hints.isEmpty) return preference;
      final wording = hints.last.content;
      const interests = [
        '剧本杀',
        '海龟汤',
        '狼人',
        '棋牌',
        '机甲',
        '书店',
        '咖啡',
        '照相馆',
        '画廊',
        '镜湖',
        '打工',
        '散步',
        '朋友',
      ];
      final items = interests.where(wording.contains).join('、');
      if (items.isEmpty) return preference;
      final avoid = RegExp('别去|不要去|别再|少去|别老|不想去|少玩').hasMatch(wording);
      return '$preference 最近他提到${avoid ? '少考虑' : '可以考虑'} $items。';
    }

    Future<void> readEvents() async {
      final stories = IslandStories(db);
      while (true) {
        var wait = const Duration(minutes: 1);
        try {
          if (await db.brainWorkAllowed()) {
            wait = await IslandService.instance.syncEventsOnce();
            await stories.remember();
          }
        } on IslandError catch (e) {
          wait = e.retryAfter ?? wait;
        } catch (_) {
          /* Retry this independent reader on the next tick. */
        }
        await Future<void>.delayed(wait);
      }
    }

    Future<void> handleTurns() async {
      while (true) {
        Duration delay;
        try {
          delay = await IslandService.instance.pollOnce(
            awake: awake,
            suggestion: suggestion,
          );
          backoff = const Duration(seconds: 3);
        } catch (e) {
          delay = e is IslandError && e.retryAfter != null
              ? e.retryAfter!
              : backoff;
          backoff = Duration(
            seconds: (delay.inSeconds * 2).clamp(3, 120).toInt(),
          );
        }
        await Future<void>.delayed(delay);
      }
    }

    await Future.wait([readEvents(), handleTurns()]);
  }
}
