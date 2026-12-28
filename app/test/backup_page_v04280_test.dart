import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/sync/check_pack_export.dart';
import 'package:ai_companion_localfirst/core/storage/portable_companion_storage.dart';
import 'package:ai_companion_localfirst/core/storage/shared_media_lock.dart';
import 'package:ai_companion_localfirst/core/storage/snapshot_restore_journal.dart';
import 'package:ai_companion_localfirst/core/sync/snapshot_restore_coordinator.dart';
import 'package:ai_companion_localfirst/core/sync/snapshot_album_summary.dart';
import 'package:ai_companion_localfirst/core/sync/snapshot_service.dart';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/features/singing/singing_models.dart';
import 'package:ai_companion_localfirst/features/singing/singing_request.dart';
import 'package:ai_companion_localfirst/features/transfer/backup_media_summary.dart';
import 'package:ai_companion_localfirst/features/transfer/transfer_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'r02_recording_recovery_cases.dart';
import 'r03_takeover_cases.dart';
import 'r04_device_event_cases.dart';
import 'r03_post_turn_cases.dart';
import 'r03_calendar_cases.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final Directory root;
  @override
  Future<String?> getTemporaryPath() async => root.path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  group('local recordings across restores', registerRecordingRecoveryCases);
  group('device takeover', registerTakeoverCases);
  group('device event privacy', registerR04DeviceEventCases);
  group('post-turn handoff', registerR03PostTurnCases);
  group('calendar restore', registerR03CalendarCases);
  group('local backup results', _mediaResults);
  group('backup page', _backupPageTests);
}

