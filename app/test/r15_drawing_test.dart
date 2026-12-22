import 'dart:io';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/illustration/illustration_client.dart';
import 'package:ai_companion_localfirst/core/illustration/illustration_cue.dart';
import 'package:ai_companion_localfirst/core/illustration/illustration_job.dart';
import 'package:ai_companion_localfirst/core/illustration/illustration_prompt.dart';
import 'package:ai_companion_localfirst/core/illustration/illustration_worker.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getTemporaryPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final now = DateTime.now();
  const request = '请给我画一张蓝钟花，使用成熟画风';
  const tag = '<illustrate>花朵和沙滩</illustrate>';
  const plan = IllustrationPlan(
    style: 'cute', scene: 'rainy window, holding a cup',
    outfit: 'yellow raincoat', camera: 'medium shot', description: '雨天的窗边',
  );

  late AppDatabase db;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
  });
  tearDown(() async {
    await db.closeForTesting();
    FlutterSecureStorage.setMockInitialValues({});
  });

  Future<void> commit(String id, String text, IllustrationJob job) async {
    final turn = await db.createGenerationTurn(
      user: ChatMessage(id: 'u$id', role: 'user', content: text, createdAt: DateTime.now()),
      assistantMessageId: id, model: 'test', reasoningEffort: 'high');
    final claim = (await db.claimGenerationJob(turn.id))!;
    expect(await db.completeGenerationJobIfCurrent(
      jobId: claim.id, runToken: claim.runToken,
      assistant: ChatMessage(id: id, role: 'assistant', content: '说说看', createdAt: DateTime.now()),
      illustration: job,
    ), isTrue);
  }

  test('R15 latest drawing request survives the queue even if the model only describes the subject', () {
    final previous = [
      for (var i = 0; i < 4; i++)
        ChatMessage(id: 'old$i', role: 'user', content: '旧画风$i' * 600, createdAt: now),
    ];
    for (final current in [request, '给我画一张蓝钟花${'🌊' * 1200}，使用成熟画风']) {
      final state = IllustrationJob(
        source: IllustrationSource.chat, ownerId: 'a',
        intent: IllustrationCue.read(tag)!,
        context: IllustrationJob.chatContext(current, '这就动笔', previous),
      ).initial();
      final context = state['context'] as String;
      expect(context.length, lessThanOrEqualTo(1600));
      expect(context, contains('给我画一张蓝钟花'));
      expect(context, contains('使用成熟画风'));
      expect(context, endsWith('assistant: 这就动笔'));
      expect(context, isNot(contains('旧画风0')));
      expect(state['intent'], '花朵和沙滩');
    }
  });

  test('R15 genuine new request and independent autonomous illustration remain available', () {
    for (final text in [request, '上次你画给我的那张真好看，再给我画一张',
        '画一张海边图，只发不保存', '那你来张可爱画风的，吃布丁的图']) {
      expect(IllustrationCue.explicitRequest(text), isTrue, reason: text);
    }
    expect(IllustrationCue.explicitRequest('今天的雨真大'), isFalse);
    expect(IllustrationCue.allowsChatDrawing('今天的雨真大'), isTrue);
  });

  test('R15 no paid drawing for recollections, discussions and cancellations even with an assistant cue', () async {
    var seq = 0;
    for (final text in [
      '如果让你画一张蓝钟花，你会怎么构图？',
      '只是想聊聊怎么画一张海边图。',
      '上次你画给我的海边图真好看',
      '画一张蓝钟花，算了，取消',
      '帮我画张图。先不要生成',
      '不要画一张蓝钟花',
      '算了，取消',
      '先不要生成',
    ]) {
      expect(IllustrationCue.explicitRequest(text), isFalse, reason: text);
      final id = 'a${seq++}';
      final job = IllustrationJob(
        source: IllustrationSource.chat, ownerId: id,
        intent: IllustrationCue.read(tag)!, requiresAutonomy: true,
      );
      await commit(id, text, job);
      expect(await db.getSetting(job.key), isNull, reason: text);
    }
    const job = IllustrationJob(
      source: IllustrationSource.chat, ownerId: 'auto',
      intent: '雨天窗边', requiresAutonomy: true,
    );
    await commit('auto', '今天的雨真大', job);
    expect(await db.getSetting(job.key), isNotNull);
  });

  test('R15 terminal drawing errors stop once, temporary errors retain one retry', () async {
    final temp = await Directory.systemTemp.createTemp('r15-draw-');
    final old = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(temp.path);
    addTearDown(() async {
      PathProviderPlatform.instance = old;
      if (await temp.exists()) await temp.delete(recursive: true);
    });
    await SecureConfig.instance.writeIllustration(const IllustrationConnection(
      baseUrl: 'https://drawing.invalid', apiKey: 'fixture', enabled: true,
    ));
    for (final status in [400, 401, 402, 403, 429, 503]) {
      var requests = 0;
      final worker = IllustrationWorker(db, client: IllustrationClient(
        clientFactory: () => MockClient((_) async {
          requests++;
          return http.Response('failed', status);
        }),
      ));
      final job = IllustrationJob(
        source: IllustrationSource.chat, ownerId: 'a$status', intent: request, plan: plan,
      );
      await commit(job.ownerId, request, job);
      await worker.drainOne();
      await worker.drainOne();
      final state = IllustrationJob.decode(await db.getSetting(job.key))!;
      expect(state['state'], 'failed');
      expect(state['attempts'], requests);
      expect(requests, status == 429 || status == 503 ? 2 : 1, reason: 'HTTP $status');
      if (status == 402) expect(state['error'], 'payment_required');
    }
  });
}
