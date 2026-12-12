import 'dart:async';
import '../database/app_database.dart';
import '../desire/daily_wake_store.dart';
import '../desire/desire_core_policy.dart';
import '../models/desire_state.dart';
import 'island_client.dart';
import 'island_service.dart';
import 'island_reports.dart';
import 'island_stories.dart';

/// The Android companion background engine owns the poll. Opening settings,
/// chat or the activity window never claims a second subscription.
class IslandBackground {
  static Future<void>? _pending;
  static Future<void> run(AppDatabase db) =>
      _pending ??= _run(db).whenComplete(() {
        _pending = null;
      });

  static Future<void> _run(AppDatabase db) async {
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

    // A wish check is local and never waits for /turns to return. In turn,
    // an agency request must not keep an urgent visit or game from arriving.
    Future<void> followWishes() async {
      Future<bool> stopped() async =>
          !service.receiver.canAsk || !await awake();
      while (true) {
        await Future<void>.delayed(const Duration(seconds: 15));
        try {
          if (!await stopped()) {
            await service.retryIslandWish(cancelled: stopped);
          }
        } catch (e) {
          await service.backgroundIssue('申请出发', e);
        }
      }
    }

    // Separate from the poll and outing loops. An unavailable model or a
    // slow social lookup must not delay a live game or an invitation.
    Future<void> errands() async {
      Future<bool> stopped() async =>
          !service.receiver.canAsk || !await awake();
      while (true) {
        await Future<void>.delayed(const Duration(seconds: 30));
        try {
          if (!await stopped()) {
            await service.followIslandErrands(cancelled: stopped);
          }
        } catch (e) {
          await service.backgroundIssue('岛上委托', e);
        }
      }
    }

    Future<void> handleTurns() async {
      while (true) {
        var delay = const Duration(seconds: 3);
        try {
          if (!await currentDevice(start: true)) {
            service.receiver.pause();
            delay = const Duration(seconds: 15);
          } else {
            delay = await service.pollOnce(
              awake: awake,
              suggestion: suggestion,
              continuous: true,
            );
          }
        } catch (e) {
          // Local storage errors are separate from a failed GET /turns.
          await service.backgroundIssue('回合接收器', e);
        }
        await Future<void>.delayed(delay);
      }
    }

    await Future.wait([
      readEvents(),
      handleTurns(),
      followWishes(),
      errands(),
      runIslandReports(db),
    ]);
  }
}
