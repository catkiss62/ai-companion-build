import 'dart:convert';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/valley/valley_fishing.dart';
import 'package:ai_companion_localfirst/core/valley/valley_game_views.dart';
import 'package:ai_companion_localfirst/core/valley/valley_view_query.dart';
import 'package:ai_companion_localfirst/core/valley/valley_vision.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

import 'valley_fishing_test.dart' show Device, failure;
import 'r2996_valley_views_test.dart' show ViewDevice;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  String id()=>const Uuid().v4();
  Future<bool> yes() async=>true;
  late AppDatabase db;
  late Database storage;
  late ViewDevice device;
  late ValleyVision host;
  late ValleyVisionSession session;
  late List<FishingRow> episodes;
  late String replayGrant, digest;
  late int now;
  final sent=<String>[];
  final change=<String,Object?>{};
  final time=DateTime(2027,1,1,10);
  ChatMessage user(String text,{int offset=0})=>ChatMessage(id:'u$offset',role:'user',
      content:text,createdAt:time.add(Duration(minutes:offset)));

  FishingRow episode(String kind,List<String> phases) {
    final stamp={'day':2,'time':1800,'source':id(),'savedAt':now-100};
    return {...stamp,'event':id(),'kind':kind,'location':kind=='farm'?'农场':'矿区',
      'expiresAt':now+60000,
      'frames':[for(final p in phases){...stamp,'digest':digest,'phase':p,'generatedAt':now,
        if(p=='before') ...{'time':1600,'source':id(),'savedAt':now-200}}]};
  }
  Future<FishingRow?> fetch(String method,String? key) async {
    if (!method.startsWith('replay')) return device.fetch(method,key);
    final scope={...device.access,'version':5,'replayGrant':replayGrant};
    if (method=='replayList') return {...scope,'entries':jsonEncode(episodes)};
    final parts=key!.split('/');
    final item=episodes.singleWhere((e)=>e['event']==parts.first);
    final png=await device.fetch('savedView','map');
    if (method=='replayView') sent.add(key);
    return {...scope,'entry':jsonEncode(item),'index':int.parse(parts.last),
      'digest':digest,'width':2,'height':2,if(method=='replayView') 'png':png!['png'],...change};
  }
  setUp(() async {
    db=await AppDatabase.createForTesting(databaseFactoryFfi);
    storage=await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
        options:OpenDatabaseOptions(singleInstance:false));
    now=DateTime.now().millisecondsSinceEpoch;
    final d=Device();
    await d.bind();
    device=ViewDevice(d);
    device.access['savedAt']=now;
    digest=(await device.fetch('savedView','map'))!['digest'] as String;
    episodes=[episode('duel',['start','middle','end']),episode('watch',['middle']),
      episode('sign',[]),episode('farm',['before','after']),episode('home',['room'])];
    replayGrant=id();
    sent.clear();
    change.clear();
    host=ValleyVision(db,link:d.link,storage:storage,fetch:fetch,describe:device.describe);
    await host.enable(await host.access(),yes);
    session=await host.session(yes);
  });
  tearDown(() async {await storage.close();await db.closeForTesting();});

  test('R29.9.7 historical access needs fresh approval independent of current views',() async {
    await expectLater(session.replays(),failure('replay_off'));
    await session.enableReplay();
    expect((await session.replays()).episodes,hasLength(5));
    expect(sent,isEmpty);
    await host.disableReplay();
    expect(await session.current(inTransaction:true),isFalse);
    final next=await host.session(yes);
    await next.enableReplay();
    expect(await session.current(),isFalse);
    replayGrant=id();
    await expectLater(next.replays(),failure('replay_off'));
    expect(await next.current(),isTrue);
    await host.enable(await host.access(),yes);
    expect(await host.hasReplayConsent(),isFalse);
  });

  test('V15 three requested frames share the two remaining calls, re-entry does not rebill', () async {
    await session.enableReplay();
    episodes = [episodes.first];
    final q = ValleyViewQuery.forTurn(user('回看山谷战斗的画面'), [])!;
    Future<List<String>> run() {
      var remaining = 2;
      return q.replay(session, (m, t) async => const [
        DeepSeekToolCall(id:'pick', name:'valley_replay', arguments:'{"episode":1,"frames":[1,2,3]}'),
      ], 'one-turn', () => remaining-- > 0);
    }
    expect(await run(), hasLength(2));
    expect(q.decisionNote, contains('不足'));
    expect(sent, ["${episodes.single['event']}/0", "${episodes.single['event']}/1"]);
    final paid = device.requests;
    expect(paid, greaterThan(0));
    await run();
    expect(device.requests, paid);
    expect(sent.any((key) => key.endsWith('/2')), isFalse);
  });

  test('R29.9.7 only matching encounter and phase are sent, not the latest battle',() async {
    await session.enableReplay();
    final ask=user('回看山谷远观海龙时的画面');
    final query=ValleyViewQuery.forTurn(ask,[])!;
    final observations=await query.replay(session,(messages,tools)async{
      final m=jsonEncode(messages);
      expect(m,contains('没有交战'));
      expect(m,isNot(contains('与黑曜海龙交战')));
      expect(m,isNot(contains(replayGrant)));
      return const [DeepSeekToolCall(id:'a',name:'valley_replay',arguments:'{"episode":1,"frames":[1]}')];
    },'request',()=>true);
    expect(sent,['${episodes[1]['event']}/0']);
    expect(observations.single,contains('重绘'));
    expect(observations.single,contains('没有交战'));
    final context=ValleyViewQuery.attach('',session,ask,'a','确实看到了。');
    final answer=ChatMessage(id:'a',role:'assistant',content:'确实看到了。',
        createdAt:time.add(const Duration(seconds:3)),worldBookContextJson:context);
    final again=ValleyViewQuery.forTurn(user('再看看中段',offset:1),[ask,answer])!;
    expect(again.views,{'replay'});
    final frame = ValleyViewQuery.forTurn(user('再看看刚刚那帧画面',offset:1),[ask,answer])!;
    expect(frame.views,{'replay'});
    await host.disableReplay();
    final renewed=await host.session(yes);
    await renewed.enableReplay();
    await expectLater(again.replay(renewed,(m,t)async=>throw StateError('stale permission'),
        'renewed',()=>true),failure('missing_replay'));
    episodes.removeAt(1);
    final another=await host.session(yes);
    await expectLater(again.replay(another,(m,t)async=>throw StateError('wrong event'),
        'new',()=>true),failure('missing_replay'));
    expect(sent,hasLength(1));
  });

  test('R29.9.7 pre-recognition is text only, no spoiler, no image or planning',() async {
    await session.enableReplay();
    episodes=[episodes[2]];
    final q=ValleyViewQuery.forTurn(user('看看山谷矿区的回放'),[])!;
    final facts=await q.replay(session,(m,t)async=>throw StateError('unneeded'),'s',()=>true);
    expect(facts.single,contains('尚未辨认'));
    expect(facts.single,isNot(contains('龙')));
    expect(sent,isEmpty);
    expect(session.seen,isFalse);
  });

  test('R29.9.7 both farm states, repeated frame, user denial and tool boundaries',() async {
    for(final text in ['回看一下山谷日记','不回看山谷','回顾山谷的钓鱼战绩','别看山谷回放','山谷能回看战斗吗','看看山谷回放按钮','她说“回看山谷的战斗”','山谷回放怎么用']) {
      expect(ValleyViewQuery.forTurn(user(text),[],hinted:true),isNull,reason:text);
    }
    await session.enableReplay();
    final q=ValleyViewQuery.forTurn(user('看看山谷农田变化的回放'),[])!;
    for (final args in ['{"episode":2,"frames":[1]}','{"episode":1,"frames":[1,3]}',
        '{"episode":1,"frames":[1],"path":"no"}']) {
      await expectLater(q.replay(session,(m,t)async=>[
        DeepSeekToolCall(id:'a',name:'valley_replay',arguments:args)],'s',()=>true),failure('missing_replay'));
    }
    expect(sent,isEmpty);
    final result=await q.replay(session,(m,t)async=>const [
      DeepSeekToolCall(id:'a',name:'valley_replay',arguments:'{"episode":1,"frames":[1,2,2]}')],'s',()=>true);
    expect(result,hasLength(2));
    expect(result.first,contains('上次保存'));
    expect(result.last,contains('变化后'));
    // This fixture deliberately uses identical pixels for both frames.
    expect(device.requests,1);
    expect(result.last,contains('未重复'));
    expect(sent,['${episodes[3]['event']}/0','${episodes[3]['event']}/1']);
  });

  test('R29.9.7 catalogues and frames cannot be interchanged, corrupted or expired',() async {
    await session.enableReplay();
    final item=episodes.first;
    for (final bad in <FishingRow>[{'event':'../../a'},{'kind':'farm'},{'day':9},
        {'expiresAt':now-1},{'frames':[]},{'location':'bad\nlocation'}]) {
      episodes[0]={...item,...bad};
      await expectLater((await host.session(yes)).replays(),failure('invalid'));
    }
    episodes[0]=item;
    final book=await session.replays();
    change['entry']=jsonEncode(episodes[1]);
    await expectLater(book.look(book.episodes.first,1,requestId:'q',focus:''),failure('invalid'));
    change.clear();
    change['index']=1;
    await expectLater(book.look(book.episodes.first,1,requestId:'q',focus:''),failure('invalid'));
    change.clear();
    change['digest']='e'*64;
    await expectLater(book.look(book.episodes.first,1,requestId:'q',focus:''),failure('invalid'));
    expect(device.requests,0);
    change.clear();
    device.during=host.disableReplay;
    await expectLater(book.look(book.episodes.first,1,requestId:'q',focus:''),failure('changed'));
    expect(session.seen,isFalse);
  });

  test('R29.9.7 resident chooses multiple frames and stale tickets never authorize another event',() async {
    await session.enableReplay();
    final game=ValleyGameViews(session,'wake',1);
    await game.offerReplay();
    expect(game.prompt,contains('历史经历'));
    final tickets=game.tickets([{'id':'x','name':'see','arguments':{'mode':'replay','episode':1,'frames':[3,1]}}]);
    expect(tickets,hasLength(2));
    final next=ValleyGameViews(await host.session(yes),'wake',2);
    await next.offerReplay();
    final tool={'role':'tool','tool_call_id':'x','content':'{"ok":true}'};
    await next.observe(tickets,[tool],'req');
    expect(sent,['${episodes.first['event']}/2','${episodes.first['event']}/0']);
    expect(next.prompt,contains('重绘'));
    expect(next.prompt,isNot(contains(episodes.first['event'] as String)));
    episodes.removeAt(0);
    final older=ValleyGameViews(await host.session(yes),'wake',2);
    await older.offerReplay();
    await older.observe(tickets,[tool],'req2');
    expect(sent,hasLength(2));
  });
}
