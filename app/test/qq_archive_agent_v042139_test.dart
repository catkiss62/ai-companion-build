import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_planner.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_registry.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_runner.dart';
import 'package:ai_companion_localfirst/core/agent/agent_progress_tracker.dart';
import 'package:ai_companion_localfirst/core/agent/agent_task_loop.dart';
import 'package:ai_companion_localfirst/core/agent/semantic_tool_route.dart';
import 'package:ai_companion_localfirst/core/ai/prompt_builder.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/qq_context_evidence.dart';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/memory/memory_brain.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
import 'package:ai_companion_localfirst/core/platform/android_bridge.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_archive_reader.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_history_catalog.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_history_reader.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_display_names.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_message_text.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_readonly_context.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_store.dart';

void main(){
  TestWidgetsFlutterBinding.ensureInitialized();sqfliteFfiInit();
  late AppDatabase db;late QqStore store;late AgentToolRunner runner;
  const scope='fixture-qq-scope',name='松林闲聊群';
  const question='你能看到松林闲聊群这个群吗？能看到刚才聊天的内容吗';
  String cid(String target)=>QqStore.conversationId(scope,'group',target);
  setUp(()async{
    FlutterSecureStorage.setMockInitialValues({});db=await AppDatabase.createForTesting(databaseFactoryFfi);store=QqStore(db);
    await db.ensureStateLineageId();
    for(final key in ['post_turn_queue_enabled','daily_continuity_enabled','memory_fading_enabled','memory_consolidation_enabled',
      'relationship_continuity_enabled','personality_learning_enabled','auto_memory']) {await db.setSetting(key,'0');}
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('ai_companion/system'),(_)async=>null);
    runner=AgentToolRunner(db:db,android:AndroidBridge.instance);
  });
  tearDown(()async{
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('ai_companion/system'),null);
    await db.closeForTesting();
  });
  Future<int> append(String id,String text,{String target='a',String kind='group',String source=scope,int images=0,int? at})async{
    final time=at??DateTime.now().subtract(const Duration(hours:3)).millisecondsSinceEpoch;
    return (await store.append(fence:await store.capture(),scope:source,kind:kind,target:target,platformId:id,
      sender:kind=='private'?'owner':'peer',owner:kind=='private',text:text,observedAt:time,receivedAt:time,images:images))!;
  }
  Future<void> seed({String target='a',String label=name,String text='今天约好种一盆铃兰'})async{
    await append('message-$target',text,target:target);
    await (await db.database).transaction((txn)=>QqDisplayNames.write(txn,scope,group:target,name:label));
  }
  Future<AgentToolResult> tool(String id,Map<String,String> args,{String latest=question})async=>
    (await runner.runPlan(AgentToolPlan(calls:[AgentToolCall(toolId:id,arguments:args,reasonTag:'explicit_request')]),latestUserText:latest)).single;
  Map metadata(String text)=>jsonDecode(text.split('\n').first) as Map;

  test('explicit named QQ request survives an incorrect room classifier',(){
    final plan=AgentToolPlanner.routeForTurn(question,const SemanticToolRoute(kind:'room',available:true,targetUncertain:true));
    expect(plan!.calls.single.toolId,'qq_history.search');
    final defs=AgentToolPlanner.nativeToolDefinitionsFor(question,semanticReadAuthoritative:true,semanticToolIds:{'room_history.search'});
    expect(defs.map((d)=>(d['function'] as Map)['name']),contains('qq_history_read'));
    expect(AgentToolRegistry.qqHistoryRead.autonomousAvailable,false);
  });
  test('ordinary chat, feature design and negated QQ requests do not force archive reads',(){
    for(final text in ['讲个笑话','QQ群今天挺安静','不要查QQ群记录','如何接入QQ群聊天记录这个功能']) {
      expect(QqHistoryCatalog.request(text),false,reason:text);
    }
    expect(AgentToolPlanner.nativeToolDefinitionsFor('讲个笑话'),isEmpty);
  });
  test('current semantic capability directory contains QQ names and a distinct QQ route',()async{
    await seed();final q=await SemanticToolQuestions.load(db);
    expect(q.questions['tool_route']!.options,contains('qq'));
    expect(jsonEncode(q.context),contains(name));
    expect(q.interpret({'tool_route':'qq','tool_scope':'single'}).toolIds,containsAll(['qq_history.search','qq_history.read']));
  });
  test('a group name mentioned in a private lookup stays a search term',()async{
    await seed(label:'松林闲聊群',text:'仅群内可见 松林闲聊群');
    await append('private','私聊提过松林闲聊群',kind:'private',target:'owner');
    await append('other','无关的私聊',kind:'private',target:'owner');
    final sql=await db.database;
    final found=await QqContextEvidence.read(sql,'QQ 私聊里有人提到松林闲聊群吗？');
    expect(found.text,contains('私聊提过松林闲聊群'));
    expect(found.text,isNot(contains('仅群内可见')));
    expect(found.text,isNot(contains('无关的私聊')));
    expect(found.evidence,isNotNull);
    final source=(await sql.query('qq_archive',where:"platform_id='private'")).single;
    final at=source['observed_at'] as int;
    await sql.insert('qq_notes',{'id':'before-reset','conversation_id':source['conversation_id'],
      'range_start':at-1,'range_end':at,'through_seq':source['seq'],'sources':jsonEncode([source['seq']]),
      'source_stamp':jsonEncode([{'table':'qq_archive','id':source['id'],'version':source['version']}]),
      'content':'混合笔记里的松林闲聊群','created_at':at});
    final reader=QqArchiveReader(sql);
    expect(await reader.privateContext('QQ 私聊',keyword:'松林闲聊群'),contains('混合笔记'));
    final fresh=await reader.privateContext('QQ 私聊',keyword:'松林闲聊群',resetAt:at);
    expect(fresh,isNot(contains('混合笔记')));
    expect(fresh,contains('私聊提过松林闲聊群'));
  });


  test('named QQ quotes do not own a preference or pending task',(){
    expect(QqContextEvidence.personalText('群友小李说“我喜欢橙子”，我自己喜欢梨'),'我自己喜欢梨');
    expect(QqContextEvidence.personalText('群友说“我喜欢橙子”，我对橙子过敏'),'我对橙子过敏');
    expect(QqContextEvidence.personalText('群里小李：我喜欢橙子'),isEmpty);
    expect(QqContextEvidence.personalText('群友小李说“明天提醒我交作业”'),isEmpty);
    expect(QqContextEvidence.personalText('群友小李说“作业交完了”，帮我明天提醒交报告'),'帮我明天提醒交报告');
    expect(QqContextEvidence.personalText('帮我明天提醒'),'帮我明天提醒');
  });

  test('an unquoted forwarded turn stays with its speaker across clauses',(){
    const personal=QqContextEvidence.personalText;
    for(final text in [
      '群友小李：我喜欢橙子，我更喜欢喝茶',
      '群友小李：\n我喜欢橙子。\n我更喜欢喝茶',
      '小李在群里说我喜欢橙子，我更喜欢喝茶',
      '群友说：我想出去玩；帮我明天提醒带伞',
      '群友说“我喜欢橙子，我喜欢喝茶',
    ]) {
      expect(personal(text),isEmpty,reason:text);
    }
    expect(personal('群友小李说“我喜欢橙子”，但我喜欢喝茶'),'我喜欢喝茶');
    expect(personal('群友小李说：\n“我喜欢橙子”\n我自己喜欢梨'),'我自己喜欢梨');
    expect(personal('我喜欢梨，群友小李：我喜欢橙子，我喜欢喝茶'),'我喜欢梨');
    expect(personal('群友小李：我喜欢橙子，我爱喝茶。而我本人喜欢梨，我更爱苹果'),
        '我本人喜欢梨。我更爱苹果');
  });

  test('natural search and directory-only follow-up stay on the receipted group',()async{
    final sql=await db.database;
    await seed(label:'松林客栈',text:'一起看紫色珊瑚');
    for(var i=0;i<13;i++) {await append('new-$i','无关晚到消息$i');}
    final natural=await QqContextEvidence.read(sql,'群里有人提到过紫色珊瑚吗');
    expect(natural.text,contains('一起看紫色珊瑚'));
    expect(natural.text,isNot(contains('无关晚到消息')));
    final at=DateTime.now();
    final u=ChatMessage(id:'q1',role:'user',content:'松林客栈有人提到过紫色珊瑚吗？',createdAt:at);
    final a=ChatMessage(id:'r1',role:'assistant',content:'提到过',createdAt:at.add(const Duration(seconds:1)));
    final hit=await QqContextEvidence.read(sql,u.content);
    expect(hit.text,contains('一起看紫色珊瑚'));
    await db.insertMessage(u);
    await db.insertMessage(a);
    await hit.evidence!.consume(sql,a.id,0,a.createdAt.millisecondsSinceEpoch);
    await append('other','另一群的紫色珊瑚',target:'b');
    final next=await QqContextEvidence.read(sql,'谁说的？',history:[a,u]);
    expect(next.text,contains('一起看紫色珊瑚'));
    expect(next.text,isNot(contains('另一群的紫色珊瑚')));
    expect((await QqContextEvidence.read(sql,'那天气呢',history:[a,u])).evidence,isNull);
  });

  test('history pages and old notes enforce reset on quoted parents and permit late receipts',()async{
    final sql=await db.database;
    final now=DateTime.now().millisecondsSinceEpoch;
    final ask=await append('incoming','当时你说什么',at:now);
    final reply=await append('receipt','回执独有信息',at:now+1);
    await sql.update('qq_archive',{'role':'assistant'},where:'seq=?',whereArgs:[reply]);
    await sql.update('qq_archive',{'reply_to':'receipt'},where:'seq=?',whereArgs:[ask]);
    final rows=await sql.query('qq_archive');
    final note={'valid':1,'conversation_id':cid('a'),'range_start':now,
      'source_stamp':jsonEncode([for(final row in rows)
        {'table':'qq_archive','id':row['id'],'version':row['version']}])};
    final reader=QqHistoryReader(sql);
    final archive=QqArchiveReader(sql);
    await db.setSetting('conversation_context_reset_at','$now');
    expect((await reader.read(cid('a'),messageSeq:ask)).text,contains('回执独有信息'));
    expect((await reader.read(cid('a'),beforeSeq:reply)).text,isNot(contains('回执独有信息')));
    expect(await archive.noteCurrent(note,resetAt:now),isTrue);
    expect(await archive.noteCurrent(note,resetAt:now,through:ask),isFalse);
    await sql.update('qq_archive',{'observed_at':now-1},where:'seq=?',whereArgs:[reply]);
    expect((await reader.read(cid('a'),messageSeq:ask)).text,isNot(contains('回执独有信息')));
    expect((await reader.read(cid('a'))).text,isNot(contains('回执独有信息')));
    expect(await archive.noteCurrent(note,resetAt:now),isFalse);
  });

  test('followups stay on the receipted topic and stop after withdrawal',()async{
    final sql=await db.database;
    final at=DateTime.now();
    final seq=await append('coral','第一群的紫色珊瑚');
    final history=<ChatMessage>[];
    Future<void> remember(int n,String question) async {
      final user=ChatMessage(id:'u$n',role:'user',content:question,createdAt:at.add(Duration(seconds:n*2)));
      final reply=ChatMessage(id:'a$n',role:'assistant',content:'第$n个回复',createdAt:user.createdAt.add(const Duration(seconds:1)));
      final q=await QqContextEvidence.read(sql,question,history:history);
      expect(q.text,contains('第一群的紫色珊瑚'));
      expect(q.text,isNot(contains('第二群的紫色珊瑚')));
      await db.insertMessage(user);
      await db.insertMessage(reply);
      await q.evidence!.consume(sql,reply.id,0,reply.createdAt.millisecondsSinceEpoch);
      history.insertAll(0,[reply,user]);
    }
    await remember(1,'群里紫色珊瑚');
    await append('other','第二群的紫色珊瑚',target:'b');
    await remember(2,'然后呢');
    await remember(3,'谁说的？');
    await sql.update('qq_archive',{'version':2},where:'seq=?',whereArgs:[seq]);
    expect((await QqContextEvidence.read(sql,'然后呢',history:history)).evidence,isNull);
  });

  test('production Agent lookup identifies the named group and returns genuine original evidence',()async{
    await seed();await seed(target:'b',label:'另一群',text:'OTHER_GROUP_SECRET');
    final result=await tool('qq_history.search',{'query':question});
    expect(result.succeeded,true);expect(result.resultCount,1);expect(result.goalSatisfied,true);
    expect(result.promptData,contains(name));expect(result.promptData,contains('铃兰'));
    expect(result.promptData,isNot(contains('OTHER_GROUP_SECRET')));expect(await result.qqEvidence!.matches(await db.database),true);
  });
  test('App and owner QQ resolve the same named archive older than the recent window',()async{
    await seed();await seed(target:'b',label:'另一群',text:'OTHER_GROUP_SECRET');
    final app=await MemoryBrain(db).buildContext(question);
    final qq=await QqReadOnlyContext(await db.database).build(question,qqScope:scope,media:true);
    for(final text in [app.qqContext,qq]) {
      expect(text,contains(name));expect(text,contains('铃兰'));expect(text,isNot(contains('OTHER_GROUP_SECRET')));
    }
  });
  test('same-name groups yield a directory and do not pretend to have read either original',()async{
    await seed(text:'FIRST_RAW_SECRET');await seed(target:'b',text:'SECOND_RAW_SECRET');
    final r=await tool('qq_history.search',{'query':question});
    expect(r.goalSatisfied,false);expect(r.resultCount,2);expect(r.promptData,isNot(contains('FIRST_RAW_SECRET')));
    expect(r.promptData,isNot(contains('SECOND_RAW_SECRET')));
    expect(AgentTaskLoopPolicy.verify([r]).state,AgentTaskVerificationState.partiallySupported);
  });
  test('an unknown named group is not substituted with the sole known group',()async{
    await seed();final r=await tool('qq_history.search',{'query':'你能看到不存在的海鸥这个群吗'},latest:'你能看到不存在的海鸥这个群吗');
    expect(r.goalSatisfied,false);expect(r.promptData,isNot(contains('铃兰')));
  });
  test('an explicit missing group cannot be rewritten to a different archive',()async{
    await seed(label:'鲸群',text:'无关群的原话');
    final sql=await db.database;
    for(final question in ['看看「蓝鲸群」的群消息','帮我查一下蓝鲸群的记录']) {
      final automatic=await QqContextEvidence.read(sql,question);
      expect(automatic.lookedUp,isTrue);
      expect(automatic.evidence,isNull);
      expect(automatic.text,contains('目录'));
      expect(automatic.text,isNot(contains('无关群的原话')));
      final direct=await QqHistoryReader(sql).search(question,keyword:'无关群');
      expect(direct.resolved,isFalse);
      expect(direct.text,isNot(contains('无关群的原话')));
      final rewritten=await tool('qq_history.search',{'query':'看看鲸群的记录'},latest:question);
      expect(rewritten.goalSatisfied,false);
      expect(rewritten.promptData,isNot(contains('无关群的原话')));
      final wrong=await tool('qq_history.read',{'conversation_id':cid('a')},latest:question);
      expect(wrong.succeeded,false);
    }
    await seed(target:'b',label:'蓝鲸群',text:'蓝鲸自己的发言');
    final selected=await QqContextEvidence.read(sql,'看看「蓝鲸群」的群消息');
    expect(selected.text,contains('蓝鲸自己的发言'));
    expect(selected.text,isNot(contains('无关群的原话')));
    final switched=await QqContextEvidence.read(sql,'刚才查的是蓝鲸群，改查「鲸群」的群消息');
    expect(switched.text,contains('无关群的原话'));
    expect(switched.text,isNot(contains('蓝鲸自己的发言')));
  });
  test('production read rejects a different group when the user specified a known name',()async{
    await seed();await seed(target:'b',label:'另一群',text:'WRONG_TARGET_SECRET');
    final r=await tool('qq_history.read',{'conversation_id':cid('b')});
    expect(r.succeeded,false);expect(r.promptData,isNot(contains('WRONG_TARGET_SECRET')));
  });
  test('a complete-history request is not satisfied while an earlier long-message cursor remains',(){
    const first=AgentToolResult(toolId:'qq_history.read',status:AgentToolStatus.succeeded,displayText:'局部',promptData:'局部',goalSatisfied:false,
      submittedArguments:{'qq_complete_requested':true,'qq_pending_reads':['c:message:2:100','c:before:2']});
    const older=AgentToolResult(toolId:'qq_history.read',status:AgentToolStatus.succeeded,displayText:'更早页',promptData:'更早页',goalSatisfied:true,
      submittedArguments:{'qq_complete_requested':true,'qq_resolved_reads':['c:before:2']});
    expect(AgentTaskLoopPolicy.verify([first,older]).state,AgentTaskVerificationState.partiallySupported);
    const tail=AgentToolResult(toolId:'qq_history.read',status:AgentToolStatus.succeeded,displayText:'尾部',promptData:'尾部',goalSatisfied:true,
      submittedArguments:{'qq_complete_requested':true,'qq_resolved_reads':['c:message:2:100']});
    expect(AgentTaskLoopPolicy.verify([first,older,tail]).state,AgentTaskVerificationState.supported);
  });
  test('owner projection remains namespace-scoped and private-only requests exclude groups',()async{
    await seed();await append('private','本人私聊资料',kind:'private',target:'owner');
    await append('foreign','FOREIGN_NAMESPACE_SECRET',source:'other-scope');
    final reader=QqHistoryReader(await db.database);
    final private=await reader.search('看看QQ私聊记录',scope:scope);
    expect(private.text,contains('本人私聊资料'));expect(private.text,isNot(contains('铃兰')));
    expect(private.text,isNot(contains('FOREIGN_NAMESPACE_SECRET')));
  });
  test('keyword lookup finds an old original across multiple group archives',()async{
    await seed(text:'很早说过紫色珊瑚');await seed(target:'b',label:'另一群',text:'其他话题');
    for(var n=0;n<25;n++) {await append('later$n','后来的普通聊天$n');}
    final r=await tool('qq_history.search',{'query':'看看群聊原文','keyword':'紫色珊瑚'},latest:'看看群聊里紫色珊瑚那句原文');
    expect(r.succeeded,true);expect(r.promptData,contains('很早说过紫色珊瑚'));expect(r.promptData,isNot(contains('其他话题')));
  });
  test('archive pages have stable sequence cursors without repeats',()async{
    for(var n=0;n<25;n++) {await append('p$n','短消息$n');}
    final reader=QqHistoryReader(await db.database);final first=await reader.read(cid('a'));
    expect(first.count,20);expect(first.more,true);
    final next=metadata(first.text)['next_before_seq'] as int;
    final second=await reader.read(cid('a'),beforeSeq:next);
    expect(second.count,5);expect(second.more,false);
    final a=first.evidence.stamps.map((s)=>s['id']).toSet();
    expect(second.evidence.stamps.any((s)=>a.contains(s['id'])),false);
  });
  test('long older records cannot push the newest message out of group or private projection',()async{
    final now=DateTime.now().millisecondsSinceEpoch;
    for(var n=0;n<3;n++) {await append('long$n','旧内容$n${List.filled(14000,'长').join()}',at:now+n);}
    await append('latest','LATEST_INPUT_SENTINEL',at:now+4);
    final reader=QqArchiveReader(await db.database);final stamps=<Map<String,Object?>>[];
    final group=await reader.groupContext(cid('a'),through:9999,stamp:stamps);
    final private=await reader.privateContext('群里刚刚说什么',scope:scope);
    for(final text in [group,private]) {expect(text,contains('LATEST_INPUT_SENTINEL'));expect(text.length,lessThanOrEqualTo(24000));}
    expect(stamps.where((s)=>s['table']=='qq_archive').length,lessThanOrEqualTo(4));
  });
  test('a long-message fragment can be continued using its real seq and character cursor',()async{
    final seq=await append('long','HEAD ${List.filled(14000,'长').join()} TAIL_SENTINEL');
    final sql=await db.database;final row=(await sql.query('qq_archive',where:'seq=?',whereArgs:[seq])).single;
    final first=jsonDecode(await QqArchiveReader(sql).render(row,maxChars:2000)) as Map;
    expect(first['partial_text'],true);expect(first['next_char_offset'],greaterThan(0));
    final tail=await QqHistoryReader(sql).read(cid('a'),messageSeq:seq,offset:first['next_char_offset'] as int);
    expect(tail.text,contains('TAIL_SENTINEL'));expect(tail.count,1);
  });
  test('summary cursor advances only over the contiguous messages actually supplied',()async{
    await db.setSetting('auto_memory','1');
    for(var n=0;n<20;n++) {await append('summary$n','消息$n${List.filled(14000,'长').join()}');}
    final claim=(await store.claimSummary(await store.capture(),cid('a'),idle:false))!;
    expect(claim.rows.length,lessThan(20));expect(claim.input.length,lessThanOrEqualTo(27500));
    final sql=await db.database;final c=(await sql.query('qq_conversations',where:'id=?',whereArgs:[cid('a')])).single;
    expect(c['summary_checked_seq'],claim.rows.last['seq']);
    final next=(await store.claimSummary(await store.capture(),cid('a'),idle:true))!;
    expect(next.rows.first['seq'],greaterThan(claim.rows.last['seq'] as int));
  });
  test('native QQ emoji projection is readable and does not rewrite canonical text',()async{
    final tag='<faceType=6,faceId="0",ext="${base64Encode(utf8.encode(jsonEncode({'text':'微笑'})))}">';
    final seq=await append('emoji','你好 $tag');final sql=await db.database;
    final row=(await sql.query('qq_archive',where:'seq=?',whereArgs:[seq])).single;
    expect(row['content'],contains('faceType'));expect(QqMessageText.project(row['content'] as String),contains('[QQ表情：微笑]'));
    final visible=await QqArchiveReader(sql).display(row,speaker:'群友');
    expect(visible,contains('微笑'));expect(visible,isNot(contains('ext=')));
    expect(QqMessageText.project('<faceType=6,faceId="0",ext="eyJ0ZXh0IjoiIn0=">'),contains('未提供含义'));
  });
  test('memory search counts QQ originals and does not cache their mutable provenance',()async{
    await seed();final r=await tool('memory.search',{'query':question});
    expect(r.resultCount,greaterThan(0));expect(r.promptData,contains('铃兰'));expect(r.qqEvidence,isNotNull);
    final tracker=AgentProgressTracker();const call=AgentToolCall(toolId:'memory.search',arguments:{'query':question},reasonTag:'fixture');
    tracker.rememberRead(call,'unchanged-main-memory',r);expect(tracker.cached(call,'unchanged-main-memory'),isNull);
    await store.forget(await store.capture(),cid('a'));expect(await r.qqEvidence!.matches(await db.database),false);
  });
  test('a cached empty memory query is invalidated by newly arrived QQ input',()async{
    const call=AgentToolCall(toolId:'memory.search',arguments:{'query':'群里刚才说什么'},reasonTag:'fixture');
    final before=await AgentProgressTracker.readState(db,call);await seed();
    expect(await AgentProgressTracker.readState(db,call),isNot(before));
  });
  test('final prompt merges independently queried QQ evidence even when automatic retrieval misses',()async{
    await seed();final r=await tool('qq_history.search',{'query':question});
    final built=await PromptBuilder(db).buildChatPrompt(latestUserText:'说说查到的结果',recent:const [],desire:DesireSnapshot(),thoughts:const [],agentToolResults:[r]);
    expect(jsonEncode(built.messages),contains('铃兰'));expect(built.qqEvidence,isNotNull);
    await store.forget(await store.capture(),cid('a'));expect(await built.qqEvidence!.matches(await db.database),false);
  });
  test('QQ reads appended after initial planning still reach the final transaction evidence',()async{
    await seed();
    final early=await PromptBuilder(db).buildChatPrompt(latestUserText:'说说查到的结果',recent:const [],desire:DesireSnapshot(),thoughts:const []);
    expect(early.qqEvidence,isNull);
    final late=await tool('qq_history.search',{'query':question});
    final winning=PromptBuilder.qqEvidenceFor(early,[late]);
    expect(winning,isNotNull);expect(await winning!.matches(await db.database),true);
    await store.forget(await store.capture(),cid('a'));expect(await winning.matches(await db.database),false);
  });
  test('deleted Agent QQ source rejects the winning commit without a phantom message',()async{
    await seed();final r=await tool('qq_history.search',{'query':question});
    final user=ChatMessage(id:'u',role:'user',content:question,createdAt:DateTime.now());
    final job=await db.createGenerationTurn(user:user,assistantMessageId:'a',model:'fixture',reasoningEffort:'high');
    final running=(await db.claimGenerationJob(job.id))!;
    await store.forget(await store.capture(),cid('a'));
    expect(await db.completeGenerationJobIfCurrent(jobId:job.id,runToken:running.runToken,
      assistant:ChatMessage(id:'a',role:'assistant',content:'旧资料',createdAt:DateTime.now()),qqEvidence:r.qqEvidence),false);
    expect(await db.messageById('a'),isNull);
  });
  test('successful QQ-backed App reply records external provenance rather than new growth',()async{
    await seed();final r=await tool('qq_history.search',{'query':question});
    final user=ChatMessage(id:'u',role:'user',content:question,createdAt:DateTime.now());
    final job=await db.createGenerationTurn(user:user,assistantMessageId:'a',model:'fixture',reasoningEffort:'high');
    final running=(await db.claimGenerationJob(job.id))!;
    expect(await db.completeGenerationJobIfCurrent(jobId:job.id,runToken:running.runToken,
      assistant:ChatMessage(id:'a',role:'assistant',content:'群友说了铃兰',createdAt:DateTime.now()),qqEvidence:r.qqEvidence),true);
    expect((await ConversationSourceStore.qualifyMessage(await db.database,'a'))!.mayGrow,false);
  });
  test('merging QQ reads from different state generations remains invalid',()async{
    await seed();final sql=await db.database;final a=await QqHistoryReader(sql).search(question);
    await db.setSetting('state_generation','99999');final b=await QqHistoryReader(sql).search(question);
    expect(await QqContextEvidence.merge([a.evidence,b.evidence])!.matches(sql),false);
  });
  test('a multi-page QQ receipt larger than the old field limit survives real backup restore',()async{
    for(var n=0;n<240;n++) {await append('receipt$n','原文$n');}
    final sql=await db.database;final rows=await sql.query('qq_archive');
    final evidence=await QqContextEvidence.capture(sql,[for(final r in rows){'table':'qq_archive','id':r['id'],'version':r['version']}]);
    final user=ChatMessage(id:'many-u',role:'user',content:'查阅完整原文',createdAt:DateTime.now());
    final job=await db.createGenerationTurn(user:user,assistantMessageId:'many-a',model:'fixture',reasoningEffort:'high');
    final running=(await db.claimGenerationJob(job.id))!;
    expect(await db.completeGenerationJobIfCurrent(jobId:job.id,runToken:running.runToken,
      assistant:ChatMessage(id:'many-a',role:'assistant',content:'已核对本机来源',createdAt:DateTime.now()),qqEvidence:evidence),true);
    final receipt=(await sql.query('qq_receipts')).single;
    expect((receipt['source_stamp'] as String).length,greaterThan(24000));
    final backup=await db.exportAll();await db.importAll(Map<String,dynamic>.from(backup));
    expect((await (await db.database).query('qq_receipts')).single['source_stamp'],receipt['source_stamp']);
  });
  test('real backup import preserves named App and private QQ reads while pausing live sends',()async{
    await seed();await db.setSetting('qq_master_enabled_v2','1');
    final before=await QqHistoryReader(await db.database).search(question);
    final snapshot=await db.exportAll();await db.importAll(Map<String,dynamic>.from(snapshot));
    expect(await db.getSetting('qq_master_enabled_v2'),'0');
    expect(await before.evidence.matches(await db.database),false);
    final after=await tool('qq_history.search',{'query':question});
    final app=await MemoryBrain(db).buildContext(question);
    final qq=await QqReadOnlyContext(await db.database).build(question,qqScope:scope,media:true);
    for(final text in [after.promptData,app.qqContext,qq]) {expect(text,contains(name));expect(text,contains('铃兰'));}
    expect((await store.pending(cid('a'))),isEmpty);
  });
}
