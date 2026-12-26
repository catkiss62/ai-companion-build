import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/features/singing/singing_chat_records.dart';
import 'package:ai_companion_localfirst/features/singing/singing_checkpoint_store.dart';
import 'package:ai_companion_localfirst/features/singing/singing_request.dart';
import 'package:ai_companion_localfirst/features/singing/singing_service.dart';
import 'package:ai_companion_localfirst/features/singing/song_chorus.dart';
import 'package:ai_companion_localfirst/features/singing/song_source.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'support/singing_wave.dart';

class _Source extends SongSource {
  int downloads = 0;
  bool preferredChorus = false;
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
    preferredChorus = preferChorus;
    downloads++;
    return SongRecording(
      file: await File(
        '${directory.path}/material',
      ).writeAsString('source $downloads'),
      title: title,
      artist: 'artist',
      provider: 'fixture',
      pageUrl: 'https://music.163.com/song?id=9',
      durationMs: 85000,
    );
  }
}

class _Chorus extends SongChorusSource {
  int calls = 0;
  ({int startMs, int endMs})? range;
  @override
  Future<({int startMs, int endMs})?> resolveChorus(
    SongRecording track, {
    required bool Function() isCancelled,
  }) async {
    calls++;
    return range;
  }
}

Future<void> _wait(bool Function() test) async {
  for (var i = 0; i < 700; i++) {
    if (test()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('任务未完成');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const host = MethodChannel('com.aicompanion.localfirst/singing');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory dir;
  late AppDatabase db;
  late SingingService service;
  late _Source source;
  late _Chorus chorus;
  late List<Map> renders;
  late int space;
  String? renderFailure;
  int? forceDuration, forcePitch;

  SingingService open() => SingingService(
    database: db,
    supportDirectory: () async => Directory('${dir.path}/files'),
    cacheDirectory: () async => Directory('${dir.path}/cache'),
    source: source,
    chorus: chorus,
  );
  Future<void> message(String id, [String role = 'user']) => db.insertMessage(
    ChatMessage(id: id, role: role, content: '点歌', createdAt: DateTime.now()),
  );
  Future<SingingJob> start(
    String id, {
    String segment = 'full',
    String pitch = 'original',
  }) async {
    await message(id);
    final job = await service.enqueueRequest(
      SingingRequest(
        '一首歌',
        aCappella: false,
        segmentMode: segment,
        pitchMode: pitch,
      ),
      requestId: id,
    );
    await _wait(() => !service.busy);
    return service.byId(job.id)!;
  }

  Future<void> restart() async {
    service.dispose();
    service = open();
    await service.initialize();
  }

  Future<File> receipt(SingingJob job) async => File(
    '${dir.path}/cache/singing-resume/${SingingCheckpointStore.key(job)}/source.json',
  );
  setUp(() async {
    sqfliteFfiInit();
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    dir = await Directory.systemTemp.createTemp('song-resume-');
    final model = await Directory(
      '${dir.path}/files/singing/models/current',
    ).create(recursive: true);
    final files = <Map<String, Object?>>[];
    for (final name in [
      'content',
      'pitch',
      'flow',
      'vocoder',
      'separation',
      'condition',
    ]) {
      final bytes = utf8.encode('fixture:$name');
      await File('${model.path}/$name.onnx').writeAsBytes(bytes);
      files.add({
        'path': '$name.onnx',
        'bytes': bytes.length,
        'sha256': sha256.convert(bytes).toString(),
      });
    }
    await File('${model.path}/manifest.json').writeAsString(
      jsonEncode({
        'format': 'little-whale-singing',
        'version': 1,
        'name': 'test',
        'files': files,
      }),
    );
    source = _Source();
    chorus = _Chorus();
    renders = [];
    space = 1024 * 1024 * 1024;
    renderFailure = null;
    forceDuration = null;
    forcePitch = null;
    messenger.setMockMethodCallHandler(host, (call) async {
      if (call.method == 'availableSpace') return space;
      if (call.method != 'render') return null;
      final args = Map.from(call.arguments as Map);
      renders.add(args);
      final input = File(args['inputPath']),
          stage = File("${args['checkpointDir']}/native-stage");
      expect(await input.readAsString(), startsWith('source '));
      expect(
        (await sha256.bind(input.openRead()).first).toString(),
        args['sourceIdentity'],
      );
      await stage.writeAsString('stage');
      if (renderFailure != null) throw PlatformException(code: renderFailure!);
      final expected =
          (args['segmentEndMs'] as int) - (args['segmentStartMs'] as int);
      final duration = forceDuration ?? (expected == 0 ? 100 : expected);
      await File(
        args['outputPath'],
      ).writeAsBytes(testSingingWave(durationMs: duration));
      return {
        'path': args['outputPath'],
        'durationMs': duration,
        'pitchSemitones':
            forcePitch ?? (args['pitchMode'] == 'octave' ? 12 : 0),
      };
    });
    service = open();
  });
  tearDown(() async {
    service.dispose();
    messenger.setMockMethodCallHandler(host, null);
    await db.closeForTesting();
    await dir.delete(recursive: true);
  });

  test(
    'cold retry reuses entire source, resolved chorus and trusted stage namespace; completion leaves only final WAV',
    () async {
      renderFailure = 'temporary';
      chorus.range = (startMs: 31000, endMs: 68000);
      final song = await start('resume', segment: 'chorus', pitch: 'octave');
      expect(song.status, 'failed');
      expect(source.preferredChorus, isTrue);
      expect(song.segmentStartMs, 31000);
      expect(source.downloads, 1);
      final receiptFile = await receipt(song);
      expect(await receiptFile.exists(), true);
      final oldDir = renders.single['checkpointDir'];
      expect(await File('$oldDir/native-stage').exists(), true);
      await restart();
      renderFailure = null;
      await service.retry(song.id);
      await _wait(() => !service.busy);
      final done = service.byId(song.id)!;
      expect(done.playable, true);
      expect(await File(done.outputPath).exists(), true);
      expect(done.attempt, isNot(song.attempt));
      expect(chorus.calls, 1);
      expect(source.downloads, 1);
      expect(renders.last['recordId'], song.id);
      expect(renders.last['checkpointDir'], oldDir);
      expect(renders.last['segmentStartMs'], 31000);
      expect(renders.last['segmentEndMs'], 68000);
      expect(renders.last['pitchMode'], 'octave');
      expect(await receiptFile.parent.exists(), false);
    },
  );

  test(
    'missing marker never starts a full render; adjacent explicit custom choice continues on original source and card',
    () async {
      final waiting = await start('marker', segment: 'chorus');
      expect(waiting.status, 'awaiting_segment');
      expect(renders, isEmpty);
      await restart();
      await message('q', 'assistant');
      await (await db.database).transaction(
        (tx) => SingingChatRecords.link(tx, 'q', waiting),
      );
      await message('answer');
      Future<SingingJob?> answer(String text) => service.respondToSegment(
        text,
        requestId: 'answer',
        jobId: waiting.id,
        questionMessageId: 'q',
      );
      expect(await answer('好'), isNull);
      await message('intervening', 'assistant');
      await message('later');
      await expectLater(
        service.respondToSegment(
          '改唱整首',
          requestId: 'later',
          jobId: waiting.id,
          questionMessageId: 'q',
        ),
        throwsStateError,
      );
      final resumed = await answer('0:20 到 0:35');
      expect(resumed?.id, waiting.id);
      await _wait(() => !service.busy);
      expect(service.forRequest('answer')?.segmentMode, 'custom');
      expect(renders.single['segmentStartMs'], 20000);
      expect(source.downloads, 1);
      expect(chorus.calls, 1);
    },
  );

  test(
    'decoded range overflow returns to same card; explicitly choosing full keeps source and resets range',
    () async {
      chorus.range = (startMs: 40000, endMs: 75000);
      renderFailure = 'segment_range';
      final waiting = await start('overflow', segment: 'chorus');
      expect(waiting.status, 'awaiting_segment');
      await service.chooseSegment(waiting.id, startMs: 74000, endMs: 90000);
      await _wait(() => !service.busy);
      expect(renders, hasLength(1));
      expect(service.byId(waiting.id)?.status, 'awaiting_segment');
      renderFailure = null;
      await service.chooseSegment(waiting.id, fullSong: true);
      await _wait(() => !service.busy);
      expect(renders, hasLength(2));
      expect(
        renders.last['checkpointDir'],
        isNot(renders.first['checkpointDir']),
      );
      expect(renders.last['segmentEndMs'], 0);
      expect(source.downloads, 1);
      expect(service.byId(waiting.id)?.segmentMode, 'full');
    },
  );

  test(
    'invalid bytes cannot resume, and explicit cancellation, deletion and model removal release the reference',
    () async {
      renderFailure = 'transient';
      final failed = await start('corrupt');
      final manifest = await receipt(failed);
      final audio = File('${manifest.parent.path}/source.audio');
      await audio.writeAsString('fource 1'); // same length, different SHA-256
      await service.retry(failed.id);
      await _wait(() => !service.busy);
      expect(source.downloads, 2);
      await service.deleteRecord(failed.id);
      expect(await manifest.parent.exists(), false);
      final waiting = await start('cancel', segment: 'chorus');
      final pending = await receipt(waiting);
      await service.cancel(waiting.id);
      expect(await pending.exists(), false);
      final waitingAgain = await start('drop-model', segment: 'chorus');
      final old = await receipt(waitingAgain);
      await service.removeModel();
      expect(await old.parent.exists(), false);
    },
  );

  test(
    'cold reconciliation drops expired and restored-snapshot references; failed tasks can still be retried from scratch',
    () async {
      renderFailure = 'oops';
      final failed = await start('ttl');
      final f = await receipt(failed);
      await f.setLastModified(
        DateTime.now().subtract(const Duration(hours: 25)),
      );
      await restart();
      expect(await f.parent.exists(), false);
      await service.retry(failed.id);
      await _wait(() => !service.busy);
      expect(source.downloads, 2);
      expect(await f.exists(), true);
      await db.setSetting(AppDatabase.videoRestoreScopeKey, 'another-snapshot');
      await restart();
      expect(await f.parent.exists(), false);
    },
  );
  test(
    'wrong pitch receipt and a complete wave with the wrong duration stay out of chat history',
    () async {
      forcePitch = 0;
      final wrongPitch = await start('pitch-lie', pitch: 'octave');
      expect(wrongPitch.status, 'failed');
      forcePitch = null;
      forceDuration = 100;
      chorus.range = (startMs: 32, endMs: 4000);
      final wrongLength = await start('wrong-length', segment: 'chorus');
      expect(wrongLength.status, 'failed');
      expect(wrongLength.outputPath, isEmpty);
    },
  );
  test(
    'cold recovery refuses mismatched excerpts and an unacknowledged octave part',
    () async {
      renderFailure = 'interrupted';
      chorus.range = (startMs: 11000, endMs: 12000);
      final wrong = await start('wrong-orphan', segment: 'chorus');
      final high = await start('high-orphan', pitch: 'octave');
      for (final job in [wrong, high]) {
        final running = job.update(status: 'running', stage: '正在合成音频');
        await db.setSetting(
          'singing_record_v1:${job.id}',
          jsonEncode(running.toMap()),
        );
        final file = File(
          '${dir.path}/files/singing/songs/${job.id}.${job.attempt}.part',
        );
        await file.writeAsBytes(testSingingWave());
      }
      await restart();
      expect(service.byId(wrong.id)?.status, 'interrupted');
      expect(service.byId(high.id)?.status, 'interrupted');
    },
  );
}
