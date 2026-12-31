import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/turn_execution_contract.dart';
import 'package:ai_companion_localfirst/core/agent/turn_execution_store.dart';
import 'package:ai_companion_localfirst/core/agent/turn_task_intent.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_conversation_context.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_conversation_target.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_timed_play_task.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_toy_activity.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const catalog = '小游戏: fishing·海边钓鱼，抛竿卖鱼·作者 | white_room·白房间自由输入互动叙事·作者';
  final now = DateTime(2026, 12, 26, 18);
  final empty = CedarToyActivityState(activeGameId:'', sessions:const {}, updatedAt:now);
  TurnTaskQuestionSet questions(String text) => TurnTaskQuestionSet(
      userText:text, state:empty, catalog:catalog, works:const []);

  test('question, withdrawal and genuine request are distinct even with a wrong semantic answer', () {
    for (final row in {
      '请问游戏能暂停吗？':true, '能不能暂停一下？':true, '游戏支持暂停吗？':true,
      '这局先不要暂停':true, '暂停游戏，算了，别停':true, '暂停一下，我撤回刚才的指令':true,
      '先暂停，算了当我没说':true, '只是问问能不能帮我暂停':true,
      '可以帮我暂停一下吗？':false, '请暂停':false, '先暂停这局，歌就不用了':false,
      '能不能帮我暂停一下？':false, '能暂停吗？那就先暂停吧':false,
    }.entries) {
      final q=questions(row.key);
      final answer={'task_game':'pause','task_game_target':'g0','task_creative':'none'};
      final intent=q.interpret(answer);
      expect(intent.gameExecutionResolved,!row.value,reason:row.key);
      expect(q.reviewed(intent,answer).gameExecutionResolved,!row.value,reason:row.key);
    }
  });

  // Exercise the final transaction with a deliberately wrong, authorized
  // control. This also covers the path without a semantic classification.
  for (final entry in {
    '请问可以暂停吗？':'pause',
    '暂停并让出，算了，不用了':'pause_and_release',
    '可以帮我暂停一下吗？':'pause',
  }.entries) {
    test('control transaction checks the actual user source: ${entry.key}', () async {
      const channel=MethodChannel('ai_companion/system');
      final messenger=TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel,(call) async =>
          call.method=='runtimeProcessEpoch'?'r19-intent':null);
      addTearDown(()=>messenger.setMockMethodCallHandler(channel,null));
      final db=await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      final store=CedarToyActivityStore(db);
      final session=await store.recordGuide(gameId:'fishing', guide:'单人游戏，start 开始，cast 抛竿。');
      final pending=await db.createGenerationTurn(
          user:ChatMessage(id:'user', role:'user',content:entry.key,createdAt:now),
          assistantMessageId:'reply',model:'fixture-first',reasoningEffort:'high');
      final job=(await db.claimGenerationJob(pending.id))!;
      final attempt=(await db.captureGenerationAttemptFence(job))!;
      final original=await db.getSetting(CedarToyActivityStore.userControlRevisionKey);
      final intent=TurnTaskIntent(available:true,gameId:'fishing',sessionId:session.id,gameAction:entry.value);
      final effects=TurnExecutionStore(db);
      expect(await effects.saveGoals(attempt,intent.goals('user')),isTrue);
      final outcome=await store.applyControl(operation:entry.value,gameId:'fishing',
          sessionId:session.id,attemptFence:attempt);
      if (entry.key.contains('帮我')) {
        expect(outcome.state,LocalEffectAdmissionState.create);
        expect((await store.loadSession('fishing'))!.phase,CedarActivityPhase.paused);
      } else {
        expect(outcome.state,LocalEffectAdmissionState.blocked);
        expect(await effects.readEffect('user',TurnEffectSlot.cedarControl),isNull);
        expect(await db.getSetting(CedarToyActivityStore.userControlRevisionKey),original);
        expect((await store.loadSession('fishing'))!.phase,session.phase);
        await store.pause();
        expect((await store.loadSession('fishing'))!.phase,CedarActivityPhase.paused);
      }
    });
  }

  test('R29.7.18 only current ordinary user remarks inform game selection, in order', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    Future<void> say(int minutes, String content, {bool roleplay = false}) async {
      await db.insertMessage(ChatMessage(id:'choice-$minutes', role:'user',
          content:content, createdAt: now.subtract(Duration(minutes:minutes)),
          worldBookContextJson: roleplay ? '{"roleplay_session_id":"fiction"}' : ''));
    }
    Future<String> load() => CedarConversationContext.selection(db, now, catalog);
    await say(1440, '去玩白房间吧');
    await say(11, '这局去玩白房间吧', roleplay:true);
    await say(-1, '现在玩白房间吧');
    await say(7, '群友说：“去玩白房间吧。”');
    await say(6, '今天如果去吃火锅');
    expect(await load(), isEmpty);
    await say(5, '去玩白房间吧');
    await say(4, '别玩白房间了');
    await say(3, '白房间的游戏画面很漂亮');
    await say(2, '去玩白房间吧，别玩白房间了');
    await say(1, '算了。');
    final history = (jsonDecode(await load()) as List).cast<Map>();
    expect(history, hasLength(5));
    expect(history.first['mentions'], ['white_room']);
    expect(history[1]['excluded'], ['white_room']);
    expect(history[1].containsKey('mentions'), isFalse);
    expect(history[2]['text'], '白房间的游戏画面很漂亮');
    expect(history[3]['excluded'], ['white_room']);
    expect(history[3].containsKey('mentions'), isFalse);
    expect(history.last['text'], '算了。');
    await db.setSetting('conversation_context_reset_at', now.millisecondsSinceEpoch.toString());
    expect(await load(), isEmpty);
    expect((await db.recentMessages()).any((m) => m.content == '别玩白房间了'), isTrue);
  });

  test('explicit exclusion beats inherited choice, alias, planner and fallback guesses', () {
    String target(String text,{String old='去钓鱼'}) => CedarConversationTarget.recentGameId(
        latestUserText:text,now:now,catalog:catalog,previous:[
          ChatMessage(id:'prev',role:'user',content:old,createdAt:now.subtract(const Duration(minutes:1)))]);
    for (final text in ['别再玩钓鱼了，换个游戏','除了钓鱼，玩什么都行','海边钓鱼先不玩了','别玩 fishing']) {
      expect(target(text),isEmpty,reason:text);
      expect(CedarToyActivityStore.catalogMentionedGameId(text,catalog),isEmpty);
      final excluded=CedarConversationTarget.exclusions(text,catalog,const {});
      expect(excluded,{'fishing'});
      for (final game in ['fishing','white_room']) {
        expect(CedarConversationTarget.conflictsWithPlan(targetGameId:'',excludedGameIds:excluded,
            calls:[(toolId:'cedar_toy.play',gameId:game)]),game=='fishing');
      }
      final q=questions(text);
      final key=q.games.entries.firstWhere((e)=>e.value.id=='fishing').key;
      final wrong={'task_game':'play','task_game_target':key,'task_creative':'none'};
      final intent=q.interpret(wrong);
      expect(intent.gameExecutionResolved,isFalse);
      expect(q.reviewed(intent,wrong).gameExecutionResolved,isFalse);
    }
    expect(target('去吧',old:'这回不玩钓鱼'),isEmpty);
    expect(target('换个游戏'),isEmpty);
    expect(target('别玩海边钓鱼，玩白房间'), 'white_room');
    expect(target('除了钓鱼，别的都不玩'), 'fishing');
    expect(target('不玩钓鱼了，算了还是玩钓鱼吧'), 'fishing');
    expect(target('走吧'), 'fishing');
  });

  test('the intent list and tool share bounded verbatim duration spans', () {
    for (final entry in {'半小时':30,'半个小时':30,'half an hour':30,'一刻钟':15,
      '三十分钟':30,'十 分钟':10,'10 分':10,'五分':5,'15 mins':15,'5 MINUTES':5}.entries) {
      final text='去玩${entry.key}吧';
      final q=questions(text);
      expect(q.durations,{'d0':entry.key});
      expect(CedarTimedPlayTaskStore.hasDuration(text),isTrue);
      final intent=q.interpret({'task_game':'play','task_creative':'none','task_duration':'d0'});
      expect(intent.minutes,entry.value,reason:text);
      expect(intent.durationText,entry.key);
      expect(CedarTimedPlayTaskStore.durationMinutes(entry.key,text),entry.value);
    }
    expect(questions('不是10分钟，玩20分钟，20分钟哦').durations,{'d0':'10分钟','d1':'20分钟'});
    expect(CedarTimedPlayTaskStore.durationMinutes('5分钟','玩35分钟'),isNull);
    expect(CedarTimedPlayTaskStore.durationMinutes('十分钟','玩三十分钟'),isNull);
    for (final text in ['玩0分钟','玩31分钟','1005分钟','0.5分钟','玩三十一分钟','三点十分','得分之和']) {
      expect(CedarTimedPlayTaskStore.hasDuration(text),isFalse,reason:text);
      expect(questions(text).durations,isEmpty);
    }
  });
}
