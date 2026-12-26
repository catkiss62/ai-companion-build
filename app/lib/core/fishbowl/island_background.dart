import 'dart:async';

import '../database/app_database.dart';
import 'island_client.dart';
import 'island_reports.dart';
import 'island_rest.dart';
import 'island_service.dart';

/// Only the background engine elects the official runner. Foreground chat
/// may use the same host without starting, pausing or replacing its loops.
class IslandBackground {
  static Future<void>? _pending;
  static Future<void> run(AppDatabase db) =>
      _pending ??= _run(db).whenComplete(() => _pending = null);

  static Future<void> _run(AppDatabase db) async {
    final service = IslandService.instance;
    Future<bool> Function()? currentGuard;

    Future<String> lineage() async =>
        await db.getSetting('runtime_state_epoch_v1') ?? '';

    Future<void> stop() async {
      currentGuard = null;
      await service.releaseDshLease();
    }

    Future<void> reconcile() async {
      if (!await db.brainWorkAllowed()) return stop();
      final epoch = await lineage();
      // Invalidate pre-restore work before enabling any callbacks. This
      // boundary applies to sync-only accounts as well as autonomous ones.
      final profile = await service.backgroundProfile(lineage: epoch);
      if (profile == null) return stop();
      final nonce = profile['binding'] as String;
      final automatic = profile['autonomous'] == true;
      final window = automatic
          ? await service.islandSession(nonce, activeOnly: true)
          : null;
      final resting = automatic && await islandNeedsRest(db, service.clock());
      final mode = IslandReceiver.selectMode(
        profile,
        resting: resting,
        timed: window != null && !window.paused,
      );
      if (mode == null ||
          !await db.brainWorkAllowed() ||
          await lineage() != epoch) {
        return stop();
      }
      final lost = await service.acquireDshLease(
        nonce,
        profile['epoch'] as int,
        mode,
      );
      if (lost == null) {
        // Another engine owns the service. Do not reset its private process.
        currentGuard = null;
        return;
      }
      Future<bool> cancelled() async =>
          await lost() ||
          !await db.brainWorkAllowed() ||
          await lineage() != epoch;
      currentGuard = cancelled;
      if (automatic) {
        await service.tickIslandSession(online: service.dshOnline);
      }
      await service.dshBackground(
        nonce,
        mode,
        heartbeat: (epoch: profile['epoch'] as int, resting: resting, session: window?.ref),
        cancelled: () async =>
            await cancelled() ||
            (mode == 'active' &&
                resting &&
                !await service.sessionActive(ref: window?.ref)),
      );
    }

    // Local tasks must not hold up the next lease heartbeat, and a blocked
    // model must never delay changing modes, closing, or receiving a turn.
    Future<void> repeat(
      String label,
      int seconds,
      Future<void> Function() task, {
      bool heartbeat = false,
    }) async {
      if (!heartbeat) await Future<void>.delayed(Duration(seconds: seconds));
      while (true) {
        var wait = Duration(seconds: seconds);
        try {
          final guard = currentGuard;
          if (heartbeat || guard != null && !await guard()) await task();
        } catch (e) {
          if (e is IslandError &&
              e.retryAfter != null &&
              e.retryAfter! > wait) {
            wait = e.retryAfter!;
          }
          await service.backgroundIssue(label, e);
        }
        await Future<void>.delayed(wait);
      }
    }

    Future<void> timedSession() async {
      final guard = currentGuard;
      if (guard == null || !service.dshOnline) return;
      final active = await service.readActiveSession();
      if (active == null || active.paused) return;
      await service.startDshSession(
        sessionRef: active.ref,
        cancelled: () async =>
            !service.dshOnline ||
            await guard() ||
            !await service.sessionActive(ref: active.ref),
      );
    }

    Future<void> errands() async {
      final guard = currentGuard;
      if (guard == null) return;
      // An owner-scheduled delivery may also run under the sync-only
      // lease. It never starts autonomous polling or borrowing sleep.
      Future<bool> cancelled() async =>
          await guard() || await islandNeedsRest(db, service.clock());
      if (await cancelled()) return;
      await service.followIslandErrands(
        cancelled: cancelled,
        chatBusy: () async =>
            (await db.localLeaseDiagnostic('chat_turn_lease'))['held'] == true,
      );
    }

    DateTime? nextHistoryCheck;
    await Future.wait([
      repeat('岛上连接', 5, reconcile, heartbeat: true),
      repeat('限时活动', 5, timedSession),
      repeat('岛上委托', 30, errands),
      repeat('岛上约见', 30, () async {
        final guard = currentGuard;
        if (guard == null || !service.dshOnline) return;
        await service.checkAppointments(
          cancelled: guard,
          chatBusy: () async =>
              (await db.localLeaseDiagnostic('chat_turn_lease'))['held'] ==
              true,
        );
      }),
      repeat('官网暂停状态', 60, service.checkActivityPause),
      repeat('回执核对', 60, service.syncReceiptsOnce),
      repeat('本机岛上记录维护', 60, () async {
        final guard = currentGuard;
        final now = service.clock();
        if (guard == null || db.isSimulation ||
            (nextHistoryCheck != null && now.isBefore(nextHistoryCheck!)) ||
            await db.getSetting('long_running_maintenance_enabled') == '0') return;
        nextHistoryCheck = now.add(const Duration(hours: 1));
        await service.maintainIslandHistory(await lineage(), guard);
      }),
      repeat('钱包核对', 30, () async {
        final guard = currentGuard;
        if (guard != null) await service.syncIslandWallet(cancelled: guard);
      }),
      repeat('照片同步', 60, service.syncIslandPhotos),
      runIslandReports(db),
    ]);
  }
}
