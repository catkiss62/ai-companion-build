import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/features/video/bili_source.dart';
import 'package:ai_companion_localfirst/features/video/shared_video_task.dart';
import 'package:ai_companion_localfirst/features/video/video_reader.dart';
import 'package:ai_companion_localfirst/features/video/video_records.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.directory);
  final String directory;
  @override
  Future<String?> getApplicationSupportPath() async => directory;
  @override
  Future<String?> getTemporaryPath() async => directory;
}

Future<void> _until(Future<bool> Function() reached, String description) async {
  final watch = Stopwatch()..start();
  while (!await reached()) {
    if (watch.elapsed > const Duration(seconds: 20)) {
      fail(description);
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  for (final local in [false, true]) {
    test(
      'committed ${local ? 'gallery' : 'Bilibili'} card writes one real chat reply, even if reading stalls or fails',
      () async {
        final db = await AppDatabase.createForTesting(databaseFactoryFfi);
        final folder = await Directory.systemTemp.createTemp(
          'video-share-card-',
        );
        final previousPaths = PathProviderPlatform.instance;
        PathProviderPlatform.instance = _TestPaths(folder.path);
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        FlutterSecureStorage.setMockInitialValues({
          'deepseek_api_key': 'test-only',
          'openrouter_jev_short_judgments_enabled': '0',
        });
        const system = MethodChannel('ai_companion/system');
        final host =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        host.setMockMethodCallHandler(system, (_) async => null);
        String? savedManifest;
        final resetJobs = <String>[];
        var begins = 0;
        final resumeReader = Completer<void>();
        host.setMockMethodCallHandler(WifiVideoClient.channel, (call) async {
          switch (call.method) {
            case 'loadJob':
              return savedManifest;
            case 'resetChangedTransfer':
              resetJobs.add(call.arguments['job'] as String);
              return null;
            case 'saveJob':
              savedManifest = call.arguments['value'] as String;
              return null;
            case 'pickLocal':
              return {
                'uri': 'content://fixture/video',
                'filename': '港边散步.mp4',
                'duration': 60000,
                'bytes': 2048,
              };
            case 'begin':
              if (!local && ++begins == 1) {
                await resumeReader.future;
                throw PlatformException(code: 'network', message: 'Fixture route changed');
              }
              throw PlatformException(
                code: 'source_changed',
                message: 'Fixture source is unavailable',
              );
            default:
              return null;
          }
        });

        final prompts = <String>[];
        const reply = '「收到啦，你说的那个转场我会留意。」';
        final task = SharedVideoTask(
          database: db,
          createReplyClient: (abort) => DeepSeekClient(
            abortWhen: abort,
            streamClientFactory: () => MockClient((request) async {
              prompts.add(utf8.decode(request.bodyBytes));
              final chunk = jsonEncode({
                'choices': [
                  {
                    'delta': {'content': reply},
                    'finish_reason': 'stop',
                  },
                ],
              });
              return http.Response.bytes(
                utf8.encode('data: $chunk\n\ndata: [DONE]\n\n'),
                200,
                headers: {'content-type': 'text/event-stream; charset=utf-8'},
              );
            }),
            jsonClientFactory: () => MockClient(
              (request) async => http.Response(
                jsonEncode({
                  'choices': [
                    {
                      'message': {'content': '{}'},
                    },
                  ],
                }),
                200,
              ),
            ),
          ),
        );
        final typing = <bool>[];
        task.receiptWriter.addListener(() => typing.add(task.receiptWriter.value != null));
        Future<void>? reading;
        try {
          await task.initialize();
          if (local) {
            await task.pickLocal((_) async => false);
          } else {
            // A resolved part from the Bilibili picker uses the same send action.
            const part = VideoPart(1, 42, '正片', 60);
            task.part = part;
            task.listing = VideoListing('BVfixture', '港边散步', [part], 1, '作者');
            task.link.text = 'BVfixture';
          }
          task.note.text = '帮我留意一下那个转场';
          final shared = Completer<void>();
          reading = task.read(onShared: shared.complete);
          await shared.future.timeout(const Duration(seconds: 5));
          final card =
              jsonDecode((await db.getSetting(VideoRecords.current))!) as Map;
          expect(card['id'], task.id);
          expect(jsonDecode(savedManifest!)['id'], task.id);
          if (local) {
            await reading;
            expect(task.phase, 'changed');
          }
          await _until(
            () async => (await db.recentMessages()).any((m) => m.isAssistant),
            'The card was saved but no assistant reply reached the chat database.',
          );
          if (!local) expect(task.phase, 'running');
          expect(prompts, hasLength(1));
          expect(prompts.single, contains(task.note.text));
          final messages = await db.recentMessages();
          expect(
            messages.where((m) => m.isAssistant).single.content,
            contains('转场'),
          );
          expect(messages.where((m) => m.isUser), isEmpty);
          await _until(() async => typing.contains(false), 'Receipt typing did not clear.');
          expect(typing, [true, false]);
          final at = task.sharedAt;
          if (!local) await task.pause();
          if (!resumeReader.isCompleted) resumeReader.complete();
          await reading;
          if (!local) {
            expect(task.phase, 'paused');
            await task.resume();
            expect(task.id, card['id']);
            expect(task.sharedAt, at);
          }
          expect(task.phase, 'changed');
          await task.restart();
          expect(task.phase, 'changed');
          expect(resetJobs, [card['id']]);
          expect(task.id, card['id']);
          expect(task.sharedAt, at);
          expect((await db.recentMessages()).where((m) => m.isAssistant), hasLength(1));
          expect(typing, [true, false]);
          expect(
            await task.records.waitingResponse(DateTime.now(), direct: task.id),
            isNull,
          );
        } finally {
          if (!resumeReader.isCompleted) resumeReader.complete();
          if (reading != null) await reading;
          task.dispose();
          await _until(
            () async => !await db.isLocalLeaseHeld('proactive_lease_until'),
            'The direct video reply writer did not release its lease.',
          );
          host.setMockMethodCallHandler(WifiVideoClient.channel, null);
          host.setMockMethodCallHandler(system, null);
          debugDefaultTargetPlatformOverride = null;
          PathProviderPlatform.instance = previousPaths;
          await db.closeForTesting();
          await folder.delete(recursive: true);
        }
      },
    );
  }
}
