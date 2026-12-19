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

void main() {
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
}
