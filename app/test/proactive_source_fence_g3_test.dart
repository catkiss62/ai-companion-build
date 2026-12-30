import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:ai_companion_localfirst/features/video/video_records.dart';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/autonomy/public_web_discovery_engine.dart';
import 'package:ai_companion_localfirst/core/autonomy/public_web_discovery_policy.dart';
import 'package:ai_companion_localfirst/core/autonomy/recent_web_topics.dart';
import 'package:ai_companion_localfirst/core/autonomy/public_web_share_coordinator.dart';
import 'package:ai_companion_localfirst/core/autonomy/public_web_share_policy.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/creative/creative_store.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/desire/proactive_engine.dart';
import 'package:ai_companion_localfirst/core/desire/proactive_selection_policy.dart';
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
import 'package:ai_companion_localfirst/core/platform/android_bridge.dart';
import 'package:ai_companion_localfirst/core/phone/calendar_reminder_state.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/core/database/automatic_memory_permit.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_archive_reader.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_options.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_private_config.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_runtime.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _timeout = Duration(seconds: 15);
const _body = '座头鲸群体的歌声包含重复主题和短句，研究者通过长期录音比较不同年份的变化。'
    '这段材料只说明特定群体的观测结果，不能推广到所有海域或每一只鲸鱼。'
    '研究仍需更多独立观察，也没有证明这些声音具有与人类语言相同的含义。';
const _reply = '「鲸歌里那些慢慢变动的段落，让我觉得像一群鲸鱼在交换旋律。」';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override Future<String?> getApplicationSupportPath() async => path;
  @override Future<String?> getTemporaryPath() async => path;
}
// The heartbeat still runs the real DesireEngine and selector. Only the
// circadian clock input is fixed so this source-concurrency test is identical
// at noon and at 03:00 on CI (forceForDebug does not bypass rest competition).
class _MiddayDesireEngine extends DesireEngine {
  _MiddayDesireEngine(super.db);
  @override
  Future<DesireSnapshot> tick({Map<DriveKey, double> pulses = const {},
      bool userBusy = false, DateTime? now}) {
    final day = DateTime.now();
    return super.tick(pulses: pulses, userBusy: userBusy,
      now: DateTime(day.year, day.month, day.day, 12));
  }
}
class _Config extends SecureConfig {
  _Config({this.beforeKey}) : super.forTesting(const FlutterSecureStorage());
  final Future<void> Function()? beforeKey;
  @override Future<String?> readApiKey() async {
    await beforeKey?.call();
    return 'test-key';
  }
}
Future<void> _entered(Future<void> entered, Future<Object?> operation) =>
    Future.any<void>([entered, operation.then<void>((value) {
      throw StateError('evaluate ended before barrier: $value');
    })]).timeout(_timeout);
