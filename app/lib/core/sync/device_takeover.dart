import 'package:flutter/material.dart';

import '../database/app_database.dart';
import '../phone/calendar_reminder_store.dart';
import '../platform/android_bridge.dart';
import 'snapshot_restore_coordinator.dart';

/// Both the device switch and the backup page must activate the exact state
/// the user confirmed. Only native preferences can authorize service restarts.
class DeviceTakeover {
  const DeviceTakeover(this.db);

  final AppDatabase db;

  Future<int?> confirmAndActivate(
    BuildContext context, {
    required void Function(String) warn,
  }) async {
    // Confirm the specific pending snapshot. A concurrent restore must not
    // let a different snapshot use this confirmation.
    final pending = await db.pendingImportedTransfer();
    final details = <String>[];
    if (pending != null) {
      final source = pending.sourceDeviceId;
      final receipt = await db.transferReceipt(pending.snapshotId);
      if (source.isNotEmpty) {
        final label = source.replaceAll(RegExp(r'[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]'), '');
        final short = label.length > 64 ? '${label.substring(0, 64)}…' : label;
        details.add('来源设备  $short');
      }
      if (receipt != null && receipt.importedAt > 0 &&
          receipt.stateSha256 == pending.stateSha256 &&
          receipt.sourceDeviceId == source && receipt.lineageId == pending.lineageId &&
          receipt.sourceGeneration == pending.sourceGeneration) {
        final at = DateTime.fromMillisecondsSinceEpoch(receipt.importedAt);
        details.add('本机导入时间  ${at.toString().split('.').first}');
      }
      details.add('本机代次  第 ${pending.sourceGeneration} 代 → 第 ${pending.sourceGeneration + 1} 代');
    }
    if (!context.mounted || ModalRoute.of(context)?.isCurrent == false) return null;
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialog) => AlertDialog(
        title: const Text('确认手动接管'),
        content: SingleChildScrollView(
          child: Text([
            ...details,
            if (details.isNotEmpty) '',
            '请确认其他设备都已下线，仅在本机运行小鲸鱼。',
            '接管会更新本机代次。其他设备上的离线副本仍可能可用，请停止使用旧接管包。',
          ].join('\n')),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('另一台已下线，接管'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return null;

    final generation = pending == null
        ? await db.forceLocalBrainTakeover()
        : await db.activatePendingImportedBrain(expectedSnapshotId: pending.snapshotId);

    // The DB decision is final. Failure in one service must neither report a
    // failed takeover nor prevent the others from seeing the new ownership.
    try {
      await SnapshotRestoreCoordinator.resumeLocalQq(db);
    } catch (_) {
      warn('QQ 暂时未能核对本机的恢复设置。');
    }
    await _syncReminders(warn);
    try {
      await AndroidBridge.instance.reconcileOverlayAfterTakeover();
    } catch (_) {
      warn('悬浮状态暂未同步，请检查悬浮权限。');
    }
    return generation;
  }

  Future<void> enterStandby({required void Function(String) warn}) async {
    await db.enterLocalStandby();
    try {
      await AndroidBridge.instance.suspendOverlayForStandby();
    } catch (_) {
      warn('本机已下线，悬浮窗口暂未能关闭。');
    }
    await _syncReminders(warn);
  }

  Future<void> _syncReminders(void Function(String) warn) async {
    try {
      if (!await CalendarReminderStore(db).sync()) {
        warn('提醒暂未完全同步，请检查闹钟权限。');
      }
    } catch (_) {
      warn('本机提醒将在下次打开应用时重新同步。');
    }
  }
}
