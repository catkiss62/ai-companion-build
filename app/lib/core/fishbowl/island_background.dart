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
    final service = IslandService.instance;
    String? acceptedEpoch;
    Future<bool> currentDevice({bool start = false}) async {
      if (!await db.brainWorkAllowed()) return false;
      final epoch = await db.getSetting('runtime_state_epoch_v1') ?? '';
      if (start) {
        if (!await service.synchronizeLineage(epoch)) return false;
        acceptedEpoch = epoch;
      }
      return acceptedEpoch == epoch;
    }

    Future<bool> awake() async {
      if (!await currentDevice()) return false;
      final now = DateTime.now();
      final wake = await DailyWakeStore.read(await db.database, now);
      if (wake.beforeWake(now)) return false;
      final desire = await db.loadDesire();
      return (desire.drives[DriveKey.fatigue] ?? 0) <
          DesireCorePolicy.fatigueRestGate;
    }

    Future<String> suggestion() async {
      final desire = await db.loadDesire();
      // The chat agent owns wishes. Do not reconstruct an old wish from the
      // transcript after a cancellation, rebind or local snapshot restore.
      return (desire.drives[DriveKey.social] ?? 0) >
              (desire.drives[DriveKey.curiosity] ?? 0)
          ? '现在比较想和朋友聊聊。'
          : '现在比较想探索。';
    }

    Future<void> readEvents() async {
      final stories = IslandStories(db);
      while (true) {
        var wait = const Duration(minutes: 1);
        try {
          if (await db.brainWorkAllowed()) {
            wait = await IslandService.instance.syncEventsOnce();
            await stories.remember();
            await service.syncIslandPhotos();
          }
        } on IslandError catch (e) {
          wait = e.retryAfter ?? wait;
          await service.backgroundIssue('事件同步', e);
        } catch (e) {
          await service.backgroundIssue('事件同步', e);
        }
        await Future<void>.delayed(wait);
      }
    }

    Future<void> handleTurns() async {
      while (true) {
        Duration delay;
        try {
          if (!await currentDevice(start: true)) {
            await Future<void>.delayed(const Duration(seconds: 15));
            continue;
          }
          if (await awake()) {
            try {
              await service.retryIslandWish(
                cancelled: () async => !await currentDevice(),
              );
            } catch (e) {
              await service.backgroundIssue('申请出发', e);
            }
          }
          delay = await service.pollOnce(awake: awake, suggestion: suggestion);
          backoff = const Duration(seconds: 3);
        } catch (e) {
          await service.backgroundIssue('岛上回合', e);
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
