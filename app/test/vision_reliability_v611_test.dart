import 'package:ai_companion_localfirst/core/agent/agent_tool_planner.dart';
import 'package:ai_companion_localfirst/core/agent/commission_workspace.dart';
import 'package:ai_companion_localfirst/core/agent/work_quiz.dart';
import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_client.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_config.dart';
import 'package:ai_companion_localfirst/core/storage/message_attachment_storage.dart';
import 'package:ai_companion_localfirst/features/chat/chat_controller.dart';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/ai/qq_vision_observation.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_vision_review.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_archive_reader.dart';
import 'dart:convert';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:ai_companion_localfirst/core/media/chat_image_tiles.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/routed_vision_client.dart';
import 'package:ai_companion_localfirst/core/ai/vision_result.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/message_attachment.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/features/video/video_records.dart';
import 'package:ai_companion_localfirst/features/video/video_notes.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path); final String path;
  @override Future<String?> getApplicationSupportPath() async => path;
  @override Future<String?> getTemporaryPath() async => path;
}

class _ImageFile extends MessageAttachmentStorage {
  _ImageFile(this.file);
  final File file;
  @override
  Future<File> fileFor(String path) async => file;
}
http.Response _stream(String text, {bool tools = false}) => http.Response.bytes(utf8.encode(
  'data: ${jsonEncode({'choices': [{'delta': tools ? {'tool_calls': [
    {'index': 0, 'id': 'gateway-entry', 'type': 'function', 'function': {'name': 'agent_request',
      'arguments': jsonEncode({'goal': '查看已有系统能力', 'families': ['system']})}}]} : {'content': text},
    'finish_reason': tools ? 'tool_calls' : 'stop'}], 'usage': {'prompt_tokens': 10, 'completion_tokens': 5,
      'completion_tokens_details': {'reasoning_tokens': 2}, 'total_tokens': 17}})}\n\ndata: [DONE]\n\n'),
  200, headers: {'content-type': 'text/event-stream; charset=utf-8'});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); sqfliteFfiInit();
  group("audit-client",_auditClient);
  group("vision",_vision);
}
void _vision() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final secure = SecureConfig.forTesting(const FlutterSecureStorage());
  late AppDatabase db;
  final sent = <Map>[], traces = <Map>[];
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'test-only'});
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    sent.clear();
    traces.clear();
    FirstChannelTrace.writer = (row) async { traces.add(row); };
  });
  tearDown(() async { FirstChannelTrace.writer = null; await db.closeForTesting(); });
  http.Response answer(String finish, Object data) => http.Response.bytes(utf8.encode(jsonEncode({
    'choices':[{'finish_reason':finish,'message':{'content': data is String ? data : jsonEncode(data)}}],
    'usage':{'prompt_tokens':500,'completion_tokens':finish=='length'?8192:45},
  })),200);
  VisionRoutingTransport route(http.Response Function() reply, {Future<bool> Function()? current}) =>
      VisionRoutingTransport(secure:secure,db:db,qq:false,route:ImageVisionRoute.first,current:current,
        clientFactory:()=>MockClient((r) async {
          sent.add(jsonDecode(r.body) as Map);
          expect(sent.last.keys.any((k)=>k.toString().startsWith('_')),false);
          return reply();
        }));
  Future<http.Response> ask(VisionRoutingTransport t, String task) async {
    try {
      return await t.post(Uri.parse(SecureConfig.defaultEndpoint),body:jsonEncode({
        '_vision_task':task,'_minute':1,'max_tokens':task=='videoMinute'?8192:2048,
        'messages':[{'role':'user','content':'PRIVATE_FRAME'}],
      }));
    } finally { t.close(); }
  }

  test('truncated minute retries once with identical pixels and safe numeric diagnostics', () async {
    final r=await ask(route(()=> sent.length==1 ? answer('length','{"summary":') :
        answer('stop',{'summary':'成功'})), 'videoMinute');
    expect(r.statusCode,200);
    expect(sent.map((e)=>e['max_tokens']),[8192,16384]);
    expect(sent.first['messages'],sent.last['messages']);
    expect(traces.first['outcome'],'incomplete');
    expect(traces.first['output_tokens'],8192);
    expect(traces.first['input_tokens'],500);
    expect(traces.first['vision_finish'],'length');
    expect(traces.first['minute'],1);
    expect(traces.last['max_tokens'],16384);
    expect(jsonEncode(traces),isNot(contains('PRIVATE_FRAME')));
    expect(jsonEncode(traces),isNot(contains('成功')));
  });
  test('no unbounded recursion on repeated truncation', () async {
    await expectLater(ask(route(()=>answer('length','{}')), 'videoMinute'), throwsA(isA<VisionIssue>()));
    expect(sent,hasLength(2));
  });
  test('no expansion on content filtering, even if JSON parses', () async {
    await expectLater(ask(route(()=>answer('content_filter',{'summary':'不采用'})), 'videoMinute'),
        throwsA(isA<VisionIssue>()));
    expect(sent,hasLength(1));
  });
  test('changed ownership blocks a second transmission after truncation', () async {
    var current=true;
    final t=route((){current=false;return answer('length','{}');},current:()async=>current);
    await expectLater(ask(t,'videoMinute'), throwsA(isA<GenerationSuspendedByRuntimeGateException>()));
    expect(sent,hasLength(1));
  });
  test('an HTTP rejection does not trigger JSON repair or expansion', () async {
    final result=await ask(route(()=>http.Response('rate',429)),'videoMinute');
    expect(result.statusCode,429);
    expect(sent,hasLength(1));
  });
  test('invalid camera and frame payloads never count as successful observations', () async {
    await expectLater(ask(route(()=>answer('stop',{'summary':'画面'})),'lensAsk'),
        throwsA(isA<VisionIssue>()));
    expect(traces.every((e)=>e['complete']==false),isTrue);
    expect(()=>VisionResult.check({'choices':[{'message':{'content':'{"summary":"ok"}'}}]},'videoReview'),
        throwsA(isA<VisionIssue>()));
    VisionResult.check({'choices':[{'message':{'content':'{"summary":"ok","reply":""}'}}]},'lensTravel');
  });
  test('chat text is kept apart from the scene and incomplete text is marked', () async {
    final t=route(()=>answer('stop',{'summary':'一张长图','visible_text':'纸'*2000+'末尾','text_complete':false}));
    final vision=RoutedVisionClient(secure:secure,db:db,clientFactory:t.clientFactory);
    final owner=vision.forAttachment(route:ImageVisionRoute.first,current:()async=>true,
        detailTiles:[Uint8List.fromList([1,2,3])], detailed:true);
    try {
      final out=await owner.observeBytes(apiKey:'',endpoint:SecureConfig.defaultEndpoint,model:'',
          imageBytes:Uint8List.fromList([1,2,3]),assessForAlbum:true);
      expect(sent.single['max_tokens'],8192);
      expect(out.summary,contains('末尾'));
      expect(out.summary,contains('未确认完整'));
      expect(out.albumSummary,'一张长图');
    } finally {owner.close();vision.close();t.close();}
  });
  test('a late matching quote survives a long minute note in both chat and tool lookup', () async {
    final records=VideoRecords(db);
    final now=DateTime.now();
    final h={'id':'one','at':now.millisecondsSinceEpoch,'title':'水果介绍','source':'local',
      'filename':'水果.mp4','seconds':120,'note':'','followup':true};
    await records.pending('',{...h,'phase':'running'});
    expect(await records.complete('',{...h,'reply':'水果介绍'},['片头','画'*3200],
        ['','[1:05 起] '+'字'*3800+'\n[1:55 起] 青柠汽水已售罄']),isTrue);
    for(final q in ['视频字幕青柠汽水','视频1:55的字幕是什么？']) {
      expect(await records.chatContext(q,now,handle:'one'),contains('青柠汽水已售罄'));
    }
    final original=(await records.segments('one')).last;
    expect(original,contains('字'*3800));
    var offset=0;
    final buffer=StringBuffer();
    for (var i=0;i<4;i++) {
      final page=await records.chatContext('追读',now,handle:'one',minute:1,charOffset:offset);
      final payload=jsonDecode(page.split('\n').last) as Map;
      buffer.write(payload['时段资料']);
      if(payload['complete_minute']==true) break;
      offset=payload['next_char_offset'] as int;
    }
    expect(buffer.toString(),original);
    expect(await records.chatContext('追读',now,handle:'one',minute:2),isEmpty);
  });
  test('only a long capture or an explicit request enables detailed reading', () async {
    expect(ChatImageTiles.wantsDetail(945,2048,''),true);
    expect(ChatImageTiles.wantsDetail(1080,1440,''),false);
    expect(ChatImageTiles.wantsDetail(1080,1440,'读一下文字'),true);
    final recorder=ui.PictureRecorder();
    final canvas=ui.Canvas(recorder);
    canvas.drawColor(const ui.Color(0xff123456),ui.BlendMode.src);
    final picture=recorder.endRecording();
    final image=await picture.toImage(450,2048);
    final bytes=await image.toByteData(format:ui.ImageByteFormat.png);
    image.dispose();
    picture.dispose();
    final tiles=await ChatImageTiles.render(bytes!.buffer.asUint8List(),450,2048);
    expect(tiles,hasLength(2));
    for (final tile in tiles) { expect(tile.take(4),[137,80,78,71]); }
  });
  test('JSON repair preserves budget and never submits unfinished fields', () async {
    await ask(route(()=>sent.length==1?answer('stop','{"summary":'):
        answer('stop',{'summary':'有效','reply':'看到啦'})),'lensAsk');
    expect(sent.map((m)=>m['max_tokens']),[2048,2048]);
    expect(traces.first['vision_failure'],'json');
    expect(traces.last['outcome'],'ok');
  });
  test('failed merge resumes without replaying a finished group', () async {
    final items=List.generate(12,(i)=>'$i'+'字'*1900);
    final cache=<String,String>{};
    var calls=0;
    Future<String> run() => VideoNotes.merge(items,cache, note:'关注对白',
        compress:(chunk) async {if (++calls==2) throw StateError('pause');return '合并$calls';},
        save:() async {},boundary:(){});
    await expectLater(run(),throwsStateError);
    expect(cache,hasLength(1));
    expect(await run(),contains('合并1'));
    expect(calls,3);
  });

  for (final n in [300,1800,3000]){
    test('audit-qq-$n',()async {
      final obs=QqVisionObservationData.encode({'summary':'街道','visible_text':'字'*n+'末行路名','uncertainty':'未读完','text_complete':false});
      final review=QqVisionReview()..record('key',obs);
      final cached=review.cached('key')!;
      final prompt=QqArchiveReader.bound(obs,1600);
      expect(QqVisionObservationData.decode(obs),isNotNull);
      print("AUD612 qq_n=$n cached_valid=${QqVisionObservationData.decode(cached)!=null} prompt_tail=${prompt.contains('末行路名')} uncertainty=${prompt.contains('未读完')}");
    });
  }
  test('audit-generic-dense', ()async {
    final replies=['结论通过','结论拒绝'];
    final output=<String>[];
    for (final verdict in replies){
      final t=route(()=>answer('stop',{'summary':'图文'*902+verdict}));
      final owner=RoutedVisionClient(secure:secure,db:db,route:ImageVisionRoute.first,clientFactory:t.clientFactory);
      try {
        final parsed=await owner.observeBytes(apiKey:'',endpoint:SecureConfig.defaultEndpoint,model:'',
            imageBytes:Uint8List.fromList([1,2,3]));
        output.add(parsed.summary);
      }finally{owner.close();t.close();}
    }
    print('AUD612 generic len=${output.first.length} identical=${output.first==output.last}');
  });
  test('audit-multi-order',()async{
    final now=DateTime.now();
    for (final names in [['z','a'],['b','c']]) {
      final id='pair-${names.first}';
      final items=[for (final (i,k) in names.indexed) MessageAttachment(
          id:k, messageId:id, kind:'image', originalPath:'$k.png',thumbnailPath:'$k.png',
          mimeType:'image/png',byteSize:4,width:10,height:10,source:'gallery',
          createdAt:now.add(Duration(milliseconds:i)),visionStatus:'completed',visionSummary:i==0?'red':'blue')];
      final user=ChatMessage(id:id,role:'user',createdAt:now,content:'图一是红色',attachments:items);
      await db.insertMessageWithAttachments(user,items);
      final data=(await ConversationSourceStore.captureMaterial(await db.database,id))!;
      final visible=(await db.messageById(id))!;
      print('AUD612 imageorder normal=${visible.attachments.map((a)=>a.visionSummary)} source=${data.message.attachments.map((a)=>a.visionSummary)} prompt_same=${data.message.promptContent==visible.promptContent}');
    }
  });

}

