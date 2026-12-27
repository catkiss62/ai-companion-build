// Keep the existing CI test entry and enforce the retirement of the cloud
// transport. These probes must not need a renderer, database, or network.
import 'dart:io';

import 'package:ai_companion_localfirst/features/singing/singing_service.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/singing_wave.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const local = MethodChannel('ai_companion/song_library');
  const retired = MethodChannel('little_whale/song_backup');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final bytes = testSingingWave();
  final hash = sha256.convert(bytes).toString();
  const request = 'local-backup-bridge';
  final song = SingingJob(
    id: SingingJob.idForRequest(request),
    requestId: request,
    attempt: '12345678-1234-4321-8123-123456789abc',
    title: 'Same title',
    scope: 'old',
    createdAt: 1,
    aCappella: true,
    status: 'completed',
    durationMs: 100,
    outputSha256: hash,
  );
  final retiredCalls = <String>[];

  setUp(() {
    retiredCalls.clear();
    messenger.setMockMethodCallHandler(retired, (call) async {
      retiredCalls.add(call.method);
      return null;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(local, null);
    messenger.setMockMethodCallHandler(retired, null);
    expect(retiredCalls, isEmpty);
  });

  test('legacy upload metadata is a read-only hint, never a playable take', () {
    SingingJob legacy(Object? old) => SingingJob.fromMap({
      ...song.toMap(),
      'cloudSha256': old,
      'outputPath': '/ignored/from/archive.wav',
    }, '')!;
    final missing = legacy(hash);
    expect(missing.previouslyUploaded, isTrue);
    expect(missing.playable, isFalse);
    expect(missing.outputSha256, hash);
    expect(missing.toMap(), isNot(contains('cloudSha256')));
    expect(missing.update(outputPath: '').previouslyUploaded, isTrue);
    expect(missing.update(attempt: 'new').previouslyUploaded, isFalse);
    expect(missing.update(outputSha256: '').previouslyUploaded, isFalse);
    expect(legacy(null).previouslyUploaded, isFalse);
    expect(legacy('mismatch').previouslyUploaded, isFalse);
    expect(legacy(1).previouslyUploaded, isFalse);
  });

  test('a private file alone cannot satisfy the lightweight library check', () async {
    final root = await Directory.systemTemp.createTemp('song-local-check');
    addTearDown(() => root.delete(recursive: true));
    final file = File('${root.path}/${song.id}.${song.attempt}.wav');
    await file.writeAsBytes(bytes);
    final card = song.update(outputPath: file.path);
    var present = false;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(local, (call) async {
      calls.add(call);
      return present;
    });
    expect(await SongLibrary.verifyForBackup(card), isFalse);
    present = true;
    expect(await SongLibrary.verifyForBackup(card), isTrue);
    expect(calls.map((c) => c.method), ['verify', 'verify']);
    for (final call in calls) {
      expect(call.arguments, {'sha256': hash});
    }
    expect(await file.readAsBytes(), bytes);
  });

  test('an authorized copy can be staged by hash without enabling automatic writes', () async {
    final root = await Directory.systemTemp.createTemp('song-local-download');
    addTearDown(() => root.delete(recursive: true));
    final target = File('${root.path}/${song.id}.${song.attempt}.wav.${song.attempt}.local');
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(local, (call) async {
      calls.add(call);
      await File(call.arguments['path'] as String).writeAsBytes(bytes);
      return true;
    });
    expect(await SongLibrary.copyForBackup(song, target), isTrue);
    expect(calls.single.method, 'copyTo');
    expect(calls.single.arguments, {'sha256': hash, 'path': target.path});
    expect(await SingingService.recordingDuration(target, song, refreshDigest: true), 100);
  });

  test('never resolve a title, unverified digest or unfinished job', () async {
    final calls = <String>[];
    messenger.setMockMethodCallHandler(local, (call) async {
      calls.add(call.method);
      return true;
    });
    for (final card in [
      song.update(status: 'running'),
      song.update(outputSha256: ''),
      song.update(outputSha256: '../wrong'),
    ]) {
      expect(await SongLibrary.verifyForBackup(card), isFalse);
      expect(await SongLibrary.copyForBackup(card, File('unused.local')), isFalse);
    }
    expect(calls, isEmpty);
  });

  test('a missing bridge or revoked grant cannot be reported as a verified backup', () async {
    expect(await SongLibrary.verifyForBackup(song), isFalse);
    messenger.setMockMethodCallHandler(local, (_) async {
      throw PlatformException(code: 'song_library');
    });
    expect(await SongLibrary.verifyForBackup(song), isFalse);
    expect(await SongLibrary.copyForBackup(song, File('unused.local')), isFalse);
  });
}
