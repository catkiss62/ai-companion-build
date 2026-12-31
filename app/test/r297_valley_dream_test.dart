import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/world_book_turn_context.dart';
import 'package:ai_companion_localfirst/core/self/dream_contract.dart';
import 'package:ai_companion_localfirst/core/memory/valley_memory_origin.dart';
import 'package:ai_companion_localfirst/core/self/dream_material.dart';
import 'package:ai_companion_localfirst/core/self/dream_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final now = DateTime(2026, 12, 29, 12);
  const catchText = '你在拉拉米山谷钓到了一条鲫鱼，收进了背包。';
  const ordinary = '游戏厅是小游戏，鱼缸岛是社交，拉拉米山谷是小镇经营。';
  const thought = '我享受收竿前等待的那一会儿。';
  DreamSource source(String id, String text, {bool cast = false}) => DreamSource(
    id: 'chat:$id', kind: cast ? 'assistant_text' : 'user_text',
    text: text, at: now.millisecondsSinceEpoch, fresh: true, valleyCast: cast,
  );
  Map<String, dynamic> update(DreamSource row, {Map<String, dynamic> state = const {},
      String view = thought, String? quote}) => DreamContract.apply(
    state: state, now: now, sources: [row],
    payload: {
      'changes': [
        {
          'id': 'own_pace', 'action': 'upsert', 'domain': 'general',
          'stance': 'tentative', 'basis': 'new_experience',
          'understanding': view, 'choice': '', 'uncertainty': '',
          'reason': '尝试分清自己在意的部分。',
          'game_source': '拉拉米山谷', // A proposed scope never grants authority.
          'evidence': [
            {'id': row.id, 'role': 'support', 'quote': quote ?? row.text},
          ],
        },
      ],
    },
  )!;

  test('整理依据已核验的游戏出处，修订不把山谷理解带进日常或其他游戏', () {
    final initial = update(source('u', catchText), quote: '钓到了一条鲫鱼');
    final views = DreamContract.records(initial['insights']);
    expect(views.single['game_source'], '拉拉米山谷');
    expect(views.single['domain'], 'play');
    expect(DreamContract.prompt(views), isEmpty);
    expect(DreamContract.prompt(views, game: true), isEmpty);
    expect(DreamContract.prompt(views, valley: true), contains(thought));
    expect(DreamContract.prompt(views, valley: true), contains('拉拉米山谷'));
    final next = update(source('a', '我钓到了一条鲫鱼，放进背包了。', cast: true),
        state: initial, view: '我也享受猜测鱼种的乐趣。');
    final revised = DreamContract.records(next['insights']).single;
    expect(revised['revision'], 2);
    expect(revised['game_source'], '拉拉米山谷');
    expect(DreamContract.records(next['history']).single['game_source'], '拉拉米山谷');
    expect(source('a', '我钓到了一条鲫鱼，放进背包了。').valley, isFalse);
    expect(source('a', '今天一起聊了聊早餐。', cast: true).valley, isFalse);
  });

  test('普通山谷与项目分工不因模型自填标签隔离，游戏经历不改写已有通用理解', () {
    for (final text in [ordinary, '山谷里的风景适合散步。']) {
      final original = update(source('u', text), view: '我愿意和用户分清不同的场景。');
      final next = update(source('other', catchText), state: original);
      final view = DreamContract.records(next['insights']).single;
      expect(view.containsKey('game_source'), isFalse);
      expect(view['revision'], 1);
      expect(DreamContract.prompt([view]), contains('不同的场景'));
    }
  });

  test('R29.7.18 verified escape, short reply and independent dinner keep separate dream evidence', () {
    DreamSource saved(String text, String role, {bool verified = true}) => DreamStore.chatSource({
      'id': 'short', 'role': role, 'content': text, 'created_at': now.millisecondsSinceEpoch,
      'worldbook_context_json': WorldBookTurnContext(valleyCast: verified)
          .encode(verifiedClause: ValleyMemoryOrigin.answerClause(text, '鲫鱼')),
    }, fresh: true)!;
    for (final text in ['「鲫鱼」跑掉了。', '鲫鱼。', '鲫鱼又溜了。']) {
      expect(saved(text, 'assistant').valley, isTrue);
      expect(saved(text, 'assistant').toJson()['game_source'], ValleyMemoryOrigin.tag);
      expect(saved(text, 'user').valley, isFalse);
      expect(saved(text, 'assistant', verified: false).valley, isFalse);
    }
    final mixed = saved('鲫鱼又溜了。今晚一起吃面。', 'assistant');
    final game = DreamContract.records(update(mixed, quote: '鲫鱼又溜了')['insights']).single;
    expect(game['game_source'], ValleyMemoryOrigin.tag);
    for (final quote in ['今晚一起吃面', '今晚一起吃面。']) {
      final meal = DreamContract.records(update(mixed, quote: quote,
          view: '我喜欢一起讨论晚饭吃什么。')['insights']).single;
      expect(meal.containsKey('game_source'), isFalse);
      expect(DreamContract.valleyInsight(meal, {mixed.id: mixed}), isFalse);
    }
  });

  test('没有游戏名的短答只沿用本轮助手已核对的来源，撤去标记会改变证据指纹', () {
    DreamSource saved(String role, bool verified) => DreamStore.chatSource({
      'id': 'cast', 'role': role, 'content': '我钓到了一条鲫鱼，放进背包了。',
      'created_at': now.millisecondsSinceEpoch,
      'worldbook_context_json': WorldBookTurnContext(valleyCast: verified).encode(),
    })!;
    final cast = saved('assistant', true);
    expect(cast.valley, isTrue);
    expect(saved('user', true).valley, isFalse);
    expect(saved('assistant', false).valley, isFalse);
    expect(saved('assistant', false).fingerprint, isNot(cast.fingerprint));
  });

  test('夜间和每周背景保留游戏来源，旧理解按有效原文只读核实，删除证据即停用', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    await db.setSetting(DreamStore.enabledKey, '1');
    final sql = await db.database;
    await db.insertMessage(ChatMessage(id: 'u', role: 'user', content: catchText,
        createdAt: now.subtract(const Duration(minutes: 1))));
    await sql.insert('memory_items', {
      'id': 'shared', 'kind': 'shared_experience', 'content': catchText,
      'tags': '拉拉米山谷|游戏', 'source': 'conversation_turn:u',
      'created_at': now.millisecondsSinceEpoch, 'updated_at': now.millisecondsSinceEpoch,
    });
    for (final weekly in [false, true]) {
      final batch = await DreamMaterial.collect(db, {}, now, weekly: weekly);
      final background = batch.background.singleWhere((r) => r['text'] == catchText);
      expect(background['game_source'], '拉拉米山谷');
      expect(background['evidence_allowed'], isFalse);
      expect(batch.sources.single.toJson()['game_source'], '拉拉米山谷');
    }

    final batch = await DreamMaterial.collect(db, {}, now, weekly: false);
    final previous = update(batch.sources.single);
    final old = DreamContract.records(previous['insights']).single..remove('game_source');
    final raw = jsonEncode({'insights': [old]});
    final revised = update(batch.sources.single, state: {'insights': [old]},
        view: '我喜欢在收竿时猜背包里的收获。');
    expect(DreamContract.records(revised['history']).single['game_source'], '拉拉米山谷');
    await db.setSetting(DreamStore.stateKey, raw);
    final store = DreamStore(db);
    expect(await store.prompt(), isEmpty);
    expect(await store.prompt(valley: true), contains(thought));
    expect(await store.prompt(valley: true, roleplay: true), isEmpty);
    expect(await db.getSetting(DreamStore.stateKey), raw);
    await sql.delete('messages', where: 'id=?', whereArgs: ['u']);
    expect(await store.prompt(valley: true), isEmpty);
  });
}
