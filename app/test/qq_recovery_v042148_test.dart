import 'dart:io';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_illustration.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_reply_recovery.dart';
import 'package:ai_companion_localfirst/core/illustration/illustration_client.dart';
import 'package:ai_companion_localfirst/core/storage/message_attachment_storage.dart';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/qq_archive_schema.dart';
import 'package:ai_companion_localfirst/core/qq/qq_message_material.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_archive_reader.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_reply_tasks.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_store.dart';

class _Files extends PathProviderPlatform {
  _Files(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getTemporaryPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();sqfliteFfiInit();
  late AppDatabase db;late QqStore store;
  const scope='recovery-fixture';final cid=QqStore.conversationId(scope,'group','g');
  var now=DateTime(2026,10,28,12).millisecondsSinceEpoch;
  setUp(() async {db=await AppDatabase.createForTesting(databaseFactoryFfi);store=QqStore(db);now=DateTime(2026,10,28,12).millisecondsSinceEpoch;});
  tearDown(() async {await db.closeForTesting();});
  Future<int?> add(String id,{bool mention=false,String sender='peer',String text='合成问题',String reply='',String context=''}) async => store.append(
    fence:await store.capture(conversationId:cid),scope:scope,kind:'group',target:'g',platformId:id,sender:sender,text:text,
    observedAt:now,receivedAt:now,mentioned:mention,replyTo:reply,contextMeta:context,policy:'policy');
  Future<QqBatch> claim(int through) async => (await store.claim(await store.capture(conversationId:cid),cid,through,now,policy:'policy'))!;

  test('QQ poll skips idle and assistant rows but keeps late mentions until consumed',() async {
    final seq=(await add('poll'))!;
    expect(await store.pendingConversationIds(scope),[cid]);
    expect(await store.pendingConversationIds('other-scope'),isEmpty);
    await store.mark(await claim(seq),'watching');
    await store.append(fence:await store.capture(conversationId:cid),scope:scope,
      kind:'group',target:'g',platformId:'sent',sender:'self',text:'收到',
      observedAt:now,receivedAt:now,role:'assistant');
    expect(await store.pendingConversationIds(scope),isEmpty);
    expect(await add('poll',mention:true),seq);
    expect(await store.pendingConversationIds(scope),[cid]);
    await store.mark(await claim(seq),'watching');
    expect(await store.pendingConversationIds(scope),isEmpty);
  });

  for(final stage in ['sent','send_uncertain','partially_sent','failed']) {
    test('one platform message, one automatic retry owner after late mention: $stage',()async{
      final recovery=QqReplyRecovery(store);
      final seq=(await add('late'))!;
      final old=await claim(seq);
      expect(await recovery.markFailedAndDefer(old,now),isTrue);
      now+=2000;
      expect(await add('late',mention:true),seq);
      final latest=await claim(seq);
      if(stage=='failed'){
        expect(await recovery.markFailedAndDefer(latest,now),isTrue);
      }else{
        await store.mark(latest,stage);
      }
      now+=18000;
      final restarted=QqReplyRecovery(QqStore(db));
      final due=await restarted.due(old.fence,now,{},policy:'policy');
      expect(due.contains(cid),stage=='failed');
      final next=await restarted.claim(old.fence,cid,now,'policy');
      expect(next?.id,stage=='failed'?latest.id:null);
      expect(await restarted.claim(old.fence,cid,now,'policy'),isNull);
    });
  }
  for(final stage in ['sent','send_uncertain','partially_sent','failed']) {
    test('follow-up after late AT uses the latest receipt, never the superseded draft: $stage',()async{
      final tasks=QqReplyTasks(store);
      final seq=(await add('late'))!;
      final old=await claim(seq);
      await tasks.addressed(old);
      await tasks.saveDraft(old,{'raw':'待核对的原稿'});
      await tasks.failure(old,'group_boundary');
      expect(await QqReplyRecovery(store).markFailedAndDefer(old,now),isTrue);
      now+=2000;
      expect(await add('late',mention:true),seq);
      final latest=await claim(seq);
      expect((await tasks.pending(latest,now,'policy'))?.draft?['raw'],'待核对的原稿');
      // No explicit continuation decision was made. Both journals survive.
      await store.mark(latest,stage);
      now+=1000;
      final fresh=await claim((await add('follow',text:'刚才怎么样了？'))!);
      final pending=await tasks.pending(fresh,now,'policy');
      expect(pending?.id,stage=='sent'?null:latest.id);
      expect(pending?.draft,isNull);
      if(stage=='send_uncertain')expect(pending?.hint['delivery_unknown'],isTrue);
    });
  }
  for(final reason in ['later','policy','normal']) {
    test('timer and claim agree, without losing a follow-up receipt: $reason',() async{
      final recovery=QqReplyRecovery(store);
      final b=await claim((await add('retry',mention:true))!);
      expect(await recovery.markFailedAndDefer(b,now),isTrue);
      now+=16000;
      final policy=reason=='policy'?'changed':'policy';
      final seq=reason=='later'?await add('new',text:'刚才的消息呢？'):null;
      for(var i=0;i<5;i++){
        expect((await recovery.due(b.fence,now+i*5000,{},policy:policy)).contains(cid),reason=='normal');
      }
      expect((await recovery.claim(b.fence,cid,now,policy))?.id,reason=='normal'?b.id:null);
      if(seq!=null){
        final fresh=await claim(seq);
        expect((await QqReplyTasks(store).pending(fresh,now,policy))?.row['id'],b.id);
      }
    });
  }

  test('reclaimed unsent illustration reads identical original; sending never replays', () async {
    final dir=await Directory.systemTemp.createTemp('qq-paid-');
    final before=PathProviderPlatform.instance;
    PathProviderPlatform.instance=_Files(dir.path);
    addTearDown(() async {PathProviderPlatform.instance=before;await dir.delete(recursive:true);});
    final b=await claim((await add('paid',mention:true))!);
    final tasks=QqReplyTasks(store);
    const raw='<qq_illustration mode="only">小鲸鱼</qq_illustration>';
    expect(await tasks.reserveIllustration(b,rawReply:raw,replyTo:'paid',autonomous:false,now:now),isTrue);
    final bytes=base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAFElEQVR4nGNkYPjPAANMDEgANwcAMdMBB1sLEtoAAAAASUVORK5CYII=');
    final storage=MessageAttachmentStorage(db:db);
    final draft=await storage.prepareImageBytes(bytes:bytes,source:'assistant_illustration:qq',mimeType:'image/png');
    final attachment=await storage.commitDraft(draft,messageId:'qq:${b.id}');
    expect(await db.saveQqIllustration(operationId:b.id,attachment:attachment,description:'小鲸鱼',
        depictsCompanion:true,fence:b.fence),isTrue);
    await storage.discardDraft(draft);
    final recovery=QqReplyRecovery(store);
    expect(await recovery.due(b.fence,now,{}),contains(cid));
    final resumed=(await recovery.claim(b.fence,cid,now,'policy'))!;
    final illustrations=QqIllustrationService(store,IllustrationClient());
    expect(await illustrations.recoverUnsent(resumed,'other',() async=>true),isNull);
    final saved=await illustrations.recoverUnsent(resumed,'paid',() async=>true);
    expect(saved?.raw,raw); expect(saved?.picture.image.bytes,bytes);
    await store.mark(b,'sending');
    expect(await illustrations.recoverUnsent(resumed,'paid',() async=>true),isNull);
    expect(await recovery.due(b.fence,now,{}),isEmpty);
  });
  for(final whileActive in [false,true]) {
    test('late AT upgrades one logical source ${whileActive?'while judging':'after watch'} and is consumed once',() async {
      final seq=(await add('same'))!;final first=await claim(seq);
      if(!whileActive)await store.mark(first,'watching');
      expect(await add('same',mention:true),seq);
      expect((await (await db.database).query('qq_archive',where:"role='user'")).length,1);
      if(whileActive) {
        expect(await store.mentioned(first),true);
        await store.sentPart(first,1,'已回应','',now);await store.mark(first,'sent');
      } else {
        final resumed=await claim(seq);expect(resumed.id,isNot(first.id));
        expect(await store.mentioned(resumed),true);await store.mark(resumed,'watching');
      }
      expect(await add('same',mention:true),isNull);
      expect(await store.pending(cid),isEmpty);
      await store.recover(await store.capture());expect(await store.pending(cid),isEmpty);
    });
  }
  for(final state in ['sent','sent_archive_failed','partially_sent','send_uncertain']) {
    test('late AT never reopens $state including pre-upgrade receipts',() async {
      final seq=(await add('sent-source'))!,b=await claim(seq);
      await store.mark(b,state);
      if(state=='sent')await (await db.database).delete('qq_reply_tasks');
      expect(await add('sent-source',mention:true),isNull);
      expect(await store.pending(cid),isEmpty);
    });
  }
  test('failed addressed request is read only on a new trigger and verification draft is reusable',() async {
    final first=await claim((await add('first',mention:true))!);final tasks=QqReplyTasks(store);
    await tasks.saveDraft(first,{'raw':'原正文'});await tasks.failure(first,'group_boundary');await store.mark(first,'failed');
    expect(await store.pending(cid),isEmpty);
    now+=1000;final next=await claim((await add('follow',text:'卡住了？'))!);
    final pending=await tasks.pending(next,now,'policy');expect(pending,isNotNull);
    expect(pending!.hint['previous_request_unfinished'],true);expect(pending.requests,['合成问题']);
    expect(pending.draft!['raw'],'原正文');
    await tasks.consume(next,pending,cancel:false);
    expect(await tasks.pending(next,now,'policy'),isNull);
    final row=(await (await db.database).query('qq_reply_tasks',where:'id=?',whereArgs:[next.id])).single;
    expect((jsonDecode(row['source_stamp'] as String) as List).length,2);
  });
  test('nine newer failures from other members cannot hide the original draft', () async {
    final tasks = QqReplyTasks(store);
    final original = await claim((await add('original', mention:true))!);
    await tasks.saveDraft(original, {'raw':'甲的原稿'});
    await tasks.failure(original, 'group_boundary');
    await store.mark(original, 'failed');
    now += 1000;
    final probe = await claim((await add('probe'))!);
    final cached = (await tasks.pending(probe, now, 'policy'))!;
    await store.mark(probe, 'watching');
    for (var i = 0; i < 9; i++) {
      now += 1000;
      final other = await claim((await add('other-$i', sender:'member-$i', mention:true))!);
      expect(await tasks.pending(other, now, 'policy'), isNull);
      if (i == 0) {
        expect(await tasks.consume(other, cached, cancel:true), isFalse);
        expect(await tasks.consume(other, cached, cancel:false), isFalse);
      }
      await store.mark(other, 'failed');
    }
    now += 1000;
    final follow = await claim((await add('follow'))!);
    final prior = (await tasks.pending(follow, now, 'policy'))!;
    expect(prior.id, original.id);
    expect(prior.draft?['raw'], '甲的原稿');
    expect(await tasks.consume(follow, prior, cancel:false), isTrue);
  });
  test('mixed trigger requires a matching target at lookup and consumption', () async {
    final tasks = QqReplyTasks(store);
    final first = await claim((await add('original', mention:true))!);
    await store.mark(first, 'failed');
    now += 1000;
    final target = (await add('follow', text:'继续'))!;
    final other = (await add('other', sender:'other', text:'不用了'))!;
    final mixed = await claim(other);
    expect(await tasks.pending(mixed, now, 'policy'), isNull);
    expect(await tasks.pending(mixed, now, 'policy', targetSeq:other), isNull);
    // A real message from the right sender outside the active batch is invalid.
    expect(await tasks.pending(mixed, now, 'policy', targetSeq:first.through), isNull);
    final prior = (await tasks.pending(mixed, now, 'policy', targetSeq:target))!;
    expect(await tasks.consume(mixed, prior, cancel:false), isFalse);
    expect(await tasks.consume(mixed, prior, cancel:true, targetSeq:other), isFalse);
    expect(await tasks.consume(mixed, prior, cancel:false, targetSeq:first.through), isFalse);
    expect((await tasks.pending(mixed, now, 'policy', targetSeq:target))?.id, first.id);
    expect(await tasks.consume(mixed, prior, cancel:true, targetSeq:target), isTrue);
    expect(await tasks.pending(mixed, now, 'policy', targetSeq:target), isNull);
  });
  test('mixed failures require a saved target and expose only requests from that sender', () async {
    final tasks = QqReplyTasks(store);
    await add('unresolved-a');
    final unresolved = await claim((await add('unresolved-b', sender:'other'))!);
    await tasks.addressed(unresolved);
    await store.mark(unresolved, 'failed');
    now += 1000;
    final target = (await add('a', text:'甲的请求', mention:true))!;
    final mixed = await claim((await add('b', sender:'other', text:'乙的插话'))!);
    expect(await tasks.pending(mixed, now, 'policy', targetSeq:target), isNull);
    expect(await tasks.pending(mixed, now, 'policy', targetSeq:mixed.through), isNull);
    await tasks.addressed(mixed, targetSeq:target);
    await tasks.saveDraft(mixed, {'raw':'给甲的回复'});
    await tasks.failure(mixed, 'group_boundary');
    await store.mark(mixed, 'failed');
    now += 1000;
    final other = await claim((await add('b-next', sender:'other'))!);
    expect(await tasks.pending(other, now, 'policy'), isNull);
    await store.mark(other, 'watching');
    now += 1000;
    final follow = await claim((await add('a-next'))!);
    final prior = (await tasks.pending(follow, now, 'policy'))!;
    expect(prior.id, mixed.id);
    expect(prior.requests, ['甲的请求']);
    expect(prior.draft?['raw'], '给甲的回复');
    expect(await tasks.consume(follow, prior, cancel:false), isTrue);
  });
  test('R29.7.5 a quote narrows to the sender’s own original or confirmed receipt', () async {
    final tasks = QqReplyTasks(store);
    final a = await claim((await add('origin-a',mention:true))!);
    store.received(a,1,platformId:'reply-a',platformIndex:'index-a');
    await tasks.confirmed(a,1,'甲的回执',false,'');
    await store.mark(a,'sent_archive_failed');
    now += 1000;
    final b = await claim((await add('origin-b',mention:true))!);
    await store.mark(b,'failed');
    Future<QqPendingReply?> probe(String id,String reply,{String index='',String sender='peer'}) async {
      now += 1000;
      final batch = await claim((await add(id,sender:sender,reply:reply,
          context:QqMessageMaterial(kind:'quote',reference:index).encode()))!);
      final candidate = await tasks.pending(batch,now,'policy');
      await store.mark(batch,'watching');
      return candidate;
    }
    expect((await probe('one','origin-a'))?.id,a.id);
    expect((await probe('two','reply-a',index:'index-a'))?.id,a.id);
    expect(await probe('three','reply-a',index:'index-b'),isNull);
    expect(await probe('four','reply-a',sender:'other'),isNull);
    expect(await probe('five','unknown'),isNull);
    expect((await probe('six','origin-b'))?.id,b.id);
  });
  test('R29.7.8 same sender can quote the first receipt after two failed continuations', () async {
    final tasks = QqReplyTasks(store);
    final original = await claim((await add('question',mention:true))!);
    store.received(original,1,platformId:'confirmed-id',platformIndex:'confirmed-index');
    await tasks.confirmed(original,1,'已确认的第一段',false,'');
    await store.mark(original,'sent_archive_failed');
    var previous = original;
    for (var i=0; i<2; i++) {
      now += 1000;
      final next = await claim((await add('again-$i'))!);
      final old = (await tasks.pending(next,now,'policy'))!;
      expect(old.id,previous.id);
      expect(await tasks.consume(next,old,cancel:false),isTrue);
      await tasks.saveDraft(next,{'raw':'旧稿不可重发'});
      await tasks.failure(next,'group_boundary');
      await store.mark(next,'failed');
      previous = next;
    }
    Future<QqPendingReply?> probe(String id,{String index='confirmed-index',String sender='peer'}) async {
      now += 1000;
      final next = await claim((await add(id,sender:sender,reply:'confirmed-id',
          context:QqMessageMaterial(kind:'quote',reference:index).encode()))!);
      final candidate = await tasks.pending(next,now,'policy');
      await store.mark(next,'watching');
      return candidate;
    }
    expect(await probe('wrong-index',index:'wrong-index'),isNull);
    expect(await probe('other',sender:'bystander'),isNull);
    final match = (await probe('right'))!;
    expect(match.id,previous.id);
    expect(match.hint['confirmed_delivered'],['已确认的第一段']);
    expect(match.hint['platform_confirmed'],isTrue);
    expect(match.draft,isNull);
  });
  test('R29.7.8 late receipt cannot consume or cancel another sender’s pending task', () async {
    final tasks = QqReplyTasks(store);
    final original = await claim((await add('original',mention:true))!);
    await store.mark(original,'failed');
    now += 1000;
    final target = (await add('follow',text:'继续'))!;
    final mixed = await claim((await add('other',sender:'other',reply:'late-receipt'))!);
    final prior = (await tasks.pending(mixed,now,'policy',targetSeq:target))!;
    await (await db.database).insert('qq_archive',{
      'id':'late-confirmation','conversation_id':cid,'platform_id':'late-receipt',
      'sender':'assistant','role':'assistant','content':'这是另一件事',
      'observed_at':now,'received_at':now,
    });
    expect(await tasks.consume(mixed,prior,cancel:false,targetSeq:target),isFalse);
    expect(await tasks.consume(mixed,prior,cancel:true,targetSeq:target),isFalse);
    expect((await tasks.pending(mixed,now,'policy',targetSeq:target))?.id,original.id);
    // A trusted direct mention of the original speaker still wins.
    expect(await add('follow',text:'继续',mention:true),target);
    expect(await tasks.consume(mixed,prior,cancel:false,targetSeq:target),isTrue);
  });
  test('R29.7.8 quote retry drops the stale addressee and cannot repeat or restart an illustration', () async {
    final tasks = QqReplyTasks(store);
    final recovery = QqReplyRecovery(store);
    final first = (await add('first'))!;
    final batch = await claim((await add('other',sender:'other'))!);
    await tasks.addressed(batch,targetSeq:first);
    await tasks.saveDraft(batch,{'raw':'不能复用'});
    await store.mark(batch,'generated',text:'不能复用');
    expect(await recovery.recheckQuote(batch,now),isTrue);
    final retry = (await recovery.claim(batch.fence,cid,now,'policy'))!;
    expect(retry.recoveryTarget,isNull);
    expect(retry.id,batch.id);
    await store.mark(retry,'generating');
    expect(await recovery.recheckQuote(retry,now),isFalse);
    await store.mark(retry,'context_invalidated');
    now += 1000;
    await add('second');
    final paid = await claim((await add('more',sender:'other'))!);
    await tasks.saveDraft(paid,{QqReplyTasks.illustrationStartedKey:true});
    await store.mark(paid,'generated');
    expect(await recovery.recheckQuote(paid,now),isFalse);
  });
  test('R29.7.5 an inherited mention is evidence only, never a new retry target', () async {
    final tasks = QqReplyTasks(store);
    final recovery = QqReplyRecovery(store);
    final old = await claim((await add('earlier',mention:true))!);
    await store.mark(old,'failed');
    now += 1000;
    final seq = (await add('follow'))!;
    final next = await claim((await add('other',sender:'other'))!);
    await tasks.addressed(next,targetSeq:seq);
    final prior = (await tasks.pending(next,now,'policy',targetSeq:seq))!;
    expect(await tasks.consume(next,prior,cancel:false,targetSeq:seq),isTrue);
    expect(await recovery.markFailedAndDefer(next,now),isTrue);
    now += 18000;
    final retry = (await recovery.claim(next.fence,cid,now,'policy'))!;
    expect(retry.recoveryTarget,seq);
    expect(retry.rows.map((r)=>r['seq']),[seq,next.through]);
    expect(retry.inheritedStamp.single['id'],old.rows.single['id']);
    final sql = await db.database;
    await sql.delete('qq_archive',where:'seq=?',whereArgs:[old.through]);
    expect(await QqArchiveReader(sql).matches(retry.inheritedStamp),isFalse);
  });
  test('unknown or partial delivery never supplies a resendable draft',() async {
    final first=await claim((await add('first',mention:true))!);final tasks=QqReplyTasks(store);
    await tasks.saveDraft(first,{'raw':'不能重发'});await tasks.failure(first,'send');await store.mark(first,'send_uncertain');
    now+=1000;final next=await claim((await add('follow'))!);
    final pending=(await tasks.pending(next,now,'policy'))!;
    expect(pending.hint['delivery_unknown'],true);expect(pending.draft,isNull);
  });
  test('expiry, policy change and archive source deletion make old requests unavailable',() async {
    final first=await claim((await add('first',mention:true))!);await store.mark(first,'failed');
    now+=1000;final next=await claim((await add('follow'))!);final tasks=QqReplyTasks(store);
    expect(await tasks.pending(next,now,'other-policy'),isNull);
    expect(await tasks.pending(next,now+QqReplyTasks.ttl.inMilliseconds,'policy'),isNull);
    await (await db.database).delete('qq_archive',where:'seq=?',whereArgs:[first.through]);
    expect(await tasks.pending(next,now,'policy'),isNull);
  });
  test('late attention can displace the last unread row without skipping or duplicating it',() async {
    final late=(await add('late'))!;
    await store.mark(await claim(late),'watching');
    final unread = <int>[];
    for (var i = 0; i < 40; i++) {
      unread.add((await add('unread_$i'))!);
    }
    final before = await store.pending(cid);
    expect(before.map((row) => row['seq']), unread);
    expect(await add('late',mention:true),late);
    final sql=await db.database;
    // A repeated attention row can also overlap the ordinary unread path.
    await sql.insert('qq_attention_events',{'id':'overlap','conversation_id':cid,
      'archive_seq':unread.first,'consumed':0,'created_at':now});
    final expected = [late,...unread.take(39)];
    expect((await store.pending(cid)).map((row)=>row['seq']),expected);
    final batch=await claim(before.last['seq'] as int);
    expect(batch.rows.map((row)=>row['seq']),expected);
    expect((await store.pending(cid)).map((row)=>row['seq']),[unread.last]);
    await claim(unread.last);
    expect(await store.pending(cid),isEmpty);
  });
  test('opening an existing schema67 database adds the pending attention index',() async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive:true));
    final path='${dir.path}/before-index.sqlite';
    final old=await AppDatabase.createForTesting(databaseFactoryFfi,path:path);
    await (await old.database).execute('DROP INDEX qq_pending_attention');
    await old.closeForTesting();
    final queries = <SqfliteLoggerSqlEvent<dynamic>>[];
    // Trace the production statement rather than copying it into the test.
    // ignore: experimental_member_use
    final tracing = SqfliteDatabaseFactoryLogger(databaseFactoryFfi,
      options: SqfliteLoggerOptions(log: (event) {
        if (event is SqfliteLoggerSqlEvent) queries.add(event);
      }));
    final reopened=await AppDatabase.createForTesting(tracing,path:path,reopenExisting:true);
    addTearDown(reopened.closeForTesting);
    final sql = await reopened.database;
    final indexes=await sql.rawQuery('PRAGMA index_list(qq_attention_events)');
    expect(indexes.any((row)=>row['name']=='qq_pending_attention' && row['partial']==1),isTrue);
    queries.clear();
    expect(await QqStore(reopened).pending(cid),isEmpty);
    final poll=queries.single;
    final plan=await sql.rawQuery('EXPLAIN QUERY PLAN ${poll.sql}',poll.arguments as List<Object?>?);
    final detail=plan.map((row)=>row['detail']).join('\n');
    expect(detail,contains('qq_archive_conversation (conversation_id=? AND seq>?'));
    expect(detail,contains('qq_pending_attention (conversation_id=?'));
  });
  test('restore invalidates drafts and mention triggers without restoring permission',() async {
    final first=await claim((await add('first',mention:true))!);await store.mark(first,'failed');
    await QqReplyTasks(store).saveDraft(first,{'raw':'旧草稿'});
    final sql=await db.database;await QqArchiveSchema.restored(sql);
    expect((await sql.query('qq_reply_tasks')).single['draft'],'');
    expect((await sql.query('qq_reply_tasks')).single['valid'],0);
    expect(await db.getSetting('qq_master_enabled_v2'),'0');expect(await store.pending(cid),isEmpty);
  });
  test('confirmed platform id and index join only same-group assistant quotes',() async {
    final first=await claim((await add('first'))!);
    store.received(first,1,platformId:'platform-receipt',platformIndex:'platform-index');
    await store.sentPart(first,1,'真实已发送的原话','',now);await store.mark(first,'sent');
    now+=1000;await add('quote',reply:'platform-receipt',context:const QqMessageMaterial(kind:'quote',reference:'platform-index').encode());
    final sql=await db.database,reader=QqArchiveReader(sql),stamp=<Map<String,Object?>>[];
    final row=(await sql.query('qq_archive',where:"platform_id='quote'")).single;
    final projection=await reader.render(row,stamp:stamp);
    expect(projection,contains('quoted_assistant'));expect(projection,contains('真实已发送的原话'));
    expect(await reader.matches(stamp),true);
    await sql.delete('qq_archive',where:"role='assistant'");expect(await reader.matches(stamp),false);
  });
}
