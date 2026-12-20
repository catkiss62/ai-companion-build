import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/ai/message_language_variant_service.dart';
import 'package:ai_companion_localfirst/core/models/chat_language_variant.dart';
import 'package:ai_companion_localfirst/core/models/chat_segment.dart';
import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_config.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/immersive/immersive_model_selection.dart';
import 'package:ai_companion_localfirst/core/immersive/immersive_room_controller.dart';
import 'package:ai_companion_localfirst/core/immersive/immersive_room_repository.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _LoopbackHttp extends HttpOverrides {}

String _reply(String text, String finish) {
  final frame = jsonEncode({
    'choices': [
      {'index': 0, 'delta': {'content': text}, 'finish_reason': finish},
    ],
    'usage': {'prompt_tokens': 11, 'completion_tokens': 3, 'total_tokens': 14},
  });
  return 'data: $frame\n\ndata: [DONE]\n\n';
}


class _AuditB2Translation implements MessageLanguageVariantGateway {
  int calls=0;
  @override
  Future<List<ChatSegment>> translate({
    required DeepSeekModelProfile model, required String apiKey,
    required String endpoint, required List<ChatSegment> source, required ChatLanguage target,
  }) async {
    calls++;
    return [for(final s in source) ChatSegment(kind:s.kind,text:'海だよ。')];
  }
}
void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); sqfliteFfiInit();
  late AppDatabase db;
  final secure = SecureConfig.forTesting(const FlutterSecureStorage());
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    await db.setSettingsAtomically({'deepseek_model':'first-configured','model':'legacy-model',
      'tts_enabled':'0','auto_tts':'0'});
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'first-key',
      'deepseek_chat_endpoint':'https://first.example/v1/chat/completions',
      'chat_api_provider':'aiwangyou_gemini'});
  });
  tearDown(() async => db.closeForTesting());


  for (final tall in [false,true]) {
    test('AUD612B immersive entry context long=$tall',() async {
      final repository=ImmersiveRoomRepository(db);
      final now=DateTime.now();
      await db.insertMessage(ChatMessage(id:'before-reset',role:'user',content:'B2RoomBeforeReset',
        createdAt:now.subtract(const Duration(minutes:2)),expectsReply:false));
      if(!tall) {
        final fresh=await db.beginFreshConversationContext();
        expect(fresh.applied,isTrue);
      } else {
        for(int i=1;i<=6;i++) {
          await db.insertMessage(ChatMessage(id:'long-$i',role:i.isOdd?'assistant':'user',
            content:'故事'*355,createdAt:now.subtract(Duration(seconds:12-i)),expectsReply:false));
        }
      }
      await db.insertMessage(ChatMessage(id:'last-user',role:'user',content:'B2RoomMostRecent',
        createdAt:DateTime.now().add(const Duration(milliseconds:1)),expectsReply:false));
      final context=(await db.recentMessagesForPrompt(limit:8)).map((m)=>m.content).join();
      final active=await repository.createRoom(title:'entry',openingScene:'',inheritCurrentChat:true);
      final room=active.entryContext;
      final isolated=await repository.createRoom(title:'entry2',openingScene:'',inheritCurrentChat:false);
      print("AUD612B roomContext long=$tall ordinaryOld=${context.contains('B2RoomBeforeReset')} ordinaryNew=${context.contains('B2RoomMostRecent')} roomOld=${room.contains('B2RoomBeforeReset')} roomNew=${room.contains('B2RoomMostRecent')} cleanRoom=${isolated.entryContext.isEmpty}");
    });
  }
  const sources = [
    ImmersiveModelSource.first,
    ImmersiveModelSource.second,
    ImmersiveModelSource.third,
    ImmersiveModelSource.work,
  ];
  // Record both probes and billable requests. A direct selection must not
  // even contact the globally enabled third channel.
  Future<List<String>> enableGateway({
    bool fail = false,
    bool truncateFirst = false,
  }) async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = _LoopbackHttp();
    addTearDown(() { HttpOverrides.global = previous; });
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async { await server.close(force: true); });
    final requests = <String>[];
    var posts = 0;
    server.listen((request) async {
      try {
        requests.add(request.uri.path);
        if (request.uri.path == '/health') {
          expect(request.headers.value('authorization'), isNull);
          request.response.headers.contentType = ContentType.json;
          request.response.write('{"status":"ok"}');
          return;
        }
        expect(request.method, 'POST');
        expect(request.uri.path, '/v1/chat/completions');
        expect(request.headers.value('authorization'), 'Bearer synthetic-third');
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        expect(body['model'], 'third-custom-model');
        expect(body['reasoning_effort'], 'low');
        posts++;
        if (fail) {
          request.response.statusCode = 401;
          request.response.write('{"error":{"message":"unauthorized"}}');
        } else {
          request.response.headers.set('content-type', 'text/event-stream; charset=utf-8');
          request.response.write(_reply('海风吹动窗帘。', truncateFirst && posts == 1 ? 'length' : 'stop'));
        }
      } finally {
        await request.response.close();
      }
    });
    await secure.writeThirdChannel(ThirdChannelConfig(
      enabled: true,
      baseUrl: 'http://127.0.0.1:${server.port}/v1',
      apiKey: 'synthetic-third',
      modelName: 'third-custom-model',
      effort: 'low',
    ));
    return requests;
  }

  test('the four sources stay visible and missing credentials cannot be selected', () async {
    final choices = await ImmersiveModelSelection.options(db, secureConfig:secure);
    expect(choices.map((c) => c.source), sources);
    expect(choices.map((c) => c.available), [true, false, false, true]);
    expect((await ImmersiveModelSelection.resolve(db, secureConfig:secure)).model,'first-configured');
    expect(choices.last.model, 'deepseek-flash');
    expect(choices.last.effort.apiName, 'max');
    // A relay getter default is not a configured second channel.
    expect(await secure.readAiWangYouModel(),isNotEmpty);
    for (final source in ['second', 'third']) {
      await db.setSetting(ImmersiveModelSelection.settingKey, source);
      await expectLater(ImmersiveModelSelection.resolve(db, secureConfig:secure), throwsFormatException);
      expect(await db.getSetting(ImmersiveModelSelection.settingKey), source);
    }
    await secure.writeThirdChannel(const ThirdChannelConfig(
      baseUrl: 'https://gateway.example/v1', apiKey: 'disabled-key',
      modelName: 'configured-but-disabled',
    ));
    final disabled = await ImmersiveModelSelection.options(db, secureConfig:secure);
    expect(disabled[2].available, isFalse);
    await expectLater(ImmersiveModelSelection.resolve(db, secureConfig:secure), throwsFormatException);
    expect(await db.getSetting(ImmersiveModelSelection.settingKey), 'third');
  });
  test('default work source stays separate and follows a later saved work model', () async {
    await db.setSetting('deepseek_model','deepseek-flash');
    final choices = await ImmersiveModelSelection.options(db,secureConfig:secure);
    expect(choices.where((c) => c.available).map((c) => c.model),
        ['deepseek-flash','deepseek-flash']);
    expect(choices.map((c) => c.source), sources);
    await db.setSetting(ImmersiveModelSelection.settingKey,'work');
    expect((await ImmersiveModelSelection.resolve(db,secureConfig:secure)).model,'deepseek-flash');
    await db.setSettingsAtomically({'creative_work_model':'new-work-model','creative_work_effort':'low'});
    final selected = await ImmersiveModelSelection.resolve(db,secureConfig:secure);
    expect(selected.model,'new-work-model');
    expect(selected.effort.apiName,'low');
    expect(await db.getSetting('deepseek_model'),'deepseek-flash');
  });
  test('same model names retain distinct sources and work effort', () async {
    await db.setSettingsAtomically({'creative_work_model':'first-configured','creative_work_effort':'max'});
    final choices = await ImmersiveModelSelection.options(db,secureConfig:secure);
    expect(choices.map((c) => c.source), sources);
    expect(choices.last.effort.apiName,'max');
    expect(choices.last.apiKey,'first-key');
  });
  test('removed selected credentials require a new selection', () async {
    await db.setSetting(ImmersiveModelSelection.settingKey,'work');
    FlutterSecureStorage.setMockInitialValues({});
    await expectLater(ImmersiveModelSelection.resolve(db,secureConfig:secure),throwsFormatException);
    expect(await db.getSetting(ImmersiveModelSelection.settingKey),'work');
  });


  for (final scenario in ['plain', 'refusal', 'advance']) {
    test('AUD612B room regeneration $scenario', () async {
      await db.setSetting(ImmersiveModelSelection.settingKey,'first');
      final repository = ImmersiveRoomRepository(db);
      final room = await repository.createRoom(title:'海边测试', openingScene:'海边', inheritCurrentChat:false);
      await repository.setNsfwManualOverride(room.id, false);
      final prompts = <String>[];
      final client = DeepSeekClient(streamClientFactory:()=>MockClient((request) async {
        final body = jsonDecode(request.body) as Map;
        String reply;
        if ((body['max_completion_tokens'] ?? body['max_tokens']) == 120) {
          reply = '{"mode":"daily","climax_event":"none"}';
        } else {
          final messages = (body['messages'] as List).whereType<Map>();
          prompts.add(messages.where((m)=>m['role']=='user').last['content'].toString());
          if (scenario=='refusal' && prompts.length>1) {
            return http.Response('bad configuration',400);
          }
          reply = prompts.length==1 ? '她看着远处的帆船，轻轻点头。' : '她看着蓝色的帆船，微微一笑。';
        }
        return http.Response.bytes(utf8.encode(_reply(reply,'stop')),200,
            headers:const {'content-type':'text/event-stream; charset=utf-8'});
      }));
      final controller = ImmersiveRoomController(roomId:room.id,db:db,secureConfig:secure,client:client);
      try {
        await controller.initialize();
        if (scenario=='advance') {
          await controller.advanceScene();
        } else {
          await controller.send('看看海面。');
        }
        expect(controller.error,isNull);
        final old=(await repository.messagesForRoom(room.id)).singleWhere((m)=>m.isAssistant);
        final frame='${ImmersiveRoomRepository.artPrefix(room.id)}${old.id}:';
        final media='${ImmersiveRoomRepository.mediaPrefix(room.id)}${old.id}:1';
        final model='immersive_message_model_v1:${room.id}:${old.id}';
        await db.setSettingsAtomically({frame:'fixture-scene',media:'fixture-blob-reference'});
        expect(await db.getSetting(media),isNotNull);
        await controller.regenerateLatestReply(old);
        final after=await repository.messagesForRoom(room.id);
        final hasOld=after.any((m)=>m.id==old.id);
        final hasNew=after.any((m)=>m.isAssistant && m.id!=old.id);
        final hasArt=(await db.getSetting(frame))!=null;
        final hasMedia=(await db.getSetting(media))!=null;
        final hasModel=(await db.getSetting(model))!=null;
        final hasError=controller.error!=null;
        final instructions=prompts.map((q)=>q.contains('这是界面的操作指令')).toList();
        final markers=prompts.map((q)=>q.contains('【房间操作：推进剧情】')).toList();
        print('AUD612B room=$scenario requests=${prompts.length} old=$hasOld new=$hasNew media=$hasMedia art=$hasArt oldModel=$hasModel error=$hasError instructions=$instructions marker=$markers');
      } finally {controller.dispose();client.close();}
    });
  }

  for (final source in sources) {
    final selected = source.key;
    test('a failed $selected request never delegates room prose', () async {
      FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'first-key',
        'deepseek_chat_endpoint':'https://first.example/v1/chat/completions',
        'aiwangyou_gemini_api_key':'second-key',
        'aiwangyou_final_reply_endpoint':'https://second.example/v1/chat/completions',
        'aiwangyou_final_reply_model':'[A]glm-test'});
      final gateway = await enableGateway(fail: true);
      await db.setSettingsAtomically({
        ImmersiveModelSelection.settingKey: selected,
        'creative_work_model': 'explicit-work-model',
      });
      final repository = ImmersiveRoomRepository(db);
      final room = await repository.createRoom(title:'选定来源失败',openingScene:'',inheritCurrentChat:false);
      await repository.setNsfwManualOverride(room.id,false);
      final models = <String>[];
      final client = DeepSeekClient(streamClientFactory:()=>MockClient((request) async {
        final body = jsonDecode(request.body) as Map;
        if (body['max_tokens'] == 120) {
          return http.Response.bytes(utf8.encode(_reply('{"mode":"daily","climax_event":"none"}', 'stop')), 200,
              headers: const {'content-type':'text/event-stream; charset=utf-8'});
        }
        models.add(body['model'] as String);
        return http.Response('bad configuration', 400);
      }));
      final controller = ImmersiveRoomController(roomId:room.id,db:db,secureConfig:secure,client:client);
      try {
        await controller.initialize();await controller.send('继续。');
        expect(controller.error, isNotNull);
        if (source == ImmersiveModelSource.work) {
          expect(controller.error, contains('第一通道未接受作品模型请求'));
        }
        if (source == ImmersiveModelSource.third) {
          expect(models, isEmpty);
          expect(gateway.where((path) => path == '/v1/chat/completions'), hasLength(1));
        } else {
          const expected = {
            'first': 'first-configured',
            'second': '[A]glm-test',
            'work': 'explicit-work-model',
          };
          expect(models, [expected[selected]]);
          expect(gateway, isEmpty);
        }
        expect((await repository.messagesForRoom(room.id)).where((m) => m.isAssistant), isEmpty);
        expect(controller.incompleteReplyDraft, isNull);
        expect(await db.getSetting(ImmersiveModelSelection.settingKey), selected);
      } finally {controller.dispose();client.close();}
    });
  }

  const subscription = FirstChannelPlan(enabled: true, apiKey: 'sub-key',
      model: 'sub-chat', workModel: 'sub-art');
  for (final source in ['first', 'work']) {
    for (final (rejectAt, afterText) in const [(0, false), (1, false), (2, false), (2, true)]) {
      test('$source continuation keeps the author, subscription rejection at request $rejectAt, after text $afterText', () async {
        await subscription.save(secure);
        // Simulate stale secure storage left behind by a pre-597 app.
        await const FlutterSecureStorage().write(key: 'creative_work_connection_v1',
            value: jsonEncode({'mode':'independent','endpoint':'https://independent.example/chat',
              'key':'private-work-key'}));
        await db.setSettingsAtomically({
          ImmersiveModelSelection.settingKey: source, 'creative_work_model': 'official-art',
          'deepseek_reasoning_effort': 'low', 'creative_work_effort': 'max',
        });
        final repository = ImmersiveRoomRepository(db);
        final room = await repository.createRoom(title: '同源续写', openingScene: '', inheritCurrentChat: false);
        await repository.setNsfwManualOverride(room.id, false);
        final calls = <http.Request>[];
        final client = DeepSeekClient(streamClientFactory: () => MockClient((request) async {
          final body = jsonDecode(request.body) as Map;
          http.Response sse(String text, String finish) =>
              http.Response.bytes(utf8.encode(_reply(text, finish)), 200,
                  headers: const {'content-type': 'text/event-stream; charset=utf-8'});
          if ((body['max_completion_tokens'] ?? body['max_tokens']) == 120) {
            return sse('{"mode":"daily","climax_event":"none"}', 'stop');
          }
          calls.add(request);
          if (calls.length == rejectAt) {
            if (afterText) {
              return http.Response.bytes(utf8.encode(
                  'data: {"choices":[{"delta":{"content":"海边"}}]}\n\n'
                  'data: {"base_resp":{"status_code":2053}}\n\n'), 200,
                  headers: const {'content-type': 'text/event-stream; charset=utf-8'});
            }
            return http.Response('{"base_resp":{"status_code":2053}}', 429);
          }
          final firstOutput = calls.length == (rejectAt == 1 ? 2 : 1);
          return sse(firstOutput ? '她轻声说，' : '这里的风很好。', firstOutput ? 'length' : 'stop');
        }));
        final controller = ImmersiveRoomController(roomId: room.id, db: db, secureConfig: secure, client: client);
        try {
          await controller.initialize();
          await controller.send('海风怎么样？');
          final paired = source == 'work' ? 'sub-art' : 'sub-chat';
          final original = source == 'work' ? 'official-art' : 'first-configured';
          expect(calls, hasLength(rejectAt == 1 ? 3 : 2));
          for (var i = 0; i < calls.length; i++) {
            final isPlan = rejectAt != 1 || i == 0;
            final body = jsonDecode(calls[i].body) as Map;
            expect(calls[i].headers['authorization'], isPlan ? 'Bearer sub-key' : 'Bearer first-key');
            expect(calls[i].url.host, isPlan ? Uri.parse(FirstChannelPlan.endpoint).host : 'first.example');
            expect(body['model'], isPlan ? paired : original);
            expect(body['reasoning_effort'], source == 'work' ? 'max' : 'low');
          }
          final messages = (await repository.messagesForRoom(room.id)).where((m) => m.isAssistant);
          if (rejectAt == 2) {
            expect(messages, isEmpty);
            expect(controller.incompleteReplyDraft?.content, afterText ? '她轻声说，海边' : '她轻声说，');
            expect(controller.notice, contains('积分不足'));
            expect(await FirstChannelSession.backoff(secure, subscription, 'account'), '积分不足');
          } else {
            expect(controller.error, isNull);
            final key = 'immersive_message_model_v1:${room.id}:${messages.single.id}';
            final recorded = jsonDecode((await db.getSetting(key))!) as Map;
            expect(recorded['source'], source);
            expect(recorded['model'], rejectAt == 1 ? original : paired);
            expect(recorded['provider'], rejectAt == 1 ? 'deepseek' : FirstChannelPlan.provider);
            expect(jsonEncode(recorded), isNot(contains('-key')));
          }
        } finally {
          controller.dispose();
          client.close();
        }
      });
    }
  }

  for (final source in ImmersiveModelSource.values) {
    test('normal and regenerated HTTP bodies use selected ${source.key} config', () async {
      FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'first-key',
        'deepseek_chat_endpoint':'https://first.example/v1/chat/completions',
        'aiwangyou_gemini_api_key':'second-key',
        'aiwangyou_final_reply_endpoint':'https://second.example/v1/chat/completions',
        'aiwangyou_final_reply_model':'[A]glm-5.3-flash-1',
        // An immersive selection works independently of the ordinary-chat switch.
        'chat_api_provider':'deepseek'});
      final third = source == ImmersiveModelSource.third;
      final relay = source == ImmersiveModelSource.second;
      if (third || relay) await subscription.save(secure);
      final gateway = await enableGateway(truncateFirst: third);
      await db.setSettingsAtomically({
        ImmersiveModelSelection.settingKey: source.key,
        'deepseek_reasoning_effort': 'low',
        'reasoning_effort': 'high',
        'creative_work_model': 'work-configured',
        'creative_work_effort': 'max',
      });
      final options = await ImmersiveModelSelection.options(db, secureConfig: secure);
      expect(options.map((c) => c.source), sources);
      expect(options.every((c) => c.available), isTrue);
      expect(options.map((c) => c.effort.apiName), ['low', 'high', 'low', 'max']);
      final repository = ImmersiveRoomRepository(db);
      final room = await repository.createRoom(title:'模型选择',openingScene:'海边',inheritCurrentChat:false);
      await repository.setNsfwManualOverride(room.id,false);
      final expected = switch (source) {
        ImmersiveModelSource.first => 'first-configured',
        ImmersiveModelSource.second => '[A]glm-5.3-flash-1',
        ImmersiveModelSource.third => 'third-custom-model',
        ImmersiveModelSource.work => 'work-configured',
      };
      final requests = <Map>[];
      final internalRequests = <Map>[];

      final client = DeepSeekClient(streamClientFactory:()=>MockClient((request) async {
        final body = jsonDecode(request.body) as Map;
        // Regeneration can run the existing short first-channel route check.
        // Verify it separately from the selected final prose request.
        if ((body['max_completion_tokens'] ?? body['max_tokens']) == 120) {
          internalRequests.add({'model':body['model'],'host':request.url.host,
            'authorization':request.headers['authorization']});
          return http.Response.bytes(utf8.encode('data: ${jsonEncode({'choices':[{'delta':{'content':jsonEncode({'mode':'daily','climax_event':'none'})},'finish_reason':'stop'}]})}\n\ndata: [DONE]\n\n'),200,
            headers:const {'content-type':'text/event-stream; charset=utf-8'});
        }
        requests.add(body);
        expect(body['model'],expected);
        expect(request.url.host,source == ImmersiveModelSource.second ? 'second.example':'first.example');
        expect(request.headers['authorization'],source == ImmersiveModelSource.second ? 'Bearer second-key':'Bearer first-key');
        final finish = requests.length == 1 ? 'length' : 'stop';
        if (source == ImmersiveModelSource.first) expect(body['reasoning_effort'],'low');
        if (source == ImmersiveModelSource.work) expect(body['reasoning_effort'],'max');
        return http.Response.bytes(utf8.encode('data: ${jsonEncode({'choices':[{'delta':{'content':'她望着海面，轻轻点头。'},'finish_reason':finish}]})}\n\ndata: [DONE]\n\n'),200,
          headers:const {'content-type':'text/event-stream; charset=utf-8'});
      }));
      final controller = ImmersiveRoomController(roomId:room.id,db:db,secureConfig:secure,client:client);
      try {
        await controller.initialize();
        await controller.send('看看眼前的海。');
        if (relay || third) {
          expect(controller.incompleteReplyDraft, isNotNull);
          if (third) {
            expect(controller.notice ?? '', isNot(contains('第二通道回复已截断')));
            final draft = controller.incompleteReplyDraft!;
            final draftKey = 'immersive_pending_reply_${Uri.encodeComponent(room.id)}';
            final before = await db.getSetting(draftKey);
            expect(before, isNotEmpty);
            final saved = await secure.readThirdChannel();
            await secure.writeThirdChannel(ThirdChannelConfig(
              baseUrl: saved.baseUrl, apiKey: saved.apiKey,
              modelName: saved.modelName, effort: saved.effort,
            ));
            final contacts = gateway.length;
            await controller.regenerateIncompleteReply();
            expect(controller.incompleteReplyDraft?.id, draft.id);
            expect(controller.incompleteReplyDraft?.content, draft.content);
            expect(await db.getSetting(draftKey), before);
            expect(await db.getSetting(ImmersiveModelSelection.settingKey), 'third');
            expect(gateway, hasLength(contacts));
            expect(requests, isEmpty);
            await secure.writeThirdChannel(saved);
          }
          await controller.regenerateIncompleteReply();
        }
        expect(controller.incompleteReplyDraft, isNull);
        // First and work continue on the same source. Second and third
        // regenerate their incomplete draft on the selected source.
        if (third) {
          expect(requests, isEmpty);
          expect(gateway.where((path) => path == '/v1/chat/completions'), hasLength(2));
        } else {
          expect(gateway, isEmpty);
          expect(requests, hasLength(2));
        }
        expect(controller.error,isNull);
        for(final internal in internalRequests) {
          expect(internal, (third || relay)
              ? {'model': 'sub-chat', 'host': Uri.parse(FirstChannelPlan.endpoint).host,
                 'authorization': 'Bearer sub-key'}
              : {'model':'first-configured','host':'first.example', 'authorization':'Bearer first-key'});
        }
        expect((await repository.messagesForRoom(room.id)).where((m)=>m.isAssistant),hasLength(1));
        expect(await secure.readChatProvider(),isNotNull);
        expect(await db.getSetting('deepseek_model'),'first-configured');
        final assistant = (await repository.messagesForRoom(room.id)).singleWhere((m)=>m.isAssistant);
        final modelKey = 'immersive_message_model_v1:${room.id}:${assistant.id}';
        final recorded = jsonDecode((await db.getSetting(modelKey))!) as Map;
        expect(recorded['model'], expected); expect(recorded['source'], source.key);
        for (final key in ['first-key', 'second-key', 'synthetic-third']) {
          expect(jsonEncode(recorded), isNot(contains(key)));
        }
        await repository.deleteRoom(room.id);
        expect(await db.getSetting(modelKey), isNull);
      } finally { controller.dispose(); client.close(); }
    });
  }

  for (final path in ['send','regenerateLatest','regenerateDraft','confirmDraft']) {
    test('AUD612B_DIALOG foreign voice projection $path',() async {
      final draft=path.endsWith('Draft');
      FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'first-key',
        'deepseek_chat_endpoint':'https://first.example/v1/chat/completions',
        'aiwangyou_gemini_api_key':'second-key',
        'aiwangyou_final_reply_endpoint':'https://second.example/v1/chat/completions',
        'aiwangyou_final_reply_model':'[A]glm-5.3-flash-1',
        'chat_api_provider':'deepseek'});
      await db.setSettingsAtomically({
        ImmersiveModelSelection.settingKey: draft?'second':'first',
        'tts_language':'ja','tts_enabled':'0','auto_tts':'0',
      });
      final repo=ImmersiveRoomRepository(db);
      final room=await repo.createRoom(title:'语言',openingScene:'海边',inheritCurrentChat:false);
      await repo.setNsfwManualOverride(room.id,false);
      final tr=_AuditB2Translation();
      var actual=0;
      final client=DeepSeekClient(streamClientFactory:()=>MockClient((req) async {
        final body=jsonDecode(req.body) as Map;
        final internal=(body['max_completion_tokens']??body['max_tokens'])==120;
        final answer=internal?jsonEncode({'mode':'daily','climax_event':'none'}):'「海面${++actual}。」';
        return http.Response.bytes(utf8.encode(_reply(answer,!internal && draft && actual==1?'length':'stop')),200,
            headers:const {'content-type':'text/event-stream; charset=utf-8'});
      }));
      final c=ImmersiveRoomController(roomId:room.id,db:db,secureConfig:secure,client:client,languageVariantGateway:tr);
      try {
        await c.initialize();
        await c.send('海边风景如何？');
        final before=tr.calls;
        final hadDraft=c.incompleteReplyDraft!=null;
        if(path=='regenerateLatest' && c.messages.isNotEmpty && c.messages.last.isAssistant) {
          await c.regenerateLatestReply(c.messages.last);
        }
        if(hadDraft && path=='regenerateDraft') await c.regenerateIncompleteReply();
        if(hadDraft && path=='confirmDraft') await c.confirmIncompleteReply();
        final rows=(await repo.messagesForRoom(room.id)).where((m)=>m.isAssistant).toList();
        final cached=rows.any((m)=>m.languageVariants.containsKey(ChatLanguage.japanese));
        print('AUD612B_DIALOG path=$path draft=$hadDraft http=$actual before=$before after=${tr.calls} answers=${rows.length} ja=$cached error=${c.error!=null}');
      } finally { c.dispose();client.close(); }
    });
  }
}
