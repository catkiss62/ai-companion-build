import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/desire/fatigue_affect_controller.dart';
import 'package:ai_companion_localfirst/core/models/awareness_observation.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/perception/current_device_context_refresher.dart';
import 'package:ai_companion_localfirst/core/perception/perception_interpreter.dart';
import 'package:ai_companion_localfirst/core/platform/android_bridge.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('ai_companion/system');
  const state = {
    'screenInteractive': true, 'deviceLocked': false, 'usageAccess': true,
    'accessibilityConnected': true, 'notificationListenerConnected': false,
  };
  late AppDatabase db;
  late CurrentDeviceContextRefresher refresher;
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    refresher = CurrentDeviceContextRefresher(db: db, android: AndroidBridge.instance);
  });
  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    await db.closeForTesting();
  });

  Map<String, Object> sample(DateTime at) => {
    'timestamp': at.millisecondsSinceEpoch, 'eventType': 'foreground',
    'packageName': 'test.reader', 'appLabel': '本地阅读', 'appCategory': 'reader',
    'contextSource': 'accessibility_event',
  };

  for (final retry in [false, true]) {
    test('fresh Android foreground is included at completion, retry=$retry', () async {
      var retries = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getPerceptionState') return state;
        if (call.method == 'getRecentUsage' && retry) return [];
        if (call.method == 'resolveCurrentAppWithRetries') retries++;
        await Future<void>.delayed(const Duration(milliseconds: 15));
        final event = sample(DateTime.now());
        return call.method == 'getRecentUsage' ? [event] : event;
      });
      final capture = await refresher.refresh(reason: 'prompt_proactive');
      expect(capture?.interpretation.currentAppLabel, '本地阅读');
      expect(retries, retry ? 1 : 0);
      expect(capture!.usage.last.timestamp.isAfter(capture.at), isFalse);
    });
  }

  test('an explicit fixture clock still excludes future observations', () async {
    final now = DateTime(2026, 7, 8, 10);
    messenger.setMockMethodCallHandler(channel, (call) async =>
      call.method == 'getPerceptionState' ? state : [sample(now.add(const Duration(seconds: 5)))]);
    final capture = await refresher.refresh(reason: 'prompt_user_turn', now: now);
    expect(capture!.at, now);
    expect(capture.interpretation.currentAppLabel, isNull);
  });

  test('perception off immediately excludes cached Android facts, not other sources', () async {
    final now = DateTime.now();
    final kinds = {
      ...PerceptionInterpreter.usageManagedKeys, ...PerceptionInterpreter.deviceManagedKeys,
      ...PerceptionInterpreter.notificationManagedKeys, 'independent',
    };
    await db.syncAwarenessObservations(
      now: now, managedKeys: kinds,
      drafts: [for (final kind in kinds) AwarenessObservationDraft(
        kind: kind, summary: kind, dedupeKey: kind, confidence: .9,
        windowStart: now, windowEnd: now, expiresAt: now.add(const Duration(minutes: 5)),
      )],
    );
    expect(await db.activeAwarenessObservations(limit: 12, now: now), hasLength(kinds.length));
    await db.setSetting('perception_enabled', '0');
    final visible = await db.activeAwarenessObservations(now: now, limit: 1);
    expect(visible.single.kind, 'independent');
    expect(await refresher.refresh(reason: 'prompt_user_turn'), isNull);
  });

  test('R29.7.14 busy cache is usable only during its enabled period', () async {
    final old = await db.currentPerceptionSession();
    expect(old, isNotNull);
    final capture = DateTime.now().subtract(const Duration(minutes: 5));
    await db.insertPerceptionSnapshot(summary: '历史快照', busyScore: .80, occurredAt: capture);
    expect(await db.latestPerceptionBusyScore(), .80);
    expect(await db.latestPerceptionBusyScore(maxAge: const Duration(minutes: 4)), isNull);
    final fence = (await db.captureBrainWorkFence(
        settingKeys: const [AppDatabase.perceptionSessionKey]))!;
    await db.setSetting('last_perception_summary', '历史快照');
    await db.setSetting('perception_enabled', '0');
    expect(await db.latestPerceptionBusyScore(), isNull);
    expect(await db.currentPerceptionSession(), isNull);
    await db.setSettingsAtomically({'perception_enabled': '1'});
    expect(await db.brainWorkFenceCurrent(fence), isFalse);
    expect(await db.latestPerceptionBusyScore(), isNull);
    await db.insertPerceptionSnapshot(summary: '晚到', busyScore: .95, perceptionSession: old);
    expect(await db.latestPerceptionBusyScore(), isNull);
    await db.insertPerceptionSnapshot(summary: '新快照', busyScore: .45);
    await db.setSetting('perception_enabled', '1');
    expect(await db.latestPerceptionBusyScore(), .45);
    expect(await db.getSetting('last_perception_summary'), isNull);
    await db.insertPerceptionSnapshot(summary: '更晚的旧结果', busyScore: .99, perceptionSession: old);
    expect(await db.latestPerceptionBusyScore(), .45);
    expect(await db.recentPerceptionSnapshots(), hasLength(4));
  });

  test('R29.7.14 off/on during a sample does not revive Android context', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getPerceptionState') return state;
      await db.setSetting('perception_enabled', '0');
      await db.setSetting('perception_enabled', '1');
      return [sample(DateTime.now())];
    });
    expect(await refresher.refresh(reason: 'prompt_user_turn'), isNull);
    expect(await db.activeAwarenessObservations(), isEmpty);
  });

  test('disabling while Android is sampling drops the outstanding capture', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getPerceptionState') return state;
      await db.setSetting('perception_enabled', '0');
      return [sample(DateTime.now())];
    });
    expect(await refresher.refresh(reason: 'prompt_user_turn'), isNull);
    await db.setSetting('perception_enabled', '1');
    expect(await db.activeAwarenessObservations(), isEmpty);
  });

  final instant = DateTime(2026, 12, 25, 12);
  UsageEventInfo usage(int seconds, String packageName, [String type = 'foreground']) =>
      UsageEventInfo(
        timestamp: instant.subtract(Duration(seconds: seconds)),
        packageName: packageName, eventType: type, appCategory: 'game',
      );
  PerceptionInterpretation interpret(List<UsageEventInfo> events) =>
      const PerceptionInterpreter().interpret(
        usage: events, deviceState: DevicePerceptionState.fromMap(state),
        recentSignals: const [], deviceStateEvents: const [], now: instant,
      );

  test('short switches accumulate and an enriched sample keeps the original start', () {
    final result = interpret([
      usage(130, 'a'), usage(90, 'a', 'background'),
      usage(85, 'b'), usage(45, 'b', 'background'),
      usage(40, 'a'), usage(0, 'a'),
    ]);
    expect(result.dominantActivityMinutes, 2);
    expect(result.currentActivityKey, 'game');
  });

  test('missing and late pauses do not double count a single foreground', () {
    final result = interpret([
      usage(120, 'a'), usage(90, 'b'), usage(10, 'a', 'background'),
    ]);
    expect(result.dominantActivityMinutes, 2);
    expect(result.currentActivityKey, 'game');
  });

  final start = DateTime(2026, 12, 24, 23);
  Future<bool> debt() => db.setSettingsAtomically({
    FatigueAffectController.debtKey: '0.18',
    FatigueAffectController.updatedAtKey: start.millisecondsSinceEpoch.toString(),
    FatigueAffectController.lastExertionAtKey: start.millisecondsSinceEpoch.toString(),
  });
  Future<void> chat(int minutes) async {
    await db.insertMessage(ChatMessage(
      id: 'message-$minutes', role: 'user', content: '早',
      createdAt: start.add(Duration(minutes: minutes)),
    ));
  }

  test('the morning reply preserves rest earned before the first chat exactly once', () async {
    await debt();
    await chat(420);
    await chat(425);
    final controller = FatigueAffectController(db);
    final now = start.add(const Duration(minutes: 430));
    final expected = .18 - 5.5 * .025;
    expect((await controller.snapshot(now: now, persistRecovery: false)).sleepDebt,
        closeTo(expected, 1e-6));
    expect(await db.getSetting(FatigueAffectController.debtKey), '0.18');
    expect((await controller.snapshot(now: now)).sleepDebt, closeTo(expected, 1e-6));
    expect((await controller.snapshot(now: now.add(const Duration(minutes: 1)))).sleepDebt,
        closeTo(expected, 1e-6));
  });

  test('each intervening message resets the existing 90-minute quiet gate', () async {
    await debt();
    for (final minute in [60, 120, 240, 300]) {
      await chat(minute);
    }
    final result = await FatigueAffectController(db).snapshot(
      now: start.add(const Duration(minutes: 420)),
    );
    expect(result.sleepDebt, closeTo(.18 - .025, 1e-6));
  });

  test('a full timestamp sample never treats omitted conversation as sleep', () async {
    await debt();
    final batch = (await db.database).batch();
    for (var minute = 1; minute <= 300; minute++) {
      batch.insert('messages', ChatMessage(
        id: 'busy-$minute', role: 'user', content: '早',
        createdAt: start.add(Duration(minutes: minute)),
      ).toDb());
    }
    await batch.commit(noResult: true);
    final result = await FatigueAffectController(db).snapshot(
      now: start.add(const Duration(minutes: 420)),
    );
    expect(result.sleepDebt, closeTo(.18 - .5 * .025, 1e-6));
  });
}
