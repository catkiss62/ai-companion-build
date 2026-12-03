import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show Endian;
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/features/singing/singing_model_store.dart';
import 'package:ai_companion_localfirst/features/singing/singing_service.dart';
import 'package:ai_companion_localfirst/features/singing/song_source.dart';
import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Uint8List _testWave({int channels = 1}) {
  const frames = 4410, rate = 44100;
  final block = channels * 2, bytes = frames * block;
  final data = Uint8List(44 + bytes), h = ByteData.sublistView(data);
  void tag(int at, String text) =>
      data.setRange(at, at + 4, ascii.encode(text));
  tag(0, 'RIFF');
  h.setUint32(4, bytes + 36, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  h.setUint32(16, 16, Endian.little);
  h.setUint16(20, 1, Endian.little);
  h.setUint16(22, channels, Endian.little);
  h.setUint32(24, rate, Endian.little);
  h.setUint32(28, rate * block, Endian.little);
  h.setUint16(32, block, Endian.little);
  h.setUint16(34, 16, Endian.little);
  tag(36, 'data');
  h.setUint32(40, bytes, Endian.little);
  return data;
}

class _RecordingSource extends SongSource {
  int requests = 0;
  @override
  Future<SongRecording> download({
    required String title,
    required Directory directory,
    required bool Function() isCancelled,
  }) async {
    requests++;
    return SongRecording(
      file: await File('${directory.path}/source').writeAsString('fixture'),
      title: title,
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
    final payload = utf8.encode('fixture:$name');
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
    calls = [];
    renderGate = null;
    host.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'pickPack') return (await _pack(dir)).path;
      if (call.method == 'render') {
        final part = File(call.arguments['outputPath'] as String);
        if (renderGate != null) await renderGate!.future;
        await part.writeAsBytes(
          _testWave(channels: call.arguments['aCappella'] == true ? 1 : 2),
        );
        return {'path': part.path, 'durationMs': 100};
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

      final audio = _testWave(channels: 2);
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
}
