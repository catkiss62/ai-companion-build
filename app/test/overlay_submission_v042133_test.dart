import 'package:ai_companion_localfirst/core/models/chat_language_variant.dart';
import 'package:ai_companion_localfirst/core/models/chat_segment.dart';
import 'dart:async';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/platform/background_chat_command_server.dart';
import 'package:ai_companion_localfirst/features/chat/chat_controller.dart';
import 'package:ai_companion_localfirst/features/singing/singing_request.dart';
import 'package:ai_companion_localfirst/widgets/immersive_lobby_controls.dart';

class _Chat extends ChatController {
  _Chat(AppDatabase db) : super(db: db, externalRecoveryOrchestrator: true);
  @override Future<void> initialize() async {}
}

class _DurableAccept extends _Chat {
  _DurableAccept(super.db);
  final generation = Completer<void>();
  @override Future<bool> sendText(String raw, {String? requestedMessageId,
      dynamic userStickerPack, dynamic userSticker, dynamic workContext, SingingRequest? singingRequest,
      void Function()? onAccepted, bool Function()? submissionCancelled}) async {
    await db.createGenerationTurn(user: ChatMessage(id: requestedMessageId!, role: 'user',
      content: raw, createdAt: DateTime.now()), assistantMessageId: 'accepted-assistant',
      model: 'deepseek-v4-flash', reasoningEffort: 'high');
    sending = true;
    onAccepted?.call();
    await generation.future;
    sending = false;
    return true;
  }
}


