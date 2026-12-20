import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/storage/portable_companion_storage.dart';
import 'package:ai_companion_localfirst/core/storage/snapshot_restore_journal.dart';
import 'package:ai_companion_localfirst/core/sync/snapshot_restore_coordinator.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Preferences extends PortableCompanionStorage {
  _Preferences(this.root);
  final Directory root;
  @override
  Future<void> recover(Map<String, dynamic> record, {required bool committed}) =>
      File(p.join(root.path, 'preferences.json')).writeAsString(
        jsonEncode(record[committed ? 'preferences' : 'previousPreferences']),
        flush: true,
      ).then((_) {});
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const channel = MethodChannel('ai_companion/system');
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async =>
            call.method == 'runtimeProcessEpoch' ? 'restarted-native-process' : null);
  });
  tearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null));

  test('batch9 manual export interrupted while picking a destination',() async{
    final root=await Directory.systemTemp.createTemp('hold36-');
    final path=p.join(root.path,'state.db');
    final source=await AppDatabase.createForTesting(databaseFactoryFfi,path:path);
    await source.setSetting('active_brain','1');
    await source.setSetting('transfer_lock','1');
    await source.reserveTransferSnapshot('fixture-36');
    await source.closeForTesting();
    final db=await AppDatabase.createForTesting(databaseFactoryFfi,path:path,reopenExisting:true);
    try{
      final flow=SnapshotRestoreCoordinator(db,_Preferences(root),journal:SnapshotRestoreJournal(root));
      await flow.ensureRecovered();
      final owner=await db.getSetting('transfer_lock_owner');
      final active=await db.getSetting('active_brain');
      final pending=await db.getSetting('pending_outbound_snapshot_id');
      final work=await db.brainWorkAllowed();
      var success=0;
      for(final purpose in ['backup_export','backup_restore']){
        try{
          final token=await db.acquireTransferFreeze(purpose:purpose);
          success++;
          await db.releaseTransferFreeze(token);
        }on StateError{}
      }
      var force=true;
      try{await db.forceLocalBrainTakeover();}on StateError{force=false;}
      await db.setSetting('active_brain','0');
      final applied=await db.forceLocalBrainTakeover();
      final resumed=await db.brainWorkAllowed();
      final cleared=(await db.getSetting('pending_outbound_snapshot_id'))=='';
      print('AUD9 takeover36 recovered=$resumed cleared=$cleared generation=$applied');
      print('AUD9 interrupted36 active=$active ownerEmpty=${owner==null||owner.isEmpty} pending=${pending=="fixture-36"} work=$work freezes=$success takeover=$force');
    }finally{
      await db.closeForTesting();
      await root.delete(recursive:true);
    }
  });
  for (final standby in [false, true]) {
    test('QQ resumes only after restore is consistent; standby=$standby', () async {
      final folder = await Directory.systemTemp.createTemp('qq-restore-');
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      final journal = SnapshotRestoreJournal(folder);
      final coordinator = SnapshotRestoreCoordinator(db, _Preferences(folder), journal: journal);
      const qq = MethodChannel('ai_companion/qq_private_control');
      final order = <String>[];
      final bridge = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      bridge.setMockMethodCallHandler(qq, (call) async {
        order.add(call.method);
        if (call.method == 'stop') {
          expect(call.arguments['reason'], 'snapshot_restore');
          expect(await db.brainWorkAllowed(), isFalse);
        } else if (call.method == 'finishSnapshotRestore') {
          expect(await db.getSetting(SnapshotRestoreCoordinator.pendingKey), '');
          expect(call.arguments['workAllowed'], !standby);
        }
        return null;
      });
      try {
        final result = await coordinator.install(
          prepare: (_) async => SnapshotInstallPlan([]),
          commitDatabase: (runtime) async {
            expect(order, ['stop']);
            await db.setSettingsAtomically({...runtime, 'active_brain': standby ? '0':'1'});
            order.add('commit');
          },
        );
        expect(result.recoveryPending, false);
        expect(order, ['stop','commit','finishSnapshotRestore']);
      } finally {
        bridge.setMockMethodCallHandler(qq, null);
        await db.closeForTesting();
        await folder.delete(recursive:true);
      }
    });
  }
  const committedCuts = {'afterDatabase', 'duringCleanup', 'afterConsistentMarker'};
  for (final cut in [
    'afterBackupFreeze', 'duringPrepare', 'beforeJournal', 'afterJournal', 'afterFirstRename', 'afterFirstTree', 'partialPreferences',
    'insideDatabase', 'duringRollback', ...committedCuts,
  ]) {
    test('SIGKILL at $cut recovers a coherent state on next process start', () async {
      final root = await Directory.systemTemp.createTemp('snapshot-kill-');
      AppDatabase? db;
      Process? child;
      try {
        child = await Process.start('dart', [
          'run', 'tools/snapshot_crash_child.dart', root.path, cut,
        ]);
        final errors = child.stderr.transform(utf8.decoder).join();
        await child.stdout.transform(utf8.decoder).transform(const LineSplitter())
            .firstWhere((line) => line == 'KILL_READY')
            .timeout(const Duration(seconds: 45));
        expect(child.kill(ProcessSignal.sigkill), isTrue);
        expect(await child.exitCode, isNot(0));
        // Dart's native-asset hooks legitimately print progress to stderr.
        final childErrors = (await errors).replaceAll('Running build hooks...', '').trim();
        expect(childErrors, isEmpty);
        db = await AppDatabase.createForTesting(databaseFactoryFfi,
            path: p.join(root.path, 'state.db'), reopenExisting: true);
        final journal = SnapshotRestoreJournal(root);
        final recovery = SnapshotRestoreCoordinator(db, _Preferences(root), journal: journal);
        expect(await recovery.recoverIfPending(), isTrue);
        expect(await recovery.recoverIfPending(), isTrue); // idempotent startup
        final committed = committedCuts.contains(cut);
        expect(await db.getSetting('fixture_state'), committed ? 'new' : 'old');
        expect(await File(p.join(root.path, 'existing', 'data')).readAsString(),
            committed ? 'new' : 'old');
        expect(await Directory(p.join(root.path, 'previously_absent')).exists(), committed);
        final prefs = jsonDecode(await File(p.join(root.path, 'preferences.json')).readAsString());
        expect(prefs['stage'], cut == 'afterConsistentMarker' ? 'user-change' : committed ? 'new' : 'old');
        expect(prefs['config'], committed ? 'new' : 'old');
        expect(await journal.read(), isNull);
        expect(await db.getSetting(SnapshotRestoreCoordinator.pendingKey), '');
        expect(await db.brainWorkAllowed(), isTrue);
      } finally {
        child?.kill(ProcessSignal.sigkill);
        await db?.closeForTesting();
        await root.delete(recursive: true);
      }
    }, timeout: const Timeout(Duration(seconds: 60)), skip: Platform.isWindows);
  }
}
