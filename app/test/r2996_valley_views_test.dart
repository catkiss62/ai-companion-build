import 'dart:convert';
import 'dart:typed_data';

import 'package:ai_companion_localfirst/core/agent/game_record_query.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/valley/valley_fishing.dart';
import 'package:ai_companion_localfirst/core/valley/valley_game_views.dart';
import 'package:ai_companion_localfirst/core/valley/valley_view_query.dart';
import 'package:ai_companion_localfirst/core/valley/valley_vision.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'valley_fishing_test.dart' show Device, original, failure;

final _png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQdN3zH4QZYAwARpQIhVEtXzQAAAAASUVORK5CYII=');
const _grant = 'd1234567-1234-1234-1234-123456789abc';
const _other = 'e1234567-1234-1234-1234-123456789abc';
Future<bool> _yes() async => true;

class ViewDevice {
  ViewDevice(this.d);
  final Device d;
  final access = <String,Object?>{
    for (final k in ['gameVersion','saveId','branch','revision','residentId','day','time','savedAt']) k:original[k],
    'version':4,'status':'ok','grant':_grant,
  };
  final stamps = <String,Object?>{};
  final events = <String>[];
  final descriptions = <String>[];
  Future<void> Function()? during;
  bool fallback = false;
  String? missing;
  int requests = 0;
  Future<FishingRow?> fetch(String method, String? view) async {
    events.add('$method:$view');
    if (method=='savedViewAccess') return {...access};
    if (view==missing) return {'version':4,'status':'empty'};
    final actual = view=='scene' && fallback ? 'map':view;
    return {
      ...access,'requested':view,'view':actual,'location':'农场','width':2,'height':2,
      'generatedAt':original['savedAt'],'digest':sha256.convert(_png).toString(),
      'appearance':actual=='self' ? 'a'*64:'',
      'kind':actual=='self' ? 'outfit':actual=='scene'?'scene':'layout',
      if (method=='savedView') 'png':Uint8List.fromList(_png),
      ...stamps,
    };
  }

  Future<String?> describe({required Uint8List png,required String question,required String evidence,
      required ViewCheck current,required String requestId}) async {
    expect(await current(), isTrue);
    expect(requestId,hasLength(64));
    expect(evidence,isNot(contains(_grant)));
    expect(evidence,isNot(contains(original['residentId'])));
    requests++;
    descriptions.add(evidence);
    await during?.call();
    return '左上有一片蓝色';
  }

  ValleyVision host(AppDatabase db, Database storage) =>
      ValleyVision(db, link:d.link, storage:storage, fetch:fetch, describe:describe);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final time = DateTime(2027,1,1,8);
  ChatMessage line(String text,{int offset=0}) => ChatMessage(id:'q$offset',role:'user',
      content:text,createdAt:time.add(Duration(minutes:offset)));
  ValleyViewQuery? parse(String text) => ValleyViewQuery.forTurn(line(text),[],hinted:true);

  test('direct and mixed requests distinguish all three actual views without reading extra archives',() async {
    const mixed='拉拉米山谷开始了，看看2D、3D场景和自己的形象，顺便看看你刚才钓鱼钓出了什么';
    final q = parse(mixed)!;
    expect(await q.choose((m,t)=>throw StateError('unexpected planning')),{'map','scene','self'});
    expect(GameRecordQuery.parse(mixed)!.valleyCast,isTrue);
    expect(parse('去看看山谷农场的布局')!.views,{'map'});
    expect(parse('看看小鲸鱼山谷的3D风景')!.views,{'scene'});
    expect(parse('你在山谷穿什么呀')!.views,{'self'});
    expect(parse('看看山谷俯视图，不要看3D')!.views,{'map'});
    expect(GameRecordQuery.viewOnly('山谷里的本人形象').allows(GameSource.valley),isFalse);
    final ambiguous=parse('拉拉米山谷长什么样子？')!;
    expect(ambiguous.views,isEmpty);
    expect(await ambiguous.choose((m,t) async=>const [
      DeepSeekToolCall(id:'one',name:'valley_saved_view',arguments:'{"view":"scene"}'),
      DeepSeekToolCall(id:'two',name:'valley_saved_view',arguments:'{"view":"self","path":"no"}'),
    ]),{'scene'});
  });

