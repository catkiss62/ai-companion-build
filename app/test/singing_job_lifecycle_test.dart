import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show Endian;
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/features/singing/singing_model_store.dart';
import 'package:ai_companion_localfirst/features/singing/singing_service.dart';
import 'package:ai_companion_localfirst/features/singing/singing_request.dart';
import 'package:ai_companion_localfirst/features/singing/singing_chat_records.dart';
import 'package:ai_companion_localfirst/features/singing/song_source.dart';
import 'package:archive/archive.dart';
import 'support/singing_wave.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _RecordingSource extends SongSource {
  int requests = 0;
  Completer<void>? searchGate;
  SongSourceConfirmation? question;
  String selectedLink = '';
  String? redirected;
  String? providerTitle;
  @override
  Future<String> catalogLink(String link) async => redirected ?? link;
  bool acceptedMuxed = false;

  @override
  Future<SongRecording> downloadSelection({
    required String title,
    String artist = '',
    String sourceLink = '',
    bool allowMuxed = false,
    bool preferChorus = false,
    required Directory directory,
    required bool Function() isCancelled,
  }) async {
    final ask = question;
    if (ask != null &&
        (sourceLink != ask.sourceLink || allowMuxed != ask.allowMuxed)) {
      throw ask;
    }
    selectedLink = sourceLink;
    acceptedMuxed = allowMuxed;
    return download(
      title: title,
      directory: directory,
      isCancelled: isCancelled,
    );
  }

  @override
  Future<SongRecording> download({
    required String title,
    required Directory directory,
    required bool Function() isCancelled,
  }) async {
    requests++;
    if (searchGate != null) await searchGate!.future;
    if (isCancelled()) throw const SongSourceException('已取消找歌');
    return SongRecording(
      file: await File('${directory.path}/source').writeAsString('fixture'),
      title: providerTitle ?? title,
      artist: '演唱者',
      provider: '音源',
      pageUrl: 'https://example.test/track/1',
    );
  }
}

Future<File> _pack(
  Directory dir, {
  bool broken = false,
  bool incomplete = false,
  String flowPayload = 'fixture:flow',
}) async {
  final archive = Archive();
  final items = <Map<String, Object?>>[];
  for (final name in [
    'content',
    'pitch',
    'flow',
    'vocoder',
    'separation',
    if (!incomplete) 'condition',
  ]) {
    final payload = utf8.encode(name == 'flow' ? flowPayload : 'fixture:$name');
    archive.add(ArchiveFile.bytes('$name.onnx', payload));
    items.add({
      'path': '$name.onnx',
      'bytes': payload.length,
      'sha256': sha256.convert(broken ? [0] : payload).toString(),
    });
  }
  archive.add(
    ArchiveFile.string(
      'manifest.json',
      jsonEncode({
        'format': 'little-whale-singing',
        'version': 1,
        'name': '测试音色',
        'files': items,
      }),
    ),
  );
  return File(
    '${dir.path}/pack.zip',
  ).writeAsBytes(ZipEncoder().encode(archive));
}

