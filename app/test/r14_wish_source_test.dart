import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/wishes/companion_wish.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_engine.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Directory temp;
  late String path;
  late AppDatabase db;
  final now = DateTime.now();
  final at = now.subtract(const Duration(hours: 1));
  const mine = '我最喜欢薄荷绿，因为清爽。';
  const hers = '我喜欢藏蓝，像夜晚的大海。';
  const stop = '我今天先不聊颜色了。';
  late List<WishEvidence> sources;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('r14-wishes');
    path = '${temp.path}/db.sqlite';
    db = await AppDatabase.createForTesting(databaseFactoryFfi, path: path);
  });
  tearDown(() async {
    await db.closeForTesting();
    await temp.delete(recursive: true);
  });

  CompanionWish wish(String id, {String state = 'active'}) => CompanionWish(
    id: id, goal: '想听你最喜欢的颜色和理由', criterion: '最喜欢的颜色和理由',
    route: 'user', reason: '想了解你的喜好', completionKind: 'user_text',
    createdAt: at, updatedAt: at, state: state,
  );

  Future<String> turn({String content = mine}) async {
    final user = ChatMessage(id: 'u', role: 'user', content: content,
        createdAt: at.add(const Duration(minutes: 1)));
    final reply = ChatMessage(id: 'a', role: 'assistant', content: hers,
        createdAt: at.add(const Duration(minutes: 2)));
    final job = await db.createGenerationTurn(user: user, assistantMessageId: reply.id,
        model: 'test', reasoningEffort: 'high');
    final run = (await db.claimGenerationJob(job.id))!;
    expect(await db.completeGenerationJobIfCurrent(jobId: job.id, runToken: run.runToken,
        assistant: reply), isTrue);
    sources = await WishEngine(db).collect(now, wishes: [wish('w')]);
    return job.id;
  }

  CompanionWish review(CompanionWish w, Map update) => WishPolicy.apply(
    wishes: [w], payload: {'updates': [{'id': w.id, ...update}]},
    evidence: sources, catalogIds: {}, now: now, canGenerate: false,
    verifiedExchanges: {w.id}, verifiedProgress: {w.id}, candidateGroups: {w.id: sources},
  ).single;

  CompanionWish progress(CompanionWish w, String key, String text) => review(w, {
    'state': 'unchanged', 'reason_code': 'criterion_unmet',
    'evidence_ids': [key], 'current_progress': text,
  });

  CompanionWish finish(CompanionWish w, {bool joint = false}) => review(w, {
    'state': 'completed', 'same_target': true, 'observed': true, 'confidence': .98,
    'speech_act': joint ? 'conversation_settlement' : 'verified_user_delivery',
    'evidence_id': 'chat:u', 'quote': mine, 'progress': joint ? '$mine$hers' : mine,
    if (joint) 'closing_reply_id': 'chat:a',
    if (joint) 'closing_quote': hers,
  });

  Future<void> save(List<CompanionWish> items) async {
    expect(await db.setSettingsAtomically(WishStore.projection(items)), isTrue);
  }

  test('撤回双方交换时恢复上一条独立进展，用户单独交付保留到用户撤回', () async {
    final job = await turn();
    final prior = progress(wish('pair'), 'chat:u', mine);
    final pair = finish(prior, joint: true);
    final user = finish(wish('user'));
    expect(pair.state, 'completed');
    expect(user.state, 'completed');
    expect(pair.toJson(), isNot(contains('source_history_v1')));
    await save([pair, user]);
    await db.closeForTesting();
    db = await AppDatabase.createForTesting(databaseFactoryFfi, path: path, reopenExisting: true);
    final backup = jsonDecode(jsonEncode(await db.exportAll())) as Map<String, dynamic>;
    await db.importAll(backup);
    expect((await WishStore(db).load()).first.state, 'completed');
    expect(await db.restartLatestCompletedReply('a'), isNotNull);
    expect(await db.getSetting(WishStore.completedKey), isNot(contains('藏蓝')));
    expect(await db.getSetting(WishStore.activeKey), contains('薄荷绿'));
    final restored = await WishStore(db).load();
    expect(restored.first.active, isTrue);
    expect(restored.first.progress, mine);
    expect(restored.last.state, 'completed');
    expect(await db.cancelGenerationJobByUser(job), isTrue);
    expect(await db.getSetting(WishStore.completedKey), '[]');
    expect(await WishStore(db).prompt(includeCompleted: true), isNot(contains('薄荷绿')));
    expect((await WishStore(db).load()).every((w) => w.active && w.progress.isEmpty), isTrue);
  });

  test('先撤回旧进展不误伤独立的新进展，后者撤回也不会复活前者', () async {
    final job = await turn();
    final earlier = progress(wish('w'), 'chat:a', hers);
    final later = progress(earlier, 'chat:u', mine);
    expect(later.progress, mine);
    await save([later]);
    expect(await db.restartLatestCompletedReply('a'), isNotNull);
    expect((await WishStore(db).load()).single.progress, mine);
    expect(await db.getSetting(WishStore.stateKey), isNot(contains('藏蓝')));
    expect(await db.cancelGenerationJobByUser(job), isTrue);
    expect((await WishStore(db).load()).single.progress, isEmpty);
  });

  test('旧愿望数据损坏不应阻断重生，也不覆盖原值', () async {
    await turn();
    const damaged = '{"items":[{"evidence_ids":["chat:a"]';
    await db.setSetting(WishStore.stateKey, damaged);
    expect(await db.restartLatestCompletedReply('a'), isNotNull);
    expect(await db.getSetting(WishStore.stateKey), damaged);
  });

  test('同一消息修订后保留有新版凭据的进展', () async {
    await turn();
    final old = progress(wish('w'), 'chat:u', mine).copyWith(evidenceIds: ['chat:u']);
    await (await db.database).execute(
        "UPDATE messages SET source_revision = source_revision + 1 WHERE id='u'");
    sources = await WishEngine(db).collect(now, wishes: [old]);
    final current = progress(old, 'chat:u', '确认喜欢薄荷绿');
    await save([current]);
    final restored = (await WishStore(db).load()).single;
    expect(restored.progress, '确认喜欢薄荷绿');
    expect(restored.evidenceIds, contains('chat:u'));
    expect(restored.sourceHistory, hasLength(1));
  });

  test('失效消息修订不能继续支撑导入的完成记录或展示投影', () async {
    await turn();
    await save([finish(wish('w'))]);
    await (await db.database).execute("UPDATE messages SET source_revision = source_revision + 1 WHERE id='u'");
    final backup = jsonDecode(jsonEncode(await db.exportAll())) as Map<String, dynamic>;
    await db.importAll(backup);
    expect(await db.getSetting(WishStore.completedKey), '[]');
    expect(await db.getSetting(WishStore.activeKey), isNot(contains('薄荷绿')));
    expect((await WishStore(db).load()).single.active, isTrue);
  });

  test('明确停止与手动暂停不会因撤回而变为可主动联系', () async {
    final job = await turn(content: stop);
    final stopped = review(wish('stop'), {
      'state': 'paused', 'evidence_id': 'chat:u', 'quote': stop, 'progress': stop,
      'observed': true, 'same_target': true, 'confidence': .99,
    });
    expect(stopped.manualHold, isTrue);
    await save([stopped, progress(wish('manual'), 'chat:a', hers)]);
    expect(await WishStore(db).setUserState('manual', 'paused', now: now), isTrue);
    expect(await db.restartLatestCompletedReply('a'), isNotNull);
    expect(await db.cancelGenerationJobByUser(job), isTrue);
    for (final w in await WishStore(db).load()) {
      expect(w.state, 'paused');
      expect(w.manualHold, isTrue);
      expect(w.progress, isEmpty);
      expect(w.mayContact(now), isFalse);
    }
    expect(await WishStore(db).prompt(), isEmpty);
  });

  test('四个名额先给活跃愿望，定向查看和剩余名额仍可展示近况', () async {
    final closed = [for (var i = 0; i < 3; i++) wish('closed$i', state: 'completed')];
    final open = [for (var i = 0; i < 4; i++) wish('open$i')];
    final store = WishStore(db);
    await save([...closed, ...open]);
    final all = await store.prompt(includeCompleted: true, now: now);
    for (final w in open) {
      expect(all, contains('"id":"${w.id}"'));
    }
    expect(all, isNot(contains('closed')));
    expect(await store.prompt(includeCompleted: true, selectedId: 'closed2', now: now),
        contains('"id":"closed2"'));
    await save([...closed, ...open.take(3)]);
    final spare = await store.prompt(includeCompleted: true, now: now);
    expect(spare, contains('"id":"closed0"'));
    expect(spare, isNot(contains('closed1')));
  });
}