class _VoiceAudit extends _Chat {
  _VoiceAudit(super.db);
  final played=<String>[];
  @override
  Future<void> speakMessage(ChatMessage message, {ChatLanguage language=ChatLanguage.chinese,
      bool rememberLanguage=true}) async {
    played.add('${message.id}/${language.key}/$rememberLanguage');
  }
}
void main() {

  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const channel = MethodChannel('ai_companion/background_commands');
  const codec = StandardMethodCodec();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  Future<Map> send(String id) async {
    final reply = Completer<Map>();
    await messenger.handlePlatformMessage(channel.name,
      codec.encodeMethodCall(MethodCall('sendMessage', {'text': '消息', 'request_id': id})),
      (ByteData? bytes) { reply.complete(codec.decodeEnvelope(bytes!) as Map); });
    return reply.future;
  }


  Future<dynamic> petCall(String name,[Map<String,Object?>? args]) async {
    final reply=Completer<dynamic>();
    await messenger.handlePlatformMessage(channel.name,
      codec.encodeMethodCall(MethodCall(name,args)),(ByteData? bytes){
        try {reply.complete(codec.decodeEnvelope(bytes!));}
        catch(e){reply.completeError(e);}
      });
    return reply.future;
  }
  for(final mode in ['own','other','stale','supersede']){
    test('AUD7 pet stop replay $mode',()async{
      final db=await AppDatabase.createForTesting(databaseFactoryFfi);
      final app=_Chat(db), overlay=_Chat(db);
      const tts=MethodChannel('ai_companion/tts');
      const system=MethodChannel('ai_companion/system');
      var active=0;
      var owner='';
      final stops=<Object?>[];
      messenger.setMockMethodCallHandler(channel, (_) async=>true);
      messenger.setMockMethodCallHandler(system, (_) async=>null);
      messenger.setMockMethodCallHandler(tts,(call) async {
        final a=call.arguments is Map?call.arguments as Map:const {};
        if(call.method=='claimPlayback'){owner=a['message_id'] as String; return ++active;}
        if(call.method=='playbackSnapshot')return {'phase':owner.isEmpty?'idle':'playing','lease':active,'message_id':owner};
        if(call.method=='stop'){
          stops.add(a['lease']);
          if(a['lease']==null||a['lease']==active)owner='';
        }
        return null;
      });
      try{
        BackgroundChatCommandServer(db:db,controller:overlay).start();
        if(mode=='stale')await overlay.ttsPlayback.createIntent(ownerId:'old',formForPlayback:false).service;
        final queue=(mode=='own'||mode=='supersede')?overlay:app;
        await queue.ttsPlayback.createIntent(ownerId:'visible',formForPlayback:false).service;
        final before=await petCall('ttsSnapshot') as Map;
        if(mode=='supersede')await overlay.ttsPlayback.createIntent(ownerId:'new',formForPlayback:false).service;
        stops.clear();
        await petCall('stopSpeech');
        final after=await petCall('ttsSnapshot') as Map;
        print('AUD7 pet stop=$mode visible=${before["message_id"]} stops=$stops native=${after["message_id"]}/${after["lease"]} after=${after["phase"]}');
      } finally {
        await Future.wait([app.stopSpeech(),overlay.stopSpeech()]);
        app.dispose();overlay.dispose();await Future<void>.delayed(Duration.zero);
        channel.setMethodCallHandler(null);
        for(final ch in [channel,tts,system]){messenger.setMockMethodCallHandler(ch,null);}
        await db.closeForTesting();
      }
    });
  }
  test('AUD7 pet language, cursor and outstanding job',()async{
    final db=await AppDatabase.createForTesting(databaseFactoryFfi);
    final chat=_VoiceAudit(db);
    const system=MethodChannel('ai_companion/system');
    messenger.setMockMethodCallHandler(channel, (_) async=>true);
    messenger.setMockMethodCallHandler(system, (_) async=>null);
    try{
      BackgroundChatCommandServer(db:db,controller:chat).start();
      final now=DateTime.now();
      for(var i=0;i<3;i++){
        final id='a$i';
        await db.insertMessage(ChatMessage(id:id,role:i==0?'user':'assistant',
          content:'第$i条',createdAt:now.add(Duration(seconds:i)),languageVariants:{
            if(i==2)ChatLanguage.english:ChatLanguageVariant(messageId:id,language:ChatLanguage.english,
            content:'Hello there',segments:ChatSegmentCodec.parseAssistantText('Hello there')),
          }));
      }
      for(final keys in ['zh0','en0','en1','ja1']){
        await db.setSetting('chat_last_presented_assistant_id','a1');
        await db.setSetting('tts_language',keys.substring(0,2));
        await db.setSetting('show_foreign_replies',keys.substring(2));
        final visible=await petCall('loadRecentMessages') as List;
        final cursor=await db.getSetting('chat_last_presented_assistant_id');
        chat.played.clear();
        for(final id in ['a0','a1','a2','missing']){
          await petCall('speakMessage',{'messageId':id});
        }
        print('AUD7 pet lang=$keys english=${visible.last["content"].toString().contains("Hello")} speech=${chat.played} cursor=$cursor');
      }
      final job=await db.createGenerationTurn(user:ChatMessage(id:'u2',role:'user',content:'新的任务',
        createdAt:now.add(const Duration(seconds:4))),assistantMessageId:'a3',
        model:'deepseek-v4-flash',reasoningEffort:'high');
      for(final state in ['pending','running','retry_wait','awaiting_confirmation','failed']){
        await (await db.database).update('generation_jobs',
          {'status':state,'partial_content':'隐藏的候选','partial_reasoning':'准备中'},where:'id=?',whereArgs:[job.id]);
        final snap=await petCall('generationSnapshot') as Map;
        print('AUD7 pet job=$state sending=${snap["sending"]} phase=${snap["phase"]} candidate=${snap["content"]} same=${snap["generation_job_id"]==job.id} hint=${snap["status_text"]}');
      }
    } finally {
      chat.dispose();
      channel.setMethodCallHandler(null);
      for(final ch in [channel,system]){messenger.setMockMethodCallHandler(ch,null);}
      await db.closeForTesting();
    }
  });

  test('bridge acknowledges the durable turn while full reply remains unfinished', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    final chat = _DurableAccept(db);
    messenger.setMockMethodCallHandler(channel, (_) async => true);
    messenger.setMockMethodCallHandler(const MethodChannel('ai_companion/system'), (_) async => null);
    try {
      BackgroundChatCommandServer(db: db, controller: chat).start();
      final result = await send('accepted-early').timeout(const Duration(seconds: 2));
      expect(result['accepted'], true);
      expect(chat.generation.isCompleted, false);
      expect(await db.messageById('accepted-early'), isNotNull);
      expect((await (await db.database).query('generation_jobs')), hasLength(1));
    } finally {
      chat.generation.complete();
      await Future<void>.delayed(Duration.zero);
      channel.setMethodCallHandler(null);
      messenger.setMockMethodCallHandler(channel, null);
      messenger.setMockMethodCallHandler(const MethodChannel('ai_companion/system'), null);
      chat.dispose(); await db.closeForTesting();
    }
  });

  for (final scenario in ['busy_reject', 'existing_idle', 'existing_busy']) {
    final busy = scenario != 'existing_idle';
    final exists = scenario != 'busy_reject';
    test('native bridge reports actual acceptance and stable identity; scenario=$scenario', () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      final chat = _Chat(db);
      messenger.setMockMethodCallHandler(channel, (_) async => true);
      messenger.setMockMethodCallHandler(const MethodChannel('ai_companion/system'), (_) async => null);
      try {
        if (busy) {
          chat.sending = true;
        }
        if (exists) {
          await db.createGenerationTurn(user: ChatMessage(id: 'stable', role: 'user',
            content: '消息', createdAt: DateTime.now()), assistantMessageId: 'a',
            model: 'deepseek-flash', reasoningEffort: 'high');
        }
        BackgroundChatCommandServer(db: db, controller: chat).start();
        final result = await send('stable');
        expect(result['accepted'], exists);
        expect(result['ok'], exists);
        expect(result['request_id'], 'stable');
        expect(result['generation_active'], true);
        if (!exists) expect(result['error'], isNotEmpty);
        final rows = await (await db.database).query('generation_jobs');
        expect(rows.length, exists ? 1 : 0);
        if (exists) {
          expect((await send('stable'))['accepted'], true);
          expect((await (await db.database).query('generation_jobs')).length, 1);
        }
      } finally {
        channel.setMethodCallHandler(null);
        messenger.setMockMethodCallHandler(channel, null);
        messenger.setMockMethodCallHandler(const MethodChannel('ai_companion/system'), null);
        chat.dispose();
        await db.closeForTesting();
      }
    });
  }
  for (final duplicate in [false, true]) {
    test('notification reports real acceptance during image work; duplicate=$duplicate', () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      final chat = _Chat(db)..analyzingImage = true;
      messenger.setMockMethodCallHandler(channel, (_) async => true);
      messenger.setMockMethodCallHandler(const MethodChannel('ai_companion/system'), (_) async => null);
      try {
        if (duplicate) await db.createGenerationTurn(user: ChatMessage(id: 'inline', role: 'user',
          content: '通知回复', createdAt: DateTime.now()), assistantMessageId: 'inline-a',
          model: 'deepseek-flash', reasoningEffort: 'high');
        BackgroundChatCommandServer(db: db, controller: chat).start();
        final response = Completer<Map>();
        await messenger.handlePlatformMessage(channel.name,
          codec.encodeMethodCall(const MethodCall('notificationReply', {'text': '通知回复', 'replyId': 'inline'})),
          (ByteData? bytes) => response.complete(codec.decodeEnvelope(bytes!) as Map));
        final result = await response.future;
        expect(result['accepted'], duplicate);
        expect(result['ok'], duplicate);
        expect((await (await db.database).query('generation_jobs')).length, duplicate ? 1 : 0);
      } finally {
        channel.setMethodCallHandler(null);
        messenger.setMockMethodCallHandler(channel, null);
        messenger.setMockMethodCallHandler(const MethodChannel('ai_companion/system'), null);
        chat.dispose(); await db.closeForTesting();
      }
    });
  }

  for (final width in [320.0, 360.0, 800.0]) {
    for (final scale in [1.0, 1.5]) {
      testWidgets('lobby controls fit width=$width text scale=$scale', (tester) async {
        tester.view.physicalSize = Size(width, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(MaterialApp(home: MediaQuery(
          data: MediaQueryData(size: Size(width, 800), textScaler: TextScaler.linear(scale)),
          child: Scaffold(body: Align(alignment: Alignment.bottomCenter, child: SizedBox(
            width: width - 32, child: ImmersiveLobbyControls(
              model: TextButton(onPressed: () {}, child: const Row(mainAxisSize: MainAxisSize.min,
                children: [Flexible(child: Text('一个名称很长的模型-v4-flash', maxLines: 1,
                  overflow: TextOverflow.ellipsis)), Icon(Icons.expand_more)])),
              onBackground: () {}, onCreate: () {})))))));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(tester.getTopLeft(find.text('背景图')).dx,
          lessThan(tester.getTopLeft(find.text('一个名称很长的模型-v4-flash')).dx));
        expect(find.text('新建房间'), findsOneWidget);
      });
    }
  }
}
