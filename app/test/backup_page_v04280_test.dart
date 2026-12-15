import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/sync/check_pack_export.dart';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/features/transfer/transfer_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final Directory root;
  @override
  Future<String?> getTemporaryPath() async => root.path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late Directory root;
  late PathProviderPlatform previousPaths;
  final calls = <String>[];
  Completer<void>? filePicker;
  var attempts = '[]';
  String? checkPack;
  const channel = MethodChannel('ai_companion/system');
  setUp(() async {
    root = await Directory.systemTemp.createTemp('backup-page-');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root);
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    await db.setSetting('active_brain', '1');
    await db.setSetting('transfer_lock', '0');
    calls.clear();
    filePicker = null;
    attempts = '[]';
    checkPack = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'openPlainBackup') {
        await filePicker?.future;
        return null;
      }
      if (call.method == 'backupRestoreRecent') return attempts;
      if (call.method == 'saveDiagnosticReport') {
        checkPack = await File(call.arguments['sourcePath'] as String).readAsString();
        return true;
      }
      if (call.method == 'syncCalendarReminders') return true;
      return null;
    });
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    PathProviderPlatform.instance = previousPaths;
    await db.closeForTesting();
    await root.delete(recursive: true);
  });
  // SQLite/file IO must originate in the real async zone. Starting a button
  // callback in the fake widget-test zone and only sleeping in runAsync later
  // leaves its IO continuation queued outside that sleep.
  Future<void> waitForUi(WidgetTester tester, Finder finder) async {
    for (var attempt = 0; attempt < 150 && finder.evaluate().isEmpty; attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await tester.pump();
    }
    expect(finder, findsOneWidget);
  }

  Future<void> show(WidgetTester tester, {bool standby = false}) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: TransferPage(database: db))));
    if (standby) {
      await waitForUi(tester, find.text('确认另一台已下线，手动接管本机'));
    }
    await tester.pumpAndSettle();
  }
  testWidgets('backup actions stay in place while picking and after cancel',
      (tester) async {
    await tester.runAsync(() async {
      await show(tester);
      final title = find.text('备份与恢复');
      expect(tester.widget<Text>(title).style,
          Theme.of(tester.element(title)).textTheme.headlineSmall);
      final save = find.text('保存备份');
      final restore = find.text('恢复备份');
      final saveAt = tester.getTopLeft(save);
      final restoreAt = tester.getTopLeft(restore);
      final bar = find.byType(LinearProgressIndicator);
      expect(bar, findsNothing);
      expect(find.textContaining(' 秒'), findsNothing);
      final picker = Completer<void>();
      filePicker = picker;
      try {
        await tester.tap(restore);
        await waitForUi(tester, find.text('选择备份文件'));
        expect(bar, findsOneWidget);
        expect(find.textContaining(' 秒'), findsOneWidget);
        expect(tester.getTopLeft(save), saveAt);
        expect(tester.getTopLeft(restore), restoreAt);
      } finally {
        picker.complete();
      }
      await waitForUi(tester, find.textContaining('已取消选择备份文件。'));
      await tester.pumpAndSettle();
      expect(bar, findsNothing);
      expect(tester.getTopLeft(save), saveAt);
      expect(tester.getTopLeft(restore), restoreAt);
      await tester.pumpWidget(const SizedBox());
    });
  });

  testWidgets('backup entry retains file restore and never starts nearby', (tester) async {
    await tester.runAsync(() async {
      await show(tester);
      expect(find.textContaining('备份会自动校验'), findsOneWidget);
      expect(find.text('保存备份'), findsOneWidget);
      expect(find.text('恢复备份'), findsOneWidget);
      expect(find.text('恢复旧版文件夹备份'), findsNothing);
      await tester.ensureVisible(find.text('旧版备份与换机'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('旧版备份与换机'));
      await tester.pumpAndSettle();
      expect(find.text('恢复旧版文件夹备份'), findsOneWidget);
      expect(find.textContaining('导出加密接管包后本机会进入待机'), findsOneWidget);
      await tester.tap(find.text('旧版备份与换机'));
      await tester.pumpAndSettle();
      expect(find.text('从本机发送'), findsNothing);
      expect(find.text('本机接收'), findsNothing);
      await tester.ensureVisible(find.text('恢复备份'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('恢复备份'));
      await waitForUi(tester, find.textContaining('已取消选择备份文件。'));
      expect(calls, contains('openPlainBackup'));
      expect(calls.where((x) => x.toLowerCase().contains('nearby')), isEmpty);
      expect(await db.getSetting('active_brain'), '1');
      expect(await db.getSetting('transfer_lock'), '0');
      await tester.pumpWidget(const SizedBox());
    });
  });
  testWidgets('native interruption survives page recreation and appears in check pack', (tester) async {
    await tester.runAsync(() async {
      attempts = jsonEncode([{
        'status': 'interrupted', 'stage': 'island_photos', 'atLeastMs': 30101,
        'elapsed': {'preferences': 7, 'secure': 83}, 'path': 'path-not-exported',
      }]);
      await show(tester);
      await waitForUi(tester, find.text('最近恢复记录'));
      await tester.tap(find.text('最近恢复记录'));
      await tester.pumpAndSettle();
      expect(find.textContaining('核对鱼缸岛照片'), findsOneWidget);
      expect(find.textContaining('至少 30 秒'), findsOneWidget);
      expect(await CheckPackExport(db).save(), isTrue);
      final pack = jsonDecode(checkPack!) as Map;
      expect(pack['restorable'], isFalse);
      final record = (pack['state']['backupRestoreAttempts'] as List).single;
      expect(record['elapsed']['secure'], 83);
      expect(record['status'], 'interrupted');
      expect(checkPack, isNot(contains('path-not-exported')));
    });
  });

  testWidgets('standby installation can still explicitly recover ownership', (tester) async {
    await tester.runAsync(() async {
      await db.setSetting('active_brain', '0');
      final before = (await db.transferStateIdentity()).generation;
      await show(tester, standby: true);
      await tester.tap(find.text('确认另一台已下线，手动接管本机'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('另一台已下线，接管'));
      await waitForUi(tester, find.textContaining('已手动接管，本机现在是第'));
      expect(await db.getSetting('active_brain'), '1');
      expect((await db.transferStateIdentity()).generation, before + 1);
      expect(await db.getSetting('transfer_lock'), '0');
      expect(calls, contains('reconcileOverlayAfterTakeover'));
      expect(calls.where((x) => x.toLowerCase().contains('nearby')), isEmpty);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
