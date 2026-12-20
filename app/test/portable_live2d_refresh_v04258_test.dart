import 'dart:async';
import 'dart:io';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/presentation/whale_motion.dart';
import 'package:ai_companion_localfirst/core/storage/snapshot_restore_journal.dart';
import 'package:ai_companion_localfirst/core/sync/snapshot_restore_coordinator.dart';
import 'package:ai_companion_localfirst/features/chat/chat_appearance_settings.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/storage/portable_companion_storage.dart';
import 'package:ai_companion_localfirst/widgets/caicai_live2d_stage.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('ai_companion/caicai_live2d');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late AndroidPortableBackend backend;
  late int revision;
  late List<MethodCall> calls;
  bool failApply = false;
  bool failFinish = false;

  setUp(() {
    backend = AndroidPortableBackend();
    revision = CaicaiLive2DService.revision.value;
    calls = [];
    failApply = false;
    failFinish = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'portableBegin') {
        return {'token': 'lease', 'live2dDirectory': '/test/models', 'preferences': {}};
      }
      if (call.method == 'portableApply' && failApply) {
        throw PlatformException(code: 'PARTIAL_NATIVE_APPLY');
      }
      if (call.method == 'portableFinish' && failFinish) {
        throw PlatformException(code: 'NATIVE_FINISH_FAILED');
      }
      return null;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('only a consistent restore refreshes the mounted appearance and motion',
      () async {
    sqfliteFfiInit();
    final root = await Directory.systemTemp.createTemp('appearance-restore-');
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    final coordinator = SnapshotRestoreCoordinator(db, PortableCompanionStorage(),
        journal: SnapshotRestoreJournal(root));
    final original = WhaleMotion.preference.value;
    WhaleMotion.preference.value = true;
    var refreshed = 0;
    final observations = Completer<Map<String, String?>>();
    final subscription = ChatAppearanceSettings.listenForRestore(db, () {
      refreshed++;
      if (!observations.isCompleted) {
        observations.complete(ChatAppearanceSettings.read(db));
      }
    });
    try {
      await coordinator.ensureRecovered();
      await expectLater(
        coordinator.install(
          prepare: (_) async => SnapshotInstallPlan([]),
          commitDatabase: (_) async => throw StateError('abort before commit'),
        ),
        throwsStateError,
      );
      await Future<void>.delayed(Duration.zero);
      expect(refreshed, 0);
      expect(WhaleMotion.preference.value, isTrue);
      final result = await coordinator.install(
        prepare: (_) async => SnapshotInstallPlan([]),
        commitDatabase: (runtime) async {
          await db.setSettingsAtomically({
            ...runtime,
            WhaleMotion.settingKey: '0',
            'chat_background_mode': 'night',
            'chat_panel_fraction': '0.71',
            'chat_panel_opacity': '0.56',
            'chat_typewriter_ms': '68',
            'chat_portrait_mode': 'caicai_live2d',
            'chat_portrait_offset_x_small_whale': '0.12',
            'chat_portrait_offset_y_large_whale': '-0.14',
            'unrelated': 'do-not-load',
          });
          expect(refreshed, 0);
        },
      );
      expect(result.recoveryPending, isFalse);
      final settings = await observations.future.timeout(const Duration(seconds: 5));
      expect(settings['chat_background_mode'], 'night');
      expect(settings['chat_panel_fraction'], '0.71');
      expect(settings['chat_panel_opacity'], '0.56');
      expect(settings['chat_typewriter_ms'], '68');
      expect(settings['chat_portrait_mode'], 'caicai_live2d');
      expect(settings['chat_portrait_offset_x_small_whale'], '0.12');
      expect(settings['chat_portrait_offset_y_large_whale'], '-0.14');
      expect(settings.containsKey('unrelated'), isFalse);
      expect(WhaleMotion.preference.value, isFalse);
      expect(refreshed, 1);
      expect(CaicaiLive2DService.revision.value, revision);

      await subscription.cancel();
      await coordinator.install(
        prepare: (_) async => SnapshotInstallPlan([]),
        commitDatabase: (runtime) async {
          await db.setSettingsAtomically({...runtime, WhaleMotion.settingKey: '1'});
        },
      );
      expect(refreshed, 1);
      expect(WhaleMotion.preference.value, isFalse);
    } finally {
      await subscription.cancel();
      WhaleMotion.preference.value = original;
      await db.closeForTesting();
      await root.delete(recursive: true);
    }
  });

  test('read-only export commits and releases the lease without stage reload', () async {
    final snapshot = await backend.begin(exporting: true);
    await backend.finish(snapshot, commit: true);
    expect(calls.map((c) => c.method), ['portableBegin', 'portableFinish']);
    expect(calls.first.arguments, {'exporting': true});
    expect(calls.last.arguments, {'token': 'lease', 'commit': true});
    expect(CaicaiLive2DService.revision.value, revision);
  });
  test('failed export or unapplied restore releases without stage reload', () async {
    final snapshot = await backend.begin();
    await backend.finish(snapshot, commit: false);
    expect(CaicaiLive2DService.revision.value, revision);
    expect(calls.last.method, 'portableFinish');
  });
  test('successful applied restore refreshes installed package and calibration', () async {
    final snapshot = await backend.begin();
    await backend.apply(snapshot, {});
    await backend.finish(snapshot, commit: true);
    expect(CaicaiLive2DService.revision.value, revision + 1);
  });
  test('settings-only restore applies calibration without replacing the model index', () async {
    final snapshot = await backend.begin();
    await backend.apply(snapshot, {'caicai_stage': {}}, restoreModels: false);
    await backend.finish(snapshot, commit: true);
    final apply = calls.singleWhere((call) => call.method == 'portableApply');
    expect((apply.arguments as Map)['restoreModels'], false);
    expect(CaicaiLive2DService.revision.value, revision);
  });
  test('settings-only rollback keeps the existing stage', () async {
    final snapshot = await backend.begin();
    await backend.apply(snapshot, {}, restoreModels: false);
    await backend.finish(snapshot, commit: false);
    expect(CaicaiLive2DService.revision.value, revision);
  });
  test('partial settings apply failure keeps the stage after rollback', () async {
    final snapshot = await backend.begin();
    failApply = true;
    await expectLater(backend.apply(snapshot, {}, restoreModels: false),
        throwsA(isA<PlatformException>()));
    await backend.finish(snapshot, commit: false);
    expect(CaicaiLive2DService.revision.value, revision);
  });
  test('settings finish failure stays visible without stage recreation', () async {
    final snapshot = await backend.begin();
    await backend.apply(snapshot, {}, restoreModels: false);
    failFinish = true;
    await expectLater(backend.finish(snapshot, commit: false),
        throwsA(isA<PlatformException>()));
    expect(CaicaiLive2DService.revision.value, revision);
  });
  test('rollback after native apply refreshes the restored model', () async {
    final snapshot = await backend.begin();
    await backend.apply(snapshot, {});
    await backend.finish(snapshot, commit: false);
    expect(CaicaiLive2DService.revision.value, revision + 1);
  });
  test('partial apply failure still refreshes after rollback', () async {
    final snapshot = await backend.begin();
    failApply = true;
    await expectLater(backend.apply(snapshot, {}), throwsA(isA<PlatformException>()));
    await backend.finish(snapshot, commit: false);
    expect(CaicaiLive2DService.revision.value, revision + 1);
  });
  test('finish failure after touching native state refreshes and keeps the error', () async {
    final snapshot = await backend.begin();
    await backend.apply(snapshot, {});
    failFinish = true;
    await expectLater(backend.finish(snapshot, commit: false), throwsA(isA<PlatformException>()));
    expect(CaicaiLive2DService.revision.value, revision + 1);
  });
}
