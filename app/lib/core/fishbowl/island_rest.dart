import '../database/app_database.dart';
import '../desire/daily_wake_store.dart';
import '../desire/desire_core_policy.dart';
import '../models/desire_state.dart';

Future<bool> islandNeedsRest(AppDatabase db, DateTime now) async {
  final wake = await DailyWakeStore.read(await db.database, now);
  if (wake.beforeWake(now)) return true;
  final desire = await db.loadDesire();
  return (desire.drives[DriveKey.fatigue] ?? 0) >=
      DesireCorePolicy.fatigueRestGate;
}

Future<bool> companionNeedsRest() =>
    islandNeedsRest(AppDatabase.instance, DateTime.now());
