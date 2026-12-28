import 'package:ai_companion_localfirst/features/singing/singing_service.dart';
import 'package:ai_companion_localfirst/core/storage/snapshot_song_install.dart';
import 'package:ai_companion_localfirst/core/storage/snapshot_restore_journal.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'support/singing_wave.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_photo_library.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_keepsakes.dart';
import 'package:ai_companion_localfirst/features/video/video_records.dart';
import 'package:ai_companion_localfirst/core/sync/snapshot_restore_coordinator.dart';
import 'package:ai_companion_localfirst/core/stickers/collected_sticker_archive.dart';
import 'package:ai_companion_localfirst/core/stickers/collected_sticker_storage.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_activity_media.dart';
import 'package:ai_companion_localfirst/core/mcp/mcp_protocol.dart';
import 'package:ai_companion_localfirst/core/database/cedar_media_schema.dart';
import 'package:ai_companion_localfirst/core/models/room_background_config.dart';
import 'package:ai_companion_localfirst/core/storage/room_background_storage.dart';
import 'package:ai_companion_localfirst/core/database/conversation_history_catalog.dart';
import 'package:ai_companion_localfirst/core/history/conversation_history_reader.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'support/cedar_task_fixture.dart';
import 'r02_media_recovery_cases.dart';
import 'r03_limits_cases.dart';
import 'r04_connection_restore_cases.dart';
import 'r03_space_cases.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:ai_companion_localfirst/core/storage/generated_image_library.dart';
import 'package:ai_companion_localfirst/core/sync/generated_image_snapshot.dart';
import 'package:ai_companion_localfirst/core/sync/snapshot_space_guard.dart';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:ai_companion_localfirst/core/stickers/sticker_pack_storage.dart';
import 'package:ai_companion_localfirst/core/storage/message_attachment_storage.dart';
import 'package:ai_companion_localfirst/core/storage/media_storage_optimizer.dart';
import 'package:ai_companion_localfirst/core/storage/shared_media_lock.dart';
import 'package:ai_companion_localfirst/core/models/message_attachment.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_play_session_policy.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_timed_play_task.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_toy_activity.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/storage/portable_companion_storage.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/core/sync/snapshot_service.dart';
import 'package:ai_companion_localfirst/core/sync/snapshot_archive_limits.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _barrierTimeout = Duration(seconds: 30);

Future<void> _waitForBarrier<T>(
  Future<void> entered,
  Future<T> operation,
) => Future.any<void>([
  entered,
  operation.then<void>((_) {
    throw StateError('Operation completed before reaching its test barrier');
  }),
]).timeout(_barrierTimeout);

// Cleanup observes failures immediately; the body still awaits each original
// operation and retains its assertions, so cleanup cannot turn a failure green.
Future<void> _drainForCleanup<T>(Future<T> operation) async {
  try {
    await operation.timeout(_barrierTimeout);
  } catch (_) { /* Preserve the original test failure during cleanup. */ }
}

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final Directory root;
  @override
  Future<String?> getTemporaryPath() async => p.join(root.path, 'temp');
  @override
  Future<String?> getApplicationSupportPath() async =>
      p.join(root.path, 'support');
}

class _Native extends NativePortableBackend {
  _Native(this.models);
  final Directory models;
  Map<String, dynamic> prefs = {
    'caicai_stage': {'motionSpeed': 1.2, 'legPivot': .87},
    'overlay_state': {'pet_motion_mode': 'half_left'},
    'companion_runtime': {'overlay_user_enabled': true},
  };
  Map<String, dynamic>? before;
  bool failApply = false;
  bool failFinishOnce = false;
  bool busy = false;
  int applyCount = 0;
  bool? restoredModels;
  @override
  Future<NativePortableSnapshot> begin({bool exporting = false}) async {
    if (busy) throw StateError('busy');
    busy = true;
    before = Map<String, dynamic>.from(jsonDecode(jsonEncode(prefs)));
    return NativePortableSnapshot('lease', models, prefs);
  }

  @override
  Future<void> validateModels(
    NativePortableSnapshot snapshot,
    Directory directory,
  ) async {
    if (await directory.exists() &&
        !(await directory.list().isEmpty) &&
        !await File(p.join(directory.path, '女仆', 'model.moc3')).exists()) {
      throw const FormatException('missing model');
    }
  }

  @override
  Future<void> validatePreferences(Map<String, dynamic> preferences) async {
    const old = {'caicai_stage', 'overlay_state', 'companion_runtime'};
    const profiles = {...old, 'deepseek_stage', 'deepseek_appearance',
      'deepseek_motion', 'caicai_appearance', 'live2d_profiles_v1'};
    final expected = preferences.length == old.length ? old : profiles;
    if (preferences.length != expected.length ||
        !preferences.keys.toSet().containsAll(expected)) {
      throw const FormatException('prefs');
    }
  }

  @override
  Future<void> apply(
    NativePortableSnapshot snapshot,
    Map<String, dynamic> preferences, {
    bool restoreModels = true,
  }) async {
    applyCount++;
    restoredModels = restoreModels;
    prefs = Map<String, dynamic>.from(jsonDecode(jsonEncode(preferences)));
    if (failApply) throw StateError('simulated native preference failure');
  }

  @override
  Future<void> finish(
    NativePortableSnapshot snapshot, {
    required bool commit,
  }) async {
    if (!commit) prefs = before!;
    busy = false;
    if (commit && failFinishOnce) {
      failFinishOnce = false;
      throw StateError('simulated failure after database commit');
    }
  }
}

class _ExportBarrier extends PortableCompanionStorage {
  _ExportBarrier({required super.native, required super.secure});
  final captured = Completer<void>();
  final release = Completer<void>();
  @override
  Future<PortableExport> exportTo(Directory directory, NativePortableSnapshot snapshot) async {
    // Production exportAll has already completed when this method is called.
    captured.complete();
    await release.future.timeout(_barrierTimeout);
    return super.exportTo(directory, snapshot);
  }
}

class _NoOriginalSpace extends SnapshotSpaceGuard {
  @override
  Future<void> requireRoom(String stage, int extraBytes, {int files = 0}) async {
    if (stage == '恢复原图') throw const FileSystemException('insufficient space for original');
  }
}

class _LocalImages extends GeneratedImageLibrary {
  _LocalImages(AppDatabase db) : super(db);
  bool verified = true;
  bool libraryOn = true;
  List<int>? bytes;
  int reads = 0;

  @override
  Future<bool> get enabled async => libraryOn;

  @override
  Future<bool> verifyCopy(String sha) async => verified;

  @override
  Future<bool> canReadOriginal(String sha) async {
    final data = bytes;
    return data != null && sha256.convert(data).toString() == sha;
  }

  @override
  Future<bool> copyOriginal(String sha, File output) async {
    reads++;
    final data = bytes;
    if (data == null) return false;
    await output.writeAsBytes(data);
    return true;
  }
}