Future<void> _wait(bool Function() condition) async {
  for (var tries = 0; tries < 500; tries++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('任务状态未被更新');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.aicompanion.localfirst/singing');
  final host =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory dir;
  late AppDatabase db;
  late SingingService service;
  late _RecordingSource source;
  late List<String> calls;
  late String flowPayload;
  Completer<void>? renderGate;
  SingingService open() => SingingService(
    database: db,
    supportDirectory: () async => Directory('${dir.path}/files'),
    cacheDirectory: () async => Directory('${dir.path}/cache'),
    source: source,
  );

  Future<void> commitTurn(String id, {String role = 'user'}) =>
      db.insertMessage(
        ChatMessage(
          id: id,
          role: role,
          content: '点歌',
          createdAt: DateTime.now(),
        ),
      );

  setUp(() async {
    sqfliteFfiInit();
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    dir = await Directory.systemTemp.createTemp('singing-test-');
    source = _RecordingSource();
    flowPayload = 'fixture:flow';
    calls = [];
    renderGate = null;
    host.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'pickPack') {
        return (await _pack(dir, flowPayload: flowPayload)).path;
      }
      if (call.method == 'render') {
        final part = File(call.arguments['outputPath'] as String);
        if (renderGate != null) await renderGate!.future;
        await part.writeAsBytes(
          testSingingWave(
            channels: call.arguments['aCappella'] == true ? 1 : 2,
          ),
        );
        return {'path': part.path, 'durationMs': 100,
          if (call.arguments['pitchMode'] == 'shift:4') 'pitchSemitones': 4};
      }
      return <String, Object?>{};
    });
    service = open();
  });
  tearDown(() async {
    service.dispose();
    host.setMockMethodCallHandler(channel, null);
    await db.closeForTesting();
    await dir.delete(recursive: true);
  });

  test('new recording saves after commit without waiting on shared storage', () async {
    const libraryChannel = MethodChannel('ai_companion/song_library');
    final pending = Completer<void>();
    final saved = <String>[];
    host.setMockMethodCallHandler(libraryChannel, (call) async {
      if (call.method == 'supported') return true;
      if (call.method != 'ensure') throw StateError('unexpected library operation');
      final file = File(call.arguments['path'] as String);
      final digest = sha256.convert(await file.readAsBytes()).toString();
      if (call.arguments['sha256'] != digest ||
          !service.jobs.any((j) => j.playable && j.outputSha256 == digest)) {
        throw StateError('uncommitted recording');
      }
      saved.add(digest);
      await pending.future;
      return 'content://songs/$digest';
    });
    try {
      await service.importModel();
      await service.library.setEnabled(true);
      await commitTurn('library-new-song');
      await service.enqueueFromChat('晴窗', requestId: 'library-new-song');
      await _wait(() => !service.busy && saved.isNotEmpty);
      final card = service.forRequest('library-new-song')!;
      expect(card.playable, isTrue);
      expect(card.previouslyUploaded, isFalse);
      expect(saved, [card.outputSha256]);
      expect(service.library.busy, isTrue);
    } finally {
      pending.complete();
      await _wait(() => !service.library.busy);
      host.setMockMethodCallHandler(libraryChannel, null);
    }
  });

  test(
    'two links to the same recording reuse the finished file before another source download',
    () async {
      await service.importModel();
      await commitTurn('original-song');
      await service.enqueueFromChat('晴窗', requestId: 'original-song');
      await _wait(() => !service.busy);
      final old = service.forRequest('original-song')!;
      expect(old.playable, isTrue);
      source.redirected = old.pageUrl;
      final count = source.requests;
      await commitTurn('short-share');
      final replay = await service.enqueueRequest(
        const SingingRequest(
          '自定义歌名',
          sourceLink: 'https://163cn.tv/sample',
          aCappella: false,
        ),
        requestId: 'short-share',
      );
      expect(replay.id, old.id);
      expect(replay.displayTitle, '自定义歌名');
      expect(replay.sourceTitle, old.sourceTitle);
      await service.renameRecording(replay, '烂奇迹');
      service.dispose();
      service = open();
      await service.initialize();
      await commitTurn('replay-by-name');
      final renamed = await service.enqueueRequest(
        const SingingRequest('烂奇迹', aCappella: false, replayOnly: true),
        requestId: 'replay-by-name',
      );
      expect(renamed.outputPath, old.outputPath);
      expect(renamed.displayTitle, '烂奇迹');
      expect(service.jobs, hasLength(1));
      expect(source.requests, count);
    },
  );

  test('变调重新下载合流须再确认，取消不授权重试，换包时拒绝续做', () async {
    await service.importModel();
    await commitTurn('original-muxed');
    source.question = const SongSourceConfirmation(
      '确认下载合流',
      title: '原曲',
      artist: '演唱者',
      sourceLink: 'https://example.test/track/1',
      allowMuxed: true,
    );
    final first = await service.enqueueFromChat('原曲', requestId: 'original-muxed');
    await _wait(() => !service.busy);
    expect(source.requests, 0);
    await service.confirmCard(service.byId(first.id)!);
    await _wait(() => !service.busy);
    final original = service.byId(first.id)!;
    expect(original.playable, isTrue, reason: original.error);
    expect(source.requests, 1);
    await service.editRecording(original, '原曲', '演唱者', 4);
    await _wait(() => !service.busy);
    final edit = service.jobs.singleWhere((job) => job.isPitchEdit);
    expect(edit.status, 'awaiting_confirmation');
    expect(edit.modelIdentity, original.modelIdentity);
    expect(source.requests, 1);
    await service.cancel(edit.id);
    await expectLater(service.confirmCard(edit), throwsStateError);
    await service.retry(edit.id);
    await _wait(() => !service.busy);
    final card = service.byId(edit.id)!;
    expect(card.status, 'awaiting_confirmation');
    expect(card.attempt, isNot(edit.attempt));
    expect(source.requests, 1);
    flowPayload = 'fixture:FLOW';
    await service.importModel();
    await expectLater(service.confirmCard(card), throwsStateError);
    expect(service.byId(edit.id)?.status, 'awaiting_confirmation');
    expect(service.byId(edit.id)?.modelIdentity, original.modelIdentity);
    expect(source.requests, 1);
    flowPayload = 'fixture:flow';
    await service.importModel();
    await service.confirmCard(card);
    await _wait(() => !service.busy);
    final result = service.byId(edit.id)!;
    expect(result.playable, isTrue, reason: result.error);
    expect(result.modelIdentity, original.modelIdentity);
    expect(result.semitones, 4);
    expect(source.requests, 2);
    expect(source.selectedLink, original.pageUrl);
    expect(source.acceptedMuxed, isTrue);
  });

  test('变调按原音源另存一张卡，两版可独立播放和删除，不发送聊天回执', () async {
    await service.importModel();
    await commitTurn('original-voice');
    await service.enqueueFromChat('烂奇迹',requestId:'original-voice');
    await _wait(() => !service.busy);
    final original = service.forRequest('original-voice')!;
    await service.editRecording(original, '烂奇迹', '只改署名', 0);
    expect(service.jobs.single.outputPath, original.outputPath);
    expect(service.jobs.single.attempt, original.attempt);
    await service.editRecording(original, '烂奇迹', '原唱署名', 4);
    await _wait(() => !service.busy);
    final other = service.jobs.singleWhere((song) => song.id != original.id);
    expect(other.playable,isTrue,reason:other.error);
    expect(other.notifyChat,isFalse);
    expect(other.artist,'原唱署名');
    expect(other.pageUrl,original.pageUrl);
    expect(other.semitones,4);
    expect(other.outputPath,isNot(original.outputPath));
    await service.editRecording(other, '烂奇迹', '原唱署名', 0);
    await _wait(() => !service.busy);
    final restored = service.jobs.singleWhere((j) => j.id != original.id && j.id != other.id);
    expect(restored.playable, isTrue, reason: restored.error);
    expect(restored.semitones, 0);
    expect(restored.outputPath, isNot(original.outputPath));
    expect(restored.pageUrl, original.pageUrl);
    await service.deleteRecord(original.id);
    expect(await File(other.outputPath).exists(),isTrue);
  });

  test('新链接手填歌名优先于视频标题，并传给聊天和重发', () async {
    await service.importModel();
    await commitTurn('named-link');
    source.providerTitle = '这段视频的标题和歌名不同';
    const request = SingingRequest(
      '烂奇迹',
      aCappella: false,
      sourceLink: 'https://www.bilibili.com/video/BV17x411w7KC?p=2',
    );
    await service.enqueueRequest(request, requestId: 'named-link');
    await _wait(() => !service.busy);
    final job = service.forRequest('named-link')!;
    expect(job.playable, isTrue);
    expect(job.displayTitle, '烂奇迹');
    expect(job.sourceTitle, source.providerTitle);
    expect(
      jsonDecode(SingingChatRecords.fact(job, playable: true))['歌名'],
      '烂奇迹',
    );
    await commitTurn('by-name');
    final replay = await service.enqueueRequest(
      const SingingRequest('烂奇迹', aCappella: false, replayOnly: true),
      requestId: 'by-name',
    );
    expect(replay.id, job.id);
    expect(source.requests, 1);
  });

  test(
    'a submitted song from an old authority is not dispatched on restart',
    () async {
      const request = SingingRequest('旧申请', aCappella: false);
      await db.createGenerationTurn(
        user: ChatMessage(
          id: 'stale-song',
          role: 'user',
          content: request.panelText,
          createdAt: DateTime.now(),
        ),
        assistantMessageId: 'stale-reply',
        model: 'test',
        reasoningEffort: 'high',
        singingIntent: request.toMap(),
      );
      await db.setSetting(
        AppDatabase.singingAuthorityRevisionKey,
        'new-authority',
      );
      await service.initialize();
      expect(service.forRequest('stale-song'), isNull);
      expect(
        await db.getSetting('${AppDatabase.pendingSongPrefix}stale-song'),
        isNull,
      );
    },
  );

  test('old invalid links cannot block other receipts or erase chat', () async {
    const bad = '唱这条链接里的歌：https://music.163.com/playlist?id=123';
    final user = ChatMessage(
      id: 'bad',
      role: 'user',
      content: bad,
      createdAt: DateTime.now(),
    );
    final request = SingingRequest.parse(bad)!;
    expect(SingingService.rejection(request, user.id), contains('单曲'));
    final p2 = SingingRequest.parse('唱 BV1234567890 P2')!;
    expect(SingingService.validatedLink(p2, 'p2'), endsWith('?p=2'));
    final turn = await db.createGenerationTurn(
      user: user,
      assistantMessageId: 'answer',
      model: 'test',
      reasoningEffort: 'high',
      singingIntent: request.toMap(),
    );
    await db.setSetting('${AppDatabase.pendingSongPrefix}broken', '{');
    await (await db.database).update(
      'generation_jobs',
      {'status': 'completed'},
      where: 'id=?',
      whereArgs: [turn.id],
    );
    const good = SingingRequest('晴窗', aCappella: false);
    await db.createGenerationTurn(
      user: ChatMessage(
        id: 'next',
        role: 'user',
        content: good.panelText,
        createdAt: DateTime.now(),
      ),
      assistantMessageId: 'next-a',
      model: 'test',
      reasoningEffort: 'high',
      singingIntent: good.toMap(),
    );
    await service.initialize();
    expect(service.forRequest('next')?.title, '晴窗');
    for (final id in ['bad', 'broken', 'next']) {
      expect(
        await db.getSetting('${AppDatabase.pendingSongPrefix}$id'),
        isNull,
      );
    }
    final row = (await (await db.database).query(
      'messages',
      where: 'id=?',
      whereArgs: ['bad'],
    )).single;
    expect(row['content'], bad);
    expect(
      (await SingingChatRecords(db).submitted(user))?.prompt,
      contains('单曲'),
    );
    service.dispose();
    service = open();
    await service.initialize();
    expect(service.forRequest('bad'), isNull);
    expect(service.forRequest('next'), isNotNull);
  });

  test('a transient write failure leaves a valid request retryable', () async {
    const song = SingingRequest('晴窗', aCappella: false);
    await db.createGenerationTurn(
      user: ChatMessage(
        id: 'hold',
        role: 'user',
        content: song.panelText,
        createdAt: DateTime.now(),
      ),
      assistantMessageId: 'hold-a',
      model: 'test',
      reasoningEffort: 'high',
      singingIntent: song.toMap(),
    );
    final sql = await db.database;
    await sql.execute(
      "CREATE TRIGGER hold_song BEFORE INSERT ON settings "
      "WHEN NEW.key GLOB 'singing_record_v1:*' "
      "BEGIN SELECT RAISE(ABORT, 'temporary write failure'); END",
    );
    await service.initialize();
    expect(
      await db.getSetting('${AppDatabase.pendingSongPrefix}hold'),
      isNotNull,
    );
    await sql.execute('DROP TRIGGER hold_song');
    await service.finishAccepted('hold');
    expect(service.forRequest('hold')?.title, '晴窗');
    expect(await db.getSetting('${AppDatabase.pendingSongPrefix}hold'), isNull);
  });

  test('a segment answer cannot reappear as a named song on restart', () async {
    const input = '唱整首歌吧';
    expect(SingingRequest.parseSegmentReply(input), isNotNull);
    expect(SingingRequest.parse(input), isNull);
    expect(SingingRequest.parse('唱《整首歌》')?.title, '整首歌');
    await db.createGenerationTurn(
      user: ChatMessage(
        id: 'segment',
        role: 'user',
        content: input,
        createdAt: DateTime.now(),
      ),
      assistantMessageId: 'segment-a',
      model: 'test',
      reasoningEffort: 'high',
      singingIntent: const SingingRequest('整首歌', aCappella: false).toMap(),
    );
    await service.initialize();
    expect(service.forRequest('segment'), isNull);
    expect(
      await db.getSetting('${AppDatabase.pendingSongPrefix}segment'),
      isNull,
    );
  });

  test(
    'an accepted song survives a stop before the foreground dispatched it',
    () async {
      const request = SingingRequest(
        '晴窗',
        aCappella: true,
        segmentMode: 'chorus',
        pitchMode: 'octave',
      );
      await db.createGenerationTurn(
        user: ChatMessage(
          id: 'accepted-song',
          role: 'user',
          content: request.panelText,
          createdAt: DateTime.now(),
        ),
        assistantMessageId: 'accepted-reply',
        model: 'test',
        reasoningEffort: 'high',
        singingIntent: request.toMap(),
      );
      await service.initialize();
      final song = service.forRequest('accepted-song')!;
      expect(song.aCappella, true);
      expect(song.pitchMode, 'octave');
      expect(song.segmentMode, 'chorus');
      await service.finishAccepted('accepted-song');
      expect(
        service.jobs.where((j) => j.requestId == 'accepted-song'),
        hasLength(1),
      );
      expect(
        await db.getSetting('${AppDatabase.pendingSongPrefix}accepted-song'),
        isNull,
      );
    },
  );

  test(
    'original card can confirm after another chat turn and rejects stale taps',
    () async {
      await service.importModel();
      await commitTurn('card-question');
      source.question = const SongSourceConfirmation(
        '选择录音',
        title: '歌名',
        artist: '歌手',
        sourceLink: 'https://www.bilibili.com/video/BV17x411w7KC',
        allowMuxed: true,
      );
      final task = await service.enqueueFromChat(
        '候选',
        requestId: 'card-question',
      );
      await _wait(() => !service.busy);
      final card = service.byId(task.id)!;
      expect(card.status, 'awaiting_confirmation');
      await commitTurn('other', role: 'assistant');
      await service.confirmCard(card);
      await _wait(() => !service.busy);
      expect(service.byId(card.id)?.status, 'completed');
      await expectLater(service.confirmCard(card), throwsStateError);
    },
  );

  test(
    'pack identity tracks verified contents across restarts and same-name replacements',
    () async {
      final store = SingingModelStore(Directory('${dir.path}/models'));
      final old = await store.install(await _pack(dir));
      final manifest = File('${store.current.path}/manifest.json');
      final metadata = jsonDecode(await manifest.readAsString()) as Map;
      metadata['files'] = (metadata['files'] as List).reversed.toList();
      await manifest.writeAsString(jsonEncode(metadata));
      expect((await store.recover())?.identity, old.identity);
      final replacement = await store.install(
        await _pack(dir, flowPayload: 'fixture:FLOW'),
      );
      expect(replacement.name, old.name);
      expect(replacement.bytes, old.bytes);
      expect(replacement.identity, isNot(old.identity));
      expect((await store.describe())?.identity, replacement.identity);
    },
  );

  test(
    'bad replacement leaves installed graphs intact; absent graphs rejected and interrupted swap recovered',
    () async {
      final root = Directory('${dir.path}/models');
      final store = SingingModelStore(root);
      final info = await store.install(await _pack(dir));
      expect(info.bytes, greaterThan(0));
      await expectLater(
        store.install(await _pack(dir, broken: true)),
        throwsFormatException,
      );
      await expectLater(
        store.install(await _pack(dir, incomplete: true)),
        throwsFormatException,
      );
      expect(
        await File('${store.current.path}/flow.onnx').readAsString(),
        'fixture:flow',
      );
      await store.current.rename('${root.path}/previous');
      await Directory('${root.path}/incoming').create();
      expect((await store.recover())?.name, '测试音色');
      await store.remove();
      expect(await store.describe(), isNull);
    },
  );

  test(
    'restart removes detached and legacy partial model files without touching recordings or other model roots',
    () async {
      final store = SingingModelStore(Directory('${dir.path}/singing/models'));
      final song = File('${dir.path}/singing/songs/old.wav');
      final voice = File('${dir.path}/tts/model.onnx');
      for (final file in [song, voice]) {
        await file.parent.create(recursive: true);
        await file.writeAsString('keep');
      }
      for (final legacy in [true, false]) {
        await store.install(await _pack(dir));
        final partial = legacy
            ? store.current
            : await store.current.rename('${store.root.path}/removing');
        await File('${partial.path}/pitch.onnx').delete();
        expect(await store.describe(), isNull);
        final restarted = SingingModelStore(store.root);
        expect(await restarted.recover(), isNull);
        expect(await restarted.recover(), isNull);
        expect(await store.root.list().isEmpty, isTrue);
        expect(await song.readAsString(), 'keep');
        expect(await voice.readAsString(), 'keep');
      }
    },
  );

  test(
    'partial current never displaces a complete interrupted install backup',
    () async {
      final store = SingingModelStore(Directory('${dir.path}/models'));
      final pack = await store.install(await _pack(dir));
      await store.current.rename('${store.root.path}/previous');
      await store.current.create();
      await File('${store.current.path}/content.onnx').writeAsString('partial');
      expect((await store.recover())?.bytes, pack.bytes);
      expect(await store.root.list().length, 1);
      expect((await store.describe())?.name, '测试音色');
    },
  );

  test(
    'reuse binds a fresh real message to the single local WAV, survives restart, and deletes links with the recording',
    () async {
      await service.importModel();
      await commitTurn('first-song');
      final first = await service.enqueueFromChat(
        '烂奇迹（不小心惹了上帝）',
        requestId: 'first-song',
      );
      await _wait(() => !service.busy);
      await commitTurn('another-turn');
      final same = await service.enqueueFromChat(
        '烂奇迹',
        requestId: 'another-turn',
      );
      expect(same.id, first.id);
      expect(same.modelIdentity, isNotEmpty);
      expect(service.forRequest('another-turn')?.outputPath, same.outputPath);
      expect(service.jobs, hasLength(1));
      expect(await File(same.outputPath).exists(), true);
      expect(source.requests, 1);
      expect(
        (await SingingService.readForRequest('another-turn', database: db))?.id,
        first.id,
      );
      service.dispose();
      service = open();
      await service.initialize();
      expect(service.forRequest('another-turn')?.id, first.id);
      await service.deleteRecord(first.id);
      expect(
        await SingingService.readForRequest('another-turn', database: db),
        isNull,
      );
      expect(service.forRequest('another-turn'), isNull);
    },
  );

  test(
    'catalog separates full, chorus, custom bounds, preview and vocal octave across restarts',
    () async {
      await service.importModel();
      await commitTurn('original-song');
      final original = await service.enqueueFromChat(
        '红豆',
        requestId: 'original-song',
      );
      await _wait(() => !service.busy);
      final full = service.byId(original.id)!;
      final base = full.toMap();
      // Existing files, including legacy trial recordings, can predate the fields.
      final preSegment = Map<String, Object?>.from(base)
        ..remove('outputSha256')
        ..remove('segmentMode')
        ..remove('pitchMode')
        ..remove('segmentStartMs')
        ..remove('segmentEndMs');
      await db.setSetting(
        'singing_record_v1:${full.id}',
        jsonEncode(preSegment),
      );
      Future<String> seed(String key, Map<String, Object?> options) async {
        await commitTurn(key);
        final id = SingingJob.idForRequest(key);
        final raw = {...preSegment, ...options, 'id': id, 'requestId': key};
        final clipLength =
            (raw['segmentEndMs'] as int? ?? 0) -
            (raw['segmentStartMs'] as int? ?? 0);
        final directory = File(full.outputPath).parent;
        final target = File('${directory.path}/$id.${full.attempt}.wav');
        if (clipLength > 0) raw['durationMs'] = clipLength;
        await target.writeAsBytes(
          testSingingWave(
            channels: 2,
            durationMs: clipLength > 0 ? clipLength : 100,
          ),
        );
        await db.setSetting('singing_record_v1:$id', jsonEncode(raw));
        return id;
      }

      final chorus = await seed('excerpt-c', {
        'segmentMode': 'chorus',
        'segmentStartMs': 40000,
        'segmentEndMs': 70000,
      });
      final window = await seed('excerpt-w', {
        'segmentMode': 'custom',
        'segmentStartMs': 40000,
        'segmentEndMs': 70000,
      });
      final anotherWindow = await seed('excerpt-w2', {
        'segmentMode': 'custom',
        'segmentStartMs': 41000,
        'segmentEndMs': 70000,
      });
      final octave = await seed('octave', {'pitchMode': 'octave'});
      final trial = await seed('preview', {'isPreview': true});
      service.dispose();
      service = open();
      await service.initialize();
      expect(service.byId(trial)?.segmentLabel, '试听片段');
      expect(service.byId(full.id)?.pitchLabel, '原调');
      expect(service.byId(chorus)?.segmentLabel, '副歌 0:40–1:10');
      var turn = 0;
      Future<SingingJob> request(SingingRequest input) async {
        final key = 'variant-turn-${turn++}';
        await commitTurn(key);
        return service.enqueueRequest(input, requestId: key);
      }

      for (final (id, spec) in [
        (full.id, const SingingRequest('红豆', aCappella: false)),
        (
          chorus,
          const SingingRequest('红豆', aCappella: false, segmentMode: 'chorus'),
        ),
        (
          window,
          const SingingRequest(
            '红豆',
            aCappella: false,
            segmentMode: 'custom',
            segmentStartMs: 40000,
            segmentEndMs: 70000,
          ),
        ),
        (
          anotherWindow,
          const SingingRequest(
            '红豆',
            aCappella: false,
            segmentMode: 'custom',
            segmentStartMs: 41000,
            segmentEndMs: 70000,
          ),
        ),
        (
          octave,
          const SingingRequest('红豆', aCappella: false, pitchMode: 'octave'),
        ),
      ]) {
        expect((await request(spec)).id, id);
      }
      await service.removeModel();
      expect(
        (await request(
          const SingingRequest(
            '红豆',
            aCappella: false,
            replayOnly: true,
            segmentMode: 'chorus',
          ),
        )).id,
        chorus,
      );
      await File(
        service.byId(window)!.outputPath,
      ).writeAsBytes(testSingingWave(channels: 2));
      final incomplete = await request(
        const SingingRequest(
          '红豆',
          aCappella: false,
          replayOnly: true,
          segmentMode: 'custom',
          segmentStartMs: 40000,
          segmentEndMs: 70000,
        ),
      );
      expect(incomplete.status, 'unavailable');
      final ambiguous = await request(
        const SingingRequest('红豆', aCappella: false, replayOnly: true),
      );
      expect(ambiguous.status, 'awaiting_confirmation');
      expect(ambiguous.localChoices.length, 4);
      expect(source.requests, 1);
    },
  );

  test(
    'unavailable and legacy files are never silently reused for new performances; explicit replay and re-record respect intent',
    () async {
      await service.importModel();
      await commitTurn('legacy');
      final song = await service.enqueueFromChat('红豆', requestId: 'legacy');
      await _wait(() => !service.busy);
      final key = 'singing_record_v1:${song.id}';
      final raw = jsonDecode((await db.getSetting(key))!) as Map;
      raw.remove('modelIdentity');
      raw.remove('modelName');
      raw.remove('notifyChat');
      await db.setSetting(key, jsonEncode(raw));
      service.dispose();
      service = open();
      await service.initialize();
      await commitTurn('replay');
      final old = await service.enqueueRequest(
        const SingingRequest('红豆', aCappella: false, replayOnly: true),
        requestId: 'replay',
      );
      expect(old.id, song.id);
      await File(old.outputPath).delete();
      await commitTurn('missing');
      final missing = await service.enqueueRequest(
        const SingingRequest('红豆', aCappella: false, replayOnly: true),
        requestId: 'missing',
      );
      expect(missing.status, 'unavailable');
      expect(source.requests, 1);
      await commitTurn('new');
      final fresh = await service.enqueueFromChat('红豆', requestId: 'new');
      await _wait(() => !service.busy);
      expect(fresh.id, isNot(song.id));
      expect(source.requests, 2);
      await commitTurn('force');
      await service.enqueueRequest(
        const SingingRequest('红豆', aCappella: false, forceNew: true),
        requestId: 'force',
      );
      await _wait(() => !service.busy);
      expect(source.requests, 3);
      await commitTurn('dry');
      await service.enqueueFromChat('红豆', requestId: 'dry', aCappella: true);
      await _wait(() => !service.busy);
      expect(source.requests, 4);
    },
  );

  test(
    'typo and muxed-source questions persist; unrelated, unbound, cancelled or repeated replies cannot start the source',
    () async {
      await service.importModel();
      for (final muxed in [false, true]) {
        final request = 'ask-$muxed',
            q = 'question-$muxed',
            reply = 'reply-$muxed';
        await commitTurn(request);
        source.question = SongSourceConfirmation(
          '请确认',
          title: '一首真歌',
          artist: '歌手',
          sourceLink: 'https://www.bilibili.com/video/BV17x411w7KC',
          allowMuxed: muxed,
        );
        final task = await service.enqueueFromChat('一首针歌', requestId: request);
        await _wait(() => !service.busy);
        expect(service.byId(task.id)?.status, 'awaiting_confirmation');
        final before = source.requests;
        service.dispose();
        service = open();
        await service.initialize();
        final pending = service.byId(task.id)!;
        await commitTurn(q, role: 'assistant');
        await commitTurn(reply);
        Future<SingingJob?> answer(String text) =>
            service.respondToConfirmation(
              text,
              requestId: reply,
              jobId: pending.id,
              questionMessageId: q,
            );
        expect(await answer('嗯，今天下雨了'), isNull);
        await expectLater(answer('确定吧'), completion(isNull));
        expect(source.requests, before);
        await expectLater(answer('可以'), throwsStateError);
        await (await db.database).transaction(
          (txn) => SingingChatRecords.link(txn, q, pending),
        );
        await commitTurn('unrelated-$muxed', role: 'assistant');
        await commitTurn('too-late-$muxed');
        await expectLater(
          service.respondToConfirmation(
            '可以',
            requestId: 'too-late-$muxed',
            jobId: pending.id,
            questionMessageId: q,
          ),
          throwsStateError,
        );
        expect(source.requests, before);
        if (muxed) expect(await answer('一首真歌'), isNull);
        final chosen = await answer(muxed ? '取消' : '是的');
        expect(chosen?.id, pending.id);
        await _wait(() => !service.busy);
        if (!muxed) {
          expect(source.requests, before + 1);
          expect(source.selectedLink, source.question!.sourceLink);
          expect(service.byId(pending.id)?.displayTitle, '一首真歌');
        } else {
          expect(source.requests, before);
          expect(service.byId(pending.id)?.status, 'cancelled');
        }
        expect((await answer('可以'))?.id, pending.id);
        expect(source.requests, before + (muxed ? 0 : 1));
      }
    },
  );

  test(
    'fuzzy replay can be confirmed in chat without downloading or duplicating files',
    () async {
      await service.importModel();
      await commitTurn('original');
      final first = await service.enqueueFromChat('烂奇迹', requestId: 'original');
      await _wait(() => !service.busy);
      await commitTurn('inexact');
      final ask = await service.enqueueRequest(
        const SingingRequest('烂奇绩', aCappella: false, replayOnly: true),
        requestId: 'inexact',
      );
      expect(ask.status, 'awaiting_confirmation');
      expect(ask.localChoices, [first.id]);
      await commitTurn('clarification', role: 'assistant');
      await (await db.database).transaction(
        (txn) => SingingChatRecords.link(txn, 'clarification', ask),
      );
      await commitTurn('confirmed');
      final stored = await service.respondToConfirmation(
        '就是它',
        requestId: 'confirmed',
        jobId: ask.id,
        questionMessageId: 'clarification',
      );
      expect(stored?.id, first.id);
      expect(service.jobs, hasLength(1));
      expect(source.requests, 1);
      expect(service.forRequest('inexact')?.id, first.id);
      expect(service.forRequest('confirmed')?.id, first.id);
    },
  );

  test('same-named replacement renders with its actual new weights', () async {
    await service.importModel();
    await commitTurn('first-model');
    final before = await service.enqueueFromChat(
      '红豆',
      requestId: 'first-model',
    );
    await _wait(() => !service.busy);
    flowPayload = 'fixture:FLOW';
    await service.importModel();
    await commitTurn('second-model');
    final after = await service.enqueueFromChat(
      '红豆',
      requestId: 'second-model',
    );
    await _wait(() => !service.busy);
    final old = service.byId(before.id)!, fresh = service.byId(after.id)!;
    expect(fresh.modelName, old.modelName);
    expect(fresh.modelIdentity, isNot(old.modelIdentity));
    expect(old.playable && fresh.playable, true);
    expect(source.requests, 2);
    await commitTurn('which-recording');
    final ask = await service.enqueueRequest(
      const SingingRequest('红豆', aCappella: false, replayOnly: true),
      requestId: 'which-recording',
    );
    expect(ask.localChoices, [fresh.id, old.id]);
    expect(source.requests, 2);
  });

  test(
    'context replay binds to the previous completed assistant turn and exact attempt only',
    () async {
      await service.importModel();
      await commitTurn('song');
      final first = await service.enqueueFromChat('春日', requestId: 'song');
      await _wait(() => !service.busy);
      final done = service.byId(first.id)!;
      Future<void> card(String id, SingingJob state) async {
        await commitTurn(id, role: 'assistant');
        await (await db.database).transaction(
          (txn) => SingingChatRecords.link(txn, id, state),
        );
      }

      await card('done', done);
      await commitTurn('again');
      expect(
        (await service.replayRecording(done.id, requestId: 'again'))?.id,
        done.id,
      );
      await card('old-card', done.update(attempt: 'obsolete'));
      await commitTurn('old-reply');
      await expectLater(
        service.replayRecording(done.id, requestId: 'old-reply'),
        throwsStateError,
      );
      await card('new-card', done);
      await commitTurn('off-topic', role: 'assistant');
      await commitTurn('late-reply');
      await expectLater(
        service.replayRecording(done.id, requestId: 'late-reply'),
        throwsStateError,
      );
      expect(service.forRequest('old-reply'), isNull);
      expect(service.forRequest('late-reply'), isNull);
      expect(source.requests, 1);
    },
  );

  test(
    'uninstalled request creates retryable record; retry, replay, restart and model deletion preserve single playable song',
    () async {
      await commitTurn('m1');
      final job = await service.enqueueFromChat(
        '月亮代表我的心',
        requestId: 'm1',
        aCappella: true,
      );
      expect(job.status, 'failed');
      expect(service.hasModel, isFalse);
      await service.importModel();
      expect(service.modelName, '测试音色');
      await service.retry(job.id);
      await _wait(() => !service.busy);
      final song = service.byId(job.id)!;
      expect(song.playable, isTrue);
      expect(song.aCappella, isTrue);
      expect(song.pageUrl, 'https://example.test/track/1');
      expect(await File(song.outputPath).exists(), isTrue);
      expect(
        (await service.enqueueFromChat('月亮代表我的心', requestId: 'm1')).id,
        job.id,
      );
      expect(source.requests, 1);
      await service.removeModel();
      expect(service.hasModel, isFalse);
      expect(await File(song.outputPath).exists(), isTrue);
      service.dispose();
      service = open();
      await service.initialize();
      expect(service.jobs.single.playable, isTrue);
      await service.deleteRecord(job.id);
      expect(await File(song.outputPath).exists(), isFalse);
      expect(service.jobs, isEmpty);
    },
  );

  test(
    'cancel racing render discards output and retries the same card exactly once',
    () async {
      await service.importModel();
      renderGate = Completer<void>();
      await commitTurn('m2');
      final job = await service.enqueueFromChat('中文歌', requestId: 'm2');
      await _wait(() => calls.contains('render'));
      await service.cancel(job.id);
      expect(service.byId(job.id)!.status, 'cancelled');
      await service.retry(job.id);
      renderGate!.complete();
      await _wait(() => !service.busy);
      expect(service.jobs.single.playable, isTrue);
      expect(Directory('${dir.path}/files/singing/songs').listSync().length, 1);
      expect(source.requests, 2);
      expect(calls.where((c) => c == 'render').length, 2);
    },
  );

  test(
    'rollback before request fences a late render and cleans the file, keeping imported model',
    () async {
      await service.importModel();
      final before = await db.exportAll();
      renderGate = Completer<void>();
      await commitTurn('m3');
      await service.enqueueFromChat('日文歌', requestId: 'm3');
      await _wait(() => calls.contains('render'));
      await db.importAll(before);
      expect(service.jobs, isEmpty);
      renderGate!.complete();
      await _wait(() => !service.busy);
      expect(Directory('${dir.path}/files/singing/songs').listSync(), isEmpty);
      expect(service.hasModel, isTrue);
      expect(
        await db.getSetting(
          'singing_record_v1:${SingingJob.idForRequest("m3")}',
        ),
        isNull,
      );
    },
  );

  test(
    'cold restart drains the surviving worker before removing its partial WAV even after index rollback',
    () async {
      final songs = await Directory(
        '${dir.path}/files/singing/songs',
      ).create(recursive: true);
      final partial = await File(
        '${songs.path}/unfinished.part',
      ).writeAsString('partial');
      final marker = await File(
        '${songs.parent.path}/native-attempt',
      ).writeAsString('native-earlier');
      final waitForStop = Completer<void>();
      host.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'cancel') {
          expect(call.arguments['jobId'], 'native-earlier');
          calls.add('cancel');
          await waitForStop.future;
        }
        return <String, Object?>{};
      });
      final started = service.initialize();
      await _wait(() => calls.contains('cancel'));
      expect(await partial.exists(), isTrue);
      waitForStop.complete();
      await started;
      expect(service.jobs, isEmpty);
      expect(await partial.exists(), isFalse);
      expect(await marker.exists(), isFalse);
    },
  );

  test(
    'guarded publish detects rollback from another engine without a local restore event',
    () async {
      await service.importModel();
      renderGate = Completer<void>();
      await commitTurn('other-engine');
      final job = await service.enqueueFromChat(
        '日文歌',
        requestId: 'other-engine',
      );
      await _wait(() => calls.contains('render'));
      final sql = await db.database;
      await sql.transaction((txn) async {
        await txn.delete(
          'settings',
          where: 'key=?',
          whereArgs: ['singing_record_v1:${job.id}'],
        );
        await txn.insert('settings', {
          'key': AppDatabase.videoRestoreScopeKey,
          'value': 'new-scope',
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      });
      renderGate!.complete();
      await _wait(() => !service.busy);
      expect(service.jobs, isEmpty);
      expect(Directory('${dir.path}/files/singing/songs').listSync(), isEmpty);
      expect(service.hasModel, isTrue);
    },
  );

  test(
    'cold recovery promotes only the complete PCM for the live running attempt and restores its duration',
    () async {
      final songs = await Directory(
        '${dir.path}/files/singing/songs',
      ).create(recursive: true);
      const attempt = '2e3adae2-d481-4a46-8225-c5415c5c285b';
      Future<SingingJob> seed(
        String request,
        List<int> audio, {
        String status = 'running',
        String scope = '',
      }) async {
        final job = SingingJob(
          id: SingingJob.idForRequest(request),
          requestId: request,
          title: '歌曲',
          createdAt: 100,
          aCappella: false,
          scope: scope,
          attempt: attempt,
          status: status,
        );
        await db.setSetting(
          'singing_record_v1:${job.id}',
          jsonEncode(job.toMap()),
        );
        await File('${songs.path}/${job.id}.$attempt.part').writeAsBytes(audio);
        return job;
      }

      final audio = testSingingWave(channels: 2);
      final ok = await seed('ok', audio);
      final truncated = await seed('cut', audio.sublist(0, audio.length - 4));
      final cancelled = await seed('cancelled', audio, status: 'cancelled');
      final outdated = await seed(
        'before-restore',
        audio,
        scope: 'retired-scope',
      );
      final fake = Uint8List.fromList(audio);
      ByteData.sublistView(fake).setUint32(28, 1, Endian.little);
      final badHeader = await seed('fake-header', fake);
      // A valid WAV from a different retry must never win over a truncated current attempt.
      await File(
        '${songs.path}/${truncated.id}.0e3adae2-d481-4a46-8225-c5415c5c285b.part',
      ).writeAsBytes(audio);
      await service.initialize();
      expect(service.byId(ok.id)!.playable, isTrue);
      expect(service.byId(ok.id)!.durationMs, 100);
      expect(songs.listSync().map((f) => f.path), [
        service.byId(ok.id)!.outputPath,
      ]);
      expect(service.byId(truncated.id)!.status, 'interrupted');
      expect(service.byId(cancelled.id)!.status, 'cancelled');
      expect(service.byId(outdated.id)!.status, 'interrupted');
      expect(service.byId(badHeader.id)!.status, 'interrupted');
    },
  );

  test(
    'a restored-away message or an assistant turn cannot register a new song',
    () async {
      final before = await db.exportAll();
      await commitTurn('removed-user');
      await db.importAll(before);
      await commitTurn('assistant-only', role: 'assistant');
      for (final request in ['removed-user', 'assistant-only']) {
        await expectLater(
          service.enqueueFromChat('歌曲', requestId: request),
          throwsStateError,
        );
        expect(
          await db.getSetting(
            'singing_record_v1:${SingingJob.idForRequest(request)}',
          ),
          isNull,
        );
      }
      expect(service.jobs, isEmpty);
      expect(source.requests, 0);
    },
  );

  for (final standby in [true, false]) {
    test(
      'standby=$standby blocks new work and retries, then permits an explicit retry',
      () async {
        await commitTurn('old');
        await commitTurn('new');
        final job = await service.enqueueFromChat('原歌', requestId: 'old');
        await service.importModel();
        final previous = await db.getSetting('singing_record_v1:${job.id}');
        final freeze = standby ? null : await db.acquireTransferFreeze();
        if (standby) await db.setSetting('active_brain', '0');
        await expectLater(service.retry(job.id), throwsStateError);
        await expectLater(
          service.enqueueFromChat('新歌', requestId: 'new'),
          throwsStateError,
        );
        expect(await db.getSetting('singing_record_v1:${job.id}'), previous);
        expect(service.jobs.single.id, job.id);
        expect(calls, isNot(contains('begin')));
        expect(source.requests, 0);
        if (standby) {
          await db.setSetting('active_brain', '1');
        } else {
          expect(await db.releaseTransferFreeze(freeze!), isTrue);
        }
        await service.retry(job.id);
        await _wait(() => !service.busy);
        final song = service.byId(job.id)!;
        expect(song.playable, isTrue);
        expect(source.requests, 1);
        await db.setSetting('active_brain', '0');
        service.dispose();
        service = open();
        await service.initialize();
        expect(service.byId(job.id)!.playable, isTrue);
        await expectLater(service.deleteRecord(job.id), throwsStateError);
        await service.removeModel();
        expect(await File(song.outputPath).exists(), isTrue);
      },
    );
  }

  test(
    'standby during a search stops the worker and queued requests without rendering',
    () async {
      await service.importModel();
      source.searchGate = Completer<void>();
      await commitTurn('first');
      final job = await service.enqueueFromChat('找歌中', requestId: 'first');
      await _wait(() => source.requests == 1);
      await commitTurn('second');
      final queued = await service.enqueueFromChat('等待', requestId: 'second');
      final key = 'singing_record_v1:${job.id}';
      final before = await db.getSetting(key);
      await db.setSetting('active_brain', '0');
      try {
        await _wait(() => calls.contains('cancel'));
      } finally {
        source.searchGate!.complete();
      }
      await _wait(() => !service.busy);
      expect(service.byId(job.id)!.status, 'interrupted');
      expect(service.byId(queued.id)!.status, 'interrupted');
      expect(calls.where((c) => c == 'begin').length, 1);
      expect(calls, isNot(contains('render')));
      expect(await db.getSetting(key), before);
      expect(source.requests, 1);
      expect(Directory('${dir.path}/files/singing/songs').listSync(), isEmpty);
    },
  );

  test(
    'render from before a short transfer freeze cannot publish after release or cold restart',
    () async {
      await service.importModel();
      renderGate = Completer<void>();
      await commitTurn('late');
      final job = await service.enqueueFromChat('旧的尝试', requestId: 'late');
      await _wait(() => calls.contains('render'));
      final token = await db.acquireTransferFreeze();
      expect(await db.releaseTransferFreeze(token), isTrue);
      renderGate!.complete();
      await _wait(() => !service.busy);
      expect(service.byId(job.id)!.status, 'interrupted');
      final songs = Directory('${dir.path}/files/singing/songs');
      expect(songs.listSync(), isEmpty);

      // Simulate a complete native file left across process death for this
      // exact old attempt. A valid WAV does not restore its execution right.
      await File(
        '${songs.path}/${job.id}.${job.attempt}.part',
      ).writeAsBytes(testSingingWave());
      service.dispose();
      service = open();
      await service.initialize();
      expect(service.byId(job.id)!.status, 'interrupted');
      expect(songs.listSync(), isEmpty);
      expect(source.requests, 1);
      await service.retry(job.id);
      await _wait(() => !service.busy);
      expect(service.byId(job.id)!.playable, isTrue);
      expect(source.requests, 2);
    },
  );

  test('重复点同一首在制歌曲只渲染一次，重启后仍沿用该录音和歌手', () async {
    await service.importModel();
    final hold = Completer<void>();
    source.searchGate = hold;
    for (final id in ['one', 'two', 'three', 'artist']) {
      await commitTurn(id);
    }
    final first = await service.enqueueFromChat('红豆', requestId: 'one');
    try {
      await _wait(() => source.requests == 1);
      final again = await Future.wait([
        service.enqueueFromChat('红豆', requestId: 'two'),
        service.enqueueFromChat('红豆', requestId: 'three'),
      ]);
      expect(again.map((job) => job.id), [first.id, first.id]);
      expect(service.jobs, hasLength(1));
      await expectLater(
        service.enqueueFromChat('红豆', requestId: 'missing-turn'),
        throwsStateError,
      );
      expect(service.forRequest('missing-turn'), isNull);
    } finally {
      hold.complete();
      await _wait(() => !service.busy);
    }
    service.dispose();
    service = open();
    await service.initialize();
    expect(service.forRequest('two')?.id, first.id);
    expect(service.forRequest('three')?.playable, isTrue);
    final named = await service.enqueueFromChat('演唱者红豆', requestId: 'artist');
    expect(named.id, first.id);
    expect(source.requests, 1);
    expect(calls.where((method) => method == 'render'), hasLength(1));
  });

  test('重唱、音高、歌手、唱法、来源和自选范围不同不会误合并排队任务', () async {
    await service.importModel();
    final hold = Completer<void>();
    source.searchGate = hold;
    var n = 0;
    Future<SingingJob> submit(SingingRequest request) async {
      n++;
      final id = 'version-$n';
      await commitTurn(id);
      return service.enqueueRequest(request, requestId: id);
    }
    const versions = [
      SingingRequest('红豆', aCappella: false),
      SingingRequest('红豆', aCappella: false, forceNew: true),
      SingingRequest('红豆', aCappella: false, artist: '王菲'),
      SingingRequest('红豆', aCappella: false, pitchMode: 'octave'),
      SingingRequest('红豆', aCappella: true),
      SingingRequest('红豆', aCappella: false, segmentMode: 'custom',
          segmentStartMs: 1000, segmentEndMs: 1100),
      SingingRequest('红豆', aCappella: false, segmentMode: 'custom',
          segmentStartMs: 2000, segmentEndMs: 2100),
      SingingRequest('红豆', aCappella: false,
          sourceLink: 'https://music.163.com/song?id=101'),
      SingingRequest('红豆', aCappella: false,
          sourceLink: 'https://music.163.com/song?id=102'),
    ];
    try {
      final ids = <String>{};
      for (final request in versions) {
        final song = await submit(request);
        expect(ids.add(song.id), isTrue, reason: request.panelText);
        expect(song.active, isTrue);
      }
      expect((await submit(versions[4])).id, ids.elementAt(4));
      expect((await submit(versions.last)).id, ids.last);
      expect(service.jobs, hasLength(versions.length));
    } finally {
      hold.complete();
      await _wait(() => !service.busy);
    }
  });
}
