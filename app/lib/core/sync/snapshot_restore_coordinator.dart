import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';

import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';
import '../fishbowl/island_service.dart';
import '../fishbowl/island_stories.dart';
import '../phone/calendar_reminder_store.dart';
import '../storage/portable_companion_storage.dart';
import '../storage/snapshot_directory_swap.dart';
import '../storage/snapshot_restore_journal.dart';
import '../storage/snapshot_song_install.dart';
import '../storage/shared_media_lock.dart';

class SnapshotInstallPlan {
  SnapshotInstallPlan(this.directories, {this.portable, this.songs});
  final SnapshotSongInstall? songs;
  final List<PreparedDirectorySwap> directories;
  final PreparedPortableState? portable;
  Iterable<PreparedDirectorySwap> get allDirectories sync* {
    yield* directories;
    final models = portable?.live2d;
    if (models != null) yield models;
    if (portable != null) yield* portable!.stickerPacks;
  }

  Future<void> activate({Future<void> Function(String)? onStage}) async {
    for (final directory in directories) {
      await directory.activate();
    }
    if (portable != null) await onStage?.call('preferences');
    await portable?.activate(onStage: onStage);
    await songs?.activate();
  }

  Future<void> rollback() async {
    Object? failure;
    try { await portable?.rollback(); } catch (error) { failure = error; }
    for (final directory in directories.reversed) {
      try { await directory.rollback(); } catch (error) { failure ??= error; }
    }
    if (failure != null) throw failure;
  }

  Future<void> commit() async {
    await portable?.commit();
    for (final directory in directories) {
      await directory.commit();
    }
  }
}

class SnapshotCommitOutcome {
  const SnapshotCommitOutcome({this.warning = '', this.recoveryPending = false});
  final String warning;
  final bool recoveryPending;
}

class SnapshotRecoveryRequired implements Exception {
  const SnapshotRecoveryRequired();
  @override
  String toString() => '恢复尚未完整结束，已保留恢复日志并暂停后台写入。请重新打开应用完成恢复。';
}

/// A single durable decision joins file renames, native/secure preferences and
/// SQLite. The commit marker is written IN the import transaction. Recovery is
/// serialized across Flutter engines with the existing process-aware DB lease.
class SnapshotRestoreCoordinator {
  SnapshotRestoreCoordinator(this.db, this.portableStorage, {this.journal,
    CalendarReminderStore? reminders,
  }) : _reminders = reminders ?? (Platform.isAndroid ? CalendarReminderStore(db) : null);
  final AppDatabase db;
  final PortableCompanionStorage portableStorage;
  final CalendarReminderStore? _reminders;
  SnapshotRestoreJournal? journal;
  static const leaseKey = 'snapshot_restore_lease_v1';
  static const pendingKey = 'snapshot_recovery_pending_v1';
  static const commitKey = 'snapshot_restore_commit_v1';

  // The active UI can survive a restore in the same engine. Cold starts and
  // other engines load their settings independently. Never replay old events.
  static final _restored = StreamController<AppDatabase>.broadcast();
  static Stream<void> committedRestoresFor(AppDatabase target) =>
      _restored.stream.where((db) => identical(db, target)).map<void>((_) {});

  Future<SnapshotRestoreJournal> _journal() async => journal ??=
      SnapshotRestoreJournal(await getApplicationSupportDirectory());

