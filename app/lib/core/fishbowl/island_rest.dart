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

/// The island receives just this soft cue. No chat, drive scores, or pending
/// tasks from an earlier chat or save are passed to other fish.
String islandDriveCue(Map<DriveKey, num> drives) {
  final social = drives[DriveKey.social] ?? 0;
  final explore = drives[DriveKey.curiosity] ?? 0;
  if (social == explore) return '';
  return social > explore ? '现在比较想和朋友聊聊。' : '现在比较想探索。';
}

Future<String> companionIslandPreference() async =>
    islandDriveCue((await AppDatabase.instance.loadDesire()).drives);
