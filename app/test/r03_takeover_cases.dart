import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/features/settings/settings_category_pages.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void registerTakeoverCases() {
  late AppDatabase db;
  const system = MethodChannel('ai_companion/system');
  const qq = MethodChannel('ai_companion/qq_private_control');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final systemCalls = <String>[];
  final qqCalls = <MethodCall>[];

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    await db.setSettingsAtomically({
      'active_brain': '1',
      'transfer_lock': '0',
      'state_lineage_id': 'lineage',
      'state_generation': '12',
    });
    systemCalls.clear();
    qqCalls.clear();
    messenger.setMockMethodCallHandler(system, (call) async {
      systemCalls.add(call.method);
      return call.method == 'syncCalendarReminders' ? true : null;
    });
    messenger.setMockMethodCallHandler(qq, (call) async {
      qqCalls.add(call);
      return null;
    });
  });
  tearDown(() async {
    messenger.setMockMethodCallHandler(system, null);
    messenger.setMockMethodCallHandler(qq, null);
    await db.closeForTesting();
  });

  Future<void> imported() async {
    final digest = List.filled(64, 'b').join();
    await db.setSettingsAtomically({
      'active_brain': '0',
      'pending_import_snapshot_id': 'incoming',
      'pending_import_source_device_id': 'source-id',
      'pending_import_lineage_id': 'lineage',
      'pending_import_generation': '12',
      'pending_import_state_sha256': digest,
    });
    await (await db.database).insert('transfer_receipts', {
      'snapshot_id': 'incoming',
      'lineage_id': 'lineage',
      'source_device_id': 'source-id',
      'source_generation': 12,
      'state_sha256': digest,
      'target_device_id': 'destination',
      'imported_at': DateTime(2026, 12, 21, 10, 11).millisecondsSinceEpoch,
    });
  }

  final tile = find.byType(SwitchListTile);
  Future<void> settleWhen(WidgetTester tester, bool Function() condition) async {
    for (var i = 0; i < 150 && !condition(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(condition(), isTrue);
  }

  Future<void> waitSwitch(WidgetTester tester, bool active) =>
      settleWhen(tester, () {
        if (tile.evaluate().isEmpty) return false;
        final item = tester.widget<SwitchListTile>(tile);
        return item.value == active && item.onChanged != null;
      });

  Future<void> show(WidgetTester tester, bool active) async {
    await tester.pumpWidget(MaterialApp(
      home: DeviceDataSettingsPage(database: db),
      routes: {
        '/transfer': (_) => const Scaffold(body: Text('transfer fixture')),
      },
    ));
    await waitSwitch(tester, active);
  }

  final confirm = find.text('另一台已下线，接管');
  Future<void> request(WidgetTester tester) async {
    await tester.tap(find.text('本机是 Active Brain'));
    await settleWhen(tester, () => confirm.evaluate().isNotEmpty);
    expect(find.textContaining('离线副本仍可能可用'), findsOneWidget);
  }

  testWidgets('device switch re-reads standby and activates the imported receipt once',
      (tester) async {
    await tester.runAsync(() async {
      await show(tester, true);
      await tester.tap(find.text('备份与恢复'));
      await tester.pumpAndSettle();
      await imported();
      Navigator.of(tester.element(find.text('transfer fixture'))).pop();
      // The route reload shows an indeterminate spinner while SQLite reads.
      // Let real I/O complete before settling animation frames.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await waitSwitch(tester, false);
      await request(tester);
      expect(find.textContaining('source-id'), findsOneWidget);
      expect(find.textContaining('2026-12-21 10:11'), findsOneWidget);
      expect(find.textContaining('第 12 代 → 第 13 代'), findsOneWidget);
      await tester.tap(confirm);
      await waitSwitch(tester, true);
      expect(await db.getSetting('state_generation'), '13');
      expect(await db.getSetting('pending_import_snapshot_id'), '');
      expect(await db.getSetting('last_takeover_snapshot_id'), 'incoming');
      expect(qqCalls.single.method, 'finishSnapshotRestore');
      expect(qqCalls.single.arguments['workAllowed'], isTrue);
      expect(systemCalls, contains('syncCalendarReminders'));
      expect(systemCalls, contains('reconcileOverlayAfterTakeover'));
      await tester.pumpWidget(const SizedBox());
    });
  });

  testWidgets('cancelled and replaced imports cannot be activated by an old confirmation',
      (tester) async {
    await tester.runAsync(() async {
      await imported();
      await show(tester, false);
      await request(tester);
      await tester.tap(find.text('取消'));
      await waitSwitch(tester, false);
      expect(await db.getSetting('pending_import_snapshot_id'), 'incoming');
      await request(tester);
      await db.setSetting('pending_import_snapshot_id', 'replacement');
      await tester.tap(confirm);
      await waitSwitch(tester, false);
      expect(await db.getSetting('pending_import_snapshot_id'), 'replacement');
      expect(await db.getSetting('active_brain'), '0');
      expect(await db.getSetting('state_generation'), '12');
      expect(qqCalls, isEmpty);
      expect(systemCalls, isNot(contains('reconcileOverlayAfterTakeover')));
      await tester.pumpWidget(const SizedBox());
    });
  });

  testWidgets('ordinary standby suspends overlay without clearing local permissions',
      (tester) async {
    await tester.runAsync(() async {
      await show(tester, true);
      await tester.tap(find.text('本机是 Active Brain'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('主动下线'));
      await waitSwitch(tester, false);
      expect(await db.getSetting('active_brain'), '0');
      expect(systemCalls, contains('suspendOverlayForStandby'));
      expect(systemCalls, isNot(contains('stopOverlay')));
      expect(systemCalls, contains('syncCalendarReminders'));
      await request(tester);
      await tester.tap(confirm);
      await waitSwitch(tester, true);
      expect(await db.getSetting('active_brain'), '1');
      expect(await db.getSetting('state_generation'), '13');
      expect(qqCalls.single.method, 'finishSnapshotRestore');
      expect(systemCalls, contains('reconcileOverlayAfterTakeover'));
      await tester.pumpWidget(const SizedBox());
    });
  });
}
