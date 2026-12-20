import 'package:ai_companion_localfirst/integrations/qq_private/qq_reply_tasks.dart';
import 'dart:convert';
import 'dart:io';
import 'package:qq_private_bridge/qq_private_bridge.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_failure.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/qq_archive_schema.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_store.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_reply_recovery.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_ingress_buffer.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();sqfliteFfiInit();
  late AppDatabase db;late QqStore store;late int now;
  final cid=QqStore.conversationId('fixture','group','g');
  setUp(() async {db=await AppDatabase.createForTesting(databaseFactoryFfi);store=QqStore(db);now=DateTime.now().millisecondsSinceEpoch;});
  tearDown(() async {await db.closeForTesting();});
  Future<QqBatch> batch(String id) async {
    final fence=await store.capture(conversationId:cid);
    final seq=(await store.append(fence:fence,scope:'fixture',kind:'group',target:'g',platformId:id,sender:'peer',text:'合成问题',observedAt:now,receivedAt:now,policy:'policy'))!;
    return (await store.claim(fence,cid,seq,now,policy:'policy'))!;
  }

  for(final mode in ['normal','mention','unknown','partial','archFail','consumed','sentBefore','fresh','changed','watch','restart']){
    test('AUD6 qsend delayed AT $mode',()async{
      final b=await batch('original'),fence=await store.capture(conversationId:cid),retry=QqReplyRecovery(store),tasks=QqReplyTasks(store);
      final at=now;
      var scheduled=false;
      if(mode=='sentBefore'){await store.mark(b,'sent');}
      else {
        if(mode=='consumed')await tasks.addressed(b);
        scheduled=await retry.markFailedAndDefer(b,now);
      }
      now+=1000;
      final later=mode=='fresh';
      final seq=mode=='normal'||mode=='changed'?null:await store.append(fence:fence,scope:'fixture',kind:'group',target:'g',platformId:later?'other':'original',sender:'peer',
        text:later?'新的消息':'合成问题',observedAt:later?now:at,receivedAt:now,mentioned:true,policy:'policy');
      final next=seq==null?null:await store.claim(fence,cid,seq,now,policy:'policy');
      var priorVisible=false;
      if(next!=null){
        final prior=await tasks.pending(next,now,'policy');
        priorVisible=prior!=null;
        if(mode=='consumed'&&prior!=null)await tasks.consume(next,prior,cancel:false);
        final state=switch(mode){
          'unknown'=>'send_uncertain','partial'=>'partially_sent','archFail'=>'sent_archive_failed','watch'=>'watching',_=>'sent'};
        if(state=='sent'||state=='partially_sent'){
          await tasks.plan(next,state=='sent'?1:2);
          store.received(next,1,platformId:'reply-sim1');
          await tasks.confirmed(next,1,'已经回了',false,'');
          await store.sentPart(next,1,'已经回了','',now);
        }
        await store.mark(next,state);
      }
      if(mode=='restart')await store.recover(fence);
      var polls=0,claims=0,original=false,atRead=false;
      for(var tick=0;tick<5;tick++){
        now=at+15000+5000*tick;
        final due=await retry.due(fence,now,{});
        if(due.contains(cid)){
          polls++;
          final active=await retry.claim(fence,cid,now,mode=='changed'?'changed':'policy');
          if(active!=null){
            claims++;original=active.id==b.id;atRead=await store.mentioned(active);
            await store.mark(active,'watching');
          }
        }
      }
      final all=await (await db.database).query('qq_archive',columns:['seq','role'],where:'conversation_id=?',whereArgs:[cid]);
      print('AUD6 qsend late=$mode deferred=$scheduled seqSame=${next?.through==b.through} prior=$priorVisible msgs=${all.length} polls=$polls claims=$claims original=$original direct=$atRead');
    });
  }
  test('AUD6 qsend queue same-id two targets',()async{
    final fence=await store.capture();
    final buffer=QqIngressBuffer();
    final events=<String>[];
    for(final g in ['A','B','A']){
      await buffer.hold({'id':'s','group_openid':g,'_trusted_event_type':'GROUP_AT_MESSAGE_CREATE'},true,fence,'policy',now);
      await store.append(fence:fence,scope:'fixture',kind:'group',target:g,platformId:'s',sender:'peer',text:'q',observedAt:now,receivedAt:now,policy:'policy');
    }
    await buffer.drain(fence,'policy',now,(e,_,_)async{events.add(e['group_openid'] as String);return true;});
    final a=await store.pending(QqStore.conversationId('fixture','group','A'));
    final b=await store.pending(QqStore.conversationId('fixture','group','B'));
    print('AUD6 qsend buffered=$events direct=${a.length}/${b.length}');
  });
  test('only a known unsent transport failure or temporary HTTP error is retryable',() {
    expect(QqFailure.retryable(QqApiException('network')),true);
    expect(QqFailure.retryable(QqApiException('http_429')),true);
    expect(QqFailure.retryable(QqApiException('network',uncertain:true)),false);
    expect(QqFailure.retryable(QqApiException('http_400')),false);
  });
  test('unsent technical failure retries without a new message after backoff',() async {
    final b=await batch('one'),retry=QqReplyRecovery(store);
    await store.mark(b,'failed');expect(await retry.defer(b,now),true);
    expect(await retry.claim(await store.capture(),cid,now,'policy'),isNull);
    now+=15000;
    final next=(await retry.claim(await store.capture(),cid,now,'policy'))!;
    expect(next.id,b.id);expect(next.rows.single['seq'],b.through);
    await store.mark(next,'failed');expect(await retry.defer(next,now),true);
    expect(await retry.claim(await store.capture(),cid,now+15000,'policy'),isNull);
    expect(await retry.claim(await store.capture(),cid,now+30000,'policy'),isNotNull);
  });
  for(final state in ['send_uncertain','partially_sent','sent_archive_failed','sent']) {
    test('$state is never automatically replayed',() async {
      final b=await batch(state),retry=QqReplyRecovery(store);
      await store.mark(b,state);expect(await retry.defer(b,now),false);
      expect(await retry.claim(await store.capture(),cid,now+60000,'policy'),isNull);
    });
  }
  test('backup orphan recovers only after unfreeze, and a sending orphan stays unknown',() async {
    final b=await batch('first'),retry=QqReplyRecovery(store);
    final token=await db.acquireTransferFreeze(purpose:'backup_export');
    await expectLater(retry.due(await store.capture(),now,{}),throwsA(anything));
    await db.releaseTransferFreeze(token);
    expect(await retry.due(await store.capture(),now,{}),contains(cid));
    final next=(await retry.claim(await store.capture(),cid,now,'policy'))!;
    await store.mark(next,'sending');
    expect(await retry.due(await store.capture(),now,{}),isEmpty);
    final row=(await (await db.database).query('qq_reply_tasks',where:'id=?',whereArgs:[b.id])).single;
    expect(row['stage'],'send_uncertain');
  });
  test('active owner, changed policy, newer topic, expiry and restored tasks cannot replay',() async {
    final b=await batch('first'),retry=QqReplyRecovery(store);
    expect(await retry.due(await store.capture(),now,{cid}),isEmpty);
    await store.mark(b,'failed');await retry.defer(b,now);now+=15000;
    expect(await retry.claim(await store.capture(),cid,now,'changed'),isNull);
    await batch('new-topic');
    expect(await retry.claim(await store.capture(),cid,now,'policy'),isNull);
    expect(await retry.claim(await store.capture(),cid,now+240000,'policy'),isNull);
    await QqArchiveSchema.restored(await db.database);
    expect(await retry.claim(await store.capture(),cid,now,'policy'),isNull);
  });
  test('known group failure and retry are claimed once across reconnects; watching stays final',() async {
    final b=await batch('real-message'),retry=QqReplyRecovery(store),fence=await store.capture();
    expect(await retry.markFailedAndDefer(b,now),true);
    expect(await retry.due(fence,now,{}),isEmpty);
    now+=15000;
    expect(await retry.due(fence,now,{}),{cid});
    final results=await Future.wait([retry.claim(fence,cid,now,'policy'),retry.claim(fence,cid,now,'policy')]);
    expect(results.whereType<QqBatch>(),hasLength(1));
    await store.mark(results.whereType<QqBatch>().single,'watching');
    expect(await retry.due(fence,now,{}),isEmpty);
    expect(await store.append(fence:fence,scope:'fixture',kind:'group',target:'g',platformId:'real-message',
      sender:'peer',text:'合成问题',observedAt:now-15000,receivedAt:now,policy:'policy'),isNull);
    expect(await store.pending(cid),isEmpty);
  });
  test('a subsequent permanent failure cannot reuse a consumed retry marker',() async {
    final b=await batch('permanent'),retry=QqReplyRecovery(store),fence=await store.capture();
    await retry.markFailedAndDefer(b,now);
    now+=15000;
    final next=(await retry.claim(fence,cid,now,'policy'))!;
    await store.mark(next,'failed');
    expect(await retry.due(fence,now,{}),isEmpty);
    expect(await retry.claim(fence,cid,now,'policy'),isNull);
  });
  test('platform replay preserves the original response deadline for claims and retries',() async {
    final fence=await store.capture();
    Future<int> replay(String id,int age) async=>(await store.append(fence:fence,scope:'fixture',kind:'group',target:'g',
      platformId:id,sender:'peer',text:'合成问题',observedAt:now-age,receivedAt:now,policy:'policy'))!;
    final old=await replay('too-old',240001);
    expect(await store.claim(fence,cid,old,now,policy:'policy'),isNull);
    final recent=await replay('almost-expired',235000);
    final b=(await store.claim(fence,cid,recent,now,policy:'policy'))!;
    final retry=QqReplyRecovery(store);
    expect(await retry.markFailedAndDefer(b,now),false);
    expect(await retry.claim(fence,cid,now+16000,'policy'),isNull);
  });
  test('malformed or inherited confirmation facts never allow an automatic retry',() async {
    final b=await batch('one'),sql=await db.database;
    await store.mark(b,'failed');
    for(final raw in ['broken',jsonEncode({'delivery':{'failure_confirmed_count':1}}),jsonEncode({'inherited_delivery':{'unknown':true}}),jsonEncode({'delivery':{'confirmed':[{'sequence':1}]}})]) {
      await sql.update('qq_reply_tasks',{'draft':raw},where:'id=?',whereArgs:[b.id]);
      expect(await QqReplyRecovery(store).defer(b,now),false);
    }
  });
  test('private backup inbox survives reopening and consumes only after acceptance',() async {
    final temp=await Directory.systemTemp.createTemp('qq-inbox-fixture-');
    try {
      final file=File('${temp.path}/inbox.json'),fence=await store.capture();
      await QqIngressBuffer(file).hold({'id':'one','content':'合成消息'},true,fence,'policy',now);
      final buffer=QqIngressBuffer(file);var calls=0;
      await buffer.drain(fence,'policy',now+1000,(e,g,at) async {calls++;expect(at,now);return false;});
      await buffer.drain(fence,'policy',now+2000,(e,g,at) async {calls++;return true;});
      await buffer.drain(fence,'policy',now+3000,(e,g,at) async {fail('duplicate');return true;});
      expect(calls,2);expect(jsonDecode(await file.readAsString()),isEmpty);
    } finally {await temp.delete(recursive:true);}
  });
  test('inbox drops changed policy, expired messages and a different state identity',() async {
    final buffer=QqIngressBuffer(),fence=await store.capture();
    Future<bool> no(Map<String,dynamic> e,bool g,int at) async {fail('stale event accepted');return true;}
    await buffer.hold({'id':'one'},true,fence,'old',now);
    await buffer.drain(fence,'new',now,no);
    await buffer.hold({'id':'two'},true,fence,'new',now);
    await buffer.drain(fence,'new',now+240001,no);
    await buffer.hold({'id':'three'},true,fence,'new',now);
    await db.setSetting('runtime_state_epoch_v1','different');
    await buffer.drain(await store.capture(),'new',now,no);
  });
}