void _mediaResults() {
  SnapshotMetadata sample({required bool light, int missing = 0,
    int album = 3, int fixed = 0, int shared = 0, int eligible = 3,
    int verified = 2, int previews = 2, SnapshotAlbumSummary? summary}) {
    return SnapshotMetadata(
      snapshotId: 'test',
      lineageId: 'test',
      sourceDeviceId: 'test',
      sourceGeneration: 1,
      targetActivationGeneration: 2,
      stateSha256: 'hash',
      stateBytes: 100,
      schemaVersion: 67,
      createdAt: DateTime.utc(2026),
      protocolVersion: 8,
      archiveKind: SnapshotArchiveKind.backup,
      lightweight: light,
      imageCount: eligible,
      albumSummary: summary ?? SnapshotAlbumSummary(
        bundled: light ? album - previews : album, local: light ? previews : 0, missing: 0,
      ),
      albumOriginalCount: album,
      fixedAlbumImageCount: fixed,
      chatPreviewCount: shared,
      libraryImageCount: verified,
      includedImageCount: light ? eligible - previews : eligible,
      externalImageCount: light ? previews : 0,
      unresolvedImageCount: summary?.unresolved ?? 0,
      previewOnlyCount: summary?.unresolved ?? 0,
      songCount: 4,
      librarySongCount: light ? 4 - missing : 1,
      missingSongCount: missing,
      bundledSongCount: light ? 0 : 4 - missing,
    );
  }

  test('R27.1 saved, staged and restored counts use the entire album', () {
    final index = {for (var i = 0; i < 97; i++) 'p$i': {'sha256': 'o$i'}};
    SnapshotMetadata operation({bool saving = false, int missing = 0}) {
      String id(int i) => i < (saving ? 97 : missing) ? 'p$i' : 'o$i';
      final files = {for (var i = 0; i < 109; i++) 'originals/${id(i)}.png': id(i)};
      final summary = SnapshotAlbumSummary.count(
        tables: {
          'companion_album_candidates': [
            for (var i = 0; i < 109; i++) {
              'lifecycle_state': 'saved', 'blob_id': id(i), 'original_status': 'stored',
              'original_path': 'media/originals/${id(i)}.png', 'original_content_sha256': id(i),
            },
          ],
          'settings': [
            for (var i = 0; i < missing; i++) {'key': 'generated_preview_v1:p$i', 'value': 'o$i'},
          ],
        },
        mediaFiles: files, albumFiles: const {}, previews: index, exporting: saving,
      );
      return sample(light: true, album: 109, fixed: 1, eligible: 108, verified: 108,
          previews: 97, summary: summary);
    }
    final saved = backupMediaSummary(operation(saving: true));
    expect(saved.details, startsWith('相册原图已核实 109/109 张。\n随档原图 12 张，另 97 张随档保存预览'));
    expect(saved.details, isNot(contains('108/108')));
    final review = restoreMediaSummary(operation(), restored: false);
    expect(review, startsWith('相册原图已核实 109/109 张'));
    expect(review, isNot(contains('已恢复')));
    final done = restoreMediaSummary(operation(), restored: true);
    expect(done, startsWith('相册原图已恢复 109/109 张。\n随档原图 12 张，本机找回 97 张。'));
    expect(done, isNot(contains('相册外')));
    final partial = restoreMediaSummary(operation(missing: 3), restored: true);
    expect(partial, startsWith('相册原图已恢复 106/109 张。\n随档原图 12 张，本机找回 94 张，3 张仅有预览。'));
    expect(partial, contains('重新授权'));
    expect(restoreMediaSummary(sample(light: false, album: 109, eligible: 108,
        verified: 108, fixed: 1), restored: true), startsWith('相册原图已恢复 109/109 张。\n随档原图 109 张。'));
  });

  test('R27.1 duplicate, pending, missing and non-album images stay separate', () {
    const legacy = {'lifecycle_state': 'saved', 'original_path': 'originals/old.jpg'};
    final summary = SnapshotAlbumSummary.count(
      tables: const {
        'companion_album_candidates': [
          legacy,
          {'lifecycle_state': 'saved', 'blob_id': 'old', 'original_status': 'stored',
            'original_path': 'media/originals/old.png', 'original_content_sha256': 'old'},
          {'lifecycle_state': 'saved', 'original_path': 'originals/missing.jpg'},
          {'lifecycle_state': 'soft_deleted'},
          {'lifecycle_state': 'candidate'},
          {'lifecycle_state': 'saved', 'nsfw': 1},
        ],
      },
      mediaFiles: const {'originals/old.png': 'old'}, albumFiles: const {'originals/old.jpg': 'old'},
      previews: const {'p': {'sha256': 'original'}, 'alias': {'sha256': 'old'}}, exporting: false,
    );
    final done = restoreMediaSummary(sample(light: true, summary: summary), restored: true);
    expect(done, contains('相册原图已恢复 1/2 张'));
    expect(done, contains('相册共 4 条，1 条待删除、1 条重复引用'));
    expect(done, contains('相册外图片从本机找回 1 张原图'));
    expect(done, contains('1 张在备份前就缺少原图'));
  });

  test('R26.5.2 separates album totals, protected originals and shared chat previews', () {
    final light = backupMediaSummary(sample(light: true, album: 4, fixed: 1, shared: 1));
    expect(light.details, startsWith('相册原图已核实 4/4 张'));
    expect(light.details, contains('1 张固定保留原图'));
    expect(light.details, contains('图片库中有 1 张未核实'));
    expect(light.details, contains('随档原图 2 张，另 2 张随档保存预览'));
    expect(light.details, contains('1 张预览图与聊天记录共用'));
    expect(light.details, isNot(contains('相册外')));
    final full = backupMediaSummary(sample(light: false, album: 3, fixed: 1));
    expect(full.details, startsWith('相册原图已核实 3/3 张。\n随档原图 3 张。'));
    expect(full.details, contains('另有 1 张相册外图片，随档原图 1 张'));
    expect(full.details, isNot(contains('与聊天记录共用')));
  });

  test('light export distinguishes original fallbacks from unverified audio', () {
    final report = backupMediaSummary(sample(light: true, missing: 1));
    expect(report.details, contains('图片库中有 1 张未核实，已随档保存原图'));
    expect(report.details, contains('随档原图 1 张，另 2 张随档保存预览'));
    expect(report.details, contains('歌曲库已核实 3/4 首'));
    expect(report.details, contains('仅保存歌曲记录'));
    expect(report.warning, contains('1 首录音没有核实到歌曲库副本'));
    expect(backupMediaSummary(sample(light: true)).warning, isEmpty);
  });

  test('full export counts bundled recordings even with no library match', () {
    final report = backupMediaSummary(sample(light: false));
    expect(report.details, contains('随档原图 3 张'));
    expect(report.details, contains('歌曲库已核实 1/4 首'));
    expect(report.details, contains('随包保存 4 首录音'));
    expect(report.warning, isEmpty);
    final incomplete = backupMediaSummary(sample(light: false, missing: 2));
    expect(incomplete.warning, contains('2 首录音未能随包保存'));
    expect(incomplete.details, contains('随包保存 2 首录音'));
  });
}