Future<Uint8List> _stripedPicture({int width = 512}) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  final paint = ui.Paint();
  for (var y = 0; y < 512; y++) {
    paint.color = ui.Color(0xff000000 | ((y * 679117) & 0xffffff));
    canvas.drawRect(ui.Rect.fromLTWH(0, y.toDouble(), width.toDouble(), 1), paint);
  }
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, 512);
  try {
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    return data!.buffer.asUint8List();
  } finally {
    image.dispose();
    picture.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late Directory root;
  late AppDatabase db;
  late _Native native;
  late SecureConfig secure;
  late PortableCompanionStorage portable;
  late SnapshotService service;
  late PathProviderPlatform previousPaths;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('portable-v7-test');
    await Directory(p.join(root.path, 'temp')).create();
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root);
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    native = _Native(Directory(p.join(root.path, 'native', 'current')));
    FlutterSecureStorage.setMockInitialValues({
      'deepseek_api_key': 'LOCAL_SECRET_KEEP',
      'cedar_toy_token': 'LOCAL_CEDAR_KEEP',
      'openrouter_jev_api_key': 'LOCAL_JEV_KEEP',
    });
    secure = SecureConfig.forTesting(const FlutterSecureStorage());
    portable = PortableCompanionStorage(
      stickers: StickerPackStorage(db:db),
      native: native,
      secure: secure,
      stickerDirectory: Directory(
        p.join(root.path, 'support', 'sticker_packs'),
      ),
    );
    service = SnapshotService(db, portableStorage: portable);
    await db.setSetting('transfer_lock', '1');
    await db.setSetting('active_brain', '1');
  });
  tearDown(() async {
    PathProviderPlatform.instance = previousPaths;
    await db.closeForTesting().timeout(_barrierTimeout);
    await root.delete(recursive: true);
  });
  Future<void> fixture() async {
    // Structural bytes only: these models are not rendered or distributed.
    final file = File(p.join(native.models.path, '女仆', 'model.moc3'));
    await file.parent.create(recursive: true);
    await file.writeAsBytes([0, 1, 2, 3, 255]);
    final pack = Directory(
      p.join((await portable.stickerRoot).path, 'fixture-pack'),
    );
    await Directory(p.join(pack.path, 'memes')).create(recursive: true);
    await File(p.join(pack.path, 'manifest.json'))
        .writeAsString('{"id":"fixture-pack","name":"Fixture"}');
    final index = await databaseFactoryFfi.openDatabase(
      p.join(pack.path, 'index.db'),
    );
    await index.execute(
      'CREATE TABLE memes(path TEXT, tag TEXT, file_name TEXT, caption TEXT, keywords TEXT)',
    );
    await index.insert('memes', {
      'path': 'memes/1.png',
      'tag': 'happy',
      'file_name': '1.png',
      'caption': 'fixture',
      'keywords': 'fixture',
    });
    await index.close();
    await File(p.join(pack.path, 'memes', '1.png')).writeAsBytes(
      base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAFklEQVR4nGP8z8DAwMDAxMDAwMDAAAANHQEDasKb6QAAAABJRU5ErkJggg==',
      ),
    );
    await secure.writeEndpoint('https://example.com/v1/chat/completions');
    await secure.writeJevEnabled(true);
    await db.setSetting('remembered_user_facts_v1', '{"fact":"中午一点吃饭"}');
    await db.setSetting('caicai_jev_motion', '0');
  }

  Future<Archive> decode(String path) async =>
      ZipDecoder().decodeBytes(await File(path).readAsBytes());
  Map<String, dynamic> object(Archive a, String name) =>
      Map<String, dynamic>.from(
        jsonDecode(utf8.decode(a.findFile(name)!.content as List<int>)),
      );
  Future<void> writeArchive(Archive archive, String path) async =>
      File(path).writeAsBytes(ZipEncoder().encode(archive));

  test('video archive follows ZIP timeline and rejects late or deleted results', () async {
    final records=VideoRecords(db);
    final now=DateTime.now();
    final old=await service.exportBackupBundle();
    Map<String,dynamic> share(String id,int number)=>{'id':id,'at':now.millisecondsSinceEpoch-100+number,'title':'水族馆的一天',
      'bv':'BV1234567890','cid':100+number,'number':number,'part':'第 $number 集','author':'演示作者','note':'留意结尾','reply':'第 $number 集摘要'};
    final first=share('first',1),second=share('second',2);
    final scope=await db.getSetting(AppDatabase.videoRestoreScopeKey)??'';
    expect(await records.complete(scope,first,['开头笔记','片尾笔记'],['00:10 蘑菇','01:12 水獭']),true);
    expect(await records.complete(scope,second,['第二集开头'],['第二集台词']),true);
    await records.pending(scope,{...share('active',3),'phase':'paused'});
    expect(await records.chatContext('今天天气怎么样',now),isEmpty);
    expect(await records.chatContext('这本小说的结尾呢',now),isEmpty);
    expect(await records.chatContext('BV1234567890 P1 的 1:12 呢',now),contains('水獭'));
    expect(await records.chatContext('它的结尾呢',now,previousUser:'我发给你的视频 P1'),contains('水獭'));
    expect(await records.chatContext('这个视频 P4 呢',now),isEmpty);
    expect(await records.chatContext('水族馆的一天 P1 里面的水獭呢',now),contains('01:12 水獭'));
    expect(await records.chatContext('那本小说你看完了吗',now),isEmpty);
    expect(await records.chatContext('刚才那条看完了吗',now),contains('已暂停'));
    expect(await records.chatContext('水族馆的一天 P2 讲了什么',now),contains('第二集台词'));
    await (await db.database).transaction((txn) =>
      VideoRecords.linkTurn(txn, 'active', 'receipt', now.millisecondsSinceEpoch, receipt: true));
    const transientKeys = [VideoRecords.current, 'video_chat_thread_v1', 'video_share_receipt_v1'];
    for (final key in transientKeys) {
      expect(await db.getSetting(key), isNotNull);
    }
    final kept=await service.exportBackupBundle();
    final zip=await decode(kept.filePath);
    final settings = object(zip,'state.json')['tables']['settings'] as List;
    expect(settings.where((row) => transientKeys.contains(row['key'])), isEmpty);
    await records.remove('second',scope);
    expect(await records.complete(scope,second,[],[]),false);
    final stages=<String>[];
    await service.restoreBackupBundle(old.filePath,onStage:(s) async {stages.add(s);});
    // This archive has no bound fish. The binding check still runs before
    // commit, but restoring it must never open an unrelated island inbox.
    // fishbowl_photo_recovery_v573_test covers the bound photo/memory path.
    expect(stages, containsAllInOrder([
      'attachments', 'album', 'shared_media', 'portable', 'journal', 'qq',
      'activate', 'preferences', 'secure', 'island_binding', 'database',
      'commit', 'cleanup',
    ]));
    expect(stages.where((stage) => stage.startsWith('island_')),
        orderedEquals(['island_binding']));
    expect(await records.list(),isEmpty);
    expect(await records.complete(scope,first,[],[]),false);
    await service.restoreBackupBundle(kept.filePath);
    expect((await records.list()).map((h)=>h['cid']),[102,101]);
    await records.remove('second',scope);
    expect(await records.segments('second'),hasLength(1));
    expect(await records.chatContext('刚才那条看完了吗',now),contains('第 2 集摘要'));
    expect(await records.segments('first',offset:1),['片尾笔记\n01:12 水獭']);
  });

  test('background startup reports media recovery only after the active writer releases', () async {
    final held = Completer<void>();
    final release = Completer<void>();
    final writer = SharedMediaLock.run(() async {
      held.complete();
      await release.future;
    }, db: db);
    await _waitForBarrier(held.future, writer);
    var starts = 0;
    final operation = SnapshotRestoreCoordinator(db, portable).ensureRecovered(
      onMediaAcquired: () { starts++; },
      retryLimit: const Duration(seconds: 90),
    );
    try {
      await Future<void>.delayed(Duration.zero);
      expect(starts, 0);
    } finally {
      release.complete();
      await Future.wait([writer, operation]).timeout(_barrierTimeout);
    }
    expect(starts, 1);
    expect(await db.getSetting(SharedMediaLock.leaseKey), '0');
  });

  test('orphan media staging cleanup protects previous, foreign names and live files',() async {
    final store=MessageAttachmentStorage(db:db);
    final rootDir=await store.rootDirectory;
    final source=Directory(p.join(root.path,'unpacked'));
    await source.create();
    await File(p.join(source.path,'a')).writeAsBytes([7]);
    final prepared=await store.prepareSnapshotInstall(extractedAttachments:source,expectedPaths:['originals/a'],snapshotId:'12345678-1234-4abc-8abc-1234567890ab');
    final staged=prepared.stagedDirectory;
    final paired=Directory(staged.path.replaceFirst('4abc','4def'));
    final previous=Directory(p.setExtension(paired.path,'.previous'));
    final other=Directory(p.join(rootDir.parent.path,'.chat_attachments.snapshot-foreign.staged'));
    for(final d in [paired,previous,other,rootDir]) { await d.create(recursive:true); }
    await File(p.join(rootDir.path,'live')).writeAsBytes([9]);
    expect(await SnapshotRestoreCoordinator(db,portable).recoverIfPending(),true);
    expect(await staged.exists(),false);
    for(final d in [paired,previous,other]) {expect(await d.exists(),true);}
    expect(await File(p.join(rootDir.path,'live')).readAsBytes(),[9]);
  });

  const islandImage = 'iVBORw0KGgoAAAANSUhEUgAAACAAAAAYCAIAAAAUMWhjAAAAJElEQVR4nGP8z0BbwERj80ctGLVg1IJRC0YtGLVg1IJRC6gEAPHIAS8Wxt4fAAAAAElFTkSuQmCC';
  test('immediate ZIP after room redraw skips only released pictures and leaves local recovery intact', () async {
    await db.setSetting('transfer_lock', '0');
    final storage = service.attachmentStorage;
    Future<MessageAttachment> register(String image) async {
      final draft = await storage.prepareImageBytes(
        bytes: base64Decode(image), source: 'immersive_art',
        mimeType: 'image/png', previewFromOriginal: true,
      );
      return storage.commitDraft(draft, messageId: 'scene');
    }
    final old = await register(islandImage);
    final next = await register(
      'iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAAAK0lEQVR42u3NQQEA'
      'QAQAMC6hYNJJdCX4bQWW1ROXXhwTCAQCgUAgEAgEWz7rPQHu8hmbmAAAAABJRU5ErkJggg==',
    );
    const key = 'room_art_media:room:scene:1';
    await db.setSetting(key, old.blobId);
    await db.setSetting(key, next.blobId);
    await db.setSetting('transfer_lock', '1');
    final archive = await decode((await service.exportBackupBundle()).filePath);
    final tables = object(archive,'state.json')['tables'] as Map;
    expect((tables['media_blobs'] as List).single['id'], next.blobId);
    expect(archive.findFile(old.originalPath), isNull);
    expect(archive.findFile(next.originalPath), isNotNull);
    expect(await db.mediaBlobById(old.blobId), isNotNull);
    expect(await (await storage.fileFor(old.originalPath)).exists(), isTrue);
    await db.setSetting('transfer_lock', '0');
    await db.setSetting('room_art_media:other:shared:1', old.blobId);
    await db.setSetting('transfer_lock', '1');
    final shared = await decode((await service.exportBackupBundle()).filePath);
    expect(shared.findFile(old.originalPath), isNotNull);
    expect(shared.findFile(next.originalPath), isNotNull);
  });
  void expectAlbumSummary(SnapshotMetadata metadata, {
    required int bundled, int local = 0, int missing = 0,
  }) {
    final album = metadata.albumSummary!;
    expect(album.total, bundled + local + missing);
    expect(album.available, bundled + local);
    expect(album.bundled, bundled);
    expect(album.local, local);
    expect(album.missing, missing);
  }

  Future<(_LocalImages, MessageAttachment)> generated({
    bool mixed = false,
    String? albumId = 'album-g',
    String? collectionSource,
    int width = 512,
  }) async {
    await db.setSetting('transfer_lock', '0');
    final images = _LocalImages(db);
    service = SnapshotService(db, portableStorage: portable, imageLibrary: images);
    final storage = service.attachmentStorage;
    final bytes = await _stripedPicture(width: width);
    images.bytes = bytes;
    final draft = await storage.prepareImageBytes(
      bytes: bytes,
      source: 'assistant_illustration:chat', mimeType: 'image/png',
    );
    final ref = await storage.commitDraft(draft, messageId: 'g');
    if (collectionSource == null) {
      await db.insertMessageWithAttachments(
        ChatMessage(id: 'g', role: 'assistant', content: '保留文字', createdAt: DateTime.now()), [ref],
      );
      await db.setSetting('illustration_diary_media:d', ref.blobId);
    }
    if (albumId == null) {
      await db.setSetting('transfer_lock', '1');
      return (images, ref);
    }
    final blob = (await db.mediaBlobById(ref.blobId))!;
    final sql = await db.database;
    await sql.insert('companion_album_candidates', {
      'id': albumId, 'source_kind': collectionSource ?? 'generated_illustration', 'source_id': 'g',
      'category': 'generated', 'lifecycle_state': 'saved', 'blob_id': blob.id,
      'content_sha256': blob.thumbnailSha256, 'thumbnail_path': ref.thumbnailPath,
      'original_path': ref.originalPath, 'original_content_sha256': blob.id,
      'original_mime_type': blob.mimeType, 'original_byte_size': blob.byteSize,
      'original_status': 'stored', 'width': blob.width, 'height': blob.height,
      'created_at': 1, 'updated_at': 1,
    });
    await sql.update('media_blobs', {'album_ref_count': 1}, where: 'id=?', whereArgs: [blob.id]);
    if (mixed) {
      final other = await storage.referenceSharedImage(
        await storage.fileFor(ref.originalPath), messageId: 'u', source: 'file', database: db,
      );
      await db.insertMessageWithAttachments(
        ChatMessage(id: 'u', role: 'user', content: '另一个引用', createdAt: DateTime.now()), [other],
      );
    }
    await db.setSetting('transfer_lock', '1');
    return (images, ref);
  }

  test('R20 full and light bundles keep only the selected island receipt with its bookmark', () async {
    await generated();
    await db.setSetting('transfer_lock', '0');
    const id = 'fishbowl:fish1:visit:one';
    const detail = '在书店遇到岛友。';
    final at = DateTime.now();
    await db.insertMessage(ChatMessage(id: id, role: 'assistant',
        content: '猜猜看今天碰上谁了', createdAt: at, isProactive: true,
        proactiveIntent: 'social_share'));
    final sql = await db.database;
    await IslandKeepsakes.add(sql, 'fish1', id, at.millisecondsSinceEpoch, fact: detail);
    for (final light in [false, true]) {
      await db.setSetting('transfer_lock', '1');
      final bundle = await service.exportBackupBundle(lightweight: light);
      expect(bundle.metadata.externalImageCount, light ? 1 : 0);
      await sql.delete('messages', where: 'id=?', whereArgs: [id]);
      expect(await sql.query(IslandKeepsakes.facts), isEmpty);
      expect(await service.restoreBackupBundle(bundle.filePath), isNotNull);
      expect((await sql.query(IslandKeepsakes.facts)).single,
          {'message_id': id, 'detail': detail});
    }
  });

  final wav = testSingingWave();
  final wavSha = sha256.convert(wav).toString();
  Future<File> saveTake(int i, {bool legacy = false, bool write = true}) async {
    final request = 'r265-take-$i';
    final job = SingingJob(
      id: SingingJob.idForRequest(request), requestId: request,
      attempt: '12345678-1234-4321-8123-123456789ab$i', scope: 'source',
      title: '备份测试', aCappella: true, createdAt: i,
      status: 'completed', durationMs: 100, outputSha256: legacy ? '' : wavSha,
    );
    await db.setSetting('singing_record_v1:${job.id}', jsonEncode(job.toMap()));
    final take = File(p.join(root.path, 'support', 'singing', 'songs',
        '${job.id}.${job.attempt}.wav'));
    if (write) {
      await take.parent.create(recursive: true);
      await take.writeAsBytes(wav);
    }
    return take;
  }

  test('R26.5 full restore reconstructs a distinct preview for a large original', () async {
    final (images, ref) = await generated(width: 1280);
    final blob = (await db.mediaBlobById(ref.blobId))!;
    expect(blob.thumbnailSha256, isNot(blob.id));
    final bundle = await service.exportBackupBundle();
    expectAlbumSummary(bundle.metadata, bundled: 1);
    final archive = await decode(bundle.filePath);
    expect(archive.findFile(ref.originalPath), isNotNull);
    expect(archive.findFile(ref.thumbnailPath), isNull);
    final restored = await service.restoreBackupBundle(bundle.filePath);
    expect(restored?.imported, true);
    expectAlbumSummary(restored!.metadata, bundled: 1);
    final item = (await db.companionAlbumItems()).single;
    expect(item.originalPath, ref.originalPath);
    expect(item.thumbnailPath, isNot(item.originalPath));
    expect((await db.allMessageAttachments()).single.thumbnailPath, item.thumbnailPath);
    final storage = service.attachmentStorage;
    final original = await storage.fileFor(item.originalPath);
    expect(await original.readAsBytes(), images.bytes);
    expect(await (await storage.fileFor(item.thumbnailPath)).length(), lessThan(await original.length()));
  });

  test('R26.5 offline full restore on a new device includes originals and deduplicated WAVs', () async {
    final (images, ref) = await generated();
    final first = await saveTake(1);
    final second = await saveTake(2, legacy: true);
    final bundle = await service.exportBackupBundle();
    expect(bundle.metadata.protocolVersion, 9);
    expect(bundle.metadata.bundledSongCount, 2);
    expect(bundle.metadata.missingSongCount, 0);
    expect(bundle.metadata.includedImageCount, 1);
    final archive = await decode(bundle.filePath);
    expect(archive.files.where((e) => e.name.startsWith('songs/')).length, 1);
    expect(archive.findFile('songs/$wavSha.wav')!.content, wav);
    expect(archive.findFile(ref.originalPath), isNotNull);
    if (ref.thumbnailPath != ref.originalPath) {
      expect(archive.findFile(ref.thumbnailPath), isNull);
    }
    final target = await Directory(p.join(root.path, 'blank')).create();
    await Directory(p.join(target.path, 'temp')).create();
    PathProviderPlatform.instance = _Paths(target);
    final other = await AppDatabase.createForTesting(databaseFactoryFfi,
        path: p.join(target.path, 'blank.db'));
    try {
      await other.ensureDeviceId();
      await other.setSetting('transfer_lock', '1');
      await other.setSetting('active_brain', '0');
      final fresh = SnapshotService(other, portableStorage: PortableCompanionStorage(
        native: _Native(Directory(p.join(target.path, 'native', 'current'))),
        secure: secure, stickers: StickerPackStorage(db: other),
        stickerDirectory: Directory(p.join(target.path, 'support', 'sticker_packs')),
      ));
      final result = await fresh.restoreBackupBundle(bundle.filePath,
        allowLineageReplacement: true, reviewLocalFiles: (_, rows) async {
          expect(rows, isEmpty);
          return LegacyResourceMode.keepDevice;
        });
      expect(result?.imported, true);
      for (final old in [first, second]) {
        final name = p.basename(old.path);
        final restored = File(p.join(target.path, 'support', 'singing', 'songs', name));
        expect(await restored.readAsBytes(), wav);
        expect(await other.getSetting('singing_record_v1:${name.split('.').first}'), contains(wavSha));
      }
      final album = (await other.companionAlbumItems()).single;
      expect(album.blobId, ref.blobId);
      expect(await (await fresh.attachmentStorage.fileFor(album.originalPath)).readAsBytes(), images.bytes);
      expect(await (await fresh.attachmentStorage.fileFor(album.thumbnailPath)).exists(), true);
      expect((await other.allMessageAttachments()).single.thumbnailPath, album.thumbnailPath);
    } finally {
      await other.closeForTesting();
      PathProviderPlatform.instance = _Paths(root);
    }
  });

  test('R26.5 expanded take count and size must fit even if the archive deduplicates WAVs', () async {
    await saveTake(1);
    await saveTake(2);
    final limited = SnapshotService(db, portableStorage: portable,
        archiveLimits: SnapshotArchiveLimits(maxBundledFileBytes: wav.length + 1));
    await expectLater(limited.exportBackupBundle(), throwsFormatException);
    expect(native.busy, isFalse);
  });

  test('R26.5 unavailable takes are explicit and a granted library supplies missing WAV', () async {
    await saveTake(1, write: false);
    final missing = await service.exportBackupBundle();
    expect(missing.metadata.missingSongCount, 1);
    expect(missing.metadata.bundledSongCount, 0);
    const channel = MethodChannel('ai_companion/song_library');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.arguments['sha256'], wavSha);
      if (call.method == 'verify') return true;
      expect(call.method, 'copyTo');
      await File(call.arguments['path'] as String).writeAsBytes(wav);
      return true;
    });
    try {
      final light = await service.exportBackupBundle(lightweight: true);
      expect(light.metadata.librarySongCount, 1);
      expect(light.metadata.bundledSongCount, 0);
      expect((await decode(light.filePath)).findFile('songs/$wavSha.wav'), isNull);
      final full = await service.exportBackupBundle();
      expect(full.metadata.bundledSongCount, 1);
      expect(full.metadata.missingSongCount, 0);
      expect((await decode(full.filePath)).findFile('songs/$wavSha.wav')!.content, wav);
    } finally {
      messenger.setMockMethodCallHandler(channel, null);
    }
  });

  test('R26.5 invalid audio and unrelated archive entries are rejected before activation', () async {
    final take = await saveTake(1);
    final bundle = await service.exportBackupBundle();
    for (final variant in ['missing', 'damaged', 'extra', 'wrong protocol']) {
      final zip = await decode(bundle.filePath);
      final name = 'songs/$wavSha.wav';
      if (variant == 'missing') zip.removeFile(zip.findFile(name)!);
      if (variant == 'damaged') zip.addFile(ArchiveFile(name, wav.length, testSingingWave()..[50] = 7));
      if (variant == 'extra') zip.addFile(ArchiveFile('songs/other.wav', wav.length, wav));
      if (variant == 'wrong protocol') {
        final manifest = object(zip, 'manifest.json')..['protocol_version'] = 7;
        final data = utf8.encode(jsonEncode(manifest));
        zip.addFile(ArchiveFile('manifest.json', data.length, data));
      }
      final broken = p.join(root.path, 'broken.aibackup');
      await writeArchive(zip, broken);
      await expectLater(service.restoreBackupBundle(broken), throwsFormatException);
      expect(await take.readAsBytes(), wav);
    }
  });

  test('R26.5 rollback removes only added takes and refuses to overwrite conflicts', () async {
    final kept = await saveTake(1);
    final missing = await saveTake(2);
    final full = await service.exportBackupBundle();
    await missing.delete();
    await expectLater(service.restoreBackupBundle(full.filePath, onStage: (stage) async {
      if (stage == 'database') {
        expect(await missing.readAsBytes(), wav);
        throw StateError('injected database failure');
      }
    }), throwsStateError);
    expect(await kept.readAsBytes(), wav);
    expect(await missing.exists(), false);
    await missing.writeAsBytes([1, 2, 3]);
    await db.setSetting('transfer_lock', '1');
    await expectLater(service.restoreBackupBundle(full.filePath), throwsA(isA<FileSystemException>()));
    expect(await missing.readAsBytes(), [1, 2, 3]);
    expect(await kept.readAsBytes(), wav);
  });

  test('R26.5 interrupted recording promotion replays journal on both sides of commit', () async {
    final file = await saveTake(1, write: false);
    final support = Directory(p.join(root.path, 'support'));
    final src = await Directory(p.join(root.path, 'archive')).create();
    await File(p.join(src.path, '$wavSha.wav')).writeAsBytes(wav);
    const id = '12345678-1234-4321-8123-123456789abb';
    final journal = SnapshotRestoreJournal(support);
    for (final committed in [false, true]) {
      final plan = (await SnapshotSongInstall.prepare(support, id, src, {
        p.basename(file.path): wavSha,
      }))!;
      await journal.write({'version': 1, 'id': id, 'swaps': [], 'new_songs': plan.pending});
      await plan.activate();
      final record = (await journal.read())!;
      await journal.recoverDirectories(record, committed: committed);
      await journal.recoverDirectories(record, committed: committed);
      expect(await file.exists(), committed);
      await journal.clear();
    }
  });

  test('R16.7 complete default and unverified originals remain portable', () async {
    final (images, ref) = await generated();
    final complete = await service.exportBackupBundle();
    expect(complete.metadata.protocolVersion, 7);
    expect((await decode(complete.filePath)).findFile(ref.originalPath), isNotNull);
    images.verified = false;
    final fallback = await service.exportBackupBundle(lightweight: true);
    expect(fallback.metadata.externalImageCount, 0);
    expect((await decode(fallback.filePath)).findFile(ref.originalPath), isNotNull);
    expect(images.reads, 0);
  });

  test('R26.5.1 light saves recheck the replacement URI and fall back after another deletion', () async {
    final (_, ref) = await generated();
    final library = GeneratedImageLibrary(db);
    service = SnapshotService(db, portableStorage: portable, imageLibrary: library);
    const channel = MethodChannel('ai_companion/generated_library');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final copies = <String, List<int>>{};
    var nextId = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map;
      switch (call.method) {
        case 'ensure':
        case 'repair':
          final bytes = await File(args['path'] as String).readAsBytes();
          if (sha256.convert(bytes).toString() != args['sha256']) return null;
          final uri = 'content://media/external_primary/downloads/${++nextId}';
          copies[uri] = bytes;
          if (call.method == 'ensure') return uri;
          return {'uri': uri, 'created': true};
        case 'verify':
          final data = copies[args['uri']];
          return data != null && sha256.convert(data).toString() == args['sha256'];
        default:
          throw StateError(call.method);
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    Future<void> checkSave({required bool compact}) async {
      await db.setSetting('transfer_lock', '1');
      final bundle = await service.exportBackupBundle(lightweight: true);
      final zip = await decode(bundle.filePath);
      expect(bundle.metadata.libraryImageCount, compact ? 1 : 0);
      expect(bundle.metadata.externalImageCount, compact ? 1 : 0);
      expect(zip.findFile(ref.originalPath), compact ? isNull : isNotNull);
      await db.setSetting('transfer_lock', '0');
    }

    await db.setSetting('transfer_lock', '0');
    await library.setEnabled(true);
    expect((await library.sync()).saved, 1);
    copies.clear(); // External deletion leaves the old device registration.
    await checkSave(compact: false);
    expect(copies, isEmpty);
    expect((await library.checkAndRecover()).copies?.repaired, 1);
    await checkSave(compact: true);
    copies.clear();
    await checkSave(compact: false);
    expect(nextId, 2);
  });

  test('R16.7 reject disguised light backups before looking up local files', () async {
    final (images, ref) = await generated();
    final bundle = await service.exportBackupBundle(lightweight: true);
    await (await service.attachmentStorage.fileFor(ref.originalPath)).delete();
    for (final (version, kind) in [(7, 'backup'), (8, 'takeover'), (9, 'backup')]) {
      final archive = await decode(bundle.filePath);
      final manifest = object(archive, 'manifest.json');
      manifest['protocol_version'] = version;
      manifest['archive_kind'] = kind;
      final bytes = utf8.encode(jsonEncode(manifest));
      archive.addFile(ArchiveFile('manifest.json', bytes.length, bytes));
      final path = p.join(root.path, 'altered-$version.zip');
      await writeArchive(archive, path);
      await expectLater(service.restoreBackupBundle(path), throwsFormatException);
    }
    expect(images.reads, 0);
    expect((await db.allMessageAttachments()).single.blobId, ref.blobId);
  });

  test('R16.7 export charges the restored original against the archive limit', () async {
    final (images, ref) = await generated();
    final limited = SnapshotService(db, portableStorage: portable, imageLibrary: images,
        archiveLimits: SnapshotArchiveLimits(maxBundledFileBytes: ref.byteSize));
    await expectLater(limited.exportBackupBundle(lightweight: true), throwsFormatException);
    expect((await db.allMessageAttachments()).single.blobId, ref.blobId);
    expect(native.busy, isFalse);
  });

  test('R16.7 low space blocks available originals but not a confirmed missing one', () async {
    final (images, ref) = await generated();
    final bundle = await service.exportBackupBundle(lightweight: true);
    final limited = SnapshotService(db, portableStorage: portable, imageLibrary: images,
        spaceGuard: _NoOriginalSpace());
    final file = await service.attachmentStorage.fileFor(ref.originalPath);
    await expectLater(limited.restoreBackupBundle(bundle.filePath), throwsA(isA<FileSystemException>()));
    expect(await file.readAsBytes(), images.bytes);
    await file.delete();
    await expectLater(limited.restoreBackupBundle(bundle.filePath), throwsA(isA<FileSystemException>()));
    images.bytes = null;
    final result = await limited.restoreBackupBundle(bundle.filePath, confirmRestore: (m) async =>
        m.unresolvedImageCount == 1 && m.previewOnlyCount == 1);
    expect(result?.imported, isTrue);
    expectAlbumSummary(result!.metadata, bundled: 0, missing: 1);
    expect(images.reads, 0);
    expect((await db.messageById('g'))?.content, '保留文字');
    await db.setSetting('transfer_lock', '1');
    final next = await service.exportBackupBundle();
    expect(next.metadata.protocolVersion, 7);
    expect(next.metadata.previewOnlyCount, 1);
    expect(next.metadata.unresolvedImageCount, 0);
    expectAlbumSummary(next.metadata, bundled: 0, missing: 1);
  });

  test('R16.7 another owner keeps the original and its references', () async {
    final (_, ref) = await generated(mixed: true);
    final archive = await service.exportBackupBundle(lightweight: true);
    expect(archive.metadata.externalImageCount, 0);
    expect((await decode(archive.filePath)).findFile(ref.originalPath), isNotNull);
  });

  test('a collection needs the library switch and verified bytes, never for full backups', () async {
    final (images, ref) = await generated(collectionSource: 'public_web');
    Future<void> expectOriginal({bool light = true}) async {
      final bundle = await service.exportBackupBundle(lightweight: light);
      expect(bundle.metadata.externalImageCount, 0);
      expect(bundle.metadata.protocolVersion, 7);
      expect((await decode(bundle.filePath)).findFile(ref.originalPath), isNotNull);
    }
    images.libraryOn = false;
    await expectOriginal();
    images.libraryOn = true;
    await expectOriginal(light: false);
    images.verified = false;
    await expectOriginal();
  });

  test('an unrelated file attachment still pins a collection original in the ZIP', () async {
    final (_, ref) = await generated(collectionSource: 'user_message', mixed: true);
    final bundle = await service.exportBackupBundle(lightweight: true);
    expect(bundle.metadata.externalImageCount, 0);
    expect((await decode(bundle.filePath)).findFile(ref.originalPath), isNotNull);
  });

  Future<(_LocalImages, MessageAttachment)> collectedChat({
    String secondRole = 'user', String secondSource = 'camera',
  }) async {
    final (images, ref) = await generated(collectionSource: 'user_message', width: 1280);
    await db.setSetting('transfer_lock', '0');
    final storage = service.attachmentStorage;
    final file = await storage.fileFor(ref.originalPath);
    Future<MessageAttachment> attach(String id, String role, String source) async {
      final row = (await storage.referenceSharedImage(
        file, messageId: id, source: source, database: db,
      )).copyWith(visionStatus: MessageAttachment.visionCompletedStatus, visionSummary: '条纹');
      await db.insertMessageWithAttachments(
        ChatMessage(id: id, role: role, content: '图片 $id', createdAt: DateTime.now()), [row],
      );
      return row;
    }
    final first = await attach('first', 'user', 'gallery');
    await attach('second', secondRole, secondSource);
    // The album points to the specific attachment the user saved, not its message.
    await (await db.database).update('companion_album_candidates', {'source_id': first.id},
        where: 'id=?', whereArgs: ['album-g']);
    await db.setSetting('transfer_lock', '1');
    return (images, first);
  }

  Future<void> checkChatOwners(MessageAttachment first, String id) async {
    final album = (await db.companionAlbumItems()).single;
    final rows = await db.allMessageAttachments();
    final blob = (await db.mediaBlobById(id))!;
    expect(album.sourceId, first.id);
    expect(album.blobId, id);
    expect(album.originalContentSha256, id);
    expect(blob.messageRefCount, 2);
    expect(blob.albumRefCount, 1);
    expect({for (final r in rows) r.messageId: r.source}, {'first': 'gallery', 'second': 'camera'});
    for (final row in rows) {
      expect(row.blobId, id);
      expect(row.originalPath, album.originalPath);
      expect(row.thumbnailPath, album.thumbnailPath);
      expect(row.byteSize, blob.byteSize);
      expect(row.visionSummary, '条纹');
    }
    final file = await service.attachmentStorage.fileFor(album.originalPath);
    expect(sha256.convert(await file.readAsBytes()).toString(), id);
  }

  test('R27.1 restore counts bundled and local album originals once across shared owners', () async {
    final (_, fixed) = await generated(mixed: true, albumId: 'pinned');
    final (images, shared) = await collectedChat();
    final saved = await service.exportBackupBundle(lightweight: true);
    expect(saved.metadata.fixedAlbumImageCount, 1);
    expect(saved.metadata.externalImageCount, 1);
    expectAlbumSummary(saved.metadata, bundled: 1, local: 1);
    await (await service.attachmentStorage.fileFor(shared.originalPath)).delete();
    final result = await service.restoreBackupBundle(saved.filePath, confirmRestore: (metadata) async {
      expectAlbumSummary(metadata, bundled: 1, local: 1);
      return true;
    });
    expect(result?.imported, isTrue);
    expectAlbumSummary(result!.metadata, bundled: 1, local: 1);
    expect(images.reads, 1);
    expect((await db.companionAlbumItems()).map((item) => item.blobId),
        unorderedEquals([fixed.blobId, shared.blobId]));
  });

  test('R27.1 an illustration in chat and diary alone is not an album original', () async {
    await generated(albumId: null);
    final saved = await service.exportBackupBundle(lightweight: true);
    expect(saved.metadata.externalImageCount, 1);
    expect(saved.metadata.albumSummary?.total ?? 0, 0);
    final result = await service.restoreBackupBundle(saved.filePath);
    expect(result!.metadata.externalImageCount, 1);
    expect(result.metadata.albumSummary?.total ?? 0, 0);
    expect(await db.companionAlbumItems(), isEmpty);
  });

  test('R26.5.2 shared gallery and camera originals require a verified light export', () async {
    final (images, first) = await collectedChat();
    for (final light in [false, true]) {
      images.verified = !light;
      final saved = await service.exportBackupBundle(lightweight: light);
      expect(saved.metadata.albumOriginalCount, 1);
      expect(saved.metadata.fixedAlbumImageCount, 0);
      expect(saved.metadata.chatPreviewCount, 0);
      expect(saved.metadata.externalImageCount, 0);
      final zip = await decode(saved.filePath);
      expect(zip.findFile(first.originalPath), isNotNull);
      expect(zip.findFile(first.thumbnailPath), isNotNull);
    }
    images.verified = true;
    final saved = await service.exportBackupBundle(lightweight: true);
    expect(saved.metadata.albumOriginalCount, 1);
    expect(saved.metadata.fixedAlbumImageCount, 0);
    expect(saved.metadata.chatPreviewCount, 1);
    expect(saved.metadata.externalImageCount, 1);
    final zip = await decode(saved.filePath);
    expect(zip.findFile(first.originalPath), isNull);
    expect(zip.findFile(first.thumbnailPath), isNull);
    final state = object(zip, 'state.json');
    final tables = state['tables'] as Map;
    final preview = (state[GeneratedImageSnapshot.indexKey] as Map).keys.single;
    final attachments = tables['message_attachments'] as List;
    expect(attachments, hasLength(2));
    for (final row in attachments) {
      expect(row['blob_id'], preview);
    }
    final album = (tables['companion_album_candidates'] as List).single as Map;
    expect(album['blob_id'], preview);
    final message = (tables['messages'] as List).singleWhere((r) => r['id'] == 'second') as Map;
    final extra = attachments.singleWhere((r) => r['message_id'] == 'second') as Map;
    void reject(Map row, String key, Object replacement) {
      final previous = row[key];
      row[key] = replacement;
      expect(() => GeneratedImageSnapshot.validate(state), throwsFormatException, reason: key);
      row[key] = previous;
    }
    reject(album, 'source_id', 'unknown-attachment');
    reject(album, 'source_kind', 'public_web');
    reject(message, 'role', 'assistant');
    reject(extra, 'source', 'file');
    reject(extra, 'byte_size', -1);
    reject(extra, 'thumbnail_path', 'media/thumbnails/unrelated.png');
    expect(GeneratedImageSnapshot.validate(state), hasLength(1));
    final file = await service.attachmentStorage.fileFor(first.originalPath);
    expect(await file.readAsBytes(), images.bytes);
    await file.delete();
    final result = await service.restoreBackupBundle(saved.filePath);
    expect(result!.metadata.previewOnlyCount, 0);
    expect(images.reads, 1);
    await checkChatOwners(first, first.blobId);
    await db.setSetting('transfer_lock', '1');
    expect((await service.exportBackupBundle(lightweight: true)).metadata.externalImageCount, 1);
  });

  test('R26.5.2 missing library leaves a shared preview and late repair updates both chats', () async {
    final (images, first) = await collectedChat();
    final saved = await service.exportBackupBundle(lightweight: true);
    final state = object(await decode(saved.filePath), 'state.json');
    final preview = (state[GeneratedImageSnapshot.indexKey] as Map).keys.single as String;
    final original = images.bytes!;
    await (await service.attachmentStorage.fileFor(first.originalPath)).delete();
    images.libraryOn = false;
    images.bytes = null;
    final result = await service.restoreBackupBundle(saved.filePath,
        confirmRestore: (metadata) async => metadata.previewOnlyCount == 1);
    expect(result?.imported, isTrue);
    await checkChatOwners(first, preview);
    expect(await db.getSetting('generated_preview_v1:$preview'), first.blobId);
    images.bytes = original;
    expect(await images.checkAndRecover(), (copies: null, found: 1, missing: 0));
    await checkChatOwners(first, first.blobId);
    expect(await db.getSetting('generated_preview_v1:$preview'), isNull);
    expect(await images.checkAndRecover(), (copies: null, found: 0, missing: 0));
  });

  for (final (role, source) in [('assistant', 'camera'), ('user', 'file')]) {
    test('R26.5.2 an extra $role/$source owner protects the shared original', () async {
      final (_, first) = await collectedChat(secondRole: role, secondSource: source);
      final saved = await service.exportBackupBundle(lightweight: true);
      expect(saved.metadata.albumOriginalCount, 1);
      expect(saved.metadata.fixedAlbumImageCount, 1);
      expect(saved.metadata.chatPreviewCount, 0);
      expect(saved.metadata.externalImageCount, 0);
      expect((await decode(saved.filePath)).findFile(first.originalPath), isNotNull);
    });
  }

  test('light album restores after opt-out and rejects unrelated or invalid album owners', () async {
    final (images, ref) = await generated(collectionSource: 'user_requested_web');
    final bundle = await service.exportBackupBundle(lightweight: true);
    expect(bundle.metadata.externalImageCount, 1);
    final zip = await decode(bundle.filePath);
    expect(zip.findFile(ref.originalPath), isNull);
    final state = object(zip, 'state.json');
    final row = ((state['tables'] as Map)['companion_album_candidates'] as List).single as Map;
    for (final source in ['user_message', 'public_web', 'user_requested_web', 'fisharchive']) {
      row['source_kind'] = source;
      expect(GeneratedImageSnapshot.validate(state), hasLength(1));
    }
    for (final change in <String, Object>{
      'source_kind': 'fishbowl_photo', 'nsfw': 1, 'lifecycle_state': 'soft_deleted',
      'original_status': 'missing', 'original_content_sha256': ref.blobId,
      'content_sha256': 'wrong',
    }.entries) {
      final before = row[change.key];
      row[change.key] = change.value;
      expect(() => GeneratedImageSnapshot.validate(state), throwsFormatException);
      row[change.key] = before;
    }
    images.libraryOn = false;
    final file = await service.attachmentStorage.fileFor(ref.originalPath);
    await file.delete();
    final result = await service.restoreBackupBundle(bundle.filePath);
    expect(result!.metadata.previewOnlyCount, 0);
    expect(images.reads, 1);
    expect(await file.readAsBytes(), images.bytes);
    final restored = (await db.companionAlbumItems()).single;
    expect(restored.sourceKind, 'user_requested_web');
    expect(restored.originalContentSha256, ref.blobId);
    expect(restored.originalPath, ref.originalPath);
  });

  test('R16.7 staged original is verified and re-export stays small', () async {
    final (images, ref) = await generated();
    final bundle = await service.exportBackupBundle(lightweight: true);
    expect(bundle.metadata.protocolVersion, 8);
    expect(bundle.metadata.externalImageCount, 1);
    final zip = await decode(bundle.filePath);
    expect(zip.findFile(ref.originalPath), isNull);
    final state = object(zip, 'state.json');
    expect((state[GeneratedImageSnapshot.indexKey] as Map).length, 1);
    final file = await service.attachmentStorage.fileFor(ref.originalPath);
    expect(await file.readAsBytes(), images.bytes);
    expect((await db.allMessageAttachments()).single.blobId, ref.blobId);
    final cancel = await service.restoreBackupBundle(bundle.filePath,
        confirmRestore: (metadata) async {
          expectAlbumSummary(metadata, bundled: 0, local: 1);
          return false;
        });
    expect(cancel, isNull);
    expect(images.reads, 0);
    expect(await file.readAsBytes(), images.bytes);
    await file.delete();
    final result = await service.restoreBackupBundle(bundle.filePath);
    expect(result!.metadata.previewOnlyCount, 0);
    expect(images.reads, 1);
    expect(await file.readAsBytes(), images.bytes);
    expect((await db.allMessageAttachments()).single.blobId, ref.blobId);
    expect(await db.getSetting('illustration_diary_media:d'), ref.blobId);
    final album = (await db.companionAlbumItems()).single;
    expect(album.blobId, ref.blobId);
    expect(album.originalPath, ref.originalPath);
    expect(album.originalContentSha256, ref.blobId);
    expect(album.thumbnailPath, (await db.allMessageAttachments()).single.thumbnailPath);
    await db.setSetting('transfer_lock', '1');
    final next = await service.exportBackupBundle(lightweight: true);
    expect(next.metadata.externalImageCount, 1);
  });

  test('R16.7 mismatched public bytes leave a verified preview, never a broken message', () async {
    final (images, ref) = await generated();
    final originalBytes = images.bytes!;
    final bundle = await service.exportBackupBundle(lightweight: true);
    final state = object(await decode(bundle.filePath), 'state.json');
    final index = state[GeneratedImageSnapshot.indexKey] as Map;
    final preview = index.keys.single;
    (index[preview] as Map)['sha256'] = '../other';
    expect(() => GeneratedImageSnapshot.validate(state), throwsFormatException);
    await (await service.attachmentStorage.fileFor(ref.originalPath)).delete();
    images.bytes = List.filled(images.bytes!.length, 0);
    final result = await service.restoreBackupBundle(bundle.filePath,
        confirmRestore: (metadata) async => metadata.previewOnlyCount == 1);
    expect(result?.imported, isTrue);
    final restored = (await db.allMessageAttachments()).single;
    expect(restored.blobId, preview);
    expect(await db.getSetting('generated_preview_v1:$preview'), ref.blobId);
    expect(await db.getSetting('illustration_diary_media:d'), preview);
    final album = (await db.companionAlbumItems()).single;
    expect(album.blobId, preview);
    expect(album.originalPath, restored.originalPath);
    expect(album.originalContentSha256, preview);
    final previewFile = await service.attachmentStorage.fileFor(restored.originalPath);
    expect(sha256.convert(await previewFile.readAsBytes()).toString(), preview);
    expect((await db.messageById('g'))?.content, '保留文字');

    // A grant made after import must be enough. No need to roll back the
    // conversation or enable publication to the shared Downloads directory.
    images.libraryOn = false;
    await db.setSetting('after_preview_restore', 'keep');
    expect((await images.checkAndRecover()).missing, 1);
    expect((await db.allMessageAttachments()).single.blobId, preview);
    images.bytes = originalBytes;
    expect(await images.checkAndRecover(), (copies: null, found: 1, missing: 0));
    expect(await db.getSetting('after_preview_restore'), 'keep');
    expect(await db.getSetting('generated_preview_v1:$preview'), isNull);
    expect(await db.getSetting('illustration_diary_media:d'), ref.blobId);
    final repaired = (await db.allMessageAttachments()).single;
    expect(repaired.blobId, ref.blobId);
    expect((await db.companionAlbumItems()).single.originalPath, repaired.originalPath);
    expect(await (await service.attachmentStorage.fileFor(repaired.originalPath)).readAsBytes(), originalBytes);
    expect(await images.checkAndRecover(), (copies: null, found: 0, missing: 0));
    await db.setSetting('transfer_lock', '1');
    final full = await service.exportBackupBundle();
    expect(full.metadata.previewOnlyCount, 0);
    expect((await decode(full.filePath)).findFile(ref.originalPath), isNotNull);
  });

  test('island ZIP restores repeated chat-only photos from one original', () async {
    await db.setSetting('transfer_lock', '0');
    final storage = service.attachmentStorage;
    final image = base64Decode(islandImage);
    for (final id in ['a', 'b']) {
      final draft = await storage.prepareImageBytes(
        bytes: image,
        source: 'assistant_album_image:island-photo-test',
        mimeType: 'image/png',
        previewFromOriginal: true,
      );
      final ref = await storage.commitDraft(draft, messageId: id);
      await db.insertMessageWithAttachments(
        ChatMessage(id: id, role: 'assistant', content: '照片', createdAt: DateTime.now()),
        [ref],
      );
    }
    await db.setSetting('transfer_lock', '1');
    final bundle = await service.exportBackupBundle();
    final zip = await decode(bundle.filePath);
    expect(object(zip, 'manifest.json')['media_files'], hasLength(1));
    final original = (await db.allMessageAttachments()).first.originalPath;
    expect(zip.findFile(original), isNotNull);
    await (await storage.fileFor(original)).delete();
    await service.restoreBackupBundle(bundle.filePath);
    expect(await db.companionAlbumItems(), isEmpty);
    expect((await db.allMediaBlobs()).single.messageRefCount, 2);
    for (final row in await db.allMessageAttachments()) {
      expect(row.thumbnailPath, original);
      expect(await (await storage.fileFor(row.originalPath)).readAsBytes(), image);
    }
  });

  for (final ordinaryOwner in [false, true]) {
    test('island ZIP keeps shared history and album, ordinary owner=$ordinaryOwner', () async {
      await db.setSetting('transfer_lock', '0');
      final image = base64Decode(islandImage);
      final library = IslandPhotoLibrary(database: db);
      final album = await library.importPhoto(
        fish: 'test',
        item: {'item_id': 'al_00000000000000a1', 'kind': 'photo'},
        download: (_) async => image,
        current: () async => true,
      );
      final old = (await db.companionAlbumItems()).single;
      expect(old.originalPath, isNot(old.thumbnailPath));
      final storage = service.attachmentStorage;
      final original = await storage.fileFor(old.originalPath);
      final file = await storage.fileFor(old.thumbnailPath);
      for (final id in ['a', 'b', if (ordinaryOwner) 'ordinary']) {
        final ref = await storage.referenceSharedImage(
          original,
          messageId: id,
          source: id == 'ordinary' ? 'file' : 'assistant_album_image:$album',
          database: db,
        );
        await db.insertMessageWithAttachments(ChatMessage(
          id: id,
          role: id == 'ordinary' ? 'user' : 'assistant',
          content: '照片',
          createdAt: DateTime.now(),
        ), [ref]);
      }
      await db.setSetting('transfer_lock', '1');
      final bundle = await service.exportBackupBundle();
      final zip = await decode(bundle.filePath);
      final paths = object(zip, 'manifest.json')['media_files'] as Map;
      expect(paths, hasLength(ordinaryOwner ? 2 : 1));
      expect(zip.findFile(old.originalPath), isNotNull);
      expect(zip.findFile(old.thumbnailPath) != null, ordinaryOwner);
      expect((await db.companionAlbumItems()).single.thumbnailPath, old.thumbnailPath);
      await original.delete();
      await file.delete();
      await service.restoreBackupBundle(bundle.filePath);
      final rows = await db.allMessageAttachments();
      expect(rows, hasLength(ordinaryOwner ? 3 : 2));
      final saved = (await db.companionAlbumItems()).single;
      expect(saved.id, old.id);
      expect(saved.thumbnailPath, ordinaryOwner ? old.thumbnailPath : old.originalPath);
      for (final row in rows) {
        expect(row.thumbnailPath, saved.thumbnailPath);
        expect(await (await storage.fileFor(row.originalPath)).readAsBytes(), image);
      }
      expect(await (await storage.fileFor(saved.thumbnailPath)).exists(), true);
      expect((await db.allMediaBlobs()).single.albumRefCount, 1);
      expect(await db.takeUnreferencedMediaBlobs(), isEmpty);
    });
  }

  test('real ZIP restores event-owned game pictures without a chat attachment owner',() async {
    await db.setSetting('transfer_lock','0');
    final activity=CedarToyActivityStore(db),now=DateTime.now();
    final game=CedarGameSession(id:'zip-game-session',gameId:'travel',guide:'合成指南',guideComplete:true,
      mode:CedarParticipationMode.solo,phase:CedarActivityPhase.active,updatedAt:now,
      events:[CedarGameEvent(id:'zip-event',kind:'outcome',summary:'真实游戏结果',createdAt:now,action:'trip_go',readOnly:false)]);
    await activity.save(game);await db.setSetting(CedarToyActivityStore.executionFenceSettingKey,'zip-execution');
    final image='iVBORw0KGgoAAAANSUhEUgAAACAAAAAYCAIAAAAUMWhjAAAAJElEQVR4nGP8z0BbwERj80ctGLVg1IJRC0YtGLVg1IJRC6gEAPHIAS8Wxt4fAAAAAElFTkSuQmCC';
    expect(await CedarActivityMedia(db).receive(session:game,executionId:'zip-execution',
      outcome:McpToolOutcome(content:[McpContentBlock(kind:McpContentKind.image,data:image,mimeType:'image/png')],isError:false)),1);
    final saved=(await activity.loadSession('travel'))!,pictures=await CedarActivityMedia(db).available((await activity.loadSession('travel'))!,saved.events);
    final file=await service.attachmentStorage.fileFor(pictures.single.attachment.originalPath);
    await db.setSetting('transfer_lock','1');
    final bundle=await service.exportBackupBundle();final archive=await decode(bundle.filePath);
    final tables=object(archive,'state.json')['tables'] as Map;
    expect(tables[CedarMediaSchema.table],hasLength(1));expect(tables['message_attachments'],isEmpty);
    expect(archive.files.any((f)=>f.name.startsWith('media/originals/')),true);
    await activity.clear();await file.delete();
    await service.restoreBackupBundle(bundle.filePath);
    final restored=(await activity.loadSession('travel'))!;
    expect(await CedarActivityMedia(db).available(restored,restored.events),hasLength(1));
    expect(await file.exists(),true);expect(await db.takeUnreferencedMediaBlobs(),isEmpty);
  });
  test('real ZIP backup carries the directory and restores originals with stale old handles rejected', () async {
    await db.insertMessage(ChatMessage(id:'catalog-source',role:'user',
      content:'完整存档中的蓝色贝壳细节',createdAt:DateTime.utc(2026,10,10)));
    final bundle=await service.exportBackupBundle();
    final archive=await decode(bundle.filePath);
    final state=object(archive,'state.json');
    expect(state[ConversationHistoryCatalog.versionKey],1);
    expect((state['tables'] as Map)[ConversationHistoryCatalog.table],isNotEmpty);
    await db.setSetting('transfer_lock','0');
    final reader=ConversationHistoryReader(db);
    final before=await reader.search({'query':'蓝色贝壳'});
    final directory=jsonDecode(before.promptData.substring(before.promptData.indexOf('{')).split('\n').first) as Map;
    final oldHandle=(directory['entries'] as List).first['handle'] as String;
    await db.setSetting('transfer_lock','1');
    await db.insertMessage(ChatMessage(id:'after-snapshot',role:'user',
      content:'回档应移除的新内容',createdAt:DateTime.utc(2026,10,11)));
    await service.restoreBackupBundle(bundle.filePath);
    await db.setSetting('active_brain','1');
    await db.setSetting('transfer_lock','0');
    final restored=await (await db.database).query(ConversationHistoryCatalog.table);
    expect(restored.map((r)=>r['message_id']),['catalog-source']);
    expect((await reader.read({'handle':oldHandle})).status,AgentToolStatus.noResult);
    final raw=await reader.read({'source_id':'catalog-source'});
    expect(raw.status,AgentToolStatus.succeeded);
    expect(raw.promptData,contains('蓝色贝壳细节'));
  });

  // Construct the previous v7 payload independently of the new exporter, so
  // compatibility tests cannot silently follow its settings-only behavior.
  Future<SnapshotBundle> legacyBackup() async {
    final bundle = await service.exportBackupBundle();
    final archive = await decode(bundle.filePath);
    final state = object(archive, 'state.json');
    final config = state['portable_state'] as Map;
    config['version'] = 1;
    config.remove('resource_files');
    final paths = <String, List<String>>{'live2d': [], 'stickers': []};
    final hashes = <String, String>{};
    var size = 0;
    for (final entry in {
      'live2d': native.models,
      'stickers': await portable.stickerRoot,
    }.entries) {
      if (!await entry.value.exists()) continue;
      await for (final file in entry.value.list(recursive: true)) {
        if (file is! File) continue;
        final relative = p.relative(file.path, from: entry.value.path)
            .replaceAll('\\', '/');
        final bytes = await file.readAsBytes();
        paths[entry.key]!.add(relative);
        hashes['${entry.key}/$relative'] = sha256.convert(bytes).toString();
        size += bytes.length;
        archive.addFile(ArchiveFile('portable/${entry.key}/$relative', bytes.length, bytes));
      }
    }
    config['file_paths'] = paths;
    final bytes = utf8.encode(jsonEncode(state));
    final manifest = object(archive, 'manifest.json');
    manifest['portable_files'] = hashes;
    manifest['portable_bytes'] = size;
    manifest['state_sha256'] = sha256.convert(bytes).toString();
    manifest['state_bytes'] = bytes.length;
    archive.addFile(ArchiveFile('state.json', bytes.length, bytes));
    final m = utf8.encode(jsonEncode(manifest));
    archive.addFile(ArchiveFile('manifest.json', m.length, m));
    await writeArchive(archive, bundle.filePath);
    return bundle;
  }

  test('real backup restore keeps task budget but excludes clock and stale leases', () async {
    await fixture();
    await db.setSetting('transfer_lock', '0');
    final session = await CedarToyActivityStore(db).recordGuide(
        gameId: 'white_room', guide: '单人游戏。explore 探索。');
    final tasks = CedarTimedPlayTaskStore(db);
    final staged = await stageCedarTask(db, turnId: 'backup', assistantId: 'task-reply',
        session: session, minutes: 20);
    expect(await commitCedarTask(db, staged), isTrue);
    await tasks.activateCommitted(turnId: 'backup');
    final periods = CedarPlaySessionStore(db);
    final period = (await periods.load())!;
    await periods.save(period.tick(period.startedAt.add(const Duration(minutes: 1))));
    await db.setSetting('transfer_lock', '1');
    final bundle = await service.exportBackupBundle();
    final exported = object(await decode(bundle.filePath), 'state.json');
    final settings = (exported['tables']['settings'] as List)
        .map((r) => r as Map).toList();
    expect(settings.singleWhere((r) => r['key'] == CedarPlaySessionStore.key)['value'], '');
    expect(jsonDecode(settings.singleWhere((r) => r['key'] == CedarTimedPlayTaskStore.activeKey)['value'])['usedMs'], 60000);
    // Saving itself only pauses the clock, never ends the current task.
    expect(await tasks.active(), isNotNull);
    expect(await tasks.pendingReports(), isEmpty);
    await service.restoreBackupBundle(bundle.filePath);
    expect(await periods.load(), isNull);
    expect(await db.getSetting(CedarTimedPlayTaskStore.leaseKey), '0');
    expect((await tasks.active())!['usedMs'], 60000);
    await tasks.reconcile(DateTime.now().add(const Duration(hours: 4)));
    final resumed = (await periods.load())!;
    expect(resumed.usedMs, 60000);
    expect(resumed.limitMs, 1200000);
    expect(await tasks.pendingReports(), isEmpty);
    expect(native.restoredModels, false);
  });

  for (final accepted in [false, true]) {
    test('formal backup restore ends ${accepted ? 'accepted' : 'uncommitted'} registration before activation', () async {
      await fixture();
      await db.setSetting('transfer_lock', '0');
      final session = await CedarToyActivityStore(db).recordGuide(
          gameId: 'white_room', guide: '单人游戏。explore 探索。');
      final staged = await stageCedarTask(db, turnId: 'pending-backup', assistantId: 'pending-reply',
          session: session, minutes: 20);
      if (accepted) expect(await commitCedarTask(db, staged), isTrue);
      await db.setSetting('transfer_lock', '1');
      final pendingBefore = await db.getSetting(CedarTimedPlayTaskStore.pendingKey);
      final bundle = await service.exportBackupBundle();
      final exported = object(await decode(bundle.filePath), 'state.json');
      final settings = (exported['tables']['settings'] as List).cast<Map>();
      expect(settings.singleWhere((row) => row['key'] == CedarTimedPlayTaskStore.pendingKey)['value'], pendingBefore);
      expect(settings.singleWhere((row) => row['key'] == CedarTimedPlayTaskStore.leaseKey)['value'], '0');
      expect(await db.getSetting(CedarTimedPlayTaskStore.pendingKey), pendingBefore);
      expect(await CedarTimedPlayTaskStore(db).pendingReports(), isEmpty);
      await service.restoreBackupBundle(bundle.filePath);
      final tasks = CedarTimedPlayTaskStore(db);
      expect(await db.getSetting(CedarTimedPlayTaskStore.pendingKey), '');
      await tasks.activateCommitted();
      expect(await tasks.active(), isNull);
      expect(await CedarPlaySessionStore(db).load(), isNull);
      final reports = await tasks.pendingReports();
      if (accepted) {
        expect(reports.single['reason'], 'restored_before_activation');
        expect(reports.single['usedMs'], 0);
        expect(reports.single['outcomes'], isEmpty);
      } else {
        expect(reports, isEmpty);
      }
    });
  }

  test('legacy full v7 backup still restores models stickers facts and non-secret settings', () async {
    await fixture();
    final bundle = await legacyBackup();
    final archive = await decode(bundle.filePath);
    expect(bundle.metadata.protocolVersion, 7);
    final state = object(archive, 'state.json');
    expect(jsonEncode(state), isNot(contains('LOCAL_SECRET_KEEP')));
    expect(jsonEncode(state), isNot(contains('LOCAL_CEDAR_KEEP')));
    expect(archive.findFile('portable/live2d/女仆/model.moc3'), isNotNull);
    expect(
      archive.findFile('portable/stickers/fixture-pack/memes/1.png'),
      isNotNull,
    );
    await native.models.delete(recursive: true);
    await (await portable.stickerRoot).delete(recursive: true);
    native.prefs = {
      'caicai_stage': {},
      'overlay_state': {},
      'companion_runtime': {},
    };
    // A different path on the device's existing origin remains portable.
    await secure.writeEndpoint('https://example.com/local-path');
    await secure.writeJevEnabled(false);
    await db.setSetting('remembered_user_facts_v1', 'changed');
    final result = await service.restoreBackupBundle(bundle.filePath);
    expect(result!.restoredFromBackup, true);
    expect(
      await File(p.join(native.models.path, '女仆', 'model.moc3')).readAsBytes(),
      [0, 1, 2, 3, 255],
    );
    expect(
      await secure.readEndpoint(),
      'https://example.com/v1/chat/completions',
    );
    expect(await secure.readJevEnabled(), true);
    expect(await secure.readApiKey(), 'LOCAL_SECRET_KEEP');
    expect(await secure.readCedarToyToken(), 'LOCAL_CEDAR_KEEP');
    expect(await secure.readOpenRouterApiKey(), 'LOCAL_JEV_KEEP');
    expect(await db.getSetting('remembered_user_facts_v1'), contains('中午一点吃饭'));
    expect(native.prefs['caicai_stage']['legPivot'], .87);
    expect(await db.getSetting('cedar_toy_play_session_v1'), '');
  });

  test('a failure after database commit completes new state instead of reporting rollback', () async {
    await fixture();
    final bundle = await service.exportBackupBundle();
    await db.setSetting('restore_sentinel', 'not-in-backup');
    await secure.writeEndpoint('https://local.invalid/v1');
    await db.setSetting(AppDatabase.videoRestoreScopeKey, 'current-video');
    final declined = await service.restoreBackupBundle(bundle.filePath, confirmRestore: (_) async => false);
    expect(declined, isNull);
    expect(await db.getSetting(AppDatabase.videoRestoreScopeKey), 'current-video');
    native.failFinishOnce = true;
    final result = await service.restoreBackupBundle(bundle.filePath);
    expect(result!.imported, isTrue);
    final newScope = await db.getSetting(AppDatabase.videoRestoreScopeKey);
    expect(newScope, isNotNull);
    expect(newScope, isNot('current-video'));
    expect(result.recoveryPending, isFalse);
    expect(result.completionWarning, contains('数据已恢复'));
    expect(await db.getSetting('restore_sentinel'), isNull);
    // Committed journal recovery must keep the current key on its own host.
    expect(await secure.readEndpoint(), 'https://local.invalid/v1');
    expect(await secure.readApiKey(), 'LOCAL_SECRET_KEEP');
    expect(native.busy, isFalse);
    expect(native.restoredModels, isFalse);
    expect(await db.getSetting('snapshot_recovery_pending_v1'), '');
  });

  test('identical saved configuration is rechecked after the native write', () async {
    await fixture();
    final bundle = await service.exportBackupBundle();
    var reachedSecure = false;
    await service.restoreBackupBundle(bundle.filePath, onStage: (stage) async {
      if (stage == 'secure') {
        reachedSecure = true;
        // The archive and initial snapshot match. A late change cannot make
        // the restore skip replacement of a value or a missing field.
        await secure.writeEndpoint('https://example.com/late-path');
        await secure.writeJevEnabled(false);
      }
    });
    expect(reachedSecure, isTrue);
    expect(await secure.readEndpoint(), 'https://example.com/v1/chat/completions');
    expect(await secure.readJevEnabled(), isTrue);
  });

  test('failure after native writes restores files prefs secure config and database', () async {
    await fixture();
    final bundle = await service.exportBackupBundle();
    await File(p.join(native.models.path, '女仆', 'model.moc3'))
        .writeAsString('LOCAL_MODEL');
    native.prefs['caicai_stage'] = {'legPivot': .96};
    await secure.writeEndpoint('https://local.invalid/v1');
    await db.setSetting('remembered_user_facts_v1', 'LOCAL_FACT');
    native.failApply = true;
    await expectLater(
      service.restoreBackupBundle(bundle.filePath),
      throwsStateError,
    );
    expect(
      await File(p.join(native.models.path, '女仆', 'model.moc3')).readAsString(),
      'LOCAL_MODEL',
    );
    expect(native.prefs['caicai_stage']['legPivot'], .96);
    expect(await secure.readEndpoint(), 'https://local.invalid/v1');
    expect(await db.getSetting('remembered_user_facts_v1'), 'LOCAL_FACT');
    expect(native.busy, false);
  });

  test(
    'database import failure rolls back already applied portable configuration',
    () async {
      await fixture();
      final bundle = await service.exportBackupBundle();
      final archive = await decode(bundle.filePath);
      // A non-map row reaches the actual database transaction after activation.
      final state = object(archive, 'state.json');
      state['tables']['messages'] = ['invalid-row'];
      final bytes = utf8.encode(jsonEncode(state));
      final manifest = object(archive, 'manifest.json');
      // Hash calculation is shared only by the fixture; production rereads all bytes.
      manifest['state_sha256'] = await _digest(bytes);
      manifest['state_bytes'] = bytes.length;
      archive.addFile(ArchiveFile('state.json', bytes.length, bytes));
      final m = utf8.encode(jsonEncode(manifest));
      archive.addFile(ArchiveFile('manifest.json', m.length, m));
      final path = p.join(root.path, 'bad-database.zip');
      await writeArchive(archive, path);
      const localUrl = 'https://example.com/local?token=local-only';
      await secure.writeEndpoint(localUrl);
      native.prefs['caicai_stage'] = {'legPivot': .96};
      final appliedBefore = native.applyCount;
      await db.setSetting(AppDatabase.videoRestoreScopeKey, 'current-video');
      final scopeChanges = <String>[];
      final subscription = db.videoRestoreScopes.listen(scopeChanges.add);
      addTearDown(subscription.cancel);
      await expectLater(service.restoreBackupBundle(path), throwsA(anything));
      expect(await db.getSetting(AppDatabase.videoRestoreScopeKey), 'current-video');
      expect(scopeChanges, isEmpty);
      expect(native.applyCount, appliedBefore + 1);
      expect(await secure.readEndpoint(), localUrl);
      expect(native.prefs['caicai_stage']['legPivot'], .96);
    },
  );

  test('fresh installation restores relative model and sticker paths without copying ownership or keys', () async {
    await fixture();
    final bundle = await legacyBackup();
    final targetRoot = Directory(p.join(root.path, 'other-installation'));
    await targetRoot.create();
    await Directory(p.join(targetRoot.path, 'temp')).create();
    PathProviderPlatform.instance = _Paths(targetRoot);
    final targetDb = await AppDatabase.createForTesting(
      databaseFactoryFfi,
      path: p.join(targetRoot.path, 'target.db'),
    );
    try {
      final targetId = await targetDb.ensureDeviceId();
      await targetDb.setSetting('transfer_lock', '1');
      await targetDb.setSetting('active_brain', '0');
      // Separate secure-storage installation; source credentials stay absent.
      FlutterSecureStorage.setMockInitialValues({
        'deepseek_api_key': 'TARGET_SECRET_KEEP',
      });
      final targetNative = _Native(
        Directory(p.join(targetRoot.path, 'native', 'current')),
      );
      final targetPortable = PortableCompanionStorage(
        native: targetNative,
        secure: secure,
        stickerDirectory: Directory(
          p.join(targetRoot.path, 'support', 'sticker_packs'),
        ),
      );
      final targetService = SnapshotService(
        targetDb,
        portableStorage: targetPortable,
      );
      final restored = await targetService.restoreBackupBundle(
        bundle.filePath,
        allowLineageReplacement: true,
      );
      expect(restored!.requiresManualTakeover, true);
      expect(await targetDb.ensureDeviceId(), targetId);
      expect(await targetDb.getSetting('active_brain'), '0');
      expect(
        await targetDb.getSetting('remembered_user_facts_v1'),
        contains('中午一点吃饭'),
      );
      expect(
        await File(p.join(targetNative.models.path, '女仆', 'model.moc3'))
            .readAsBytes(),
        [0, 1, 2, 3, 255],
      );
      expect(
        await File(
          p.join(
            (await targetPortable.stickerRoot).path,
            'fixture-pack',
            'memes',
            '1.png',
          ),
        ).exists(),
        true,
      );
      expect(targetNative.prefs['caicai_stage']['legPivot'], .87);
      expect(await secure.readApiKey(), 'TARGET_SECRET_KEEP');
      expect(await secure.readCedarToyToken(), isNull);
      // The new device had a key for its default endpoint. The archive may
      // restore its content but cannot reassign the recipient of that key.
      expect(await secure.readEndpoint(), SecureConfig.defaultEndpoint);
    } finally {
      await targetDb.closeForTesting();
    }
  });

  test('corrupt missing and unsafe portable entries are rejected before installation', () async {
    await fixture();
    final bundle = await legacyBackup();
    for (final kind in ['corrupt', 'missing', 'unsafe']) {
      final archive = await decode(bundle.filePath);
      const model = 'portable/live2d/女仆/model.moc3';
      if (kind == 'missing') {
        archive.removeFile(archive.findFile(model)!);
      } else if (kind == 'corrupt') {
        archive.addFile(ArchiveFile(model, 3, [9, 9, 9]));
      } else {
        archive.addFile(ArchiveFile('portable/live2d/../secret', 1, [9]));
      }
      final path = p.join(root.path, '$kind.zip');
      await writeArchive(archive, path);
      await expectLater(service.inspectBundle(path), throwsFormatException);
      expect(native.busy, false);
    }
  });

  test('v6 archive leaves native and secure settings alone', () async {
    final bundle = await service.exportBackupBundle();
    final archive = await decode(bundle.filePath);
    final state = object(archive, 'state.json');
    state.remove('portable_state');
    final bytes = utf8.encode(jsonEncode(state));
    final manifest = object(archive, 'manifest.json');
    manifest['protocol_version'] = 6;
    manifest.remove('portable_files');
    manifest.remove('portable_bytes');
    manifest['state_sha256'] = await _digest(bytes);
    manifest['state_bytes'] = bytes.length;
    archive.addFile(ArchiveFile('state.json', bytes.length, bytes));
    final m = utf8.encode(jsonEncode(manifest));
    archive.addFile(ArchiveFile('manifest.json', m.length, m));
    final path = p.join(root.path, 'v6.zip');
    await writeArchive(archive, path);
    await fixture();
    await secure.writeEndpoint('https://local.invalid/v1');
    await service.restoreBackupBundle(path);
    expect(await secure.readEndpoint(), 'https://local.invalid/v1');
    expect(
      await File(p.join(native.models.path, '女仆', 'model.moc3')).exists(),
      true,
    );
  });

  test('R02 empty legacy trees do not erase installs across a current/legacy/current restore', () async {
    final empty = await legacyBackup();
    await fixture();
    final model = File(p.join(native.models.path, '女仆', 'model.moc3'));
    final image = File(p.join((await portable.stickerRoot).path,
        'fixture-pack', 'memes', '1.png'));
    final expected = [await _digest(await model.readAsBytes()), await _digest(await image.readAsBytes())];
    final current = await service.exportBackupBundle();
    for (final bundle in [current, empty, current]) {
      await db.setSetting('transfer_lock', '1');
      await service.restoreBackupBundle(bundle.filePath);
      expect(await _digest(await model.readAsBytes()), expected[0]);
      expect(await _digest(await image.readAsBytes()), expected[1]);
      expect(native.restoredModels, isFalse);
    }
    expect(await secure.readApiKey(), 'LOCAL_SECRET_KEEP');
  });

  test('R02 legacy fills only missing whole packs, preserving local variants and collection', () async {
    await fixture();
    final local = await portable.stickerRoot;
    final first = Directory(p.join(local.path, 'fixture-pack'));
    final second = Directory(p.join(local.path, 'other-pack'));
    await Directory(p.join(second.path,'memes')).create(recursive: true);
    await File(p.join(second.path,'manifest.json'))
        .writeAsString('{"id":"other-pack","name":"Other"}');
    for (final path in ['index.db', 'memes/1.png']) {
      await File(p.join(first.path,path)).copy(p.join(second.path,path));
    }
    final expected = await File(p.join(second.path,'memes/1.png')).readAsBytes();
    final old = await legacyBackup();
    await second.delete(recursive: true);
    final model = File(p.join(native.models.path, '女仆','model.moc3'));
    await model.writeAsString('local model');
    native.prefs['caicai_stage'] = {'legPivot': .94};
    final distinct = File(p.join(first.path, 'memes','1.png'));
    await distinct.writeAsBytes([...expected, 123]);
    final collected = File(p.join(local.path, CollectedStickerStorage.packId,'kept.txt'));
    await collected.parent.create(recursive: true);
    await collected.writeAsString('local collection');
    final localOnly = File(p.join(local.path,'only-on-device','mine.txt'));
    await localOnly.parent.create(recursive: true);
    await localOnly.writeAsString('device');
    final result = await service.restoreBackupBundle(old.filePath,
      reviewLocalFiles: (preview, rows) async {
        expect(preview!.canAddModel, false);
        expect(preview.existingPacks, 1);
        expect(preview.missingPacks, 1);
        return LegacyResourceMode.addMissing;
      });
    expect(result!.restoredFromBackup, true);
    expect(await model.readAsString(), 'local model');
    expect(native.restoredModels, false);
    expect(native.prefs['caicai_stage']['legPivot'], .94);
    expect(await distinct.readAsBytes(), [...expected, 123]);
    expect(await collected.readAsString(), 'local collection');
    expect(await localOnly.readAsString(), 'device');
    expect(await File(p.join(second.path, 'memes/1.png')).readAsBytes(), expected);
  });

  test('R02 a late local pack survives pre-activation rejection and journal replay', () async {
    await fixture();
    final full = await legacyBackup();
    final target = Directory(p.join((await portable.stickerRoot).path, 'fixture-pack'));
    await target.delete(recursive: true);
    final arriving = File(p.join(target.path, 'installed-after-preflight'));
    await expectLater(service.restoreBackupBundle(full.filePath, onStage: (stage) async {
      if (stage == 'activate') {
        await target.create(recursive: true);
        await arriving.writeAsString('keep me');
      }
    }), throwsA(isA<FileSystemException>()));
    expect(await arriving.readAsString(), 'keep me');
    expect(await db.getSetting(SnapshotRestoreCoordinator.pendingKey), '');
    expect(native.busy, isFalse);
  });

  test('R02 adding a legacy model preserves the active independent profile', () async {
    await fixture();
    final full = await legacyBackup();
    await native.models.delete(recursive: true);
    final fingerprint = List.filled(64, 'c').join();
    native.prefs.addAll({
      'live2d_profiles_v1': {'active': 'deepseek-avatar', 'deepseekFingerprint': fingerprint},
      'deepseek_stage': {'legPivot': .95}, 'deepseek_motion': {'jevEnabled': true},
      'deepseek_appearance': {}, 'caicai_appearance': {},
    });
    await service.restoreBackupBundle(full.filePath);
    expect(native.restoredModels, true);
    expect(native.prefs['live2d_profiles_v1']['active'], 'deepseek-avatar');
    expect(native.prefs['live2d_profiles_v1']['deepseekFingerprint'], fingerprint);
    expect(native.prefs['deepseek_stage']['legPivot'], .95);
    expect(native.prefs['caicai_stage']['legPivot'], .87);
    expect(await native.models.list().map((e) => p.basename(e.path)).toList(), ['女仆']);
  });

  test('R02 legacy cancellation and keep-device choices leave vacant slots empty', () async {
    await fixture();
    final full = await legacyBackup();
    await native.models.delete(recursive: true);
    await (await portable.stickerRoot).delete(recursive: true);
    await db.setSetting('remembered_user_facts_v1', 'after');
    final result = await service.restoreBackupBundle(full.filePath,
      reviewLocalFiles: (preview, rows) async {
        expect(preview!.canAddModel, true);
        expect(preview.missingPacks, 1);
        return null;
      },
      confirmRestore: (_) async => fail('cancel must precede transfer freeze'));
    expect(result, isNull);
    expect(await db.getSetting('remembered_user_facts_v1'), 'after');
    expect(native.busy, isFalse);
    await service.restoreBackupBundle(full.filePath,
      reviewLocalFiles: (_, __) async => LegacyResourceMode.keepDevice);
    expect(await db.getSetting('remembered_user_facts_v1'), contains('中午一点吃饭'));
    expect(await native.models.exists(), isFalse);
    expect(await (await portable.stickerRoot).exists(), isFalse);
    expect(native.restoredModels, false);
  });

  test('R02 failed legacy install rolls back only the newly staged pack and model', () async {
    await fixture();
    final full = await legacyBackup();
    await native.models.delete(recursive: true);
    final local = await portable.stickerRoot;
    final existing = Directory(p.join(local.path, 'fixture-pack'));
    await existing.delete(recursive: true);
    final survivor = File(p.join(local.path, 'local-only','kept'));
    await survivor.parent.create(recursive: true);
    await survivor.writeAsString('keep');
    native.failApply = true;
    await expectLater(service.restoreBackupBundle(full.filePath), throwsStateError);
    expect(await survivor.readAsString(), 'keep');
    expect(await existing.exists(), isFalse);
    expect(await native.models.exists(), isFalse);
    expect(await local.list().length, 1);
    expect(native.busy, isFalse);
  });

  test('collection ZIP restores images and edited meanings independently of main backup', () async {
    await fixture();
    final store=CollectedStickerStorage(db:db), packs=StickerPackStorage(db:db);
    final image=base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAFklEQVR4nGP8z8DAwMDAxMDAwMDAAAANHQEDasKb6QAAAABJRU5ErkJggg==');
    await store.collect(image,caption:'困得不想上班',source:'user',sourceId:'test');
    final pack=(await packs.scanPacks()).firstWhere((p)=>p.id==CollectedStickerStorage.packId);
    final record=(await packs.readRecords(pack)).single;
    await packs.saveCaptionEdits({record.usageKey:'想摸鱼'});
    final bundle=await service.exportBackupBundle();
    final archive=await decode(bundle.filePath);
    expect(archive.files.any((f)=>f.name.contains('companion-collected-v1/index.db')),false);
    final archiveService=CollectedStickerArchive(db);
    final collection=await archiveService.exportZip();
    expect(collection.path,contains('收集的表情'));
    expect(archive.files.any((f)=>f.name.contains('fixture-pack/')),false);
    await packs.deletePack(CollectedStickerStorage.packId);
    await service.restoreBackupBundle(bundle.filePath);
    expect((await packs.scanPacks()).any((p)=>p.id==CollectedStickerStorage.packId),false);
    expect((await archiveService.importZip(collection.path))?.added,1);
    expect((await archiveService.importZip(collection.path))?.existing,1);
    final restored=(await packs.scanPacks()).firstWhere((p)=>p.id==CollectedStickerStorage.packId);
    final restoredRecord=(await packs.readRecords(restored)).single;
    expect(restoredRecord.caption,'想摸鱼');
    expect(await (await packs.fileFor(restored,restoredRecord)).readAsBytes(),image);
    expect((await store.sources())[record.path]?['source'],'user');
    expect((await packs.scanPacks()).any((p)=>p.id=='fixture-pack'),true);
    expect(await store.collect(image,caption:'重复',source:'qq',sourceId:'test2'),false);
  });

  test('legacy v3 collection is extracted explicitly and a later full restore preserves local edits', () async {
    await fixture();
    final store=CollectedStickerStorage(db:db), packs=StickerPackStorage(db:db);
    final gif=base64Decode('R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7');
    await store.collect(gif,caption:'旧表情',source:'qq',sourceId:'test');
    final pack=(await packs.scanPacks()).firstWhere((p)=>p.id==CollectedStickerStorage.packId);
    final record=(await packs.readRecords(pack)).single;
    final bundle=await service.exportBackupBundle();
    final archive=await decode(bundle.filePath);
    final state=object(archive,'state.json'), manifest=object(archive,'manifest.json');
    final portable=state['portable_state'] as Map;
    portable['version']=3;
    portable['resource_files']='external_with_collection';
    final hashes=<String,String>{};
    var length=0;
    for(final entry in {'index.db':File(p.join(pack.rootPath,'index.db')),
      'manifest.json':File(p.join(pack.rootPath,'manifest.json')),record.path:await packs.fileFor(pack,record)}.entries) {
      final path='stickers/${pack.id}/${entry.key}', bytes=await entry.value.readAsBytes();
      hashes[path]=sha256.convert(bytes).toString();length+=bytes.length;
      (portable['file_paths']['stickers'] as List).add('${pack.id}/${entry.key}');
      archive.addFile(ArchiveFile('portable/$path',bytes.length,bytes));
    }
    manifest['portable_bytes']=length;manifest['portable_files']=hashes;
    final bytes=utf8.encode(jsonEncode(state));
    manifest['state_bytes']=bytes.length;manifest['state_sha256']=sha256.convert(bytes).toString();
    archive.addFile(ArchiveFile('state.json',bytes.length,bytes));
    final meta=utf8.encode(jsonEncode(manifest));archive.addFile(ArchiveFile('manifest.json',meta.length,meta));
    await writeArchive(archive,bundle.filePath);
    await packs.deletePack(pack.id);
    expect((await service.extractLegacyCollection(bundle.filePath)).added,1);
    await packs.saveCaptionEdits({record.usageKey:'本机改过'});
    expect((await service.extractLegacyCollection(bundle.filePath)).existing,1);
    await service.restoreBackupBundle(bundle.filePath);
    final retained=(await packs.readRecords(pack)).single;
    expect(retained.caption,'本机改过');
    expect(await (await packs.fileFor(pack,retained)).readAsBytes(),gif);
  });

  test('collection restore failure rolls back current images and meanings', () async {
    await fixture();
    final store=CollectedStickerStorage(db:db), packs=StickerPackStorage(db:db);
    final image=base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAFklEQVR4nGP8z8DAwMDAxMDAwMDAAAANHQEDasKb6QAAAABJRU5ErkJggg==');
    await store.collect(image,caption:'开心',source:'user',sourceId:'test');
    final bundle=await service.exportBackupBundle();
    final gif=base64Decode('R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7');
    await store.collect(gif,caption:'后来收藏的',source:'qq',sourceId:'later');
    native.failApply=true;
    await expectLater(service.restoreBackupBundle(bundle.filePath), throwsStateError);
    final pack=(await packs.scanPacks()).firstWhere((p)=>p.id==CollectedStickerStorage.packId);
    final records=await packs.readRecords(pack);
    expect(records.map((r)=>r.caption),containsAll(['开心','后来收藏的']));
    expect(await (await packs.fileFor(pack,records.singleWhere((r)=>r.path.endsWith('.gif')))).readAsBytes(),gif);
    expect(native.busy,false);
  });

  test('restoring empty collection snapshot retains local collection and caption', () async {
    await fixture();
    final bundle=await service.exportBackupBundle();
    final store=CollectedStickerStorage(db:db), packs=StickerPackStorage(db:db);
    final image=base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAFklEQVR4nGP8z8DAwMDAxMDAwMDAAAANHQEDasKb6QAAAABJRU5ErkJggg==');
    await store.collect(image,caption:'开心',source:'user',sourceId:'test');
    await service.restoreBackupBundle(bundle.filePath);
    expect((await packs.scanPacks()).map((p)=>p.id),containsAll(['fixture-pack',CollectedStickerStorage.packId]));
    expect(await store.collect(image,caption:'重新收藏',source:'user',sourceId:'test'),false);
    expect((await packs.scanPacks()).length,2);
  });

  test('new backup restores settings while retaining externally imported resource files', () async {
    await fixture();
    final bundle = await service.exportBackupBundle();
    final archive = await decode(bundle.filePath);
    expect(archive.files.where((file) => file.name.startsWith('portable/')), isEmpty);
    expect(object(archive, 'manifest.json')['portable_bytes'], 0);
    final state = object(archive, 'state.json');
    expect(state['portable_state']['version'], 2);
    expect(state['portable_state']['resource_files'], 'external');
    final model = File(p.join(native.models.path, '女仆', 'model.moc3'));
    await model.writeAsString('KEEP_CURRENT_MODEL');
    native.prefs['caicai_stage'] = {'legPivot': .96};
    await service.restoreBackupBundle(bundle.filePath);
    expect(await model.readAsString(), 'KEEP_CURRENT_MODEL');
    expect(await File(p.join((await portable.stickerRoot).path,
      'fixture-pack', 'memes', '1.png')).exists(), true);
    expect(native.prefs['caicai_stage']['legPivot'], .87);
    expect(native.restoredModels, false);
  });

  test('settings-only archive on an installation without resources restores preferences without creating models', () async {
    await fixture();
    final bundle = await service.exportBackupBundle();
    await native.models.delete(recursive: true);
    await (await portable.stickerRoot).delete(recursive: true);
    native.prefs['caicai_stage'] = {};
    await service.restoreBackupBundle(bundle.filePath);
    expect(await native.models.exists(), false);
    expect(await (await portable.stickerRoot).exists(), false);
    expect(native.prefs['caicai_stage']['legPivot'], .87);
    expect(native.restoredModels, false);
  });

  test('settings-only payload cannot disguise resource entries as excluded', () {
    final config = {
      'version': 2, 'resource_files': 'external',
      'native_preferences': native.prefs,
      'secure_config': {for (final key in SecureConfig.portableKeys) key: null},
      'file_paths': {'live2d': ['model.moc3'], 'stickers': []},
    };
    expect(() => PortableCompanionStorage.validateState(config), throwsFormatException);
  });

  test('API URL credentials are stripped; unknown secure keys cannot enter portable config', () async {
    await secure.writeEndpoint(
      'https://user:pass@example.com/v1?api_key=SECRET&region=cn#token',
    );
    final state = await secure.exportPortableSettings();
    expect(state['deepseek_chat_endpoint'], 'https://example.com/v1?region=cn');
    expect(jsonEncode(state), isNot(contains('SECRET')));
    expect(
      () => SecureConfig.validatePortableSettings({
        ...state,
        'deepseek_api_key': 'SECRET',
      }),
      throwsFormatException,
    );
  });
  test('shared stickers survive backup on an empty device and keep local pack on restore', () async {
    await fixture();
    final stickers = StickerPackStorage(db: db);
    final pack = (await stickers.scanPacks()).single;
    await stickers.setPackEnabled(pack.id, true);
    final record = (await stickers.readRecords(pack)).single;
    final image = await stickers.prepareAttachment(pack: pack, record: record,
      messageId: 'shared-u', source: 'user_sticker:${pack.id}', attachments: MessageAttachmentStorage());
    await db.setSetting('transfer_lock', '0');
    await db.insertMessageWithAttachments(ChatMessage(id: 'shared-u', role: 'user',
      content: '', createdAt: DateTime.now()), [image]);
    await db.setSetting('transfer_lock', '1');
    final bundle = await service.exportBackupBundle();
    final archive = await decode(bundle.filePath);
    expect(archive.files.where((f) => f.name.startsWith('portable/stickers/')), isEmpty);
    expect(archive.files.where((f) => f.name.startsWith('media/originals/')).length, 1);
    final pickerBeforeRestore = await stickers.loadPickerCatalog();
    expect(pickerBeforeRestore.items.length, 1);
    await service.restoreBackupBundle(bundle.filePath);
    final pickerAfterRestore = await stickers.loadPickerCatalog();
    expect(identical(pickerBeforeRestore, pickerAfterRestore), isFalse);
    expect(pickerAfterRestore.items.length, pickerBeforeRestore.items.length);
    expect(await (await stickers.fileFor(pack, record)).exists(), isTrue);
    await stickers.deletePack(pack.id);
    await service.restoreBackupBundle(bundle.filePath);
    final restored = (await db.allMessageAttachments()).single;
    expect(await (await MessageAttachmentStorage().fileFor(restored.originalPath)).exists(), isTrue);
  });

  test('restoring an older backup preserves newly imported local shared originals', () async {
    await fixture();
    final old = await service.exportBackupBundle();
    final stickers = StickerPackStorage(db: db);
    final pack = (await stickers.scanPacks()).single;
    final record = (await stickers.readRecords(pack)).single;
    final before = await (await stickers.fileFor(pack, record)).readAsBytes();
    await service.restoreBackupBundle(old.filePath);
    expect(await (await stickers.fileFor(pack, record)).readAsBytes(), before);
    expect(await db.allMediaBlobs(), isEmpty);
  });

  Future<void> legacyMediaFixture({bool missing = false}) async {
    final attachment = MessageAttachment(id: 'legacy-image', messageId: 'legacy-message',
      kind: 'image', originalPath: 'originals/legacy.jpg', thumbnailPath: 'thumbnails/legacy.png',
      mimeType: 'image/jpeg', byteSize: 4, width: 2, height: 2, source: 'fixture', createdAt: DateTime(2026));
    await db.setSetting('transfer_lock', '0');
    await db.insertMessageWithAttachments(ChatMessage(id: attachment.messageId, role: 'user',
      content: 'fixture', createdAt: DateTime(2026)), [attachment]);
    await db.setSetting('transfer_lock', '1');
    final sql = await db.database;
    await sql.insert('companion_album_candidates', {
      'id': 'legacy-album', 'source_kind': 'fixture', 'source_id': 'legacy-album',
      'lifecycle_state': 'saved', 'created_at': 1, 'updated_at': 1,
      'original_path': 'originals/album.jpg', 'thumbnail_path': 'thumbnails/album.png',
    });
    if (!missing) {
      for (final path in ['chat_attachments/originals/legacy.jpg', 'chat_attachments/thumbnails/legacy.png',
        'companion_album/originals/album.jpg', 'companion_album/thumbnails/album.png']) {
        final file = File(p.join(root.path, 'support', path));
        await file.parent.create(recursive: true);
        await file.writeAsBytes([1, 2, 3, 4]);
      }
    }
  }

  for (final manual in [false, true]) {
    test('native export finish failure cleans only this ZIP and allows retry (manual=$manual)', () async {
      await db.setSetting('transfer_lock', '0');
      final purpose = manual ? 'manual_export' : 'backup_export';
      final token = await db.acquireTransferFreeze(purpose: purpose);
      final temp = Directory(p.join(root.path, 'temp'));
      final other = await File(p.join(temp.path, 'another.zip')).writeAsString('keep');
      native.failFinishOnce = true;
      final doExport = manual ? service.exportBundle : service.exportBackupBundle;
      await expectLater(doExport(), throwsStateError);
      expect(native.failFinishOnce, isFalse);
      expect(await temp.list().map((entry) => entry.path).toList(), [other.path]);
      expect(await db.getSetting('active_brain'), '1');
      expect(await db.getSetting('pending_outbound_snapshot_id') ?? '', isEmpty);
      // The page still owns an ordinary backup freeze. A cancelled takeover
      // drops its reservation and freeze together before returning the error.
      expect(await db.releaseTransferFreeze(token), !manual);
      final retry = await db.acquireTransferFreeze(purpose: purpose);
      final bundle = await doExport();
      expect(await File(bundle.filePath).exists(), isTrue);
      if (manual) {
        final id = bundle.metadata.snapshotId;
        expect(await db.markManualExportSaving(retry, id), isTrue);
        await expectLater(doExport(), throwsStateError);
        expect(await db.getSetting('pending_outbound_snapshot_id'), id);
        expect(await File(bundle.filePath).exists(), isTrue);
        expect(await db.cancelPreparedTransferSnapshot(id, pickerOwner: retry), isTrue);
      } else {
        expect(await db.releaseTransferFreeze(retry), isTrue);
      }
    });
  }

  test('R03 offline transfer honors target generation, explicit takeover and replay receipt', () async {
    await db.setSetting('transfer_lock', '0');
    await db.setSetting('state_generation', '11');
    final outgoing = await db.acquireTransferFreeze(purpose: 'manual_export');
    final bundle = await service.exportBundle();
    final meta = bundle.metadata;
    expect(meta.protocolVersion, 7);
    expect(meta.sourceGeneration, 12);
    expect(await db.markManualExportSaving(outgoing, meta.snapshotId), isTrue);
    await db.pauseAfterManualTransferExport(
      snapshotId: meta.snapshotId, lineageId: meta.lineageId,
      generation: meta.sourceGeneration, pickerOwner: outgoing,
    );
    // This device cannot revoke the offline file on a different installation.
    expect(await db.forceLocalBrainTakeover(), 13);
    await db.enterLocalStandby();

    final other = Directory(p.join(root.path, 'receiver'));
    await Directory(p.join(other.path, 'temp')).create(recursive: true);
    PathProviderPlatform.instance = _Paths(other);
    final target = await AppDatabase.createForTesting(databaseFactoryFfi,
        path: p.join(other.path, 'receiver.db'));
    try {
      final receiver = SnapshotService(target, portableStorage: PortableCompanionStorage(
        stickers: StickerPackStorage(db: target),
        native: _Native(Directory(p.join(other.path, 'native', 'current'))),
        secure: secure, stickerDirectory: Directory(p.join(other.path, 'support', 'sticker_packs')),
      ));
      await target.setSetting('state_lineage_id', meta.lineageId);
      for (final generation in [13, 12]) {
        await target.setSetting('state_generation', '$generation');
        final owner = await target.acquireTransferFreeze(purpose: 'manual_import');
        await expectLater(receiver.importBundle(bundle.filePath),
            throwsA(isA<SnapshotStaleException>()));
        expect(await target.releaseTransferFreeze(owner), isTrue);
      }
      await target.setSetting('state_generation', '11');
      final owner = await target.acquireTransferFreeze(purpose: 'manual_import');
      final imported = await receiver.importBundle(bundle.filePath);
      expect(imported.imported, isTrue);
      expect(await target.releaseTransferFreeze(owner), isFalse);
      expect(await target.getSetting('transfer_lock_owner'), '');
      expect(await target.getSetting('transfer_lock'), '0');
      expect(await target.brainWorkAllowed(), isFalse);
      await expectLater(target.forceLocalBrainTakeover(), throwsStateError);
      expect(await target.activatePendingImportedBrain(expectedSnapshotId: meta.snapshotId), 13);
      expect(await target.brainWorkAllowed(), isTrue);
      final retry = await target.acquireTransferFreeze(purpose: 'manual_import');
      expect((await receiver.importBundle(bundle.filePath)).duplicate, isTrue);
      expect(await target.releaseTransferFreeze(retry), isTrue);
      expect(await target.getSetting('state_generation'), '13');
      expect(await target.pendingImportedTransfer(), isNull);
    } finally {
      await target.closeForTesting();
    }
  });

  registerR04ConnectionCases(() => db, () => service, () => secure);
  registerR03LimitsCases(() => db, () => service, () => root, () => legacyMediaFixture());
  registerR03SpaceCases(() => db, () => service, () => root, () => fixture());
  registerR02MediaCases(() => db, () => service, () => root, () => legacyMediaFixture());

  test('optimizer cannot change owners or bytes after exportAll until archive is complete', () async {
    await legacyMediaFixture();
    final barrier = _ExportBarrier(native: native, secure: secure);
    final exporter = SnapshotService(db, portableStorage: barrier);
    final exporting = exporter.exportBackupBundle();
    final exportingCleanup = _drainForCleanup(exporting);
    Future<void>? optimizingCleanup;
    try {
      await _waitForBarrier(barrier.captured.future, exporting);
      var optimized = false;
      final optimizing = MediaStorageOptimizer(db: db).optimize().then((value) {
        optimized = true;
        return value;
      });
      optimizingCleanup = _drainForCleanup(optimizing);
      await Future<void>.delayed(Duration.zero);
      expect(optimized, isFalse);
      expect((await db.allMessageAttachments().timeout(_barrierTimeout)).single.blobId, isEmpty);
      barrier.release.complete();
      final bundle = await exporting.timeout(_barrierTimeout);
      expect(await exporter.inspectBundle(bundle.filePath), isA<SnapshotMetadata>());
      expect(bundle.metadata.missingLegacyMediaFiles, 0);
      expectAlbumSummary(bundle.metadata, bundled: 1);
      final archive = await decode(bundle.filePath);
      expect((object(archive, 'manifest.json')['attachment_files'] as Map).length, 2);
      expect((object(archive, 'manifest.json')['album_files'] as Map).length, 2);
      await optimizing.timeout(_barrierTimeout);
      expect((await db.allMessageAttachments()).single.blobId, isNotEmpty);
      expect(await File(p.join(root.path, 'support/chat_attachments/originals/legacy.jpg')).exists(), isFalse);
      // Export after the migration must use the new shared owners and pass the
      // same semantic import validator, not just ZIP CRC verification.
      final next = await service.exportBackupBundle();
      expect((await service.inspectBundle(next.filePath)).missingLegacyMediaFiles, 0);
      final nextManifest = object(await decode(next.filePath), 'manifest.json');
      expect(nextManifest['attachment_files'], isEmpty);
      expect(nextManifest['album_files'], isEmpty);
      expect(nextManifest['media_files'], isNotEmpty);
    } finally {
      if (!barrier.release.isCompleted) barrier.release.complete();
      await exportingCleanup;
      if (optimizingCleanup != null) await optimizingCleanup;
    }
  });

  test('known missing legacy files are accurately reported through export inspect and restore', () async {
    await legacyMediaFixture(missing: true);
    final bundle = await service.exportBackupBundle();
    expect(bundle.metadata.missingAttachmentFiles, 2);
    expect(bundle.metadata.missingAlbumFiles, 2);
    expectAlbumSummary(bundle.metadata, bundled: 0, missing: 1);
    final inspected = await service.inspectBundle(bundle.filePath);
    expect(inspected.missingLegacyMediaFiles, 4);
    expect(inspected.missingMediaWarning, contains('4 个旧图片文件缺失'));
    final restored = await service.restoreBackupBundle(bundle.filePath);
    expect(restored!.metadata.missingLegacyMediaFiles, 4);
    expectAlbumSummary(restored.metadata, bundled: 0, missing: 1);
    expect((await db.allMessageAttachments()).single.originalPath, 'originals/legacy.jpg');
  });

  test('missing shared bytes are rejected instead of being downgraded to a legacy warning', () async {
    await legacyMediaFixture();
    await MediaStorageOptimizer(db: db).optimize();
    final blobs = await db.allMediaBlobs();
    final missing = File(p.join(root.path, 'support/media_blobs', blobs.first.originalPath));
    await missing.delete();
    await expectLater(service.exportBackupBundle(), throwsStateError);
  });

  for (final capacity in <String, SnapshotArchiveLimits>{
    'state': const SnapshotArchiveLimits(maxStateBytes: 1),
    'manifest': const SnapshotArchiveLimits(maxManifestBytes: 1),
    'entry count': const SnapshotArchiveLimits(maxArchiveEntries: 1),
    'expanded bytes': const SnapshotArchiveLimits(maxExpandedBytes: 1),
    'ZIP bytes': const SnapshotArchiveLimits(maxArchiveBytes: 1),
  }.entries) {
    test('export rejects ${capacity.key} overflow and leaves source state intact', () async {
      await db.setSetting('capacity_test_kept', '完整的记忆与作品🙂');
      final bounded = SnapshotService(db, portableStorage: portable,
        archiveLimits: capacity.value);
      await expectLater(bounded.exportBackupBundle(), throwsFormatException);
      expect(await db.getSetting('capacity_test_kept'), '完整的记忆与作品🙂');
      expect(await db.getSetting('active_brain'), '1');
      expect(native.busy, isFalse);
      expect(await Directory(p.join(root.path, 'temp')).list().toList(), isEmpty);

      // The same bound rejects a valid default-sized archive before restore.
      // A failed export must also leave the ordinary exporter usable.
      final bundle = await service.exportBackupBundle();
      await expectLater(bounded.inspectBundle(bundle.filePath), throwsFormatException);
      expect(await service.inspectBundle(bundle.filePath), isA<SnapshotMetadata>());
      expect(await db.getSetting('capacity_test_kept'), '完整的记忆与作品🙂');
    });
  }

  test('immersive background image and offscreen geometry survive the real ZIP backup restore',() async {
    await db.setSetting('transfer_lock','0');
    final source=File(p.join(root.path,'picked-background.png'));
    await source.writeAsBytes(base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Wl2lGAAAAAASUVORK5CYII='));
    final draft=PreparedImageAttachment(id:'room-background',originalFile:source,thumbnailFile:source,
      originalExtension:'.png',mimeType:'image/png',byteSize:await source.length(),
      width:1,height:1,source:'immersive_background',createdAt:DateTime.now());
    final backgrounds=RoomBackgroundStorage(db);
    const geometry=RoomBackgroundConfig(mode:'custom',scale:2.3,x:-2.4,y:3.7);
    await backgrounds.save(await backgrounds.load(),geometry,image:draft);
    final id=(await backgrounds.load()).blobId;
    expect(await db.removeUnreferencedMediaBlob(id),isNull);
    expect(await db.deleteMediaCacheBlobs({id}),isEmpty);
    expect(await db.takeUnreferencedMediaBlobs(),isEmpty);
    await db.setSetting('transfer_lock','1');
    final bundle=await service.exportBackupBundle();
    await source.delete(); // The picker path must not be required after Save.
    await db.setSetting(RoomBackgroundConfig.settingKey,const RoomBackgroundConfig(mode:'none').encode());
    await db.setSetting(RoomBackgroundConfig.blobKey,'');
    await service.restoreBackupBundle(bundle.filePath);
    await db.setSetting('active_brain','1');await db.setSetting('transfer_lock','0');
    final restored=await backgrounds.load();
    expect(restored.config.encode(),geometry.encode());expect(restored.blobId,id);
    expect(await restored.file!.exists(),true);
    expect(await restored.file!.readAsBytes(),base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Wl2lGAAAAAASUVORK5CYII='));
    final stale=await backgrounds.load();
    await db.setSetting('runtime_state_epoch_v1','new-runtime-after-restore');
    await expectLater(backgrounds.save(stale,const RoomBackgroundConfig(mode:'none')),throwsStateError);
    expect((await backgrounds.load()).blobId,id);
    await backgrounds.save(await backgrounds.load(),const RoomBackgroundConfig(mode:'none'));
    expect((await backgrounds.load()).config.visible,false);
    expect((await backgrounds.load()).blobId,isEmpty);
    expect(await db.mediaBlobById(id),isNull);
  });

}

Future<String> _digest(List<int> bytes) async =>
    sha256.convert(bytes).toString();
