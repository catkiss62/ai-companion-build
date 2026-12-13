import 'dart:async';
import '../database/app_database.dart';
import 'island_rest.dart';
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
    Future<bool> currentDevice({
      bool start = false,
      bool syncOnly = false,
    }) async {
      if (!await db.brainWorkAllowed()) return false;
      final epoch = await db.getSetting('runtime_state_epoch_v1') ?? '';
      // Local memory repair also runs for sync-only accounts. Establish the
      // restore boundary without enabling any autonomous receiver work.
      if (syncOnly && acceptedEpoch != epoch) {
        await service.synchronizeLineage(epoch);
        return await db.brainWorkAllowed() &&
            (await db.getSetting('runtime_state_epoch_v1') ?? '') == epoch;
      }
      if (start) {
        if (!await service.synchronizeLineage(epoch)) return false;
        acceptedEpoch = epoch;
      }
      return acceptedEpoch == epoch;
    }

    Future<bool> awake() async {
      if (!await currentDevice()) return false;
      return !await islandNeedsRest(db, DateTime.now());
    }

    // Only the turn receiver may borrow a scheduled window. In particular
    // next-morning errands keep their ordinary wake/fatigue checks.
    Future<bool> receiverAwake() async {
      if (!await currentDevice()) return false;
      final b = await service.readActiveSession();
      if (b != null) return !b.paused;
      return !await islandNeedsRest(db, DateTime.now());
    }

    Future<void> checkSchedulePause() async {
      while (true) {
        var delay = const Duration(seconds: 60);
        try {
          if (await currentDevice()) await service.checkActivityPause();
        } on IslandError catch (e) {
          if (e.retryAfter != null && e.retryAfter! > delay) {
            delay = e.retryAfter!;
          }
        } catch (_) {}
        await Future<void>.delayed(delay);
      }
    }

    Future<void> schedule() async {
      while (true) {
        try {
          if (await currentDevice()) {
            await service.tickIslandSession(online: service.receiver.online);
          }
        } catch (e) {
          await service.backgroundIssue('限时活动', e);
        }
        await Future<void>.delayed(const Duration(seconds: 5));
      }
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

    Future<void> rememberEvents() async {
      final stories = IslandStories(db);
      while (true) {
        try {
          if (await currentDevice(syncOnly: true)) await stories.remember();
        } catch (e) {
          await service.backgroundIssue('岛上记忆', e);
        }
        await Future<void>.delayed(const Duration(seconds: 15));
      }
    }

    // A committed restore can leave pending originals even while /events
    // is unavailable. The album has its own durable queue and cooldown.
    Future<void> syncPhotos() async {
      while (true) {
        try {
          if (await db.brainWorkAllowed()) {
            // Share a single minute tick. Each endpoint keeps its own durable
            // deadline, so a long wait on one never suspends the other.
            await Future.wait([
              service.syncReceiptsOnce().catchError(
                (Object e) => service.backgroundIssue('回执核对', e),
              ),
              service.syncIslandPhotos().catchError(
                (Object e) => service.backgroundIssue('照片同步', e),
              ),
            ]);
          }
        } catch (e) {
          await service.backgroundIssue('活动核对', e);
        }
        await Future<void>.delayed(const Duration(minutes: 1));
      }
    }

    Future<void> readEvents() async {
      while (true) {
        var wait = const Duration(minutes: 1);
        try {
          if (await db.brainWorkAllowed()) {
            wait = await service.syncEventsOnce(alsoReceipts: false);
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
      while (true) {
        await Future<void>.delayed(const Duration(seconds: 5));
        try {
          if (!await service.receiverCanAsk() || !await currentDevice()) {
            continue;
          }
          final session = await service.tickIslandSession(
            online: service.receiver.online,
          );
          // retryIslandWish rechecks the exact session, pause and receiver
          // lease at each step. Only a live timed window may borrow sleep.
          await service.retryIslandWish(
            cancelled: () async =>
                !service.receiver.canAsk ||
                !(session == null ? await awake() : await currentDevice()),
            sessionRef: session?.ref,
          );
        } catch (e) {
          await service.backgroundIssue('申请出发', e);
        }
      }
    }

    // Separate from the poll and outing loops. An unavailable model or a
    // slow social lookup must not delay a live game or an invitation.
    Future<void> errands() async {
      Future<bool> stopped() async =>
          !await service.receiverCanAsk() || !await awake();
      while (true) {
        await Future<void>.delayed(const Duration(seconds: 30));
        try {
          if (!await stopped()) {
            await service.followIslandErrands(
              cancelled: stopped,
              chatBusy: () async =>
                  (await db.localLeaseDiagnostic('chat_turn_lease'))['held'] == true,
            );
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
              awake: receiverAwake,
              allowStartup: () async =>
                  await service.readActiveSession() == null,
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
      checkSchedulePause(),
      schedule(),
      readEvents(),
      rememberEvents(),
      syncPhotos(),
      handleTurns(),
      followWishes(),
      errands(),
      runIslandReports(db),
    ]);
  }
}