  test('hints never override capability questions, UI, denial, quotation or unrelated photos',(){
    for(final input in ['山谷能看3D吗？','你能看山谷的2D图吗？','山谷能看到2D、3D和形象吗？','山谷的3D画面里有聊天气泡吗？',
        '山谷的3D聊天气泡能看到吗？看看日记','不要看山谷的3D画面','不许查山谷的2D',
        '只查拉拉米山谷的战绩','看看山谷日程','看看山谷的最近一竿','看看山谷的按钮',
        '她说“看看拉拉米山谷3D”','看看QQ里那张山谷的图片','这身怎么样','换个视角呢','今天吃啥？']) {
      expect(parse(input),isNull,reason:input);
    }
  });

  late AppDatabase db;
  late Database storage;
  late Device d;
  late ViewDevice v;
  late ValleyVision host;
  setUp(() async {
    db=await AppDatabase.createForTesting(databaseFactoryFfi);
    storage=await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
        options:OpenDatabaseOptions(singleInstance:false));
    d=Device();
    await d.bind();
    v=ViewDevice(d);
    host=v.host(db,storage);
  });
  tearDown(() async {await storage.close(); await db.closeForTesting();});
  Future<ValleyVisionSession> allow() async {
    await host.enable(await host.access(),_yes);
    return host.session(_yes);
  }

  test('two independent grants, cold fixed views, same image over a fresh request, no game mutation',() async {
    final before=d.reads;
    await expectLater(host.session(_yes),failure('vision_off'));
    expect(v.events,isEmpty);
    final session=await allow();
    expect(await session.look('map',requestId:'first',focus:'田地'),contains('俯视布局示意'));
    expect(await session.look('map',requestId:'first',focus:'田地'),contains('未重复'));
    expect(v.requests,1);
    final second=await v.host(db,storage).session(_yes);
    await second.look('map',requestId:'second',focus:'田地');
    expect(v.requests,2);
    expect(await host.lastStage(),'已识别');
    expect(d.reads,before);
    expect(d.factReads,isEmpty);
    expect(v.events.every((e)=>e.startsWith('savedView')),isTrue);
    expect(d.row,original);
    await host.disable();
    expect(await session.current(),isFalse);
    expect(await host.lastStage(),isNull);
    await allow();
    expect(await session.current(),isFalse);
    v.access['grant']=_other;
    expect(await host.enabled(),isFalse);
  });

  test('late callback after swap, rollback, revision change or disconnect never becomes evidence',() async {
    for (final k in ['saveId','branch','revision','residentId','grant']) {
      final old=v.access[k];
      final session=await allow();
      v.during=() async {v.access[k]=_other;};
      await expectLater(session.look('map',requestId:k,focus:'农场'),failure('changed'));
      v.access[k]=old;
      expect(session.seen,isFalse);
    }
    final session=await allow();
    v.during=host.disable;
    await expectLater(session.look('self',requestId:'last',focus:'穿搭'),failure('changed'));
    expect(session.seen,isFalse);
    final live=await allow();
    await d.link.disconnect();
    await d.bind();
    expect(await live.current(inTransaction:true),isFalse);
  });

  test('actual fallback, 3D scenery and saved outfit card stay distinct and invalidate stale appearance',() async {
    final session=await allow();
    v.fallback=true;
    final intro=await session.look('scene',requestId:'1',focus:'风景');
    expect(intro,contains('实际是俯视图'));
    expect(session.lastSeenView,'map');
    v.fallback=false;
    expect(await session.current(),isFalse);
    final outdoor=await host.session(_yes);
    expect(await outdoor.look('scene',requestId:'2',focus:'风景'),contains('不能证明当时天气'));
    final mirror=await host.session(_yes);
    expect(await mirror.look('self',requestId:'3',focus:'穿搭'),contains('穿搭示意卡'));
    v.stamps['appearance']='b'*64;
    expect(await mirror.current(),isFalse);
    v.stamps.clear();
    v.stamps['kind']='portrait';
    expect(await mirror.current(inTransaction:true),isFalse);
  });

  test('malformed, missing and oversized images never reach the model',() async {
    final session=await allow();
    v.missing='scene';
    await expectLater(session.look('scene',requestId:'bad',focus:'场景'),failure('missing_view'));
    for (final bad in <FishingRow>[
        {'width':4096},{'height':0},{'digest':'f'*64},{'view':'self'},{'kind':'scene'},
        {'png':Uint8List(716801)},{'png':Uint8List(3)},{'location':'a\nb'},
        {'requested':'other'},{'appearance':'a'*64}]) {
      v.stamps..clear()..addAll(bad);
      await expectLater(session.look('map',requestId:'bad',focus:'地图'),failure('invalid'));
    }
    expect(v.requests,0);
  });

  test('follow-up requires a verified adjacent pair, binding and matching permission',() async {
    final s=await allow();
    await s.look('map',requestId:'1',focus:'布局');
    final u=line('看看拉拉米山谷里田地的2D图');
    final ctx=ValleyViewQuery.attach('',s,u,'answer','刚看了布局。');
    final a=ChatMessage(id:'answer',role:'assistant',content:'刚看了布局。',
        createdAt:time.add(const Duration(seconds:3)),worldBookContextJson:ctx);
    final history=[u,a];
    final q=ValleyViewQuery.forTurn(line('这身怎么样',offset:1),history)!;
    expect(q.views,{'self'});
    expect(q.permits(s),isTrue);
    expect(q.stillAdjacent([line('另一个问题'),a]),isFalse);
    expect(ValleyViewQuery.forTurn(line('换个视角呢',offset:2),history)!.views,{'scene'});
    await s.look('scene',requestId:'2',focus:'场景');
    final change=ValleyViewQuery.attach('',s,u,'answer','刚看了场景。');
    final scene=ChatMessage(id:'answer',role:'assistant',content:'刚看了场景。',
        createdAt:time.add(const Duration(seconds:3)),worldBookContextJson:change);
    expect(ValleyViewQuery.forTurn(line('换个角度呢',offset:2),[u,scene])!.views,{'map'});
    expect(ValleyViewQuery.forTurn(line('看看3D',offset:30),history),isNull);
    expect(q.permits(await allow()),isFalse);
    expect(ctx,isNot(contains('左上')));
    expect(ctx,isNot(contains(original['residentId'])));
  });

  test('resident only sees the next same-wake requested view after a successful tool call',() async {
    final s=await allow();
    final action=ValleyGameViews(s,'wake',1);
    final tickets=action.tickets([
      {'id':'picture','name':'see','arguments':{'mode':'3d'}},
      {'id':'try','name':'wardrobe','arguments':{'action':'preview'}},
    ]);
    expect(tickets,hasLength(1));
    const success=[{'role':'tool','tool_call_id':'picture','content':'{"ok":true}'}];
    await ValleyGameViews(s,'other',2).observe(tickets,success,'other');
    await ValleyGameViews(s,'wake',3).observe(tickets,success,'late');
    final next=ValleyGameViews(s,'wake',2);
    await next.observe(tickets,[{'role':'tool','tool_call_id':'picture','content':'{"ok":false}'}],'failed');
    expect(v.requests,0);
    await next.observe(tickets,success,'decision');
    expect(v.requests,1);
    expect(next.prompt,contains('左上有一片蓝色'));
    expect(jsonEncode(tickets),isNot(contains('左上')));
  });
}
