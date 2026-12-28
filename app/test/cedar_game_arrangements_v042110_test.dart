import 'dart:convert';
import 'package:ai_companion_localfirst/core/ai/memory_extractor.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_game_arrangements.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_game_protocol.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_toy_activity.dart';
import 'package:ai_companion_localfirst/core/mcp/mcp_protocol.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late CedarGameArrangementStore store;
  late ChatMessage user, assistant;
  late DateTime origin;
  late CedarGameSession session;
  late CedarArrangementExtraction context;
  late Map<String,Object?> sources;

  Future<void> saveSession(CedarGameSession value, {String? active}) async {
    final state=CedarToyActivityState(activeGameId:active??value.gameId,
      sessions:{value.gameId:value},updatedAt:DateTime.now());
    await db.setSetting(CedarToyActivityStore.stateSettingKey,jsonEncode(state.toJson()));
  }
  CedarGameEvent event(String id,{int slot=1,bool success=true,bool failed=false,
      String action='cmd',DateTime? at,String command='plant daisy 3'}) => CedarGameEvent(
    id:id,kind:failed?'failure':'outcome',summary:jsonEncode({'ok':success,'message':'在盆3种下了雏菊'}),
    createdAt:at??DateTime.now(),action:action,inputJson:jsonEncode({'slot':slot,'command':command}));
  Future<CedarGameNote> item() async => (await store.notes(includeArchived:true)).last;
  Map<String,Object?> proposal({String actor='ai',String operation='remember',String target='',String? scope}) => {
    'action':operation,if(scope!=null)'scope_id':scope,'game':'','topic_key':'daisy.planting',
    'text':'下次把雏菊种在盆3，实际种下后完成。','condition':'下次玩同一存档时',
    'actor':actor,'executor':'ai','target_id':target,
    'assistant_quote':actor=='user'?'':assistant.content,'user_quote':actor=='ai'?'':user.content};
  Future<int> apply(List<Object?> plans,{Object? local}) => store.applyExtraction(plans,
    localContext:local??context.toJson(),localTimeSources:sources,user:user,assistant:assistant);
  Future<CedarArrangementReviewBundle> review() async => store.captureReview(
    (await CedarToyActivityStore(db).loadState()).sessions[session.gameId]!);

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'test-only'});
    db=await AppDatabase.createForTesting(databaseFactoryFfi);store=CedarGameArrangementStore(db);
    for(final key in ['daily_continuity_enabled','memory_fading_enabled','memory_consolidation_enabled',
        'relationship_continuity_enabled','personality_learning_enabled','post_turn_queue_enabled'])await db.setSetting(key,'0');
    origin=DateTime.now().subtract(const Duration(hours:1));
    user=ChatMessage(id:'arr-user',role:'user',content:'你自己决定种哪里，下次去种吧。',createdAt:origin);
    assistant=ChatMessage(id:'arr-ai',role:'assistant',content:'好，下次我把雏菊种到盆3。',createdAt:origin.add(const Duration(seconds:1)));
    await db.insertMessage(user);await db.insertMessage(assistant);
    session=CedarGameSession.fromJson({'id':'garden-session','game_id':'garden_cat','game_title':'种花养猫',
      'guide':'每游戏5槽，slot=1-5，cmd buy plant water harvest','guide_complete':true,
      'mode':'solo','phase':'active','next_actor':'companion','updated_at':origin.millisecondsSinceEpoch,
      'events':[event('old-play',at:origin.subtract(const Duration(minutes:5))).toJson()]});
    await saveSession(session);
    final fence=(await db.captureBrainWorkFence(settingKeys:const ['conversation_context_reset_at','conversation_context_reset_count']))!;
    context=(await store.captureExtraction(fence,assistant.createdAt))!;
    final sql=await db.database;
    sources={'user':(await ConversationSourceStore.qualifyMessage(sql,user.id))!.toJson(),
      'assistant':(await ConversationSourceStore.qualifyMessage(sql,assistant.id))!.toJson()};
  });
  tearDown(() async => db.closeForTesting());

  test('ordinary extraction reuses one request with an isolated notebook target index and no game progress',() async {
    final previous=proposal()..['text']='下次雏菊种到盆3（旧安排）';
    expect(await apply([previous]),1);
    await db.upsertThought(id:'old-outcome',text:'旧工具结果正文不可修订',drive:DriveKey.curiosity,
      kind:'fixation',strength:.99,source:'mcp/cedar_game:garden:old',topicKey:'cedar_game:garden');
    await db.upsertThought(id:'ordinary',text:'普通聊天可延续的疑问',drive:DriveKey.curiosity,
      kind:'flit',strength:.3,source:'conversation_turn:earlier',topicKey:'ordinary.question');
    var calls=0;Map<String,dynamic>? sent;
    final client=DeepSeekClient(client:MockClient((request) async {
      calls++;sent=jsonDecode(request.body) as Map<String,dynamic>;
      return http.Response(jsonEncode({'choices':[{'message':{'content':jsonEncode({
        'game_arrangements':[proposal()], 'memories':[], 'threads':[], 'thoughts':[],
        'relationship_events':[], 'desire_pulses':{}})},'finish_reason':'stop'}]}),200,
        headers:{'content-type':'application/json; charset=utf-8'});
    }));
    try {
      await MemoryExtractor(db:db,client:client,desireEngine:DesireEngine(db)).extractFromTurn(user:user,assistant:assistant);
      expect(calls,1);
      expect(jsonEncode(sent!['messages']),isNot(contains(context.scopes.single.id)));
      expect(jsonEncode(sent!['messages']),isNot(contains('actual_progress_before_reply')));
      expect(jsonEncode(sent!['messages']),isNot(contains('old-play')));
      expect(jsonEncode(sent!['messages']),contains('游戏记事本目标索引'));
      expect(jsonEncode(sent!['messages']),contains('严禁由此生成 memories/threads/thoughts'));
      expect(jsonEncode(sent!['messages']),contains((await item()).id));
      expect(jsonEncode(sent!['messages']),isNot(contains('旧工具结果正文不可修订')));
      expect(jsonEncode(sent!['messages']),contains('普通聊天可延续的疑问'));
      expect((await review()).items,hasLength(1));
    } finally {client.close();}
  });

  test('an imported archive retains game identity and memory source metadata',() async {
    expect(await apply([proposal()]),1);
    final before=await item();
    final archive=Map<String,dynamic>.from(await db.exportAll());
    await db.importAll(archive);
    expect((await item()).snapshot,before.snapshot);
    expect((await review()).items,hasLength(1));
  });

  test('AI plan survives the chat window in a separate deletable notebook',() async {
    expect(await apply([proposal()]),1);
    for(var n=0;n<15;n++) await db.insertMessage(ChatMessage(id:'later-$n',role:'user',content:'今天的生活闲聊$n',createdAt:DateTime.now()));
    final bundle=await review();expect(bundle.items,hasLength(1));
    expect(bundle.prompt,contains('下次把雏菊种在盆3'));
    expect((await item()).factState,'ongoing');
    expect(await (await db.database).query('memory_items'),isEmpty);
    await store.deleteNote((await item()).id);
    expect((await review()).items,isEmpty);
    expect(await apply([proposal()]),0,reason:'a replay must honor manual deletion');
    expect(await (await db.database).query('unfinished_threads'),isEmpty);
  });

  test('user and mutual arrangements require their actual source quotes',() async {
    final invalid=proposal(actor:'shared')..['user_quote']='用户没有说过这句话';
    expect(await apply([invalid]),0);
    expect(await apply([proposal(actor:'shared')]),1);
    expect((await item()).actorKey,'shared');
  });

  for(final invalid in ['scope','quote','role','completion']) {
    test('rejects $invalid supplied by an extraction response',() async {
      final p=proposal();
      if(invalid=='scope')p['scope_id']='a made up slot';
      if(invalid=='quote')p['assistant_quote']='我从未说过的计划';
      if(invalid=='role')p['actor']='external';
      if(invalid=='completion')p['action']='complete';
      expect(await apply([p]),0);expect(await store.notes(),isEmpty);
      expect(await (await db.database).query('memory_items'),isEmpty);
    });
  }

  test('ordinary chat and old source snapshots cannot become game authority after a reset',() async {
    await db.beginFreshConversationContext();
    expect(await apply([proposal()]),0);
  });

  test('edited and deleted source messages revoke later plan use',() async {
    expect(await apply([proposal()]),1);
    await (await db.database).update('messages',{'content':'改过的旧回复'},where:'id = ?',whereArgs:[assistant.id]);
    expect((await review()).items,isEmpty);
  });

  test('source object with genuine ID but invented text cannot authorize an arrangement',() async {
    assistant=assistant.copyWith(content:'伪造的新计划');
    expect(await apply([proposal()]),0);
  });

  test('another game or another slot does not receive this save arrangement',() async {
    expect(await apply([proposal()]),1);
    final otherSlot=session.copyWith(events:[...session.events,event('slot-two',slot:2)]);
    await saveSession(otherSlot);expect((await store.captureReview(otherSlot)).items,isEmpty);
    final otherGame=CedarGameSession.fromJson({...session.toJson(),'id':'pond-session','game_id':'fishing','game_title':'钓鱼'});
    await saveSession(otherGame);expect((await store.captureReview(otherGame)).items,isEmpty);
  });

  test('a real later result can settle the plan and an extraction replay cannot recreate it',() async {
    final p=proposal();expect(await apply([p]),1);
    session=session.copyWith(events:[...session.events,event('new-plant')]);await saveSession(session);
    final bundle=await review();
    expect(await store.completeReviewed(bundle,[{'id':bundle.items.single.id,'event_id':'new-plant'}]),1);
    expect((await item()).factState,'completed');
    expect((await review()).items,isEmpty);
    expect(await apply([p]),0);
    expect(await (await db.database).query('memory_items'),isEmpty);
  });

  test('a real read result may settle an explicit viewing goal',() async {
    assistant=assistant.copyWith(content:'下次我去看看盆3的花开了没有。');
    await (await db.database).update('messages',assistant.toDb(),where:'id = ?',whereArgs:[assistant.id]);
    sources['assistant']=(await ConversationSourceStore.qualifyMessage(await db.database,assistant.id))!.toJson();
    final p=proposal()..['text']='下次查看盆3是否开花。'..['completion_basis']='state';
    expect(await apply([p]),1);
    session=session.copyWith(events:[...session.events,event('new-view',action:'status')]);await saveSession(session);
    final bundle=await review();
    expect(await store.completeReviewed(bundle,[{'id':bundle.items.single.id,'event_id':'new-view'}]),1);
    expect((await item()).factState,'completed');
  });

  test('identical wording in another save stays separate from this arrangement',() async {
    expect(await apply([proposal()]),1);
    session=session.copyWith(events:[...session.events,event('slot-two',slot:2,at:origin.subtract(const Duration(minutes:1)))]);
    await saveSession(session);
    context=(await store.captureExtraction(context.fence,assistant.createdAt))!;
    expect(await apply([proposal()]),1);
    expect((await review()).items,hasLength(1));
    expect(await store.notes(),hasLength(2));
    expect(await (await db.database).query('memory_items'),isEmpty);
    await db.insertMemory(kind:'shared_experience',content:proposal()['text'] as String,importance:.6,
      source:'ordinary-memory',factState:'completed');
    expect((await review()).items,hasLength(1),reason:'ordinary exact-text reinforcement cannot settle a game goal');
    expect(await (await db.database).query('memory_items'),hasLength(1));
  });

  test('an operation before the spoken plan cannot count as its fulfillment',() async {
    expect(await apply([proposal()]),1);final bundle=await review();
    expect(await store.completeReviewed(bundle,[{'id':bundle.items.single.id,'event_id':'old-play'}]),0);
    expect((await item()).factState,'ongoing');
  });

  for(final kind in ['failed','business-failed','unknown','read-only','empty-result']) {
    test('$kind result does not falsely complete the plan',() async {
      expect(await apply([proposal()]),1);
      final e=kind=='empty-result'?CedarGameEvent(id:'invalid-result',kind:'outcome',summary:'远端没有返回可展示的内容。',
        createdAt:DateTime.now(),action:'cmd',inputJson:jsonEncode({'slot':1,'command':'plant daisy 3'})):
        event('invalid-result',failed:kind=='failed',success:kind!='business-failed',action:kind=='read-only'?'status':'cmd');
      session=session.copyWith(events:[...session.events,e]);await saveSession(session);
      final bundle=await review();
      expect(await store.completeReviewed(bundle,[{'id':bundle.items.single.id,'event_id':kind=='unknown'?'missing-event':e.id}]),0);
    });
  }

  test('a requested user action cannot be completed by her own operation',() async {
    final p=proposal(actor:'user')..['executor']='user';expect(await apply([p]),1);
    session=session.copyWith(events:[...session.events,event('new-plant')]);await saveSession(session);
    final bundle=await review();
    expect(await store.completeReviewed(bundle,[{'id':bundle.items.single.id,'event_id':'new-plant'}]),0);
  });

  test('stop and user deletion invalidate an in-flight completion',() async {
    expect(await apply([proposal()]),1);
    session=session.copyWith(events:[...session.events,event('new-plant')]);await saveSession(session);
    final bundle=await review();
    await db.setSetting(CedarToyActivityStore.userControlRevisionKey,'new-stop');
    expect(await store.completeReviewed(bundle,[{'id':bundle.items.single.id,'event_id':'new-plant'}]),0);
    final fresh=await review();
    await store.deleteNote(fresh.items.single.id);
    expect(await store.completeReviewed(fresh,[{'id':fresh.items.single.id,'event_id':'new-plant'}]),0);
  });

  test('cancellation needs a captured target and a new user quote for user-owned requirements',() async {
    expect(await apply([proposal(actor:'user')]),1);final old=await item();
    user=ChatMessage(id:'cancel-user',role:'user',content:'那朵不用留了，取消这个约定吧。',createdAt:origin.add(const Duration(minutes:2)));
    assistant=ChatMessage(id:'cancel-ai',role:'assistant',content:'好，这个约定取消。',createdAt:origin.add(const Duration(minutes:2,seconds:1)));
    await db.insertMessage(user);await db.insertMessage(assistant);
    final sql=await db.database;
    sources={'user':(await ConversationSourceStore.qualifyMessage(sql,user.id))!.toJson(),
      'assistant':(await ConversationSourceStore.qualifyMessage(sql,assistant.id))!.toJson()};
    final fence=(await db.captureBrainWorkFence())!;
    context=(await store.captureExtraction(fence,assistant.createdAt))!;
    expect(await apply([proposal(operation:'cancel',target:old.id)]),0);
    expect(await apply([proposal(actor:'user',operation:'cancel')]),1);
    expect((await item()).factState,'cancelled');expect((await review()).items,isEmpty);
  });

  test('new-save epochs persist through serialization and prevent old save arrangements applying',() async {
    expect(await apply([proposal()]),1);
    final activity=CedarToyActivityStore(db);
    final next=await activity.recordPlay(gameId:'garden_cat',action:'new',submittedParams:const {'slot':1,'confirm':true},
      outcome:McpToolOutcome(content:const [],isError:false,structuredContent:const {'ok':true,'message':'new garden'}),
      mode:CedarParticipationMode.solo,nextActor:'companion',shareLevel:'none',invitationApproved:false);
    expect(next.arrangementSaveEpochs['1'],isNotNull);
    expect(CedarGameSession.fromJson(next.toJson()).arrangementSaveEpochs,next.arrangementSaveEpochs);
    expect((await store.captureReview(next)).items,isEmpty);
  });
  test('MCP business failure does not create a new save epoch or completion evidence',() async {
    expect(await apply([proposal()]),1);
    final activity=CedarToyActivityStore(db);
    final failed=await activity.recordPlay(gameId:'garden_cat',action:'new',submittedParams:const {'slot':1},
      outcome:McpToolOutcome(content:const [],isError:false,structuredContent:const {'ok':false,'error':'save exists'}),
      mode:CedarParticipationMode.solo,nextActor:'companion',shareLevel:'none',invitationApproved:false);
    expect(failed.arrangementSaveEpochs,isEmpty);
    expect(CedarGameArrangementStore.successfulReceipt(failed.events.last),isFalse);
    expect((await store.captureReview(failed)).items,hasLength(1));
  });

  test('reading, entering again and an empty review never settle a note',() async {
    expect(await apply([proposal()]),1);
    final first=await item();
    final a=await review();final b=await review();
    expect(a.items.single.snapshot,b.items.single.snapshot);
    expect(await store.completeReviewed(b,[]),0);
    expect((await item()).snapshot,first.snapshot);
  });

  test('a one-off user request cannot become a persistent state requirement', () async {
    user = ChatMessage(id: 'try-user', role: 'user', content: '今天可以去种花养猫看看能买什么种子。',
        createdAt: origin.add(const Duration(minutes: 3)));
    assistant = ChatMessage(id: 'try-ai', role: 'assistant', content: '好，我去看看。',
        createdAt: origin.add(const Duration(minutes: 3, seconds: 1)));
    await db.insertMessage(user);
    await db.insertMessage(assistant);
    final sql = await db.database;
    sources = {'user': (await ConversationSourceStore.qualifyMessage(sql, user.id))!.toJson(),
      'assistant': (await ConversationSourceStore.qualifyMessage(sql, assistant.id))!.toJson()};
    context = (await store.captureExtraction((await db.captureBrainWorkFence())!, assistant.createdAt))!;
    final p = proposal(actor: 'user', scope: context.scopes.single.id)
      ..['text'] = '查看当前可购买的种子。'
      ..['condition'] = ''
      ..['lifetime'] = 'persistent'
      ..['completion_basis'] = 'state';
    expect(await apply([p]), 1);
    expect((await item()).data['lifetime'], 'once');
  });

  test('persistent preferences survive a real successful operation',() async {
    final p=proposal()..['lifetime']='persistent';expect(await apply([p]),1);
    session=session.copyWith(events:[...session.events,event('new-plant')]);await saveSession(session);
    final bundle=await review();
    expect(bundle.prompt,contains('persistent'));
    expect(await store.completeReviewed(bundle,[{'id':bundle.items.single.id,'event_id':'new-plant'}]),0);
    expect((await item()).factState,'ongoing');
  });

  test('a game name absent from this actual source pair cannot route a notebook write',() async {
    final p=proposal()..['game']='garden_cat';expect(await apply([p]),0);
    await saveSession(session,active:'no-current-game');
    context=(await store.captureExtraction(context.fence,assistant.createdAt))!;
    expect(await apply([proposal()]),0);
  });

  test('legacy arrangements migrate once, archive ordinary rows and retain deletion',() async {
    final meta={'version':1,'scope_id':context.scopes.single.id,'scope':context.scopes.single.toJson(),
      'condition':'下次','executor':'ai','completion_basis':'action',
      'formed_at':assistant.createdAt.millisecondsSinceEpoch,'user_source':sources['user'],
      'assistant_source':sources['assistant']};
    await db.insertMemory(kind:'shared_experience',content:'旧版尚未执行的约定',importance:.6,
      source:'game_arrangement:legacy',subjectKey:'game_plan.scope.daisy.planting',
      factState:'ongoing',tags:const [CedarGameArrangementStore.tag],
      sourceContextJson:jsonEncode({CedarGameArrangementStore.metadataKey:meta}));
    expect(await store.migrateLegacy(),1);
    expect(await store.migrateLegacy(),0);
    final old=(await (await db.database).query('memory_items')).single;
    expect(old['status'],'archived');
    expect((await review()).items,hasLength(1));
    final note=await item();expect(note.topic,'daisy.planting');
    await store.deleteNote(note.id);
    // Even if an old row is reactivated, a tombstone must not resurrect it.
    await (await db.database).update('memory_items',{'status':'active'},where:'id = ?',whereArgs:[note.id]);
    expect(await store.migrateLegacy(),0);expect((await review()).items,isEmpty);
  });

  test('invalidated legacy sources never create a notebook entry',() async {
    await db.insertMemory(kind:'shared_experience',content:'无效旧约定',importance:.6,
      source:'game_arrangement:invalid',tags:const [CedarGameArrangementStore.tag],factState:'ongoing',
      sourceContextJson:jsonEncode({CedarGameArrangementStore.metadataKey:{'version':1}}));
    expect(await store.migrateLegacy(),0);expect(await store.notes(),isEmpty);
  });

  test('user deletion works while paused but honors exclusive restore ownership',() async {
    expect(await apply([proposal()]),1);final note=await item();
    await db.setSetting('active_brain','0');await db.setSetting('transfer_lock','1');
    expect(await store.deleteNote(note.id),isFalse);
    await db.setSetting('transfer_lock','0');
    expect(await store.deleteNote(note.id),isTrue);expect(await store.notes(),isEmpty);
  });

  test('deleting a note rejects an already captured newer-turn remember proposal',() async {
    expect(await apply([proposal()]),1);final old=await item();
    user=ChatMessage(id:'pending-user',role:'user',content:'下次再种雏菊。',createdAt:origin.add(const Duration(minutes:3)));
    assistant=ChatMessage(id:'pending-ai',role:'assistant',content:'好，下次我再去种雏菊。',createdAt:origin.add(const Duration(minutes:3,seconds:1)));
    await db.insertMessage(user);await db.insertMessage(assistant);
    final sql=await db.database;
    sources={'user':(await ConversationSourceStore.qualifyMessage(sql,user.id))!.toJson(),
      'assistant':(await ConversationSourceStore.qualifyMessage(sql,assistant.id))!.toJson()};
    context=(await store.captureExtraction((await db.captureBrainWorkFence())!,assistant.createdAt))!;
    await store.deleteNote(old.id);
    expect(await apply([proposal()]),0,reason:'new source IDs cannot bypass a user deletion during the provider wait');
    expect(await store.notes(),isEmpty);
  });

  for(final edited in [false,true]) {
    test('new source can ${edited ? 'replace a revoked source' : 'revise a unique topic'} without historical notebook injection',() async {
      expect(await apply([proposal()]),1);final old=await item();
      if(edited)await (await db.database).update('messages',{'content':'已编辑的旧来源'},where:'id = ?',whereArgs:[assistant.id]);
      user=ChatMessage(id:'revise-user',role:'user',content:'改成把雏菊种在盆4吧。',createdAt:origin.add(const Duration(minutes:4)));
      assistant=ChatMessage(id:'revise-ai',role:'assistant',content:'好，改成下次种在盆4。',createdAt:origin.add(const Duration(minutes:4,seconds:1)));
      await db.insertMessage(user);await db.insertMessage(assistant);
      final sql=await db.database;
      sources={'user':(await ConversationSourceStore.qualifyMessage(sql,user.id))!.toJson(),
        'assistant':(await ConversationSourceStore.qualifyMessage(sql,assistant.id))!.toJson()};
      context=(await store.captureExtraction((await db.captureBrainWorkFence())!,assistant.createdAt))!;
      final p=proposal(actor:'shared')..['text']='下次改为在盆4种雏菊。';
      expect(await apply([p]),1);
      final active=await store.notes();expect(active,hasLength(1));
      expect(active.single.content,contains('盆4'));
      expect(active.single.id,edited?isNot(old.id):old.id);
    });
  }

  Future<void> nextTurn(String text) async {
    final at=origin.add(const Duration(minutes:10));
    user=ChatMessage(id:'revision-user',role:'user',content:text,createdAt:at);
    assistant=ChatMessage(id:'revision-ai',role:'assistant',content:'好，按你这次说的来。',createdAt:at.add(const Duration(seconds:1)));
    await db.insertMessage(user);await db.insertMessage(assistant);
    final sql=await db.database;
    sources={'user':(await ConversationSourceStore.qualifyMessage(sql,user.id))!.toJson(),
      'assistant':(await ConversationSourceStore.qualifyMessage(sql,assistant.id))!.toJson()};
    context=(await store.captureExtraction((await db.captureBrainWorkFence())!,assistant.createdAt))!;
  }

  test('target index lets cancellation bind despite an independently regenerated topic',() async {
    expect(await apply([proposal(actor:'user')]),1);final old=await item();
    await nextTurn('上次种雏菊那个约定取消，不用种了。');
    final index=context.referencePrompt(user.content);
    expect(index,contains(old.id));expect(index,contains(old.content));
    expect(index,isNot(contains('old-play')));
    expect(context.referencePrompt('今天吃了好吃的披萨。'),isEmpty);
    final cancel=proposal(actor:'user',operation:'cancel',target:old.id)..['topic_key']='flower.cancel';
    expect(await apply([cancel]),1);
    expect((await item()).factState,'cancelled');expect((await item()).topic,old.topic);
  });

  test('remember with an existing target revises once without duplicating a renamed topic',() async {
    expect(await apply([proposal(actor:'user')]),1);final old=await item();
    await nextTurn('上次那个种雏菊计划改成盆4。');
    final change=proposal(actor:'user',target:old.id)..['topic_key']='flower.pot4'..['text']='下次改种到盆4。';
    expect(await apply([change]),1);
    final all=await store.notes();expect(all,hasLength(1));
    expect(all.single.id,old.id);expect(all.single.topic,old.topic);expect(all.single.content,contains('盆4'));
    final forged=proposal(actor:'user',operation:'cancel',target:'not-a-captured-id');
    expect(await apply([forged]),0);
  });

  Future<void> seedNotebook({required int pending,required int persistent}) async {
    expect(await apply([proposal()]),1);final base=await item();
    for(var n=1;n<pending+persistent;n++) {
      final id='fixture-${n.toString().padLeft(3,'0')}';
      await db.setSetting('${CedarGameArrangementStore.notePrefix}$id',jsonEncode({...base.data,
        'id':id,'topic':'fixture.$n','text':'独立安排$n','lifetime':n<pending?'once':'persistent',
        'metadata':{...base.metadata,'formed_at':origin.add(Duration(minutes:n)).millisecondsSinceEpoch}}));
    }
  }

  test('eight newer persistent preferences cannot exclude an older pending task',() async {
    await seedNotebook(pending:1,persistent:8);
    final bundle=await review();
    expect(bundle.items.where((m)=>m.persistent),hasLength(8));
    expect(bundle.items.where((m)=>!m.persistent),hasLength(1));
    expect(bundle.prompt,contains('下次把雏菊种在盆3'));
  });

  test('pending rotation covers more than one page while every restriction stays visible',() async {
    await seedNotebook(pending:20,persistent:2);
    final seen=<String>{};
    for(var n=0;n<3;n++) {
      final bundle=await review();
      expect(bundle.items.where((m)=>m.persistent),hasLength(2));
      expect(bundle.items.where((m)=>!m.persistent),hasLength(8));
      seen.addAll(bundle.items.where((m)=>!m.persistent).map((m)=>m.id));
    }
    expect(seen,hasLength(20));
    expect((await store.notes()).every((m)=>m.factState=='ongoing'),isTrue);
  });

  for(final mutation in ['delete','update','cancel']) {
    test('$mutation after planning rejects actual dispatch admission without a write receipt',() async {
      expect(await apply([proposal(actor:'user')]),1);final old=await item();
      final bundle=await review();
      const execution='notebook-dispatch';
      await db.setSetting(CedarToyActivityStore.executionFenceSettingKey,execution);
      if(mutation=='delete') {
        expect(await store.deleteNote(old.id),isTrue);
      } else {
        await nextTurn(mutation=='cancel'?'取消上次的种花约定。':'上次种花改到盆4。');
        expect(await apply([proposal(actor:'user',operation:mutation,target:old.id)]),1);
      }
      final activity=CedarToyActivityStore(db);
      expect(await activity.admitRemoteDispatch(gameId:session.gameId,action:'cmd',
        params:{'command':'plant daisy 3'},executionId:execution,planningFence:bundle.fence),isFalse);
      expect(await db.getSetting('${CedarToyActivityStore.uncertainWritePrefix}${session.gameId}'),isNull);
      expect(await activity.admitRemoteDispatch(gameId:session.gameId,action:'state',
        params:{},executionId:execution,planningFence:bundle.fence),isFalse);
      // A fresh independent planning snapshot may proceed normally.
      final fresh=await review();
      expect(await activity.admitRemoteDispatch(gameId:session.gameId,action:'state',
        params:{},executionId:execution,planningFence:fresh.fence),isTrue);
    });
  }

  test('reviewing fulfillment does not invalidate its own otherwise current next action',() async {
    expect(await apply([proposal()]),1);
    session=session.copyWith(events:[...session.events,event('fulfilled')]);await saveSession(session);
    final bundle=await review();
    expect(await store.completeReviewed(bundle,[{'id':bundle.items.single.id,'event_id':'fulfilled'}]),1);
    await db.setSetting(CedarToyActivityStore.executionFenceSettingKey,'current');
    expect(await CedarToyActivityStore(db).admitRemoteDispatch(gameId:session.gameId,
      action:'cmd',params:{'command':'water 3'},executionId:'current',planningFence:bundle.fence),isTrue);
  });

  test('first game action has a control fence even before a successful game event exists',() async {
    session=session.copyWith(events:[]);await saveSession(session);
    final bundle=await review();expect(bundle.items,isEmpty);expect(bundle.fence,isNotNull);
    await db.setSetting(CedarToyActivityStore.executionFenceSettingKey,'first');
    expect(await CedarToyActivityStore(db).admitRemoteDispatch(gameId:session.gameId,
      action:'state',params:{},executionId:'first',planningFence:bundle.fence),isTrue);
  });

}