http.Response _answer(String text) => http.Response.bytes(utf8.encode(
    'data: ${jsonEncode({'choices': [{'delta': {'content': text}, 'finish_reason': 'stop'}]})}\n\n'
    'data: [DONE]\n\n'), 200, headers: {'content-type': 'text/event-stream; charset=utf-8'});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late Directory files;
  late PathProviderPlatform oldPaths;
  final clients = <DeepSeekClient>[];
  const channel = MethodChannel('ai_companion/system');
  setUp(() async {
    files = await Directory.systemTemp.createTemp('proactive-g3-');
    oldPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(files.path);
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    // Optional network engines remain unconfigured; only the final writer has
    // the explicitly injected key and controlled HTTP transport.
    FlutterSecureStorage.setMockInitialValues({'openrouter_jev_short_judgments_enabled': '0'});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, (_) async => null);
    for (final key in ['self_drive_enabled', 'perception_enabled', 'memory_fading_enabled',
      'thought_consolidation_enabled', 'simulated_phone_enabled', 'ai_self_reflection_enabled',
      'cedar_toy_autonomy_enabled', 'tts_enabled']) {
      await db.setSetting(key, '0');
    }
    await db.saveDesire(DesireSnapshot(drives: {for (final k in DriveKey.values) k: .05},
      lastTickAt: DateTime.now()));
  });
  tearDown(() async {
    for (final client in clients) { client.close(); }
    clients.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null);
    await db.closeForTesting();
    PathProviderPlatform.instance = oldPaths;
    await files.delete(recursive: true);
  });

  Future<(String, String)> seedReady() async {
    final id = await db.seedDiagnosticPublicWebShareCandidate();
    await (await db.database).update('public_web_candidates', {'page_body': _body},
      where: 'id = ?', whereArgs: [id]);
    final stage = await PublicWebShareCoordinator(db: db, desire: DesireEngine(db))
      .stageNextCandidate();
    expect(stage.ready, isTrue);
    return (id, stage.thoughtId!);
  }
  ProactiveEngine engine({Future<void> Function()? beforeKey,
      required Future<http.Response> Function(http.Request) writer}) {
    final ai = DeepSeekClient(streamClientFactory: () => MockClient(writer),
      jsonClientFactory: () => MockClient((_) async => http.Response(
        jsonEncode({'choices': [{'message': {'content': '{}'}}]}), 200)));
    clients.add(ai);
    return ProactiveEngine(db: db, desireEngine: _MiddayDesireEngine(db), ai: ai,
      android: AndroidBridge.instance, secureConfig: _Config(beforeKey: beforeKey),
      webReader: (page, _, __) async => page.copyWith(appraisalState: 'share_candidate', readAt: DateTime.now()));
  }

  test('a direct video receipt survives calendar quiet and an initial WAIT', () async {
    final now = DateTime.now();
    final sql = await db.database;
    await db.setSetting(CalendarReminderStateStore.key, jsonEncode({
      'revision': await CalendarReminderStateStore.revision(sql),
      'records': [{'status': 'stopped', 'stoppedAt': now.millisecondsSinceEpoch}],
    }));
    // An older interrupted turn has no active writer. Only the new video is due.
    await db.insertMessage(ChatMessage(id: 'interrupted', role: 'user',
        content: '上一轮已经中止了。', createdAt: now.subtract(const Duration(minutes: 1))));
    final records = VideoRecords(db);
    await records.pending('', {
      'id': 'quiet-video', 'at': now.millisecondsSinceEpoch, 'phase': 'waiting',
      'source': 'local', 'title': '海边', 'note': '等回家再一起看', 'followup': true,
    });
    var calls = 0;
    final e = engine(writer: (request) async {
      calls++;
      expect(utf8.decode(request.bodyBytes), contains('等待读取条件恢复'));
      return _answer(calls == 1 ? 'WAIT' : '「好呀，回家再一起看。」');
    });
    final ordinary = await e.evaluate();
    expect(ordinary.reason, 'calendar_reminder_quiet');
    expect(calls, 0);
    final receipt = await e.evaluate(directVideoId: 'quiet-video', expectedVideoReceipt: true);
    expect(receipt.sent, isTrue, reason: receipt.reason);
    expect(calls, 2);
    expect(await records.waitingResponse(DateTime.now(), direct: 'quiet-video'), isNull);
    expect(await db.getSetting('proactive_last_selection_sampling_v1'), isNull);
    expect(await sql.query('proactive_history', where: "decision='sent'"), isEmpty);
    expect(await sql.query('proactive_feedback'), isEmpty);
    expect(await sql.query('autonomous_behavior_events'), isEmpty);
  });

  for (final note in ['这条只聊，别画。', '这条很可爱。']) {
    test('direct video drawing cue after $note', () async {
      FlutterSecureStorage.setMockInitialValues({
        'openrouter_jev_short_judgments_enabled': '0',
        'illustration_connection_v1':jsonEncode({'enabled':true,'autonomous':true,
          'url':'https://illustration.invalid','key':'fixture-only'}),
      });
      expect(await db.tryAcquireLocalLease('illustration_worker_lease_until',holdFor:const Duration(minutes:2)),isTrue);
      await VideoRecords(db).pending('',{'id':'v','at':DateTime.now().millisecondsSinceEpoch,'phase':'running',
        'source':'local','title':'猫玩纸箱','note':note,'followup':true});
      final e=engine(writer:(_) async => _answer('「你发的这段视频我收到了，我先看看。」<illustrate>窗台上的猫</illustrate>'));
      final result=await e.evaluate(directVideoId:'v',expectedVideoReceipt:true);
      expect(result.sent,true,reason:result.reason);
      final jobs=await (await db.database).query('settings',where:'key GLOB ?',whereArgs:['illustration_job:proactive:*']);
      expect(jobs.length,note.contains('别画') ? 0 : 1);
    });
  }

  for (final wronglyQuotesHistory in [false, true]) {
    test('a live user share is a real turn; earlier text stays historical, wrong=$wronglyQuotesHistory', () async {
      final now = DateTime.now();
      final user = ChatMessage(id:'old-user',role:'user',content:'明天再聊吧。',createdAt:now.subtract(const Duration(minutes:8)));
      final job = await db.createGenerationTurn(user:user,assistantMessageId:'old-assistant',model:'test',reasoningEffort:'high');
      final owned = (await db.claimGenerationJob(job.id))!;
      expect(await db.completeGenerationJobIfCurrent(jobId:job.id,runToken:owned.runToken,assistant:
          ChatMessage(id:'old-assistant',role:'assistant',content:'好。',createdAt:now.subtract(const Duration(minutes:7)))),true);
      final records = VideoRecords(db);
      await records.pending('',{'id':'bridge','at':now.millisecondsSinceEpoch,'phase':'running',
        'source':'local','title':'老栈桥','note':'海边','followup':true});
      var requests = 0;
      final e = engine(writer:(req) async {
        requests++;
        final prompt = utf8.decode(req.bodyBytes);
        expect(prompt,isNot(contains('CURRENT_USER_TURN = NONE')));
        if (requests == 1 && wronglyQuotesHistory) return _answer('「你刚才说要辞职了，我有点惊讶。」');
        if (requests > 1) {
          expect(prompt,contains('你确实刚收到宿主标出的这条视频'));
          expect(prompt,isNot(contains('推理和正文都不能虚构用户刚刚说了、回复了或发来了任何内容')));
        }
        return _answer('「你刚刚发的视频我收到了，我留意一下。」');
      });
      final ack = await e.evaluate(directVideoId:'bridge',expectedVideoReceipt:true);
      expect(ack.sent,true,reason:ack.reason);
      expect(requests,wronglyQuotesHistory ? 2 : 1);
      expect(await records.waitingResponse(now,direct:'bridge'),isNull);
    });
  }
  test('late first receipt uses the actual completed phase without sending the read summary', () async {
    final records = VideoRecords(db);
    final h = {
      'id': 'fast-read', 'source': 'local', 'at': DateTime.now().millisecondsSinceEpoch,
      'filename': 'clip.mp4', 'title': '短片', 'seconds': 2, 'note': '留意最后一下',
      'followup': true, 'receipt_state': 'pending',
    };
    await records.pending('', {...h, 'phase': 'running'});
    await records.complete('', {...h, 'reply': '窗边的小猫打了个哈欠'}, ['窗边的小猫打了个哈欠'], []);
    final e = engine(writer: (req) async {
      final body = utf8.decode(req.bodyBytes);
      expect(body, contains('阅读已完成'));
      expect(body, isNot(contains('尚未看完')));
      expect(body, isNot(contains('窗边的小猫打了个哈欠')));
      return _answer('「收到了，我记着你说的最后一下。」');
    });
    final ack = await e.evaluate(directVideoId: 'fast-read', expectedVideoReceipt: true);
    expect(ack.sent, isTrue, reason: ack.reason);
    expect(await db.getSetting(VideoRecords.responseKey(h)), isNotNull);
  });
  for (final completesDuringDraft in [false,true]) {
    test('shared video receipt and completion use separate atomic deliveries, fast=$completesDuringDraft', () async {
      final records=VideoRecords(db);
      final h={'id':'share-receipt','source':'local','at':DateTime.now().millisecondsSinceEpoch,
        'filename':'cat.mp4','title':'狸花猫','seconds':60,'note':'留意最后一下','followup':true};
      await records.pending('',{...h,'phase':'running'});
      Future<void> finish() => records.complete('',{...h,'reply':'猫踩翻了纸箱'},['猫踩翻了纸箱'],[]).then((_) {});
      var calls=0;
      final e=engine(writer:(req) async {
        final body=utf8.decode(req.bodyBytes);
        calls++;
        if(calls==1){
          expect(body,contains('留意最后一下'));
          expect(body,contains('尚未看完'));
          if(completesDuringDraft) await finish();
          return _answer('「行，我留意最后那一下。」');
        }
        expect(body,contains('猫踩翻了纸箱'));
        return _answer('「它踩翻纸箱以后还坐得挺端正。」');
      });
      final ack=await e.evaluate(directVideoId:'share-receipt');
      expect(ack.sent,isTrue,reason:ack.reason);
      if(!completesDuringDraft) await finish();
      final done=await e.evaluate(directVideoId:'share-receipt');
      expect(done.sent,true,reason:done.reason);
      expect(await db.getSetting(VideoRecords.responseKey(h)),isNull);
      final messages=await (await db.database).query('messages',columns:['content'],
          where:"role='assistant'", orderBy:'created_at ASC,source_ingest_seq ASC');
      expect(messages.map((row) => row['content']), [
        '「行，我留意最后那一下。」', '「它踩翻纸箱以后还坐得挺端正。」',
      ]);
      expect(await records.waitingResponse(DateTime.now(), direct:'share-receipt'), isNull);
      expect(calls,2);
    });
  }
  for (final preempt in [false,true]) {
    test('shared video goes through normal routed writer, preempt=$preempt', () async {
      final at = DateTime.now();
      final records = VideoRecords(db);
      final h = {'id':'video-direct','source':'local','at':at.millisecondsSinceEpoch,
        'filename':'cat.mp4','title':'猫玩纸箱','seconds':60,'note':'看看它','reply':'猫咪伸出爪子敲纸箱','followup':true};
      await records.complete('',h,['猫咪敲纸箱'],[]);
      var wrote = false;
      final e = engine(writer: (request) async {
        expect(utf8.decode(request.bodyBytes),contains('猫咪伸出爪子敲纸箱'));
        wrote = true;
        if (preempt) {
          await db.insertMessage(ChatMessage(id:'new-message',role:'user',content:'聊点别的',
            createdAt:DateTime.now().add(const Duration(seconds:1))));
        }
        return _answer('「这猫伸出爪子敲纸箱的时候也太认真了。」');
      });
      final result = await e.evaluate(directVideoId:'video-direct');
      expect(wrote,isTrue,reason:result.reason);
      expect(result.sent,!preempt,reason:result.reason);
      expect(await db.getSetting(VideoRecords.responseKey(h)), preempt ? isNotNull : isNull);
    });
  }

  test('R29.7.16 only an offered sticker can stand alone, and WAIT stays explicit', () {
    const only = '<sticker_choice>only:s1</sticker_choice>';
    final sticker = ProactiveDraftContent('<emotion>开心</emotion>\n$only');
    expect(sticker.text, isEmpty);
    expect(sticker.isWait, isFalse);
    expect(sticker.hasExpression(['s1']), isTrue);
    expect(sticker.hasExpression(['s2']), isFalse);
    for (final raw in ['<emotion>开心</emotion>', '$only$only',
        '<sticker_choice>none</sticker_choice>', '<sticker_choice>with_text:s1</sticker_choice>']) {
      final draft = ProactiveDraftContent(raw);
      expect(draft.hasExpression(['s1']), isFalse, reason: raw);
      expect(draft.isWait, isFalse, reason: raw);
    }
    final wait = ProactiveDraftContent('WAIT\n$only');
    expect(wait.isWait, isTrue);
    expect(wait.hasExpression(['s1']), isFalse);
    expect(ProactiveDraftContent('「WAIT 这个词怎么读？」').hasExpression([]), isTrue);
  });

  for (final mode in ['WAIT', 'retry_WAIT', 'empty', 'retry_empty', 'stream_cut',
      'stream_cut_blank', 'stream_cut_after_limit',
      'newer_claim_WAIT', 'preempt_WAIT', 'preempt', 'exception', 'sent']) {
    test('real proactive QQ story $mode settles the App claim',() async {
      const c=QqPrivateConfig(appId:'12345',secret:'fixture-only',namespace:'proactive153',owner:'owner',replyChannel:'first');
      await c.save(); await QqPrivateConfig.bind(c.namespace,c.owner);
      await QqOptions(namespace:c.namespace,groups:const {'group'},ownerShare:true).save(db:db);
      await db.setSetting('qq_master_enabled_v2','1');await db.setSetting('post_turn_queue_enabled','0');
      final store=QqStore(db),scope=QqRuntime.scope(c),at=DateTime.now();
      final cid=QqStore.conversationId(scope,'group','group'),fence=await store.capture();
      await store.append(fence:fence,scope:scope,kind:'group',target:'group',platformId:'source153',sender:'peer',
        text:'群友讨论周末看珊瑚',observedAt:at.millisecondsSinceEpoch,receivedAt:at.millisecondsSinceEpoch);
      final sql=await db.database,rows=await sql.query('qq_archive',where:'conversation_id=?',whereArgs:[cid]);
      final stamps=<Map<String,Object?>>[],reader=QqArchiveReader(sql);
      for(final row in rows) {await reader.render(row,stamp:stamps);}
      expect(await store.saveNote(fence,cid,rows,stamps,await AutomaticMemoryPermit.capture(sql,'auto_memory'),
        '群友讨论周末看珊瑚','群里聊到周末去看珊瑚',at.millisecondsSinceEpoch),true);
      var calls=0;
      int? replacementClaim;
      final e=engine(writer:(_) async {
        calls++;
        final claim = (await sql.query('qq_shares')).single;
        expect(claim['state'],'claimed');
        if (mode.startsWith('retry_') && calls == 1) return _answer('「我刚刚创建了闹钟。」');
        if (mode.startsWith('stream_cut')) {
          // Even a buffer spelling WAIT is not authoritative before the terminal event.
          final frames = switch (mode) {
            'stream_cut_blank' => 'data: {"choices":[{"delta":{"content":"WAIT"},"finish_reason":" "}]}\n\n',
            'stream_cut_after_limit' => 'data: {"choices":[{"delta":{"content":"WAIT"},"finish_reason":"length"}]}\n\n'
                'data: {"choices":[{"delta":{},"finish_reason":""}]}\n\ndata: [DONE]\n\n',
            _ => 'data: {"choices":[{"delta":{"content":"WAIT"}}]}\n\n',
          };
          return http.Response(frames, 200,
              headers: {'content-type':'text/event-stream; charset=utf-8'});
        }
        if(mode=='exception') throw http.ClientException('synthetic transport failure');
        if(mode.startsWith('preempt')) { await db.insertMessage(ChatMessage(id:'new-user153',role:'user',content:'新的消息',
          createdAt:DateTime.now().add(const Duration(seconds:1)))); }
        if (mode == 'newer_claim_WAIT') {
          replacementClaim = (claim['updated_at'] as int) + 1;
          await sql.update('qq_shares', {'updated_at':replacementClaim}, where:'id=?', whereArgs:[claim['id']]);
        }
        if (mode.endsWith('empty')) return _answer('<emotion>开心</emotion>');
        if (mode.endsWith('WAIT')) return _answer('WAIT');
        return _answer('<emotion>开心</emotion>\n「群里聊到珊瑚了，我也有点想看。」');
      });
      ProactiveDecision? result;
      try {result=await e.evaluate(forceForDebug:true);}
      catch(_) {if(mode!='exception') rethrow;}
      expect(calls, greaterThan(0), reason:result?.reason);
      if (mode != 'exception') {
        expect(calls, mode.startsWith('retry_') || mode.startsWith('stream_cut') ? 2 : 1, reason: result?.reason);
      }
      final share=(await sql.query('qq_shares')).single;
      final declined = mode == 'WAIT' || mode == 'retry_WAIT';
      expect(share['state'], mode == 'sent' ? 'sent' : declined ? 'skipped'
          : replacementClaim != null ? 'claimed' : 'pending', reason:result?.reason);
      if (replacementClaim != null) expect(share['updated_at'], replacementClaim);
      final decisions = (await sql.query('proactive_history')).map((row) => row['decision']);
      expect(decisions.where(['model_wait','grounding_retry_wait'].contains), hasLength(declined ? 1 : 0));
      if (mode.endsWith('empty')) expect(decisions, contains('reply_empty'));
      if (mode.startsWith('stream_cut')) expect(decisions, contains('reply_incomplete'));
      if (mode == 'sent') expect(result?.message?.content,'「群里聊到珊瑚了，我也有点想看。」');
      expect((await sql.query('messages',where:"role='assistant'")).length,mode=='sent'?1:0);
    });
  }

  for (final mode in ['draw', 'retry_draw', 'retry_text', 'wait', 'disabled']) {
    test('only the accepted proactive draft can enqueue its illustration: $mode', () async {
      const intent = '窗台的狸花猫和半透明的绿叶';
      const finalText = '「窗台的叶子透着光，刚好把猫耳朵染绿了一点。」';
      final retry = mode.startsWith('retry_');
      final shouldDraw = mode == 'draw' || mode == 'retry_draw';
      FlutterSecureStorage.setMockInitialValues({
        'openrouter_jev_short_judgments_enabled': '0',
        'illustration_connection_v1': jsonEncode({
          'enabled': true, 'autonomous': mode != 'disabled',
          'url': 'https://illustration.invalid', 'key': 'fixture-only',
        }),
      });
      // Inspect the atomic admission before the separate image worker processes it.
      expect(await db.tryAcquireLocalLease('illustration_worker_lease_until',
        holdFor: const Duration(minutes: 2)), isTrue);
      await db.upsertThought(id: 'window-cat', text: '窗台上的猫被树影围住了',
        drive: DriveKey.curiosity, kind: 'idea', strength: .9);
      var attempts = 0;
      final e = engine(writer: (request) async {
        attempts++;
        final body = utf8.decode(request.bodyBytes);
        expect(body.contains('<illustrate>'), mode != 'disabled');
        if (retry && attempts == 1) {
          return _answer('「我刚刚创建了闹钟。」<illustrate>被退回的旧画意</illustrate>');
        }
        if (mode == 'wait') return _answer('WAIT<illustrate>画意</illustrate>');
        return _answer(mode == 'retry_text' ? finalText :
            '<emotion>平静</emotion>\n$finalText\n<illustrate>$intent</illustrate>');
      });
      final result = await e.evaluate(forceForDebug: true, forcedThoughtIdForDebug: 'window-cat');
      expect(result.sent, mode != 'wait', reason: result.reason);
      expect(attempts, retry ? 2 : 1);
      final sql = await db.database;
      final jobs = await sql.query('settings', where: 'key GLOB ?',
        whereArgs: ['illustration_job:proactive:*']);
      expect(jobs.length, shouldDraw ? 1 : 0);
      if (result.sent) {
        expect(result.message!.content, finalText);
        if (shouldDraw) {
          final job = jsonDecode(jobs.single['value'] as String);
          expect(job['intent'], intent);
          expect(job['context'], finalText);
          expect(job['owner_id'], result.message!.id);
        }
      }
    });
  }

  for (final mode in ['single', 'second_success', 'second_failure']) {
    test('proactive real HTTP and committed model follow configured routes: $mode', () async {
      await db.setSetting('deepseek_model', 'first-proactive-custom');
      FlutterSecureStorage.setMockInitialValues({
        'openrouter_jev_short_judgments_enabled': '0',
        'chat_api_provider': mode == 'single' ? 'deepseek' : 'aiwangyou_gemini',
        'aiwangyou_gemini_api_key': 'second-test',
        'aiwangyou_final_reply_endpoint': 'https://relay.invalid/v1/chat/completions',
        'aiwangyou_final_reply_model': 'second-proactive-custom',
      });
      final (_, thoughtId) = await seedReady();
      final models = <String>[];
      final e = engine(writer: (request) async {
        final model = (jsonDecode(request.body) as Map)['model'] as String;
        models.add(model);
        if (model == 'second-proactive-custom' && mode == 'second_failure') {
          return http.Response('upstream unavailable', 503);
        }
        return _answer(_reply);
      });
      final sent = await e.evaluate(forceForDebug: true, forcedThoughtIdForDebug: thoughtId);
      expect(sent.sent, isTrue, reason: sent.reason);
      final row = (await (await db.database).query('messages', where: 'is_proactive = 1')).single;
      expect(row['model'], mode == 'second_success' ? 'second-proactive-custom' : 'first-proactive-custom');
      expect(models, mode == 'single' ? ['first-proactive-custom']
          : mode == 'second_success' ? ['second-proactive-custom']
          : ['second-proactive-custom', 'second-proactive-custom', 'first-proactive-custom']);
    });
  }

  for (final point in ['before_late_fence', 'writer_wait', 'same_ms_count']) {
    test('real evaluate rejects reset at $point without consuming the ready source', () async {
      final (id, thoughtId) = await seedReady();
      if (point == 'same_ms_count') {
        await db.setSetting('conversation_context_reset_at', '123456789');
        await db.setSetting('conversation_context_reset_count', '1');
      }
      // An independent durable task is not context garbage.
      await db.setSetting('cedar_timed_play_reports_v1', '[{"id":"keep-independent-result"}]');
      final entered = Completer<void>(), release = Completer<void>();
      var writerCalls = 0;
      Future<void> hold() async {
        if (!entered.isCompleted) entered.complete();
        await release.future.timeout(_timeout);
      }
      final run = engine(beforeKey: point == 'before_late_fence' ? hold : null,
        writer: (request) async {
          writerCalls++;
          expect(jsonEncode(jsonDecode(request.body)['messages']), contains(_body));
          await hold();
          return _answer(_reply);
        }).evaluate(forceForDebug: true, forcedThoughtIdForDebug: thoughtId);
      var bodyFailed = false;
      try {
        await _entered(entered.future, run);
        if (point == 'same_ms_count') {
          // Reproduce two resets whose timestamp is identical: only count moves.
          await db.setSetting('conversation_context_reset_count', '2');
        } else {
          expect((await db.beginFreshConversationContext()).applied, isTrue);
        }
      } catch (_) { bodyFailed = true; rethrow; }
      finally {
        if (!release.isCompleted) release.complete();
        try { await run.timeout(_timeout); } catch (_) { if (!bodyFailed) rethrow; }
      }
      final result = await run;
      expect(result.sent, isFalse, reason: result.reason);
      expect(writerCalls, point == 'before_late_fence' ? 0 : 1);
      final sql = await db.database;
      expect(await sql.query('messages', where: 'is_proactive = 1'), isEmpty);
      expect((await db.thoughtById(thoughtId))!.lastActedAt, isNull);
      final row = (await sql.query('public_web_candidates', where: 'id = ?', whereArgs: [id])).single;
      expect(row['lifecycle_state'], 'share_ready');
      expect(row['shared_message_id'], '');
      expect(await db.getSetting('cedar_timed_play_reports_v1'), '[{"id":"keep-independent-result"}]');
    });
  }

  test('R29.7.14 disabling during evaluation leaves the ready source intact', () async {
    await db.setSetting('perception_enabled', '1');
    await db.insertPerceptionSnapshot(summary: '来源已关', busyScore: .80);
    await db.setSetting('last_perception_capture_at',
        DateTime.now().millisecondsSinceEpoch.toString());
    final (_, thoughtId) = await seedReady();
    var calls = 0;
    final sent = await engine(beforeKey: () async {
      await db.setSetting('perception_enabled', '0');
    }, writer: (_) async {
      calls++;
      return _answer(_reply);
    }).evaluate(forceForDebug: true, forcedThoughtIdForDebug: thoughtId);
    expect(await db.getSetting('perception_enabled'), '0');
    expect(sent.sent, isFalse);
    expect(calls, 0);
    expect((await db.thoughtById(thoughtId))!.lastActedAt, isNull);
    expect(await db.latestPerceptionBusyScore(), isNull);
  });

  test('R29.7.14 diagnostics distinguish standard consumption and recent web permission', () async {
    for (final standard in ['0', '1']) {
      await db.setSettingsAtomically({
        'ai_interest_consumption_enabled': standard, 'public_web_discovery_enabled': '1',
      });
      final stats = await db.aiInterestEvidenceDiagnosticStats();
      expect(stats['topicSelectionEnabled'], standard == '1');
      expect(stats['topicSelectionScope'], 'standard_interest_consumption_only');
      expect(stats['recentWebInterestAllowedBySetting'], isTrue);
      expect(stats['labelsOrDomainsIncluded'], isFalse);
      final recent = RecentWebTopics.choose(
        fallback: const PublicWebDiscoveryTopic(query: 'q', interestKey: 'own:1',
          searchMode: 'standard', domain: 'art'),
        now: DateTime.fromMillisecondsSinceEpoch(const Duration(hours: 12).inMilliseconds),
        ownInterest: const ['海洋'],
      );
      expect(recent.domain, 'ocean');
    }
    await db.setSetting('public_web_discovery_enabled', '0');
    final stats = await db.aiInterestEvidenceDiagnosticStats();
    expect(stats['recentWebInterestAllowedBySetting'], isFalse);
    final result = await PublicWebDiscoveryEngine(db: db, desire: DesireEngine(db),
        android: AndroidBridge.instance).maybeDiscover(snapshot: await db.loadDesire());
    expect(result.state, 'disabled');
  });

  for (final mode in ['bridge_returned', 'bridge_failed', 'scope_unavailable', 'unread_failed']) {
    test('R29.7.16 chat is committed once before device presentation: $mode', () async {
      final (id, thoughtId) = await seedReady();
      final sql = await db.database;
      var requests = 0, posts = 0, unread = 0;
      String? statusBeforePresentation;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'incrementOverlayUnread') {
          unread++;
          final events = await sql.query('autonomous_behavior_events',
              where: "reason_tag = 'delivered'");
          statusBeforePresentation = events.single['status'] as String;
          if (mode == 'unread_failed') throw PlatformException(code: 'overlay');
          if (mode == 'scope_unavailable') {
            // The chat was saved before a context reset. Its old publisher
            // may not create a reply binding in the new context.
            await db.setSetting('conversation_context_reset_at',
                DateTime.now().add(const Duration(seconds: 1)).millisecondsSinceEpoch.toString());
          }
        }
        if (call.method == 'postCompanionNotification') {
          posts++;
          if (mode == 'bridge_failed') throw PlatformException(code: 'notify');
        }
        return null;
      });
      final e = engine(writer: (request) async { requests++; return _answer(_reply); });
      final sent = await e.evaluate(forceForDebug: true, forcedThoughtIdForDebug: thoughtId);
      expect(sent.sent, isTrue, reason: sent.reason);
      expect(statusBeforePresentation, 'completed');
      expect(unread, 1);
      expect(posts, mode == 'scope_unavailable' ? 0 : 1);
      final events = await sql.query('proactive_policy_events');
      expect(events.where((e) => e['lane'] == 'delivery' && e['outcome'] == 'sent'), hasLength(1));
      expect(events.where((e) => e['lane'] == 'generation' && e['outcome'] == 'failed'), isEmpty);
      final notifications = events.where((e) => e['lane'] == 'notification').map((e) => e['outcome']);
      expect(notifications, contains(mode));
      if (mode == 'unread_failed') expect(notifications, contains('bridge_returned'));
      final page = (await sql.query('public_web_candidates', where: 'id = ?', whereArgs: [id])).single;
      expect(page['shared_message_id'], sent.message!.id);
      if (mode == 'bridge_failed') {
        await e.evaluate(forceForDebug: true, forcedThoughtIdForDebug: thoughtId);
      }
      expect(requests, 1);
      expect(await sql.query('messages', where: 'is_proactive = 1'), hasLength(1));
      expect(await sql.query('proactive_history', where: "decision = 'sent'"), hasLength(1));
      expect(await sql.query('proactive_feedback'), hasLength(1));
      expect((await db.thoughtById(thoughtId))!.actionCount, 1);
    });
  }

  test('real evaluate commits a current ready page and its thought once', () async {
    final (id, thoughtId) = await seedReady();
    var calls = 0;
    final e = engine(writer: (request) async {
      calls++;
      expect(jsonEncode(jsonDecode(request.body)['messages']), contains(_body));
      return _answer(_reply);
    });
    final sent = await e.evaluate(forceForDebug: true, forcedThoughtIdForDebug: thoughtId);
    expect(sent.sent, isTrue, reason: sent.reason);
    final sql = await db.database;
    final messages = await sql.query('messages', where: 'is_proactive = 1');
    expect(messages, hasLength(1));
    final page = (await sql.query('public_web_candidates', where: 'id = ?', whereArgs: [id])).single;
    expect(page['shared_message_id'], messages.single['id']);
    expect(page['lifecycle_state'], 'shared');
    expect((await db.thoughtById(thoughtId))!.actionCount, 1);
    await e.evaluate(forceForDebug: true, forcedThoughtIdForDebug: thoughtId);
    expect(await sql.query('messages', where: 'is_proactive = 1'), hasLength(1));
    expect(calls, 1);
  });

  for (final phase in ['ready', 'pending-social', 'pending-curiosity']) {
    test('R29.7.16 verified web delivery counts once towards island sharing: $phase', () async {
      final sql = await db.database;
      final String id;
      String? readyThought;
      if (phase == 'ready') {
        final ready = await seedReady();
        id = ready.$1;
        readyThought = ready.$2;
      } else {
        id = await db.seedDiagnosticPublicWebShareCandidate();
        await sql.update('public_web_candidates', {
          'page_body': _body, 'drive_key': phase == 'pending-social' ? 'social' : 'curiosity',
          'discovered_at': DateTime.now().subtract(const Duration(hours: 12)).millisecondsSinceEpoch,
          'last_viewed_at': DateTime.now().subtract(const Duration(minutes: 10)).millisecondsSinceEpoch,
        }, where: 'id = ?', whereArgs: [id]);
        expect(await db.thoughtBySource(PublicWebSharePolicy.source(id)), isNull);
      }
      final sent = await engine(writer: (_) async => _answer(_reply))
          .evaluate(forceForDebug: true, forcedThoughtIdForDebug: readyThought);
      expect(sent.sent, isTrue, reason: sent.reason);
      final later = DateTime.now().add(const Duration(minutes: 40));
      final feedback = await db.recentProactiveFeedback();
      final behaviors = await db.recentAutonomousBehaviors(now: later);
      expect(behaviors.single['behavior_kind'], 'public_web_share');
      expect(behaviors.single['status'], 'completed');
      expect(behaviors.single['intent_kind'], 'social_share');
      expect(feedback.single.topicKey, PublicWebSharePolicy.source(id));
      expect(feedback.single.intentKind, 'social_share');
      final page = (await sql.query('public_web_candidates', where: 'id = ?', whereArgs: [id])).single;
      expect(page['shared_message_id'], feedback.single.proactiveMessageId);
      final island = ProactiveSelectionPolicy.select(
        candidates: const [DesireIntent(drive: DriveKey.social, score: .76,
            reason: '岛上经历', wantAction: 'share_thought', reasonSource: 'fishbowl_share')],
        thoughtsById: const {}, now: later, recentFeedback: feedback, recentBehaviors: behaviors,
        recentSourceTypes: await db.recentDeliveredProactiveSourceTypes(now: later),
      )!;
      expect(island.repetitionPenalty, closeTo(.10, .0001));
      expect(island.cooldownPenalty, closeTo(.08, .0001));
      expect(island.intent.score, closeTo(.58, .0001));
    });
  }

  for (final declines in [false, true]) {
    test('R29.7.16 web source becomes dormant only after explicit WAIT: $declines', () async {
      final (id, thoughtId) = await seedReady();
      var calls = 0;
      final result = await engine(writer: (_) async {
        calls++;
        return _answer(declines ? '<emotion>平静</emotion>\nWAIT' : '<emotion>开心</emotion>');
      }).evaluate(forceForDebug: true, forcedThoughtIdForDebug: thoughtId);
      expect(result.sent, isFalse);
      expect(calls, 1);
      final sql = await db.database;
      final page = (await sql.query('public_web_candidates', where: 'id = ?', whereArgs: [id])).single;
      expect(page['lifecycle_state'], declines ? 'declined' : 'share_ready', reason: result.reason);
      final thought = (await db.thoughtById(thoughtId))!;
      expect(thought.isDormant, declines);
      expect(thought.actionCount, 0);
      expect(await sql.query('messages', where: 'is_proactive = 1'), isEmpty);
      expect(await sql.query('proactive_feedback'), isEmpty);
      final event = (await sql.query('proactive_policy_events', where: "lane='generation'")).single;
      expect(event['outcome'], declines ? 'model_wait_declined' : 'failed');
      expect(event['reason_tag'], declines ? 'public_web_declined' : 'reply_empty');
    });
  }

  test('real evaluate can select its only expired staging candidate and invoke the stage reader', () async {
    final id = await db.seedDiagnosticPublicWebShareCandidate();
    final sql = await db.database;
    await sql.update('public_web_candidates', {'page_body': _body,
      'lifecycle_state': 'share_staging', 'share_stage_token': '', 'share_stage_until': 0,
      'discovered_at': DateTime.now().subtract(const Duration(hours: 12)).millisecondsSinceEpoch,
      'last_viewed_at': DateTime.now().subtract(const Duration(minutes: 10)).millisecondsSinceEpoch,
    }, where: 'id = ?', whereArgs: [id]);
    expect(await sql.query('public_web_candidates', where: "lifecycle_state = 'unread'"), isEmpty);
    var calls = 0;
    final result = await engine(writer: (_) async { calls++; return _answer('WAIT'); })
      .evaluate(forceForDebug: true);
    expect(calls, 1, reason: result.reason);
    expect(result.sent, isFalse);
    expect(await db.thoughtBySource(PublicWebSharePolicy.source(id)), isNotNull);
    final page = (await sql.query('public_web_candidates', where: 'id = ?', whereArgs: [id])).single;
    expect(page['lifecycle_state'], 'declined');
    expect(await sql.query('messages', where: 'is_proactive = 1'), isEmpty);
  });
  test('real evaluate reset after choosing a private work does not spend its share cooldown', () async {
    final store = CreativeStore(db);
    await store.setAutonomyEnabled(true);
    final now = DateTime.now();
    final work = {...store.autonomousWork({'id': 'g3-private-idea', 'brief': '小灯',
      'motive': '记录颜色', 'evidence': <Object?>[]}, now,
      model: 'deepseek-flash', effort: 'high'), 'status': 'ready',
      'current': 'stored-version', 'share_after': 0};
    expect(await store.write({}, work), isTrue);
    final entered = Completer<void>(), release = Completer<void>();
    var writerCalls = 0;
    final run = engine(beforeKey: () async {
      entered.complete();
      await release.future.timeout(_timeout);
    }, writer: (_) async { writerCalls++; return _answer(_reply); })
      .evaluate(forceForDebug: true);
    var bodyFailed = false;
    try {
      await _entered(entered.future, run);
      expect((await db.beginFreshConversationContext()).applied, isTrue);
    } catch (_) { bodyFailed = true; rethrow; }
    finally {
      if (!release.isCompleted) release.complete();
      try { await run.timeout(_timeout); } catch (_) { if (!bodyFailed) rethrow; }
    }
    final result = await run;
    expect(result.sent, isFalse, reason: result.reason);
    expect(result.reason, '作品已变化或仍在私存冷却');
    expect(writerCalls, 0);
    expect(await store.get(work['id'] as String), work);
  });

}