  Future<void> ensureRecovered({
    void Function()? onMediaAcquired,
    Duration? retryLimit,
  }) async {
    final elapsed = retryLimit == null ? null : (Stopwatch()..start());
    var report = onMediaAcquired;
    while (!await recoverIfPending(onMediaAcquired: report)) {
      // Only bound retries BETWEEN attempts. Never time out an active swap or
      // abandon SharedMediaLock.run before its finally has released the lease.
      if (retryLimit != null && elapsed!.elapsed >= retryLimit) {
        throw TimeoutException('等待其他恢复任务完成超时', retryLimit);
      }
      report = null; // A lease retry is not progress.
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }

  static Future<void> resumeLocalQq(AppDatabase db) async {
    try {
      await const MethodChannel('ai_companion/qq_private_control')
          .invokeMethod<void>('finishSnapshotRestore', {'workAllowed': await db.brainWorkAllowed()});
    } on MissingPluginException {
      // A headless engine can finish file recovery; the next UI entry resumes QQ.
    } on PlatformException {
      // Native retains the local preference and retries on visible entry.
    }
  }

  Future<bool> recoverIfPending({void Function()? onMediaAcquired}) =>
      SharedMediaLock.run(() {
        onMediaAcquired?.call();
        return _recoverIfPending();
      }, db: db, allowLegacyRecovery: true);

  Future<bool> _recoverIfPending() async {
    final log = await _journal();
    if (await log.read() == null) {
      if ((await db.getSetting(pendingKey) ?? '').isNotEmpty) {
        throw const SnapshotRecoveryRequired();
      }
      // The media lock excludes journal creation/prepare in another engine.
      // Recover only proven old-process owners, including imports and
      // exports known not to have been delivered. Never guess delivery.
      await log.cleanAbandonedMediaStages();
      await db.recoverAbandonedBackupFreeze();
      await resumeLocalQq(db);
      return true;
    }
    if (!await db.tryAcquireLocalLease(leaseKey,
        holdFor: const Duration(minutes: 30))) return false;
    try {
      await _recoverLocked(log);
      return true;
    } finally {
      await db.releaseLocalLease(leaseKey);
    }
  }

  Future<void> _recoverLocked(SnapshotRestoreJournal log) async {
    final record = await log.read();
    if (record == null) return;
    final id = record['id'] as String;
    final committed = await db.getSetting(commitKey) == id;
    final needsPreferences = (await db.getSetting(pendingKey) ?? '').isNotEmpty || !committed;
    // Restore directories before the legacy model index can refer to them.
    await log.recoverDirectories(record, committed: committed);
    if (needsPreferences && record['portable'] is Map) {
      await portableStorage.recover(
        Map<String, dynamic>.from(record['portable'] as Map), committed: committed,
      );
    }
    await _markConsistent(record, committed: committed, recovered: true);
    await log.clear();
  }

  Future<String> _markConsistent(Map<String, dynamic> record, {
    required bool committed,
    bool recovered = false,
  }) async {
    final id = record['id'] as String;
    final pending = await db.getSetting(pendingKey) ?? '';
    if (pending.isNotEmpty && pending != id) throw const SnapshotRecoveryRequired();
    // A rollback never published the new calendar. A committed restore
    // replaces the Android mirror before releasing other writers, including
    // on a new device where takeover can be deferred indefinitely.
    final reminders = _reminders;
    CalendarMirrorResult? calendar;
    if (committed && pending == id && reminders != null) {
      calendar = await reminders.syncAfterCommit(id);
      if (calendar == null) throw const SnapshotRecoveryRequired();
    }
    final marked = await db.setSettingsAtomically({
      pendingKey: '',
      if (calendar != null) 'calendar_native_sync_warning': calendar.warning,
      'snapshot_restore_outcome_v1': jsonEncode({
        'committed': committed, 'recoveredOnRestart': recovered,
        if (calendar != null) ...{
          'calendarMirrorReplaced': calendar.replaced,
          'calendarActive': calendar.active,
          'calendarScheduled': calendar.scheduled,
        },
        'at': DateTime.now().millisecondsSinceEpoch,
      }),
    }, expectedSettings: {pendingKey: pending});
    if (!marked) throw const SnapshotRecoveryRequired();
    if (!committed) {
      final owner = record['freezeOwner'] as String? ?? '';
      // Only release this restore's exact freeze, never another operation's
      // lock or a durable transfer awaiting remote acknowledgement.
      if (owner.contains(':backup_restore:') || owner.contains(':manual_import:')) {
        await db.setSettingsAtomically({'transfer_lock': '0', 'transfer_lock_owner': ''},
            expectedSettings: {'transfer_lock_owner': owner});
      }
    }
    await resumeLocalQq(db);
    if (committed && _restored.hasListener) _restored.add(db);
    if (calendar == null || calendar.ok) return '';
    return calendar.replaced
        ? '日历已更新，部分提醒未能排入系统，请检查闹钟权限。'
        : '未能确认旧提醒已清除，请重新打开应用同步日历。';
  }

  Future<SnapshotCommitOutcome> install({
    Future<void> Function(String)? onStage,
    required Future<SnapshotInstallPlan> Function(String transactionId) prepare,
    required Future<void> Function(Map<String, String> runtime) commitDatabase,
  }) => SharedMediaLock.run(() => _install(onStage: onStage, prepare: prepare, commitDatabase: commitDatabase), db: db);

  Future<SnapshotCommitOutcome> _install({
    Future<void> Function(String)? onStage,
    required Future<SnapshotInstallPlan> Function(String transactionId) prepare,
    required Future<void> Function(Map<String, String> runtime) commitDatabase,
  }) async {
    if (!await db.tryAcquireLocalLease(leaseKey,
        holdFor: const Duration(minutes: 30))) {
      throw StateError('另一个恢复操作尚未完成');
    }
    try {
      final log = await _journal();
      await _recoverLocked(log);
      if ((await db.getSetting(pendingKey) ?? '').isNotEmpty) throw const SnapshotRecoveryRequired();
      await log.cleanAbandonedMediaStages();
      final id = const Uuid().v4();
      final plan = await prepare(id);
      final record = <String, dynamic>{
        'version': 1, 'id': id,
        'freezeOwner': await db.getSetting('transfer_lock_owner') ?? '',
        'swaps': plan.allDirectories.map((item) => item.recoveryRecord).toList(),
        'portable': plan.portable?.recoveryRecord,
        if (plan.songs != null) 'new_songs': plan.songs!.pending,
      };
      var warning = '';
      try {
        await onStage?.call('journal');
        await log.write(record);
        await db.setSetting(pendingKey, id);
        // Stop the old JS generation under the transfer fence, while its
        // binding and lineage are still available to the initiating engine.
        await IslandService.instance.dshStop(currentBinding: true);
        // Restored QQ history is never permission to resume local sending.
        await onStage?.call('qq');
        await db.setSetting('qq_master_enabled_v2','0');
        try {await const MethodChannel('ai_companion/qq_private_control').invokeMethod<void>('stop', {'reason':'snapshot_restore'});} on MissingPluginException { /* Native-less tests. */ } on PlatformException { /* DB master flag and restore epoch independently fence QQ. */ }
        await onStage?.call('activate');
        await plan.activate(onStage: onStage);
        await IslandStories(db).prepareRestore(id, onStage: onStage);
        await commitDatabase({
          commitKey: id, pendingKey: id,
          'runtime_state_epoch_v1': id,
          leaseKey: await db.getSetting(leaseKey) ?? '',
          SharedMediaLock.leaseKey: await db.getSetting(SharedMediaLock.leaseKey) ?? '',
        });
      } catch (error) {
        // importAll may report a seed/maintenance error AFTER its transaction
        // committed. Its durable marker, not the exception, decides rollback.
        if (await db.getSetting(commitKey) != id) {
          try {
            await plan.rollback();
            await log.recoverDirectories(record, committed: false);
            await _markConsistent(record, committed: false);
            await log.clear();
          } catch (_) {
            throw const SnapshotRecoveryRequired();
          }
          rethrow;
        }
        warning = '数据已恢复，部分后续整理需在重新打开应用后完成。';
      }
      try {
        try {
          await plan.commit();
        } catch (_) {
          // Activity detachment/refresh can fail after the database committed.
          // Replay the chosen NEW preferences, never roll back only that half.
          if (record['portable'] is Map) {
            await portableStorage.recover(
              Map<String, dynamic>.from(record['portable'] as Map), committed: true,
            );
          }
          warning = '数据已恢复，本机显示设置已重新同步。';
        }
        await log.recoverDirectories(record, committed: true);
        final reminderWarning = await _markConsistent(record, committed: true);
        try {
          await log.clear();
        } catch (_) {
          // Consistency was durably confirmed above. A leftover journal only
          // needs deletion; it must not be reported as a blocked half-restore.
          warning = '数据已恢复，恢复日志将在下次启动时清理。';
        }
        return SnapshotCommitOutcome(warning: '$warning$reminderWarning');
      } catch (_) {
        return const SnapshotCommitOutcome(
          warning: '数据已恢复，但本机设置或文件收尾尚未完成。请重新打开应用，自动完成恢复后再继续。',
          recoveryPending: true,
        );
      }
    } finally {
      await db.releaseLocalLease(leaseKey);
    }
  }
}
