import 'package:ai_companion_localfirst/features/video/video_records.dart' show VideoRecords;
import 'package:ai_companion_localfirst/integrations/qq_private/qq_store.dart' show QqStore;
import 'package:ai_companion_localfirst/core/models/message_attachment.dart' show MessageAttachment;
import 'dart:convert';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/brain_work_fence.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/features/lens/lens_session.dart';
import 'package:ai_companion_localfirst/features/lens/lens_entry.dart';
import 'package:ai_companion_localfirst/core/wishes/companion_wish.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_engine.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  for (final mode in ['steady','badArchive','restored']) {
    test('batch9 old media ownership $mode',() async {
      final db=await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      final at=DateTime.now();
      final m=ChatMessage(id:'m',role:'user',content:'图片',createdAt:at);
      await db.insertMessageWithAttachments(m,[MessageAttachment(id:'ia',messageId:'m',
          kind:'image',originalPath:'originals/one.png',thumbnailPath:'thumbnails/one.png',
          mimeType:'image/png',byteSize:4,width:1,height:1,source:'gallery',createdAt:at)]);
      final backup=await db.exportAll();
      final video=VideoRecords(db);
      final qq=QqStore(db);
      final handle=await db.database;
      Future<void> deliver(String stage, Future<void> Function() transition) async {
        final tag=await db.getSetting(AppDatabase.videoRestoreScopeKey) ?? '';
        final q=await qq.capture();
        final song=(await db.captureBrainWorkFence(settingKeys:const [AppDatabase.singingAuthorityRevisionKey]))!;
        final live=LensSession()..remember(LensTurn('', '隔离测试盆栽$stage', '',keep:true));
        await live.memory.bind(db);
        const lease='image_vision_lease';
        expect(await db.tryAcquireLocalLease(lease),isTrue);
        final pic=(await db.captureBrainWorkFence(leaseKey:lease))!;
        await db.markAttachmentVisionAnalyzing('ia',fence:pic);
        await transition();
        final v=await video.complete(tag,{
          'id':'v-$stage','title':'fixture','source':'local','seconds':10,'at':at.millisecondsSinceEpoch,
          'filename':'sample.mp4','reply':'stub','note':'','followup':false,
        },['note'],['fixture']);
        var l=true, g=true;
        try{await live.memory.save(db,travel:false);} on BrainWorkInvalidated {l=false;}
        try{await qq.discover(q,'local','group','q-$stage');} on BrainWorkInvalidated {g=false;}
        final singing=await db.setSettingsAtomically({'song_fixture':'$stage'},workFence:song);
        var img=false;
        try{
          img=(await db.completeAttachmentVisionAndCreateGeneration(attachmentId:'ia',
            summary:'sample $stage',visionModel:'fixture',assistantMessageId:'rp$stage',
            model:'fixture',reasoningEffort:'high',visionFence:pic))!=null;
        } on BrainWorkInvalidated {img=false;}
        await db.releaseLocalLease(lease);
        final n=(await handle.query('memory_items',where:"source='lens'")).length;
        final gcount=(await handle.query('qq_conversations')).length;
        final jobs=(await handle.query('generation_jobs')).length;
        final nvid=(await video.list()).length;
        print('AUD9 cross mode=$mode stage=$stage video=$v lens=$l qq=$g song=$singing pic=$img rows=$nvid/$n/$gcount/$jobs');
      }
      await deliver('old',() async {
        if(mode=='badArchive') await expectLater(db.importAll({}),throwsFormatException);
        if(mode=='restored') await db.importAll(Map<String,dynamic>.from(backup));
      });
      if(mode=='restored') await deliver('new',() async {});
    });
  }

  test('分段排除同时撤回回看的派生描述，其他现场仍可保存', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final session = LensSession()
      ..remember(const LensTurn('', '门牌号下有一只猫', '门牌是123', keep:true))
      ..remember(const LensTurn('刚才那个数字是多少', '路面', '一二三', keep:true));
    session.memory.applyExclusion('猫别记');
    expect(session.conversation.last.reply, '一二三');
    expect(session.prompt('刚才看到什么'), isNot(contains('一二三')));
    expect(session.memory.hasMaterial, isFalse);
    session.remember(const LensTurn('', '海边灯塔', '看到灯塔了', keep:true));
    await session.memory.save(db, travel:false);
    final rows = await (await db.database).query('memory_items', where:'source = ?', whereArgs:['lens']);
    expect(rows, hasLength(1));
    expect(rows.single['content'], contains('海边灯塔'));
    expect(rows.single.toString(), isNot(contains('一二三')));
  });

  test('隐式回问及独立新观察按引用来源分开保存', () async {
    final db=await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    const original=LensTurn('', '门牌号123', '', keep:true);
    final session=LensSession()..remember(original);
    for (final refs in [[1],null]) {
      session.remember(LensSession.parse(jsonEncode({'summary':'墙','reply':'一二三','keep':true,
        if(refs != null) 'history_refs':refs}), '多少号来着？', context:[original]));
    }
    session.remember(LensSession.parse('{"summary":"风车","reply":"在转呢","keep":true,"history_refs":[]}',
      '那里是什么？',context:[original]));
    session.memory.applyExclusion('门牌号别记');
    await session.memory.save(db,travel:false);
    final rows=await (await db.database).query('memory_items',where:'source = ?',whereArgs:['lens']);
    expect(rows,hasLength(1)); expect(rows.single['content'],contains('风车'));
  });

  test('新场命中的旧观察保留后半段的答案', () async {
    final db=await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final session=LensSession()..remember(LensTurn('','${List.filled(150,'石').join()}。青铜钟背面刻着长风。','',keep:true));
    await session.memory.save(db,travel:false);
    final old=await LensSession().memory.background(db,'青铜钟背面刻着什么');
    expect(old['相关旧记忆（过去发生）'].toString(),contains('刻着长风'));
  });

  test('共玩书签重新打开超过近期窗口的原话', () async {
    final db=await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final now=DateTime.now(), start=now.subtract(const Duration(days:28));
    final w=CompanionWish(id:'joint',route:'user',goal:'一起解谜',reason:'',criterion:'同场作答',
        completionKind:'shared_play',createdAt:start,updatedAt:start,
        notes:const [WishNote('agreement',['chat:old-u','chat:old-a'])]);
    for(final pair in [('old-u','user','方形留给我'),('old-a','assistant','那我负责圆形')]) {
      await db.insertMessage(ChatMessage(id:pair.$1,role:pair.$2,content:pair.$3,
        createdAt:start.add(Duration(hours:pair.$2=='user' ? 1 : 2))));
    }
    final evidence=await WishEngine(db).collect(now,wishes:[w]);
    final answer=evidence.singleWhere((e)=>e.id=='chat:old-a');
    expect(answer.text,'那我负责圆形'); expect(answer.proposalIds,contains('chat:old-u'));
  });

  test('视觉证据用肯定的完整观察句，保留其他对象的不确定性', () {
    final e = WishEvidence(id:'lens', kind:'lens_observation', text:'', at:DateTime.now(),
        vision:'墙上挂着黄色风车。花架上好像有紫藤。远处没有白塔。');
    expect(e.confirmsLensObservation('墙上挂着黄色风车。'), isTrue);
    for (final quote in ['好像有紫藤', '花架上好像有紫藤。', '远处没有白塔。']) {
      expect(e.confirmsLensObservation(quote), isFalse);
    }
  });
  test('only saved lens text becomes attributable, recallable shared experience', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final session = LensSession();
    await session.memory.bind(db);
    session.remember(const LensTurn('', '一面白墙', ''));
    expect(session.memory.hasMaterial, false);
    await session.memory.save(db, travel:true);
    final handle = await db.database;
    Future<List<Map<String,Object?>>> stored()=>handle.query('memory_items', where:'source = ?',whereArgs:['lens']);
    expect(await stored(),isEmpty);
    session.remember(const LensTurn('', '镜头掠过一株紫藤', '紫藤开得真好。',keep:true));
    final start = DateTime.now().subtract(const Duration(hours:1));
    CompanionWish flower(String criterion) => CompanionWish(id:'flowers',goal:'想看看紫藤花',
      reason:'',route:'user',criterion:criterion,completionKind:'user_photo',createdAt:start,updatedAt:start);
    final see = flower('让我看看紫藤花'), photo = flower('拍一张紫藤花的照片给我');
    final engine = WishEngine(db);
    Future<List<WishEvidence>> scenes() async =>
      (await engine.collect(DateTime.now(),wishes:[see])).where((e)=>e.kind=='lens_observation').toList();
    expect(await stored(),isEmpty);
    expect(await scenes(),isEmpty);
    session.remember(const LensTurn('不要记住门牌号','门牌号是123','好',keep:true));
    await session.memory.save(db,travel:true);
    await session.memory.save(db,travel:true);
    final row=(await stored()).single;
    final scene = (await scenes()).single;
    final result = {'id':see.id,'state':'completed','confidence':.99,'observed':true,'same_target':true,
      'visual_suffices':true,'evidence_id':scene.id,'quote':scene.vision};
    CompanionWish check(CompanionWish w) => WishPolicy.apply(wishes:[w],evidence:[scene],
      catalogIds:{},canGenerate:false,now:DateTime.now(),payload:{'updates':[result]}).single;
    expect(check(see).state,'completed');
    expect(check(photo).active,isTrue);
    expect(scene.text,isNot(contains('门牌')));
    final denied = LensSession()..remember(const LensTurn('', '门牌号是123','我看到了',keep:true))
        ..remember(const LensTurn('刚才那段别记','门牌号是123','好',keep:true));
    expect(denied.memory.hasMaterial,isFalse);
    expect(row['content'],contains('镜头'));
    final source=jsonDecode(row['source_context_json'] as String);
    expect(source['mode'],'travel');
    expect(source['当时镜头'],contains('紫藤'));
    expect(source.containsKey('用户原话'),false);
    expect(await db.recentMessages(limit:4),isEmpty);
    expect((await db.relevantMemories('紫藤',limit:4,recordRecall:false)).map((m)=>m.id),contains(row['id']));
  });

  test('segment exclusions survive failed recognition and leave other saved moments intact', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    for (final words in ['门牌号不要记', '这个门牌号就别记了', '不要把门牌号记下来', '这段不存', '这段不要保存到记忆里', '刚才那段别记']) {
      final session = LensSession()
        ..remember(const LensTurn('', '蓝色风车', '看到了', keep:true))
        ..remember(const LensTurn('', '门牌号是123', '好', keep:true));
      // The user request may fail after capture; exclusions precede model IO.
      session.memory.applyExclusion(words);
      await session.memory.save(db,travel:false);
      final rows = await (await db.database).query('memory_items', where:'subject_key LIKE ?',
          whereArgs:['lens:${session.memory.sessionId}:%']);
      expect(rows, hasLength(1), reason:words);
      expect(rows.single['content'],contains('蓝色风车'));
      session.remember(LensTurn(words, '门牌号是123', '好的', keep:true));
      await session.memory.save(db,travel:false);
      expect(await (await db.database).query('memory_items', where:'content LIKE ?', whereArgs:['%门牌号%']), isEmpty);
    }
  });

  test('old saved visual is a wish candidate beyond both recent windows', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final start = DateTime.now().subtract(const Duration(days:1));
    final wish = CompanionWish(id:'flower',goal:'一起看看紫藤',reason:'',route:'user',
        criterion:'亲眼看紫藤，不用拍照',completionKind:'user_visual',createdAt:start,updatedAt:start);
    final session = LensSession()..remember(const LensTurn('', '紫藤花架', '', keep:true));
    for (var i=0;i<24;i++) {
      session.remember(LensTurn('', '路边第$i块石头', '', keep:true));
    }
    await session.memory.save(db,travel:true);
    final evidence = await WishEngine(db).collect(DateTime.now(),wishes:[wish]);
    expect(evidence.where((e)=>e.kind == 'lens_observation').map((e)=>e.vision),contains('紫藤花架'));
    CompanionWish requirement(String text) => CompanionWish(id:'pic',goal:'看看紫藤',reason:'',route:'user',
        criterion:text,completionKind:'user_visual',createdAt:start,updatedAt:start);
    expect(requirement('不用拍照，但是要发给我一张照片').acceptsLens,isFalse);
  });

  test('targeted long negotiation retains full original and adjacent proposal', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final now = DateTime.now();
    final start = now.subtract(const Duration(days:3));
    final wish = CompanionWish(id:'film',goal:'一起聊科幻电影',criterion:'说说电影的结局',reason:'',
        route:'user',completionKind:'user_text',createdAt:start,updatedAt:start,
        notes:const [WishNote('agreement',['chat:u','chat:a'])]);
    final long = '${List.filled(700,'嗯').join()}。行，这次换成动画电影。';
    await db.insertMessage(ChatMessage(id:'u',role:'user',content:'换动画电影可以吗？',createdAt:start.add(const Duration(hours:1))));
    await db.insertMessage(ChatMessage(id:'a',role:'assistant',content:long,createdAt:start.add(const Duration(hours:2))));
    final evidence = await WishEngine(db).collect(now,wishes:[wish]);
    final reply = evidence.singleWhere((e)=>e.id == 'chat:a');
    expect(reply.text,long);
    expect(reply.proposalIds,contains('chat:u'));
    expect(reply.fullReplyRef,isNotNull);
    expect(reply.matchesAgreement({'quote':'行，这次换成动画电影。','full_reply_ref':reply.fullReplyRef}),isTrue);
    expect(reply.matchesAgreement({'quote':'换成动画电影','full_reply_ref':reply.fullReplyRef}),isFalse);
    expect(reply.matchesAgreement({'quote':'行，这次换成动画电影。','full_reply_ref':'stale'}),isFalse);
  });

  test('recent conversation and old memories are separate from present scene; reset fences saved writes',() async {
    final db=await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final now=DateTime.now();
    await db.insertMessage(ChatMessage(id:'plant',role:'user',content:'等下带你看紫藤',createdAt:now.subtract(const Duration(minutes:2))));
    await db.insertMemory(kind:'shared_experience',content:'曾聊过紫藤花架',importance:.75);
    final session=LensSession();
    final background=await session.memory.background(db,'还记得紫藤花架吗');
    expect(jsonEncode(background),contains('等下带你看紫藤'));
    expect(jsonEncode(background),contains('曾聊过紫藤花架'));
    expect(session.prompt('',glance:true,background:background),isNot(contains('紫藤')));
    for (var i = 0; i < 3; i++) {
      session.remember(const LensTurn('', '路面', ''));
    }
    expect(await session.memory.background(db, ''), isEmpty);
    final identity = await session.memory.identity(db);
    expect(identity, contains('小鲸鱼'));
    expect(identity, isNot(contains('当前试穿')));
    session.remember(const LensTurn('记住这株', '紫藤', '看到了'));
    await db.setSetting('conversation_context_reset_at',DateTime.now().millisecondsSinceEpoch.toString());
    await expectLater(session.memory.save(db,travel:false),throwsA(isA<BrainWorkInvalidated>()));
    expect(await (await db.database).query('memory_items',where:'source = ?',whereArgs:['lens']),isEmpty);
    expect(jsonEncode(await LensSession().memory.background(db,'')),isNot(contains('等下带你看紫藤')));
  });

  testWidgets('entry radio selection is local until the start button is pressed',(tester) async {
    final starts=<bool>[];
    await tester.pumpWidget(MaterialApp(home:LensEntry(onStart:(travel) async {starts.add(travel);})));
    expect(find.text('想怎么一起看？'),findsOneWidget);
    await tester.tap(find.text('随行'));await tester.pump();
    expect(starts,isEmpty);
    await tester.ensureVisible(find.text('开始随行'));
    await tester.tap(find.text('开始随行'));await tester.pump();
    expect(starts,[true]);
    await tester.pumpWidget(const SizedBox());
  });
}
