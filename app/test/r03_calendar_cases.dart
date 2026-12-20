import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/phone/calendar_reminder_store.dart';
import 'package:ai_companion_localfirst/core/storage/portable_companion_storage.dart';
import 'package:ai_companion_localfirst/core/storage/snapshot_restore_journal.dart';
import 'package:ai_companion_localfirst/core/sync/snapshot_restore_coordinator.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void registerR03CalendarCases() {
  const channel = MethodChannel('ai_companion/system');
  const pending = SnapshotRestoreCoordinator.pendingKey;
  const commit = SnapshotRestoreCoordinator.commitKey;
  const epoch = 'runtime_state_epoch_v1';
  const reminders = CalendarReminderStore.settingKey;
  const report = 'snapshot_restore_outcome_v1';
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late AppDatabase db;
  late Directory root;
  late SnapshotRestoreJournal journal;
  late CalendarReminderStore store;
  late SnapshotRestoreCoordinator coordinator;
  late List<Map> calls;
  late bool canSchedule;
  late bool failChannel;

  String calendar(String id) => jsonEncode([
    CalendarReminder(id: id, title: id, year: 2030, month: 2, day: 1,
        hour: 8, minute: 30, yearly: false).toJson(),
  ]);
  List<Object?> mirrored() =>
      [for (final entry in calls.last['entries'] as List) (entry as Map)['id']];
  Future<Map> outcome() async => jsonDecode((await db.getSetting(report))!) as Map;

  setUp(() async {
    sqfliteFfiInit();
    root = await Directory.systemTemp.createTemp('calendar-restore-');
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    store = CalendarReminderStore(db);
    journal = SnapshotRestoreJournal(root);
    coordinator = SnapshotRestoreCoordinator(db, PortableCompanionStorage(),
        journal: journal, reminders: store);
    calls = [];
    canSchedule = true;
    failChannel = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'syncCalendarReminders') return null;
      calls.add(call.arguments as Map);
      if (failChannel) throw PlatformException(code: 'calendar_sync_failed');
      return canSchedule;
    });
    await db.setSetting(reminders, calendar('old'));
    expect(await store.sync(), isTrue);
    expect(mirrored(), ['old']);
  });
  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    await db.closeForTesting();
    await root.delete(recursive: true);
  });

  Future<SnapshotCommitOutcome> install({required bool active}) =>
      coordinator.install(
        prepare: (_) async => SnapshotInstallPlan([]),
        commitDatabase: (runtime) async {
          await db.setSettingsAtomically({
            ...runtime, 'active_brain': active ? '1' : '0',
            reminders: calendar('new'),
          });
          expect(await store.sync(), isFalse);
          expect(await store.syncAfterCommit('another-restore'), isNull);
          expect(calls, hasLength(1));
        },
      );

  test('R03 standby clears old alarms until takeover, retaining the SQL calendar', () async {
    final result = await install(active: false);
    expect(result.recoveryPending, isFalse);
    expect(result.warning, isEmpty);
    expect(calls, hasLength(2));
    expect(mirrored(), isEmpty);
    expect(calls.last['revision'], endsWith(':${await db.getSetting(epoch)}'));
    final state = await outcome();
    expect(state['calendarMirrorReplaced'], isTrue);
    expect(state['calendarActive'], isFalse);
    expect(state['calendarScheduled'], isNull);
    expect((await store.load()).single.id, 'new');
    expect(await CalendarReminderStore(db).sync(), isTrue);
    expect(mirrored(), isEmpty);
    await db.setSetting('active_brain', '1');
    expect(await store.sync(), isTrue);
    expect(mirrored(), ['new']);
  });

  test('R03 active restore schedules the new calendar before returning', () async {
    expect((await install(active: true)).warning, isEmpty);
    expect(mirrored(), ['new']);
    expect((await outcome())['calendarScheduled'], isTrue);
    expect(await db.getSetting(pending), isEmpty);
  });

  test('R03 rollback releases its own encrypted import and keeps the old alarms', () async {
    await db.setSettingsAtomically({
      'transfer_lock': '1', 'transfer_lock_owner': 'test:manual_import:attempt',
    });
    await expectLater(coordinator.install(
      prepare: (_) async => SnapshotInstallPlan([]),
      commitDatabase: (_) async => throw StateError('stop before commit'),
    ), throwsStateError);
    expect(calls, hasLength(1));
    expect(mirrored(), ['old']);
    expect(await db.getSetting('transfer_lock'), '0');
    expect(await db.getSetting('transfer_lock_owner'), isEmpty);
  });

  test('R03 restart replays a committed standby restore, never a different epoch', () async {
    const id = 'replay-calendar';
    await journal.write({'version': 1, 'id': id, 'swaps': []});
    await db.setSettingsAtomically({
      pending: id, commit: id, epoch: 'other',
      'active_brain': '0', reminders: calendar('new'),
    });
    await expectLater(coordinator.ensureRecovered(), throwsA(isA<SnapshotRecoveryRequired>()));
    expect(calls, hasLength(1));
    expect(await db.getSetting(pending), id);
    await db.setSetting(epoch, id);
    await coordinator.ensureRecovered();
    expect(mirrored(), isEmpty);
    expect((await outcome())['recoveredOnRestart'], isTrue);
    expect(await db.getSetting(pending), isEmpty);
    await coordinator.ensureRecovered();
    expect(calls, hasLength(2));
  });

  test('R03 scheduling failure is distinct from a mirror replacement failure', () async {
    canSchedule = false;
    expect((await install(active: true)).warning, contains('闹钟权限'));
    final state = await outcome();
    expect(state['calendarMirrorReplaced'], isTrue);
    expect(state['calendarScheduled'], isFalse);
    expect(await db.getSetting('calendar_native_sync_warning'), 'alarm_schedule_unavailable');
  });

  test('R03 unavailable Android mirror is reported without blocking a valid restore', () async {
    failChannel = true;
    final result = await install(active: false);
    expect(result.recoveryPending, isFalse);
    expect(result.warning, contains('旧提醒'));
    expect((await outcome())['calendarMirrorReplaced'], isFalse);
    expect(await db.getSetting('calendar_native_sync_warning'), 'alarm_mirror_unconfirmed');
    failChannel = false;
    expect(await store.sync(), isTrue);
    expect(mirrored(), isEmpty);
  });
}
