import 'package:ai_companion_localfirst/core/phone/simulated_note_generator.dart';
import 'package:ai_companion_localfirst/core/phone/simulated_phone_policy.dart';
import 'package:ai_companion_localfirst/core/phone/phone_history_store.dart';
import 'package:ai_companion_localfirst/core/agent/semantic_tool_route.dart';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_planner.dart';
import 'package:ai_companion_localfirst/core/models/companion_album.dart';
import 'package:ai_companion_localfirst/core/phone/simulated_phone_reader.dart';
import 'package:ai_companion_localfirst/core/phone/simulated_phone_repository.dart';


class _NoteAudit4 implements SimulatedNoteGenerator {
  final seen=<String>[];
  @override
  Future<SimulatedNoteDraft?> generate({required SimulatedNoteMaterial material, required List<String> recentBodies}) async {
    seen.add(material.items.join());
    return SimulatedNoteDraft(title:'小小纪念',body:seen.length==1?'把今天看到的漂亮颜色留给以后的我，像珍藏一颗宝石。':'多走几步原来也很值，光是吹了会风就开心了很多。');
  }
}
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    await db.setSetting(SimulatedPhoneRepository.enabledKey, '1');
  });
  tearDown(() => db.closeForTesting());

  test('natural history questions use existing phone records with no fresh web request', () {
    for (final text in ['你看不到你的联网记录吗', '你最近搜过什么？', '你保存了哪些图？', '你最近写了什么？']) {
      final calls = AgentToolPlanner.routeLocally(text)!.calls;
      expect(calls, hasLength(1), reason: text);
      expect(calls.single.toolId, 'phone.search', reason: text);
      final names = AgentToolPlanner.nativeToolDefinitionsFor(text)
          .map((d) => (d['function'] as Map)['name']).toSet();
      expect(names, {'phone_search', 'phone_read'}, reason: text);
    }
    for (final text in ['今天抽到的塔罗牌有点怪', '我想和你聊聊日记这件事',
      '如果你搜过什么，能不能告诉我？', '不要查看你的购物车']) {
      expect(AgentToolPlanner.routeLocally(text), isNull, reason: text);
    }
  });

  test('explicit image sending retains priority when request also says take a look', () {
    final text = '把你相册里那张海边照片发给我看看';
    expect(AgentToolPlanner.routeLocally(text)!.calls.single.toolId, 'album.image_send');
    expect(AgentToolPlanner.nativeToolDefinitionsFor(text)
      .map((d) => (d['function'] as Map)['name']), contains('album_image_send'));
  });

  Future<void> entry(String key, String id, String kind, {String state = 'active'}) async {
    await db.setSetting(key, jsonEncode([SimulatedPhoneEntry(id: id, kind: kind,
      title: '真实标题$id', body: '保存的正文$id', localDay: '2026-10-14',
      createdAt: DateTime.now(), provenance: 'self_written', state: state,
      metadata: {'reversed': true, 'card_index': 9, 'closing': '原有牌面解读'}).toJson()]));
  }


  test('AUD4 phone daily tarot orientations', () {
    int matching=0, initialSameParity=0, finalSameParity=0;
    for(int i=0;i<365;i++){
      final d=SimulatedPhonePolicy.localDay(DateTime(2026,1,1+i,12));
      int pick(int salt,int size)=>SimulatedPhonePolicy.stableIndex(d,size,salt:salt);
      if(pick(509,2)==pick(701,2)) matching++;
      final self=pick(101,22);
      var user=pick(307,22);
      if(self%2==user%2) initialSameParity++;
      if(self==user) user=(user+1)%22;
      if(self%2==user%2) finalSameParity++;
    }
    print('AUD4 phone tarot sameOrientation=$matching indexParity=$initialSameParity afterCollision=$finalSameParity total=365');
  });
  test('AUD4 phone reads subject and date via fallback', () async {
    final reader=SimulatedPhoneReader(db);
    final stamp=DateTime(2026,12,20,13);
    Map<String,Object?> make(String kind, String title,int age, String state){
      final at=stamp.subtract(Duration(days:age));
      return SimulatedPhoneEntry(id:'$kind:$age:$state',kind:kind,title:title,body:'测试内容',localDay:SimulatedPhonePolicy.localDay(at),createdAt:at,provenance:'test',state:state).toJson();
    }
    await db.setSetting('simulated_phone_tarot_json',jsonEncode([make('tarot','隐者',0,'self'),make('tarot','星星',0,'user')]));
    await db.setSetting('simulated_phone_notes_json',jsonEncode([make('note','海边',0,'active'),make('note','看展',1,'active')]));
    for(final q in ['看看你昨天的随笔','看看你今天的随笔','看看你的随笔“看展”','看看你的随笔，看展那一篇','看看你今天给我抽到的塔罗牌','看看你的塔罗牌','看看我的塔罗牌','给我看看你自己今天的塔罗牌','请你看看你的随笔，算了，不用看了']){
      final plan=AgentToolPlanner.routeForTurn(q,const SemanticToolRoute());
      final call=plan==null||plan.calls.isEmpty ? null:plan.calls.first;
      final a=call?.arguments;
      final value=call?.toolId=='phone.read'&&a!=null ? await reader.read(section:a['section']??'all',query:a['query']??'',subject:a['subject']??'all',activity:a['activity']??'all'):null;
      print('AUD4 phone fallback=$q id=${call?.toolId} args=$a returned=${value?.title} target=${value?.facts["subject"]}');
    }
    final sql=await db.database;
    final archived=make('note','风车镇',90,'active');
    await db.setSettingsAtomically(PhoneHistoryStore.values(archived));
    final history=await PhoneHistoryStore.page(sql,day:archived['local_day'] as String);
    final exact=await reader.search('风车镇',section:'note');
    final byId=await reader.read(handle:'phone:note:${archived["id"]}');
    print('AUD4 phone projection archive=${history.length} search=${exact.length} byId=${byId?.title}');
    await entry('simulated_phone_cart_json','old','cart');
    final cart=await reader.search('',section:'cart');
    final generic=await reader.search('');
    await db.setSetting(SimulatedPhoneRepository.enabledKey, '0');
    final closed=await reader.search('',section:'cart');
    print('AUD4 phone cart enabled=${SimulatedPhoneRepository.cartGenerationEnabled} direct=${cart.length} generic=${generic.where((i)=>i.section=="cart").length} disabled=${closed.length}');
  });
  test('AUD4 phone album search visibility',()async{
    final sql=await db.database;
    final stamp=DateTime(2026,12,20,13).millisecondsSinceEpoch;
    for(final mode in ['saved','expired','private']){
      await sql.insert('companion_album_candidates',{'id':mode,'source_kind':'web','source_id':mode,'title':'海边$mode','vision_summary':'蓝色','lifecycle_state':mode=='expired'?'expired':'saved','nsfw':mode=='private'?1:0,'saved_at':stamp,'created_at':stamp,'updated_at':stamp,'unread':1});
    }
    final reader=SimulatedPhoneReader(db);
    final before=await db.companionAlbumUnreadCount();
    final visible=await reader.search('海边',section:'album');
    final denied=await reader.read(handle:'phone:album:private');
    final gone=await reader.read(handle:'phone:album:expired');
    final after=await db.companionAlbumUnreadCount();
    print('AUD4 phone album names=${visible.map((i)=>i.title).toList()} denied=${denied==null} gone=${gone==null} unread=$before/$after');
  });

  for(final mode in ['keep','removeFirst','repeatSecond']){
    test('AUD4 phone note source rebasing $mode',() async {
      final stamp=DateTime(2026,12,20,10);
      final sql=await db.database;
      final events=<Map<String,Object?>>[];
      for(final x in ['我和你聊画展','我和你去海边']){
        await db.addRelationshipEvent(kind:'milestone',summary:x);
        final row=(await sql.query('relationship_events',where:'summary=?',whereArgs:[x])).single;
        final instant=stamp.subtract(Duration(hours:13-events.length)).millisecondsSinceEpoch;
        await sql.update('relationship_events',{'created_at':instant},where:'id=?',whereArgs:[row['id']]);
        events.add({'id':row['id'],'label':'共同经历','summary':x,'created_at':instant});
      }
      await db.upsertDailyContinuityIfBrainOwned(localDay:'2026-12-19',
        windowStart:DateTime(2026,12,19),windowEnd:DateTime(2026,12,20),
        finalizedAt:DateTime(2026,12,20),sharedMomentsJson:jsonEncode(events),
        carriedThreadsJson:'[]',caresJson:'[]',awarenessJson:'[]',messageCount:4,relationshipEventCount:2,
        quietDay:false,sourceFingerprint:'note4');
      final g=_NoteAudit4();
      final repo=SimulatedPhoneRepository(db,noteGenerator:g,
        noteIndexPicker:(length)=>mode=='repeatSecond'&&length>1?1:0);
      Future<void> tick(DateTime current) async{
        await db.setSettingsAtomically({for(final key in ['simulated_phone_diary_attempt_at','simulated_phone_mood_reflection_attempt_at','simulated_phone_tarot_reflection_attempt_at']) key:current.millisecondsSinceEpoch.toString()});
        await repo.refreshIfDue(now:current);
      }
      await tick(stamp);
      if(mode!='keep')await sql.update('relationship_events',{'summary':'已更正为其他事情'},where:'id=?',whereArgs:[events.first['id']]);
      final active=(await db.latestDailyContinuity()).first.sharedMoments.map((v)=>v.summary).toList();
      await tick(stamp.add(const Duration(hours:3)));
      final notes=(await repo.readOnlySnapshot()).notes;
      print('AUD4 phone note mode=$mode active=$active selected=${g.seen} count=${notes.length}');
    });
  }
  test('read adapter retrieves writing and tarot targets without mutating or drawing', () async {
    await entry('simulated_phone_diary_json', 'diary', 'diary');
    await entry('simulated_phone_notes_json', 'note', 'note');
    final now = DateTime.now();
    await db.setSetting('simulated_phone_tarot_json', jsonEncode([
      for (final subject in ['self', 'user']) SimulatedPhoneEntry(id: subject,
        kind: 'tarot', title: subject == 'self' ? '隐者' : '星星', body: '实际保存牌意',
        localDay: '2026-10-14', createdAt: now, provenance: 'daily_tarot', state: subject,
        metadata: {'reversed': subject == 'self', 'card_index': 9, 'closing': '已有解读'}).toJson(),
    ]));
    final before = await db.getSetting('simulated_phone_tarot_json');
    final reader = SimulatedPhoneReader(db);
    expect((await reader.search('', activity: 'writing')).map((i) => i.section).toSet(), {'diary', 'note'});
    final self = (await reader.search('', section: 'tarot', subject: 'self')).single;
    final user = (await reader.read(section: 'tarot', subject: 'user'))!;
    expect(self.title, '隐者');
    expect(self.facts['reversed'], true);
    expect(user.title, '星星');
    expect(user.facts['reversed'], false);
    expect(user.facts['new_draw_performed'], false);
    expect(user.body, contains('已有解读'));
    expect(await db.getSetting('simulated_phone_tarot_json'), before);
  });

  test('exact title wins over a newer partial hit while browsing stays chronological', () async {
    final now=DateTime.now();
    await db.setSetting('simulated_phone_diary_json',jsonEncode([
      for(final row in [('old','海边日落','看落日',now.subtract(const Duration(days:1))),
                        ('new','下班路上','路过海边',now)])
        SimulatedPhoneEntry(id:row.$1,kind:'diary',title:row.$2,body:row.$3,localDay:'2026-12-02',
          createdAt:row.$4,provenance:'self_written',state:'active').toJson()
    ]));
    final reader=SimulatedPhoneReader(db);
    expect((await reader.search('海边日落',section:'diary')).first.title,'海边日落');
    expect((await reader.search('',section:'diary')).first.title,'下班路上');
  });
  test('fictional cart is explicit only and never a purchased capability', () async {
    await entry('simulated_phone_cart_json', 'cart', 'cart');
    final reader = SimulatedPhoneReader(db);
    expect(await reader.search(''), isEmpty);
    final cart = (await reader.search('', section: 'cart')).single;
    expect(cart.facts['fictional'], true);
    expect(cart.facts['purchased'], false);
    expect(cart.facts['real_item_or_capability'], false);
    expect((await reader.read(handle: cart.handle))!.handle, cart.handle);
  });

  test('database browser projection preserves autonomous and delegated origins', () async {
    final sql = await db.database;
    final at = DateTime.now().millisecondsSinceEpoch;
    await sql.insert('autonomous_action_runs', {'id': 'run', 'dedupe_key': 'run',
      'tool_kind': 'public_web', 'intent_action': 'search', 'drive_key': 'curiosity',
      'intent_score': .8, 'reason_source': 'curiosity', 'status': 'succeeded',
      'gate_reason': 'allowed', 'outcome_kind': 'candidate_stored',
      'requested_at': at, 'state_generation': 0, 'device_id': 'test'});
    for (final origin in ['autonomous', 'user_turn']) {
      await sql.insert('companion_browser_visits', {'id': origin, 'title': '过去的网页',
        'summary': '保存的摘要', 'url': 'https://example.com/page', 'source_domain': 'example.com',
        'provider': 'fixture', 'discovered_at': at, 'created_at': at,
        'action_run_id': 'run', 'origin': origin, 'search_query': '实际搜索词', 'read_state': 'verified'});
    }
    final rows = await SimulatedPhoneReader(db).search('', section: 'browser');
    expect(rows.map((r) => r.facts['origin']).toSet(), {'autonomous', 'user_turn'});
    for (final row in rows) {
      expect(row.facts['self_search_evidence'], true);
      expect(row.facts['new_search_performed'], false);
      expect(row.body, contains('实际搜索词'));
    }
    expect(CompanionBrowserVisit.fromDb({'id': 'legacy'}).origin, 'unknown');
  });
}
