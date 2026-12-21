import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_runner.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/qq_context_evidence.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/platform/android_bridge.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_display_names.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_history_catalog.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_history_reader.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late Database sql;
  late QqStore store;
  late AgentToolRunner agent;
  final now = DateTime.now();
  final today = DateTime(now.year,now.month,now.day);
  final previous = DateTime(now.year,now.month,now.day-1,21);
  const owner='test.local', question='昨天松林客栈群里说了什么？';
  String cid(String group) => QqStore.conversationId(owner,'group',group);
  Future<int> put(String key,String text,DateTime when,{String group='pine'}) async {
    final ms=when.millisecondsSinceEpoch;
    return (await store.append(fence:await store.capture(),scope:owner,kind:'group',target:group,
      sender:'peer',owner:false,text:text,observedAt:ms,receivedAt:ms,platformId:key))!;
  }
  Future<AgentToolResult> call(String latest,String tool,Map<String,String> args) async =>
    (await agent.runPlan(AgentToolPlan(calls:[
      AgentToolCall(toolId:tool,arguments:args,reasonTag:'explicit_request')
    ]),latestUserText:latest)).single;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('ai_companion/system'),(_)async=>null);
    db=await AppDatabase.createForTesting(databaseFactoryFfi);
    await db.ensureStateLineageId();
    sql=await db.database;
    store=QqStore(db);
    agent=AgentToolRunner(db:db,android:AndroidBridge.instance);
    await put('one','昨日的白纸',previous);
    await put('two','今天的黄纸',today);
    await sql.transaction((tx)=>QqDisplayNames.write(tx,owner,group:'pine',name:'松林客栈'));
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('ai_companion/system'),null);
    await db.closeForTesting();
  });

  test('a withdrawn or quoted request cannot be restored by the planner',()async{
    for(final text in ['别查$question','看看昨天松林客栈群里说了什么，算了别查了',
        '昨天松林客栈群里说了什么，不用查记录','他说「$question」','不要调用任何工具，$question']){
      expect(QqHistoryCatalog.request(text),isFalse,reason:text);
      final context=await QqContextEvidence.read(sql,question,ownerText:text);
      expect(context.lookedUp,isFalse,reason:text);
      expect(context.text,isEmpty);
      for(final result in [await call(text,'qq_history.search',{'query':question}),
          await call(text,'qq_history.read',{'conversation_id':cid('pine')})]){
        expect(result.succeeded,isFalse,reason:text);
        expect(result.promptData,isNot(contains('白纸')));
      }
    }
    for(final text in ['【检查系统】查系统，算了别查了','这次不用检查','不要调用任何工具，也不要检查系统']){
      expect((await call(text,'system_self.read',{'scope':'facts'})).succeeded,isFalse,reason:text);
    }
  });

  test('withdrawal covers the same QQ label with a spoken suffix or case change',()async{
    await put('abc1','ABC私密消息',previous,group:'abc');
    await sql.transaction((tx)=>QqDisplayNames.write(tx,owner,group:'abc',name:'ABC'));
    for(final (group,text) in [
      ('pine','查松林客栈群，不要查“松林客栈”群'),
      ('pine','查“松林客栈”群，不要查松林客栈群'),
      ('abc','查ABC群，不要查abc群'),
    ]){
      expect(QqHistoryCatalog.ownerCue(text),isEmpty,reason:text);
      expect((await QqContextEvidence.read(sql,question,ownerText:text)).lookedUp,isFalse,reason:text);
      expect((await call(text,'qq_history.read',{'conversation_id':cid(group)})).succeeded,isFalse,reason:text);
    }
  });

  test('scoped exclusion preserves an allowed archive and its date, even on a forced read',()async{
    await put('bay1','蓝湾昨夜',previous,group:'bay');
    await put('bay2','蓝湾今天',today,group:'bay');
    await sql.transaction((tx)=>QqDisplayNames.write(tx,owner,group:'bay',name:'蓝湾'));
    for(final text in ['只查昨天蓝湾群，不要查松林客栈群','不要查松林客栈群，只查昨天蓝湾群']){
      final context=await QqContextEvidence.read(sql,question,ownerText:text);
      expect(context.text,contains('蓝湾昨夜'),reason:text);
      expect(context.text,isNot(contains('白纸')));
      expect(context.text,isNot(contains('蓝湾今天')));
      expect((await call(text,'qq_history.read',{'conversation_id':cid('bay')})).promptData,contains('蓝湾昨夜'));
      expect((await call(text,'qq_history.read',{'conversation_id':cid('pine')})).succeeded,isFalse);
      expect((await call(text,'qq_history.search',{'query':question})).promptData,isNot(contains('白纸')));
    }
  });

  test('unknown bare group never widens to another archive, even with a rewritten tool query',() async {
    const unknown='昨天蓝鲸群里说了什么？';
    final context=await QqContextEvidence.read(sql,unknown);
    expect(context.lookedUp,isTrue);
    expect(context.evidence,isNull);
    expect(context.text,contains('目录'));
    final search=await call(unknown,'qq_history.search',{'query':question});
    expect(search.promptData,isNot(contains('白纸')));
    expect(search.goalSatisfied,isFalse);
    final read=await call(unknown,'qq_history.read',{'conversation_id':cid('pine')});
    expect(read.succeeded,isFalse);
  });

  test('archive label outranks optional generic group suffix and group switch resets target',() async {
    final known = await QqHistoryCatalog(sql).list();
    for(final query in [question,'看看松林客栈群里的消息','昨晚在松林客栈群里聊了什么？',
        '刚才查蓝鲸群，改查松林客栈群里的记录']) {
      expect(QqHistoryCatalog.namedMatches(query, known).single['id'],cid('pine'),reason:query);
    }
    for(final query in ['昨天群里说了什么？','你昨天在群里聊了什么？','看看群里的消息','昨天在 QQ 群里聊了啥？']) {
      expect(QqHistoryCatalog.namedReference(query),isFalse,reason:query);
    }
    expect(QqHistoryCatalog.namedReference('群里有人提到「蓝鲸群」吗？'),isFalse);
    await put('three','后缀同名',previous,group:'other');
    await sql.transaction((tx)=>QqDisplayNames.write(tx,owner,group:'other',name:'松林客栈群'));
    expect(QqHistoryCatalog.namedMatches(question,await QqHistoryCatalog(sql).list()).single['id'],cid('other'));
  });

  test('automatic, search, tool rewrite, message cursor and reset respect the same calendar window',() async {
    final newer=await put('three','今日附加内容',today);
    await put('four','更早的橙纸',previous.subtract(const Duration(days:2)));
    final auto=await QqContextEvidence.read(sql,question);
    final rewritten=await call(question,'qq_history.search',{'query':'今天群里说了什么'});
    final page=await call(question,'qq_history.read',{'conversation_id':cid('pine')});
    for(final text in [auto.text,rewritten.promptData,page.promptData]) {
      expect(text,contains('昨日的白纸'));
      expect(text,isNot(contains('黄纸')));
      expect(text,isNot(contains('橙纸')));
      expect(text,isNot(contains('今日附加内容')));
    }
    final keyword=await QqHistoryReader(sql).search(question,keyword:'黄纸');
    expect(keyword.resolved,isFalse);
    expect(keyword.text,isNot(contains('黄纸')));
    final cursor=await call(question,'qq_history.read',{'conversation_id':cid('pine'),'message_seq':'$newer'});
    expect(cursor.promptData,isNot(contains('今日附加内容')));
    await db.setSetting('conversation_context_reset_at','${today.millisecondsSinceEpoch}');
    expect((await QqContextEvidence.read(sql,question)).evidence,isNull);
    expect((await QqHistoryReader(sql).search(question)).count,0);
  });

  test('switching groups uses the last requested date and period, and invalid dates never widen',() async {
    await put('three','昨天早上的草纸',DateTime(now.year,now.month,now.day-1,9));
    await put('four','错误群的白纸',previous,group:'other');
    await sql.transaction((tx)=>QqDisplayNames.write(tx,owner,group:'other',name:'海鸥群'));
    const changed='今天海鸥群里说了什么，改查昨晚松林客栈群里的消息';
    final answer=await QqContextEvidence.read(sql,changed);
    final searched=await call(changed,'qq_history.search',{'query':'群聊记录'});
    for(final text in [answer.text,searched.promptData]) {
      expect(text,contains('昨日的白纸'));
      expect(text,isNot(contains('错误群')));
      expect(text,isNot(contains('草纸')));
      expect(text,isNot(contains('黄纸')));
    }
    final invalid=await QqContextEvidence.read(sql,'松林客栈群里2026年2月30日聊了什么？');
    expect(invalid.evidence,isNull);
  });

  test('later quoted parent and cross-day note stay outside yesterday; continuation keeps original date',() async {
    final old=(await sql.query('qq_archive',where:"platform_id='one'")).single;
    final late=(await sql.query('qq_archive',where:"platform_id='two'")).single;
    await sql.update('qq_archive',{'role':'assistant'},where:"platform_id='two'");
    await sql.update('qq_archive',{'reply_to':'two'},where:"platform_id='one'");
    await sql.insert('qq_notes',{'id':'cross','conversation_id':cid('pine'),
      'range_start':previous.millisecondsSinceEpoch,'range_end':today.millisecondsSinceEpoch,
      'through_seq':late['seq'],'created_at':today.millisecondsSinceEpoch,
      'content':'跨日的蓝纸','sources':jsonEncode([old['seq'],late['seq']]),
      'source_stamp':jsonEncode([for(final r in [old,late]){'table':'qq_archive','id':r['id'],'version':r['version']}])});
    final answer=await QqContextEvidence.read(sql,question);
    expect(answer.text,contains('白纸'));
    expect(answer.text,isNot(contains('蓝纸')));
    expect(answer.text,isNot(contains('黄纸')));
    final user=ChatMessage(id:'user',role:'user',content:question,createdAt:today);
    final bot=ChatMessage(id:'bot',role:'assistant',content:'好',createdAt:today.add(const Duration(seconds:1)));
    await db.insertMessage(user);
    await db.insertMessage(bot);
    await answer.evidence!.consume(sql,bot.id,0,bot.createdAt.millisecondsSinceEpoch);
    final next=await QqContextEvidence.read(sql,'谁说的？',history:[bot,user]);
    expect(next.text,contains('白纸'));
    expect(next.text,isNot(contains('黄纸')));
    final read=await call('谁说的？','qq_history.read',{'conversation_id':cid('pine')});
    expect(read.promptData,contains('白纸'));
    expect(read.promptData,isNot(contains('黄纸')));
    final earlier=await call('再往前翻翻','qq_history.search',{'query':'今天群里说了什么'});
    expect(earlier.promptData,isNot(contains('白纸')));
    await put('other','别的群聊记录',previous,group:'other');
    final mismatch=await call('谁说的？','qq_history.read',{'conversation_id':cid('other')});
    expect(mismatch.succeeded,isFalse);
  });
}