void _auditClient() {
  for(final caption in ['图片仅供阅读','不要保存这张图片','帮我保存这张图片','只保存第二张图片','两个失败后重试','识图时占用聊天']) {
  test(
    'AUD612 album and retry $caption',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'chat-vision-fallback-',
      );
      final paths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(directory.path);
      const bridge = MethodChannel('ai_companion/system');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        bridge,
        (call) async =>
            call.method == 'runtimeProcessEpoch' ? 'fixture-process' : null,
      );
      FlutterSecureStorage.setMockInitialValues({});
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      final secure = SecureConfig.forTesting(const FlutterSecureStorage());
      await secure.writeApiKey('first-fixture');
      await secure.writeEndpoint('http://first.invalid/chat');
      await secure.writeVisionApiKey('qwen-fixture');
      await secure.writeVisionEndpoint('http://qwen.invalid/vision');
      await secure.writeThirdChannel(
        const ThirdChannelConfig(
          enabled: false,
          baseUrl: 'http://gateway.invalid/v1',
          apiKey: 'third-fixture',
        ),
      );
      final client = DeepSeekClient(
        secureConfig: secure,
        thirdClientFactory: () => ThirdChannelClient(
          clientFactory: () =>
              MockClient((_) async => http.Response('{}', 503)),
        ),
        streamClientFactory: () =>
            MockClient((_) async => _stream('<emotion>正常</emotion>\n「看到照片了。」')),
        jsonClientFactory: () => MockClient(
          (_) async => http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {'content': '{}'},
                  'finish_reason': 'stop',
                },
              ],
            }),
            200,
          ),
        ),
      );
      final attempted = <String>[];
      final vision = RoutedVisionClient(
        secure: secure,
        db: db,
        clientFactory: () => MockClient((request) async {
          attempted.add(request.url.host);
          if(caption=='识图时占用聊天') {
            expect(await db.tryAcquireLocalLease('chat_turn_lease',holdFor:const Duration(seconds:30)), isTrue);
          }
          if (request.url.host == 'qwen.invalid')
            return http.Response('{}', 503);
          return http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {'content': '{"summary":"A test image.","visible_text":"","text_complete":true,"album":{"save":false}}'},
                },
              ],
            }),
            200,
          );
        }),
      );
      final file = await File(
        '${directory.path}/thumbnail.png',
      ).writeAsBytes(base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII='));
      final controller = ChatController(
        db: db,
        client: client,
        visionClient: vision,
        secureConfig: secure,
        attachmentStorage: _ImageFile(file),
        externalRecoveryOrchestrator: true,
      );
      try {
        await db.setSettingsAtomically({
          for (final key in [
            'tts_enabled',
            'auto_tts',
            'emotion_sound_enabled',
            'cedar_toy_enabled',
            'post_turn_queue_enabled',
            'daily_continuity_enabled',
            'memory_fading_enabled',
            'memory_consolidation_enabled',
            'relationship_continuity_enabled',
            'personality_learning_enabled',

          ])
            key: '0',
        });
        await db.setSetting('simulated_phone_enabled','1');
        final retry=caption=='两个失败后重试';
        final many=retry || caption=='只保存第二张图片';
        MessageAttachment picture(int n)=>MessageAttachment(
          visionStatus: many ? 'failed':'pending',
          id: 'image$n',
          messageId: 'user',
          kind: 'image',
          originalPath: 'original.png',
          thumbnailPath: 'thumbnail.png',
          mimeType: 'image/png',
          byteSize: 3,
          width: 8,
          height: 8,
          source: 'gallery',
          createdAt: DateTime.now().add(Duration(milliseconds: 10*n)),
        );
        final images=[picture(1),if(many) picture(2)];
        final user = ChatMessage(
          id: 'user',
          role: 'user',
          content: caption,
          createdAt: DateTime.now(),
          attachments: images,
          expectsReply: false,
        );

        await db.insertMessageWithAttachments(user,images,imageVisionRoute:ImageVisionRoute.first);
        await controller.retryImageVision(user).timeout(const Duration(seconds:20));
        final rows=await (await db.database).query('companion_album_candidates',columns:['source_id','lifecycle_state','ai_reason']);
        final read=await db.messageById('user');
        final states=read!.attachments.map((a)=>a.visionStatus).join('/');
        print('AUD612 scene=$caption calls=$attempted status=$states album=$rows');
        expect(attempted,isNotEmpty);
        if(caption=='帮我保存这张图片') expect(rows.single['lifecycle_state'],'saved');
        if(caption=='图片仅供阅读') expect(rows.single['lifecycle_state'],'rejected');
      } finally {
        controller.dispose();
        await db.closeForTesting();
        messenger.setMockMethodCallHandler(bridge, null);
        PathProviderPlatform.instance = paths;
        await directory.delete(recursive: true);
      }
    },
  );

  }

  for (final works in [true,false]) {
  test('audit-work-point-$works', () async {
    final dir=await Directory.systemTemp.createTemp();
    addTearDown(()=>dir.delete(recursive:true));
    const id='269254ed-86bc-4613-bffa-142a78ea5755';
    const png='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+i1JkAAAAASUVORK5CYII=';
    final state=jsonEncode({'key':'same','question':'Choose','position':'第 1 题','page':'/quiz',
      'controls':[{'id':0,'name':'A','kind':'button'}]});
    var asks=0, actions=0, images=0, closed=false;
    final messenger=TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(CommissionWorkspace.channel,(call) async {
      switch(call.method){
        case 'workPageOpen': case 'workPageRead': return state;
        case 'workPageAct':
          expect(call.arguments['id'],id);expect(call.arguments['point'],[0.25,0.75]);
          actions++;return 'ok';
        case 'workPageFrame':return png;
        case 'workQuizClose':closed=true;return null;
        default:throw StateError(call.method);
      }
    });
    addTearDown(()=>messenger.setMockMethodCallHandler(CommissionWorkspace.channel,null));
    final result=await WorkQuiz.run(uri:Uri.parse('https://example.org/quiz'),order:id,id:id,goal:'答题',
      workspace:CommissionWorkspace(directory:dir),cancel:GenerationCancellationToken(),answers:[],
      save:() async{},ask:(_) async{
        asks++;
        if (asks==1) return '{"look":true}';
        if (asks==2) return '{"point":[0.25,0.75]}';
        return '{"stop":"test done"}';
      },vision:(_) async{images++;if (!works) throw StateError('no image');return '一个按钮';},progress:(_){});

    print("AUD612 work success=$works calls=$images points=$actions closed=$closed finished=${result.isNotEmpty}");
    expect(images,1);
  });
  }
  test('audit-intent',() {
    for(final v in ['相册里那张海边照片发给我','相册里那张海边照片别发给我','不要发相册里那张海边照片','相册里上次发给我的海边照片真好看','联网找海边照片，不要发给我']) {
      final tools = AgentToolPlanner.routeLocally(v)?.calls.map((c)=>c.toolId);
      print('AUD612 prompt=$v tools=$tools');
    }
  });

}
