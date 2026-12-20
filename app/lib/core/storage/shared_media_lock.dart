import 'dart:async';
import '../database/app_database.dart';
import '../platform/android_bridge.dart';

/// Serializes file ownership changes with restore directory swaps in this engine.
/// Reentrant only for awaited work belonging to the current operation.
/// A live native process must explicitly release the DB lease. TTL is not
/// permission to race a long copy/restore in another Flutter engine. A dead
/// process is reclaimed using the native process identity on the next start.
class SharedMediaLock {
  static final Object _zoneKey = Object();
  static Future<void> _tail = Future<void>.value();

  static const leaseKey = AppDatabase.sharedMediaLeaseKey;
  static Future<T> run<T>(Future<T> Function() action, {
    AppDatabase? db,
    bool allowLegacyRecovery = false,
  }) async {
    if (Zone.current[_zoneKey] == true) return action();
    final previous = _tail;
    final done = Completer<void>();
    // A timed-out waiter must not let later waiters skip an active predecessor.
    _tail = previous.then((_) => done.future);
    final database = db ?? AppDatabase.instance;
    var acquired = false;
    const limit = Duration(seconds: 30);
    final wait = Stopwatch()..start();
    var reason = 'queue';
    try {
      try {
        await previous.timeout(limit);
      } on TimeoutException {
        unawaited(AndroidBridge.instance.noteLeaseRecovery(
            'media_timeout', wait.elapsedMilliseconds, reason));
        throw _busyError();
      }
      reason = 'busy';
      while (!(acquired = await database.tryAcquireLocalLease(leaseKey,
          holdFor: const Duration(minutes: 30),
          allowLegacyRecovery: allowLegacyRecovery,
          onMediaBlocked: (category) => reason = category,
          requireProcessExitBeforeSteal: true))) {
        if (wait.elapsed >= limit) {
          unawaited(AndroidBridge.instance.noteLeaseRecovery(
              'media_timeout', wait.elapsedMilliseconds, reason));
          throw _busyError();
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      if (wait.elapsedMilliseconds >= 3000) {
        unawaited(AndroidBridge.instance.noteLeaseRecovery(
            'media_slow', wait.elapsedMilliseconds, reason));
      }
      return await runZoned(action, zoneValues: {_zoneKey: true});
    } finally {
      try {
        if (acquired) await database.releaseLocalLease(leaseKey);
      } finally { done.complete(); }
    }
  }
  static StateError _busyError() => StateError(
      '图片保存、整理或恢复仍在进行中，请稍后重试；若操作页面已关闭且持续无法完成，请完全关闭应用后重新打开。');

}