void _backupPageTests() {
  late AppDatabase db;
  late Directory root;
  late PathProviderPlatform previousPaths;
  final calls = <String>[];
  Completer<void>? filePicker;
  var attempts = '[]';
  String? checkPack;
  String? processEpoch;
  const previousProcess = 'mxi6p4pc-11111111-1111-4111-8111-111111111111';
  const currentProcess = 'mxi6p9b4-22222222-2222-4222-8222-222222222222';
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
    processEpoch = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'runtimeProcessEpoch') return processEpoch;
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
  test('old QQ fallback media token is recovered only at journal entry', () async {
    processEpoch = currentProcess;
    const key = SharedMediaLock.leaseKey;
    const token = 'dart-172000:11111111-1111-4111-8111-111111111111|1';
    await db.setSetting(key, token);
    final before = await db.localLeaseDiagnostic(key);
    expect(before['ownerCategory'], 'legacy');
    expect(before['expiredButProtected'], isTrue);
    expect(jsonEncode(before), isNot(contains('172000')));
    expect(await db.tryAcquireLocalLease(key), isFalse);
    expect(await db.getSetting(key), token);
    final coordinator = SnapshotRestoreCoordinator(db, PortableCompanionStorage(),
        journal: SnapshotRestoreJournal(root));
    await coordinator.ensureRecovered().timeout(const Duration(seconds: 5));
    expect(await db.getSetting(key), '0');
    await coordinator.ensureRecovered().timeout(const Duration(seconds: 5));
    expect(calls.where((e) => e == 'noteLeaseRecovery'), hasLength(1));
    expect(await SharedMediaLock.run(() async => 42, db: db), 42);
  });

  test('media recovery preserves live and malformed ownership across expiry', () async {
    processEpoch = currentProcess;
    const key = SharedMediaLock.leaseKey;
    const nonce = '33333333-3333-4333-8333-333333333333';
    for (final raw in [
      '$currentProcess:$nonce|1', 'other:$nonce|1', 'dart-unknown:$nonce|1',
      'dart-234:broken|1', '$previousProcess:$nonce|broken', '1',
    ]) {
      await db.setSetting(key, raw);
      expect(await db.tryAcquireLocalLease(key, allowLegacyRecovery: true), isFalse);
      expect(await db.getSetting(key), raw);
    }
    await db.setSetting(key, '$previousProcess:$nonce|9999999999999');
    expect(await db.tryAcquireLocalLease(key), isTrue);
    expect((await db.localLeaseDiagnostic(key))['ownerCategory'], 'current');
    await db.releaseLocalLease(key);
    expect(await db.getSetting(key), '0');
  });

  test('recovery may replace orphaned media but cannot skip an incomplete restore', () async {
    processEpoch = currentProcess;
    const key = SharedMediaLock.leaseKey;
    await db.setSetting(key, 'dart-57:11111111-1111-4111-8111-111111111111|1');
    await db.setSetting(SnapshotRestoreCoordinator.pendingKey, 'pending');
    final coordinator = SnapshotRestoreCoordinator(db, PortableCompanionStorage(),
        journal: SnapshotRestoreJournal(root));
    await expectLater(coordinator.recoverIfPending().timeout(const Duration(seconds: 5)),
        throwsA(isA<SnapshotRecoveryRequired>()));
    expect(await db.getSetting(SnapshotRestoreCoordinator.pendingKey), 'pending');
    expect(await db.getSetting(key), '0');
  });

  test('lease report distinguishes deadline, actual blocker and protected media', () async {
    processEpoch = currentProcess;
    const writer = 'immersive_room_lease';
    const media = SharedMediaLock.leaseKey;
    const nonce = '33333333-3333-4333-8333-333333333333';
    await db.setSetting(writer, '$previousProcess:$nonce|9999999999999');
    await db.setSetting(media, '$currentProcess:$nonce|1');
    final report = await db.localLeaseDiagnostics(const [
      ...AppDatabase.transferWriterLeaseKeys, media, SnapshotRestoreCoordinator.leaseKey,
    ]);
    expect(report[writer]!['held'], isTrue);
    expect(report[writer]!['blocksTransfer'], isFalse);
    expect(report[media]!['held'], isFalse);
    expect(report[media]!['expiredButProtected'], isTrue);
    expect(report[SnapshotRestoreCoordinator.leaseKey]!['ownerCategory'], 'none');
    expect(jsonEncode(report), isNot(contains(nonce)));
    expect(jsonEncode(report), isNot(contains(currentProcess)));
    expect(jsonEncode(report), isNot(contains(previousProcess)));
  });

  for (final saving in [false, true]) {
    test('manual export restart distinguishes unoffered and ambiguous files, saving=$saving', () async {
      final path = '${root.path}/handoff.db';
      processEpoch = previousProcess;
      final before = await AppDatabase.createForTesting(databaseFactoryFfi, path: path);
      final token = await before.acquireTransferFreeze(purpose: 'manual_export');
      final reserved = await before.reserveTransferSnapshot('outbound');
      if (saving) expect(await before.markManualExportSaving(token, 'outbound'), isTrue);
      expect((await before.transferPageState()).interrupted, isNull);
      expect(await before.recoverAbandonedBackupFreeze(), isFalse);
      await before.closeForTesting();

      processEpoch = currentProcess;
      final after = await AppDatabase.createForTesting(databaseFactoryFfi,
          path: path, reopenExisting: true);
      addTearDown(after.closeForTesting);
      expect(await after.recoverAbandonedBackupFreeze(), !saving);
      expect(await after.brainWorkAllowed(), !saving);
      if (saving) {
        expect(await after.releaseTransferFreeze(token), isFalse);
        expect(await after.cancelPreparedTransferSnapshot('outbound'), isFalse);
        await expectLater(after.acquireTransferFreeze(purpose: 'manual_import'), throwsStateError);
        await expectLater(after.enterLocalStandby(), throwsStateError);
        final unknown = (await after.transferPageState()).interrupted!;
        await after.resolveInterruptedExport(unknown, stayOnThisDevice: true);
        await expectLater(after.resolveInterruptedExport(unknown, stayOnThisDevice: false),
            throwsStateError);
      }
      expect(await after.brainWorkAllowed(), isTrue);
      expect(await after.getSetting('pending_outbound_snapshot_id'), '');
      expect((await after.transferStateIdentity()).generation, reserved.generation + 1);
      final own = await after.acquireTransferFreeze(purpose: 'backup_export');
      expect(await after.releaseTransferFreeze(token), isFalse);
      expect(await after.ownsTransferFreeze(own), isTrue);
    });
  }

  test('save callback must own the reservation and a delivered package leaves standby', () async {
    final first = await db.acquireTransferFreeze(purpose: 'manual_export');
    await db.reserveTransferSnapshot('first');
    expect(await db.markManualExportSaving(first, 'first'), isTrue);
    expect(await db.cancelPreparedTransferSnapshot('first', pickerOwner: 'wrong'), isFalse);
    expect(await db.cancelPreparedTransferSnapshot('first', pickerOwner: first), isTrue);
    expect(await db.brainWorkAllowed(), isTrue);
    final next = await db.acquireTransferFreeze(purpose: 'manual_export');
    final state = await db.reserveTransferSnapshot('second');
    expect(await db.markManualExportSaving(next, 'second'), isTrue);
    Future<void> complete(String token) => db.pauseAfterManualTransferExport(
        pickerOwner: token, snapshotId: 'second',
        lineageId: state.lineageId, generation: state.generation);
    await expectLater(complete(first), throwsStateError);
    await complete(next);
    expect(await db.cancelPreparedTransferSnapshot('second', pickerOwner: next), isFalse);
    expect(await db.brainWorkAllowed(), isFalse);
    expect((await db.transferPageState()).interrupted, isNull);
    final incoming = await db.acquireTransferFreeze(purpose: 'manual_import');
    await expectLater(db.forceLocalBrainTakeover(), throwsStateError);
    expect(await db.releaseTransferFreeze(incoming), isTrue);
    expect(await db.forceLocalBrainTakeover(), state.generation + 1);
  });

  test('failed save after picker remains fenced until an explicit choice', () async {
    final token = await db.acquireTransferFreeze(purpose: 'manual_export');
    await db.reserveTransferSnapshot('unknown');
    expect(await db.markManualExportSaving(token, 'unknown'), isTrue);
    expect(await db.markManualExportUnknown(token, 'unknown'), isTrue);
    final pending = (await db.transferPageState()).interrupted!;
    expect(await db.releaseTransferFreeze(token), isFalse);
    await db.resolveInterruptedExport(pending, stayOnThisDevice: false);
    expect(await db.getSetting('active_brain'), '0');
    expect(await db.brainWorkAllowed(), isFalse);
    expect((await db.transferPageState()).interrupted, isNull);
  });

  test('legacy reservation with dropped lock can be recovered without a new export', () async {
    processEpoch = currentProcess;
    await db.setSettingsAtomically({
      'pending_outbound_snapshot_id': 'legacy', 'pending_outbound_generation': '5',
      'state_generation': '5', 'transfer_lock': '0', 'transfer_lock_owner': '',
    });
    await db.recoverAbandonedBackupFreeze();
    expect(await db.brainWorkAllowed(), isFalse);
    await expectLater(db.acquireTransferFreeze(purpose: 'backup_restore'), throwsStateError);
    final pending = (await db.transferPageState()).interrupted!;
    await db.resolveInterruptedExport(pending, stayOnThisDevice: true);
    expect(await db.getSetting('state_generation'), '6');
    expect(await db.brainWorkAllowed(), isTrue);
  });

  testWidgets('standby cannot start the ordinary picker or export', (tester) async {
    await tester.runAsync(() async {
      await db.enterLocalStandby();
      await show(tester, standby: true);
      for (final title in ['轻量备份', '恢复备份', '保存完整存档', '图片库与歌曲库']) {
        await tester.tap(find.text(title));
      }
      await tester.pumpAndSettle();
      expect(find.text('本地歌曲库'), findsNothing);
      expect(calls, isNot(contains('openPlainBackup')));
      expect(calls, isNot(contains('savePlainBackup')));
      expect(await db.getSetting('transfer_lock'), '0');
      await tester.pumpWidget(const SizedBox());
    });
  });

  test('backup skips only abandoned process writers, never a live sibling engine', () async {
    // Use real lease acquisition and an on-disk reopen. No expiry or
    // post-restart worker activity is required to unblock the backup.
    final path = '${root.path}/writers.db';
    const key = 'immersive_archive_lease_until';
    processEpoch = previousProcess;
    final old = await AppDatabase.createForTesting(databaseFactoryFfi, path: path);
    expect(await old.tryAcquireLocalLease(key, holdFor: const Duration(minutes: 15)), isTrue);
    final token = await old.getSetting(key);
    expect(token, startsWith('$previousProcess:'));
    await old.closeForTesting();

    processEpoch = currentProcess;
    final main = await AppDatabase.createForTesting(databaseFactoryFfi,
        path: path, reopenExisting: true);
    addTearDown(main.closeForTesting);
    final sibling = await AppDatabase.createForTesting(databaseFactoryFfi,
        path: path, reopenExisting: true);
    addTearDown(sibling.closeForTesting);
    const live = 'long_running_maintenance_lease';
    expect(await sibling.tryAcquireLocalLease(live), isTrue);
    final freeze = await main.acquireTransferFreeze(purpose: 'backup_export');
    expect(await main.blockingTransferWriter(), live);
    await sibling.releaseLocalLease(live);
    expect(await main.blockingTransferWriter(), isNull);
    expect(await main.isLocalLeaseHeld(key), isTrue);
    expect(await main.getSetting(key), token);
    expect(await main.releaseTransferFreeze(freeze), isTrue);
  });

  test('restore waits for unexpired legacy and unidentified writers', () async {
    processEpoch = currentProcess;
    const key = 'post_turn_memory_lease';
    const nonce = '33333333-3333-4333-8333-333333333333';
    final until = DateTime.now().add(const Duration(minutes: 12)).millisecondsSinceEpoch;
    final freeze = await db.acquireTransferFreeze(purpose: 'backup_restore');
    for (final raw in [
      '$until',
      'dart-123:$nonce|$until',
      'unknown:$nonce|$until',
      '$previousProcess:broken|$until',
      '$currentProcess:$nonce|$until',
    ]) {
      await db.setSetting(key, raw);
      expect(await db.blockingTransferWriter(), key);
    }
    await db.setSetting(key, 'dart-123:$nonce|1');
    expect(await db.blockingTransferWriter(), isNull);
    expect(await db.releaseTransferFreeze(freeze), isTrue);
  });

  test('no native process proof keeps active deadlines and strict locks intact', () async {
    const key = 'immersive_room_lease';
    final until = DateTime.now().add(const Duration(minutes: 10)).millisecondsSinceEpoch;
    final raw = '$previousProcess:33333333-3333-4333-8333-333333333333|$until';
    await db.setSetting(key, raw);
    expect(await db.blockingTransferWriter(), key);
    await db.setSetting(key, '0');
    for (final install in ['shared_media_files_lease_v1', 'snapshot_restore_lease_v1']) {
      await db.setSetting(install, raw);
      expect(await db.blockingTransferWriter(), isNull);
      expect(await db.getSetting(install), raw);
    }
  });

  const revision = AppDatabase.singingAuthorityRevisionKey;
  Future<SingingJob> stageSong(String status) async {
    final owner = (await db.captureBrainWorkFence(settingKeys: [revision]))!;
    final song = SingingJob(
      id: SingingJob.idForRequest('backup-song'),
      requestId: 'backup-song',
      title: 'Test recording',
      aCappella: false,
      status: status,
      scope: await db.getSetting(AppDatabase.videoRestoreScopeKey) ?? '',
      executionIdentity: {...owner.identity, ...owner.expectedSettings},
      attempt: '11111111-1111-4111-8111-111111111111',
      createdAt: DateTime.now().millisecondsSinceEpoch,
    );
    await db.setSetting('singing_record_v1:${song.id}', jsonEncode(song.toMap()));
    return song;
  }

  test('ordinary export defers before revoking an active song, then succeeds', () async {
    await db.setSetting(revision, 'live-song');
    final owner = (await db.captureBrainWorkFence(settingKeys: [revision]))!;
    for (final status in ['queued', 'running']) {
      final job = await stageSong(status);
      await expectLater(db.acquireTransferFreeze(purpose: 'backup_export'),
          throwsA(isA<BackupSongInProgress>()));
      expect(await db.getSetting('transfer_lock'), '0');
      expect(await db.getSetting(revision), 'live-song');
      expect(await db.setSettingsAtomically({
        'singing_record_v1:${job.id}':
            jsonEncode(job.update(status: 'completed').toMap()),
      }, workFence: owner), isTrue);
    }
    final token = await db.acquireTransferFreeze(purpose: 'backup_export');
    expect(await db.releaseTransferFreeze(token), isTrue);
    expect(await db.brainWorkFenceCurrent(owner), isFalse);
  });

  test('accepted song survives export request, but restore retires it', () async {
    const id = 'accepted-for-backup';
    const key = '${AppDatabase.pendingSongPrefix}$id';
    const request = SingingRequest('test song', aCappella: false);
    await db.createGenerationTurn(
      user: ChatMessage(id: id, role: 'user', content: 'test song', createdAt: DateTime.now()),
      assistantMessageId: 'answer',
      model: 'test',
      reasoningEffort: 'high',
      singingIntent: request.toMap(),
    );
    final receipt = await db.getSetting(key);
    expect(receipt, isNotNull);
    await expectLater(db.acquireTransferFreeze(purpose: 'backup_export'),
        throwsA(isA<BackupSongInProgress>()));
    expect(await db.getSetting(key), receipt);
    final owner = (await db.captureBrainWorkFence(settingKeys: [revision]))!;
    await stageSong('running');
    final restore = await db.acquireTransferFreeze(purpose: 'backup_restore');
    expect(await db.releaseTransferFreeze(restore), isTrue);
    expect(await db.brainWorkFenceCurrent(owner), isFalse);
    // Neither the receipt nor the running row has been cleaned up yet.
    final token = await db.acquireTransferFreeze(purpose: 'backup_export');
    expect(await db.releaseTransferFreeze(token), isTrue);
  });

  test('old-scope jobs and requests awaiting consent do not block ordinary backups', () async {
    await db.setSetting('${AppDatabase.pendingSongPrefix}invalid', '{');
    await stageSong('running');
    await db.setSetting(AppDatabase.videoRestoreScopeKey, 'replaced');
    final token = await db.acquireTransferFreeze(purpose: 'backup_export');
    expect(await db.releaseTransferFreeze(token), isTrue);
    for (final status in ['failed', 'interrupted', 'awaiting_segment', 'awaiting_confirmation']) {
      await stageSong(status);
      final freeze = await db.acquireTransferFreeze(purpose: 'backup_export');
      expect(await db.releaseTransferFreeze(freeze), isTrue);
    }
  });

  testWidgets('saving during a recording leaves the worker running and the page usable',
      (tester) async {
    await tester.runAsync(() async {
      await stageSong('running');
      await show(tester);
      await tester.tap(find.text('保存完整存档'));
      await waitForUi(tester, find.textContaining('本次未开始备份'));
      await tester.pumpAndSettle();
      expect(calls, isNot(contains('savePlainBackup')));
      expect(await db.getSetting('transfer_lock'), '0');
      expect(find.byType(LinearProgressIndicator), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  });

  testWidgets('backup actions stay in place while picking and after cancel',
      (tester) async {
    await tester.runAsync(() async {
      await show(tester);
      final title = find.text('备份与恢复');
      expect(tester.widget<Text>(title).style,
          Theme.of(tester.element(title)).textTheme.headlineSmall);
      final save = find.text('轻量备份');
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

  testWidgets('two export sizes share one restore and one local library menu',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(340, 760);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    // Only the database-backed setup needs real IO. Keep the sheet animation,
    // geometry and assertions on the widget tester's own clock.
    await tester.runAsync(() async {
      await show(tester);
      // Wait for the initial page read before the test removes its temp DB.
      await db.transferPageState();
    });
    await tester.pumpAndSettle();
    Rect button(String text) => tester.getRect(find.ancestor(
      of: find.text(text),
      matching: find.byWidgetPredicate((widget) => widget is OutlinedButton),
    ));
    final light = button('轻量备份');
    final restore = button('恢复备份');
    final full = button('保存完整存档');
    expect(light.top, restore.top);
    expect(full.top, greaterThan(light.bottom));
    expect(full.left, light.left);
    expect(full.right, restore.right);
    expect(find.text('保存备份'), findsNothing);
    expect(find.text('图片库与轻量备份'), findsNothing);
    await tester.tap(find.text('图片库与歌曲库'));
    await tester.pumpAndSettle();
    expect(find.text('Download/小鲸鱼图片库/'), findsOneWidget);
    expect(find.text('Download/小鲸鱼歌曲库/'), findsOneWidget);
    expect(find.textContaining('云端'), findsNothing);
    expect(calls, isNot(contains('savePlainBackup')));
    expect(tester.takeException(), isNull);
    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();
    expect(find.text('Download/小鲸鱼歌曲库/'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('backup entry retains file restore and never starts nearby', (tester) async {
    await tester.runAsync(() async {
      await show(tester);
      expect(find.textContaining('备份会自动校验'), findsOneWidget);
      expect(find.text('轻量备份'), findsOneWidget);
      expect(find.text('保存完整存档'), findsOneWidget);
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
      await waitForUi(tester, find.text('另一台已下线，接管'));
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
