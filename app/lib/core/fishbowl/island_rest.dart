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

bool islandRestSoon(Map<DriveKey, num> drives, DateTime now) =>
    now.hour >= 22 ||
    (now.hour >= 20 &&
        (drives[DriveKey.fatigue] ?? 0) >=
            DesireCorePolicy.fatigueCompetitionFloor);

/// The island receives just this soft cue. No chat, drive scores, or pending
/// tasks from an earlier chat or save are passed to other fish.
String islandDriveCue(Map<DriveKey, num> drives, {DateTime? now}) {
  // Use the same local clock as the sleep gate. This only shapes an existing
  // plan, without starting an extra turn or changing the wake schedule.
  if (now != null && islandRestSoon(drives, now)) {
    return '临近休息，先顾已有约定、行程和限时任务。若这轮能自由安排且还没计划回家，'
        '可把回现住处睡觉（sleep）作为最后一站。住处以岛服当前给出的家、民宿或已租床位为准，'
        '不清楚就先确认，不为回家另租房或续租。';
  }
  final social = drives[DriveKey.social] ?? 0;
  final explore = drives[DriveKey.curiosity] ?? 0;
  if (social == explore) return '';
  return social > explore ? '现在比较想和朋友聊聊。' : '现在比较想探索。';
}

Future<String> companionIslandPreference() async => islandDriveCue(
  (await AppDatabase.instance.loadDesire()).drives,
  now: DateTime.now(),
);
