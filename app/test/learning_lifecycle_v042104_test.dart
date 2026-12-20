import 'package:ai_companion_localfirst/core/relationship/relationship_assimilator.dart';
import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/memory_extractor.dart';
import 'package:ai_companion_localfirst/core/memory/local_semantic_index.dart';
import 'package:ai_companion_localfirst/core/models/message_attachment.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/memory/personality_learning_prompt_policy.dart';
import 'package:ai_companion_localfirst/core/memory/low_frequency_clarification.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/personality_learning.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  setUp(() async { db = await AppDatabase.createForTesting(databaseFactoryFfi); });
  tearDown(() => db.closeForTesting());
  Future<PersonalityLearningCandidate> current() async => (await db.personalityLearningCandidatesForExtraction(contextKey: 'ordinary')).single;
  Future<bool> add(String source, int time, {bool conflict = false,
    PersonalityLearningCandidate? target, bool resolve = false, String? token}) async {
    final old = target;
    return db.applyPersonalityLearningProposal(
      proposal: PersonalityLearningProposal(scope: PersonalityLearningScope.userPreference,
        subjectKey: 'user.preference.communication.less_formal',
        proposition: '用户偏好少一些客套', polarity: conflict ? PersonalityLearningPolarity.contradict : PersonalityLearningPolarity.support,
        evidenceKind: PersonalityLearningEvidenceKind.explicitPreference,
        evidenceText: conflict ? '不想这样了' : '以后少些客套', confidence: .99,
        targetCandidateId: old?.id),
      context: const PersonalityLearningContext.ordinary(), sourceMessageId: source,
      assistantMessageId: '', observedAt: DateTime.fromMillisecondsSinceEpoch(time),
      expectedTargetToken: token, resolvesBarrierIds: resolve ? old!.barrierIds : const []);
  }

  for (final src in ['user','ocr','irrelevant','correct15','correct16','correct40']) {
    test('AUD3 growth $src', () async {
      FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'test-only'});
      final d=await AppDatabase.simulation(databaseFactoryFfi,LocalSemanticIndex(enabled:false));
      final stamp=DateTime.now().subtract(const Duration(minutes:2));
      const subject='user.preference.communication.less_formal';
      const claim='你也不用跟我说话真的客气';
      const prop='用户偏好更少客气、更自然直接的交流';
      final fix=src.startsWith('correct');
      final quote=fix?'我不是说永远不要客气':claim;
      final caption=src=='user'?'任性一点其实挺好的，而且$claim':fix?'我不是说永远不要客气，只是别用客服腔':'看看这张图';
      var calls=0, targetVisible=false, quoteSeen=false;
      String? target;
      Future<http.Response> handler(http.Request request)async{
        calls++;
        final data=utf8.decode(request.bodyBytes);
        quoteSeen=quoteSeen||data.contains(quote);
        final shown=target!=null&&data.contains(target!);
        targetVisible=targetVisible||shown;
        return http.Response.bytes(utf8.encode(jsonEncode({'choices':[{'message':{'content':jsonEncode({'memories':[], 'learning_signals':[
          {'target_id':shown?target:'','scope':'user_preference','subject_key':subject,
          'proposition':prop,'polarity':fix?'contradict':'support','evidence_kind':fix?'explicit_correction':'explicit_preference',
          'evidence_quote':quote,'confidence':.94}
        ]})},'finish_reason':'stop'}]})),200,headers:{'content-type':'application/json; charset=utf-8'});
      }
      final client=DeepSeekClient(client:MockClient(handler),jsonClientFactory:()=>MockClient(handler),
        streamClientFactory:()=>MockClient(handler),runCostRecorder:(e)async{});
      try{
        await d.setSettingsAtomically({'auto_memory':'1','personality_learning_enabled':'1',
          'memory_fading_enabled':'0','memory_consolidation_enabled':'0','daily_continuity_enabled':'0'});
        Future<List<PersonalityLearningCandidate>> pool() => d.personalityLearningCandidatesForExtraction(contextKey:'ordinary',limit:100);
        if(fix){
          final other=int.parse(src.substring(7));
          for(var i=-2;i<other;i++){
            await d.applyPersonalityLearningProposal(
              proposal:PersonalityLearningProposal(scope:PersonalityLearningScope.userPreference,
                subjectKey:i<0?subject:'user.preference.communication.topic_$i',
                proposition:i<0?prop:'用户倾向第$i种表达',polarity:PersonalityLearningPolarity.support,
                evidenceKind:PersonalityLearningEvidenceKind.explicitPreference,
                evidenceText:i<0?claim:'第$i种表达',confidence:.99,targetCandidateId:i==-1?target:null),
              context:const PersonalityLearningContext.ordinary(),sourceMessageId:'seed-$i',assistantMessageId:'',
              observedAt:stamp.subtract(Duration(minutes:60-i)));
            if(i==-2){target=(await pool()).single.id;}
          }
        }
        final before=(await d.establishedPersonalityLearningCandidates()).length;
        for(var i=0;i<(fix?1:2);i++){
          final at=stamp.add(Duration(seconds:3*i));
          final attachments=<MessageAttachment>[if(src=='ocr')
            MessageAttachment(id:'pix$i',messageId:'source$i',kind:'image',originalPath:'o',thumbnailPath:'t',
              mimeType:'image/png',byteSize:4,width:2,height:2,createdAt:at,
              source:'gallery',visionStatus:'completed',visionSummary:'画面文字：$claim')];
          final u=ChatMessage(id:'source$i',role:'user',content:caption,createdAt:at,attachments:attachments);
          final a=ChatMessage(id:'answer$i',role:'assistant',content:'听到了。',createdAt:at.add(const Duration(seconds:1)));
          if(attachments.isNotEmpty){await d.insertMessageWithAttachments(u,attachments);}else{await d.insertMessage(u);}
          await d.insertMessage(a);
          final owner=(await d.messageById(u.id))!;
          final reply=(await d.messageById(a.id))!;
          await MemoryExtractor(db:d,client:client,desireEngine:DesireEngine(d)).extractSimulationTurn(owner,reply);
          final found=(await pool()).where((c)=>c.subjectKey==subject);
          if(found.isNotEmpty){target=found.first.id;}
        }
        final found=(await pool()).where((c)=>c.subjectKey==subject);
        final candidate=found.isEmpty?null:found.first;
        final selected=PersonalityLearningPromptPolicy.select(candidates:await d.establishedPersonalityLearningCandidates(),query:'我喜欢交流少些客气吗').candidates;
        print('AUD3 growth=$src calls=$calls inCaption=${caption.contains(quote)} inPayload=$quoteSeen oldShown=$targetVisible establishedBefore=$before status=${candidate?.status.key} supports=${candidate?.supportCount} conflicts=${candidate?.contradictionCount} selected=${selected.any((c)=>c.subjectKey==subject)}');
      }finally{client.close();await d.close();}
    });
  }
  test('AUD3 growth conflicting votes',()async{
    final states=<String>[];
    for(var i=0;i<8;i++){
      final old=i==0?null:await current();
      await add('turn-$i',1000*(i+1),target:old,conflict:i==2||i==3,resolve:i==6,token:old?.reviewToken);
      final candidate=await current();
      final allowed=LowFrequencyClarification.eligibleLearning(candidate,'用户偏好少一些客套');
      states.add('${candidate.status.key}:${candidate.supportCount}/${candidate.contradictionCount}:$allowed');
    }
    print('AUD3 growth=clarification states=$states');
  });


  test('AUD3 promise update and replay',()async{
    const topic='user.agreement.movie';
    final assimilator=RelationshipAssimilator(db:db);
    await db.setSettingsAtomically({'relationship_continuity_enabled':'1'});
    Future<int> addEvent(String summary,String source) async{
      await db.addRelationshipEvent(kind:'promise',summary:summary,sourceMessageId:source,
          metadata:const {'topic_key':topic},intensity:.7);
      return assimilator.assimilatePending();
    }
    final first=await addEvent('我们约好周六一起看电影','sat');
    final second=await addEvent('我们把看电影的时间改到了周日','sun');
    final replay=await addEvent('我们把看电影的时间改到了周日','sun');
    final thoughts=await db.thoughtsByTopic(topic);
    final visible=(await db.currentThoughtsForPresentation()).where((c)=>c.topicKey==topic).toList();
    print('AUD3 growth=promise commits=$first/$second/$replay old=${thoughts.any((c)=>c.text.contains("周六"))} new=${thoughts.any((c)=>c.text.contains("周日"))} feeds=${thoughts.map((c)=>c.fedCount).toList()} visible=${visible.map((c)=>c.text).toList()}');
  });

  test('old majority cannot erase a boundary; new permission starts a fresh epoch', () async {
    expect(await add('one', 1000), isTrue);
    expect(await add('two', 2000, target: await current()), isTrue);
    expect(await db.establishedPersonalityLearningCandidates(), hasLength(1));
    expect(await add('no', 3000, conflict: true, target: await current()), isTrue);
    for (var i = 0; i < 5; i++) { await add('late-$i', 1500, target: await current()); }
    expect(await db.establishedPersonalityLearningCandidates(), isEmpty);
    final blocked = await current();
    expect(blocked.lastObservedAt.millisecondsSinceEpoch, 3000);
    expect(await add('permission', 4000, target: blocked, resolve: true, token: blocked.reviewToken), isTrue);
    expect((await current()).supportCount, 1);
    expect(await db.establishedPersonalityLearningCandidates(), isEmpty);
    await add('confirmation', 5000, target: await current());
    expect(await db.establishedPersonalityLearningCandidates(), hasLength(1));
    expect((await (await db.database).query('personality_learning_evidence', where: "polarity = 'contradict'")).length, 1);
  });
  test('changed candidate rejects stale semantic permission', () async {
    await add('one', 1000);
    await add('no', 2000, conflict: true, target: await current());
    final captured = await current();
    await add('new-no', 3000, conflict: true, target: captured);
    expect(await add('old-permission', 4000, target: captured, resolve: true, token: captured.reviewToken), isFalse);
    expect((await current()).blockedByConflict, isTrue);
  });
  test('same-time permission cannot resolve a boundary', () async {
    await add('one', 1000);
    await add('no', 2000, conflict: true, target: await current());
    final captured = await current();
    await add('permission', 2000, target: captured, resolve: true, token: captured.reviewToken);
    expect((await current()).blockedByConflict, isTrue);
  });
}
