import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/creative/creative_autonomy_policy.dart';
import 'package:ai_companion_localfirst/core/creative/creative_contract.dart';
import 'package:ai_companion_localfirst/core/creative/creative_delivery.dart';
import 'package:ai_companion_localfirst/core/creative/creative_inspiration_engine.dart';
import 'package:ai_companion_localfirst/core/creative/creative_model_binding.dart';
import 'package:ai_companion_localfirst/core/creative/creative_play.dart';
import 'package:ai_companion_localfirst/core/creative/creative_store.dart';
import 'package:ai_companion_localfirst/core/creative/creative_worker.dart';
import 'package:ai_companion_localfirst/core/creative/creative_workspace.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/features/creative/creative_pages.dart';
import 'creative_agent_test.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late CreativeStore store;
  late DateTime clock;
  const secret = '金色树叶的小灯';
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    // This suite tests creation lifecycle, not timezone-dependent pricing windows.
    await db.setSetting('background_offpeak_enabled', '0');
    store = CreativeStore(db); clock = DateTime(2026, 10, 12, 12);
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key': 'test-key-only'});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      CreativeWorker.preview, (method) async => fixture.nativePreviewResult(method.arguments));
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(CreativeWorker.preview, null);
    await db.closeForTesting();
  });
  Future<void> source([String text = '今天看到金色的树叶，觉得特别好看']) async {
    await (await db.database).insert('messages', {'id': 'source', 'role': 'user',
      'content': text, 'created_at': clock.subtract(const Duration(hours: 1)).millisecondsSinceEpoch});
  }
  Map<String, dynamic> decision(Map<String, Object?> input, {String action = 'start', String kind = 'experience'}) {
    final s = (input['sources'] as List).whereType<Map>().first;
    return {'classification': [{'id': s['id'], 'kind': kind}], 'action': action, 'idea_id': '',
      'brief': secret, 'motive': '我想把最近注意到的颜色做成可以点亮的灯',
      'evidence': [{'id': s['id'], 'quote': s['text']}]};
  }
  Future<Map<String, dynamic>> privateWork({bool ready = false, String ideaId = 'idea'}) async {
    await store.setAutonomyEnabled(true);
    final idea = {'id': ideaId, 'brief': secret, 'motive': '想留下这个颜色',
      'evidence': <Object?>[], 'status': 'building'};
    var work = store.autonomousWork(idea, clock, model: 'deepseek-flash', effort: 'max');
    work.addAll((await CreativeModelBinding.capture()).fields('deepseek-flash'));
    final version = CreativeContract.hash(fixture.repaired);
    if (ready) work = {...work, 'title': secret, 'intro': '点亮树叶', 'status': 'ready',
      'current': version, 'versions': [version], 'completed_request': work['request_id'],
      'completed_at': clock.millisecondsSinceEpoch};
    expect(await store.write({}, work, extra: {
      if (ready) '${CreativeContract.sourcePrefix}$version': fixture.repaired}), true);
    return work;
  }
  CreativeWorker worker(List<Map<String, dynamic>> calls,
          {void Function()? requested, void Function(List<dynamic>)? captureMessages}) =>
      CreativeWorker(db, now: () => clock, clientFactory: (abort) => DeepSeekClient(abortWhen: abort,
        streamClientFactory: () => MockClient((r) async {
          requested?.call();
          captureMessages?.call(jsonDecode(utf8.decode(r.bodyBytes))['messages'] as List);
          return fixture.response(fixture.sse(calls));
        })));
  ChatMessage shareMessage(String id) => ChatMessage(id: id, role: 'assistant', content: '给你做了一盏灯',
    createdAt: clock, isProactive: true);
  Future<Map<String, dynamic>> backup() async =>
      Map<String, dynamic>.from(jsonDecode(jsonEncode(await db.exportAll())) as Map);

  test('default off; ordinary thinking switch does not grant autonomy', () async {
    await source(); await db.setSetting('deep_thinking_enabled', '1');
    var calls = 0;
    final engine = CreativeInspirationEngine(db, reviewer: (m) async { calls++; return decision(m); });
    expect(await engine.maybeThink(now: clock, manual: true), false);
    expect(calls, 0);
    await store.setAutonomyEnabled(true); await db.setSetting('deep_thinking_enabled', '0');
    expect(await engine.maybeThink(now: clock, manual: true), true);
    expect(calls, 1); expect(await store.list(), isEmpty);
    final work = (await store.list(includePrivate: true)).single;
    expect(work['origin'], 'autonomous'); expect(work['original_request'], '');
    expect(work['brief'], secret);
    expect(await store.chatContext(), isNot(contains(secret)));
  });

  test('R29.7.19 first private build receives the idea, only checked effects enter preview', () async {
    const intent = '点亮后叶脉慢慢浮出一只鲸鱼';
    await source();
    await store.setAutonomyEnabled(true);
    final engine = CreativeInspirationEngine(db, reviewer: (input) async =>
        {...decision(input), 'experience': intent});
    expect(await engine.maybeThink(now: clock, manual: true), isTrue);
    final requests = <List<dynamic>>[];
    await worker([fixture.plan(), fixture.write(fixture.repaired), fixture.previewCall(),
      fixture.call('work_finish', {})], captureMessages: requests.add).runOnce();
    final first = requests.first.whereType<Map>().firstWhere((m) => m['role'] == 'user');
    final input = jsonDecode(first['content'] as String) as Map;
    expect(input['creative_brief'], secret);
    expect(input['private_motive'], '我想把最近注意到的颜色做成可以点亮的灯');
    expect(input['original_request'], isEmpty);
    expect(input['intended_experience'], intent);
    final work = (await store.list(includePrivate: true)).single;
    expect(work['status'], 'ready');
    expect(work['experience'], intent);
    final preview = work['preview_experience'] as Map;
    expect((preview['通过的画面检查'] as List).single['text'], '亮了');
    expect(jsonEncode(preview), isNot(contains('叶脉')));
    expect(await store.chatContext(), isNot(contains(intent)));
  });

  test('R29.7.19 an overlapping brief conveys intent without changing commission or proof', () {
    const intent = '松手后潮水退去，露出脚印';
    final state = CreativeWorkspace.create('card', 'request');
    Map request(String origin) {
      final rows = CreativeWorkspace.messages(state, {
        'origin': origin, 'brief': '海边小卡。松手后潮水退去，露出脚印', 'experience': intent,
      });
      return jsonDecode(rows.firstWhere((m) => m['role'] == 'user')['content'] as String) as Map;
    }
    expect(request('autonomous')['intended_experience'], intent);
    expect(request('commission').containsKey('intended_experience'), isFalse);
    expect(state['verification'], isEmpty);
  });

  test('unapproved request cannot become an autonomous commission', () async {
    await source('请帮我做一盏树叶灯'); await store.setAutonomyEnabled(true);
    final engine = CreativeInspirationEngine(db, reviewer: (m) async => decision(m, kind: 'unapproved_request'));
    expect(await engine.maybeThink(now: clock, manual: true), false);
    expect(await store.list(includePrivate: true), isEmpty);
    final state = CreativeContract.decode(await db.getSetting(CreativeAutonomyPolicy.stateKey));
    expect(state['blocked_sources'], isNotEmpty);
    expect(await engine.maybeThink(now: clock.add(const Duration(days: 1)), manual: true), false);
    expect(await store.list(includePrivate: true), isEmpty);
  });

  test('held idea is private, survives JSON backup and requires explicit resume', () async {
    await source(); await store.setAutonomyEnabled(true);
    var calls = 0;
    final engine = CreativeInspirationEngine(db, reviewer: (m) async { calls++; return decision(m, action: 'hold'); });
    expect(await engine.maybeThink(now: clock, manual: true), true);
    final raw = await db.getSetting(CreativeAutonomyPolicy.stateKey);
    expect(raw, contains(secret)); expect(await store.list(), isEmpty);
    await db.importAll(await backup());
    final restored = CreativeContract.decode(await db.getSetting(CreativeAutonomyPolicy.stateKey));
    expect((restored['ideas'] as List).single['brief'], secret);
    expect(restored['suspended'], true);
    expect(await engine.maybeThink(now: clock, manual: true), false); expect(calls, 1);
    final choice = (await store.restoreChoices()).single;
    expect(choice.isIdea, true);
    expect(await store.resumeImported(choice), true);
    final kept = CreativeContract.decode(await db.getSetting(CreativeAutonomyPolicy.stateKey));
    expect(kept['suspended'], true);
    expect(kept['cursor'], restored['cursor']);
    expect((kept['ideas'] as List).single['restore_kept'], true);
    expect(await store.restoreChoices(), isEmpty);
    expect(await engine.maybeThink(now: clock, manual: true), true);
    expect(calls, 2);
  });

  test('a new user turn or toggle roundtrip invalidates in-flight inspiration', () async {
    await source(); await store.setAutonomyEnabled(true);
    final engine = CreativeInspirationEngine(db, reviewer: (m) async {
      await store.setAutonomyEnabled(false); await store.setAutonomyEnabled(true);
      return decision(m);
    });
    expect(await engine.maybeThink(now: clock, manual: true), false);
    expect(await store.list(includePrivate: true), isEmpty);
  });

  test('private finish checks source and never queues ordinary completion', () async {
    final work = await privateWork(); final id = work['id'] as String;
    await worker([fixture.plan(), fixture.write(fixture.repaired), fixture.previewCall(), fixture.call('work_finish', {})]).runOnce();
    final ready = await store.get(id);
    expect(ready['status'], 'ready'); expect(ready['visibility'], 'private');
    expect(ready['completed_request'], ready['request_id']);
    expect(await db.getSetting(CreativeDelivery.key(id)), isNull);
    expect(await store.list(), isEmpty); expect(await store.forMessage(''), isEmpty);
    expect(await store.chatContext(), isNot(contains(secret)));
    expect(() => CreativePlay(db, id).open(), throwsFormatException);
  });

  test('private worker yields to chat without consuming calls, then resumes saved files', () async {
    final work = await privateWork(); var calls = 0;
    final runtime = worker([fixture.plan(), fixture.write(fixture.repaired)], requested: () => calls++);
    await db.tryAcquireLocalLease('chat_turn_lease');
    await runtime.runOnce(); expect(calls, 0);
    await db.releaseLocalLease('chat_turn_lease');
    await runtime.runOnce(); expect(calls, 1);
    final checkpoint = await db.getSetting(CreativeWorkspace.key(work['id'] as String));
    await store.setAutonomyEnabled(false); await runtime.runOnce(); expect(calls, 1);
    expect(await db.getSetting(CreativeWorkspace.key(work['id'] as String)), checkpoint);
  });

  test('chat starting during preview keeps the last checkpoint and prevents private finish', () async {
    final w = await privateWork(); final id = w['id'] as String;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      CreativeWorker.preview, (method) async {
        await db.tryAcquireLocalLease('chat_turn_lease');
        return fixture.nativePreviewResult(method.arguments);
      });
    await worker([fixture.plan(), fixture.write(fixture.repaired), fixture.previewCall(), fixture.call('work_finish', {})]).runOnce();
    final paused = await store.get(id);
    final agent = CreativeContract.decode(await db.getSetting(CreativeWorkspace.key(id)));
    expect(paused['status'], isNot('ready'));
    expect(CreativeWorkspace.files(agent), isNotEmpty);
    expect(agent['verification'], isEmpty);
    expect(await store.list(), isEmpty);
  });

  test('active private files and tool cursor survive full export/import paused', () async {
    final work = await privateWork(); final id = work['id'] as String;
    await worker([fixture.plan(), fixture.write(fixture.repaired)]).runOnce();
    final prior = CreativeContract.decode(await db.getSetting(CreativeWorkspace.key(id)));
    await db.importAll(await backup());
    final restored = await store.get(id);
    final agent = CreativeContract.decode(await db.getSetting(CreativeWorkspace.key(id)));
    expect(restored['status'], 'paused'); expect(restored['preempt'], 'import');
    expect(restored['visibility'], 'private'); expect(agent['files'], prior['files']);
    expect(agent['pending'], prior['pending']); expect(agent['next_tool'], prior['next_tool']);
    expect(agent['verification'], isEmpty); expect(await store.list(), isEmpty);
    final choice = (await store.restoreChoices()).single;
    expect(choice.id, id);
    expect(await store.resumeImported(choice), true);
    expect((await store.get(id))['status'], 'queued');
  });

  test('restore offers only interrupted work and resumes one confirmed draft', () async {
    final first = await privateWork(ideaId: 'first');
    final second = await privateWork(ideaId: 'second');
    final ignored = <String>[];
    for (final entry in <String, Map<String, Object>>{
      'manual': {'status': 'paused', 'preempt': 'user_stop'},
      'budget': {'status': 'paused'},
      'failed': {'status': 'failed'},
      'retired': {'status': 'paused', 'preempt': 'self_retired'},
      'shared': {'visibility': 'shared'},
      'proof': {'recheck_v589': true},
    }.entries) {
      final work = await privateWork(ideaId: entry.key);
      expect(await store.write(work, {...work, ...entry.value}), true);
      ignored.add(work['id'] as String);
    }
    await db.importAll(await backup());
    await db.importAll(await backup());
    final preserved = [for (final id in ignored) await store.get(id)];
    final choices = await store.restoreChoices();
    expect(choices.map((c) => c.id), unorderedEquals([first['id'], second['id']]));
    final selected = choices.firstWhere((c) => c.id == second['id']);
    expect(await store.resumeImported(selected), true);
    expect(await store.resumeImported(selected), false);
    expect((await store.get(first['id'] as String))['status'], 'paused');
    expect((await store.get(second['id'] as String))['status'], 'queued');
    expect([for (final id in ignored) await store.get(id)], preserved);
  });

  test('configuration-paused private work survives two imports and needs a new explicit confirmation', () async {
    final work = await privateWork(ideaId: 'config');
    final id = work['id'] as String;
    expect(await store.write(work, {...work, 'status': 'paused',
      'preempt': 'subscription_config', 'api_profile_id': 'retired',
      'title': secret, 'plan_waits': 3}), true);
    final stopped = await privateWork(ideaId: 'stopped');
    expect(await store.write(stopped, {...stopped, 'status': 'paused',
      'preempt': 'user_stop', 'import_pause_origin': 'subscription_config'}), true);
    await db.importAll(await backup());
    final old = (await store.restoreChoices()).single;
    await db.importAll(await backup());
    expect(await store.resumeImported(old), false);
    final imported = await store.get(id);
    expect(imported['status'], 'paused');
    expect(imported['preempt'], 'import');
    expect(imported['import_pause_origin'], 'subscription_config');
    expect(CreativeAutonomyPolicy.usesPrivateSlot(imported), false);
    final choice = (await store.restoreChoices()).single;
    expect(choice.id, id);
    expect(choice.label, isNot(contains(secret)));
    expect(await store.resumeImported(choice), true);
    expect(await store.resumeImported(choice), false);
    final resumed = await store.get(id);
    expect(resumed['status'], 'queued');
    expect(resumed['api_profile_id'], isNot('retired'));
    expect(resumed.containsKey('import_pause_origin'), false);
    expect(resumed.containsKey('plan_waits'), false);
    expect(resumed['title'], secret);
    expect((await store.get(stopped['id'] as String))['status'], 'paused');
    expect(await store.restoreChoices(), isEmpty);
  });

  test('a legacy import note is required and stale confirmation cannot resume another save', () async {
    final work = await privateWork();
    final id = work['id'] as String;
    final old = {...work, 'status': 'paused', 'preempt': 'import', 'note': '已暂停'};
    expect(await store.write(work, old), true);
    expect(await store.restoreChoices(), isEmpty);
    expect(await store.write(old, {...old, 'note': CreativeContract.importPauseNote}), true);
    final stale = (await store.restoreChoices()).single;
    await store.setAutonomyEnabled(false);
    expect(await store.restoreChoices(), isEmpty);
    await store.setAutonomyEnabled(true);
    expect(await store.resumeImported(stale), false);
    final replacement = (await store.restoreChoices()).single;
    await db.setSetting('runtime_state_epoch_v1', 'another-save');
    expect(await store.resumeImported(replacement), false);
    expect((await store.get(id))['status'], 'paused');
    expect(await store.resumeImported((await store.restoreChoices()).single), true);
  });

  test('resuming a draft respects the current private slot limit', () async {
    final old = await privateWork(ideaId: 'old');
    await db.importAll(await backup());
    for (var i = 0; i < CreativeAutonomyPolicy.maxPrivateWorks; i++) {
      await privateWork(ideaId: 'new-$i');
    }
    final choice = (await store.restoreChoices()).single;
    expect(choice.id, old['id']);
    await expectLater(store.resumeImported(choice), throwsFormatException);
    expect((await store.get(choice.id))['status'], 'paused');
  });

  test('restored private work can compete for sharing without publishing a card or receipt', () async {
    final w = await privateWork(ready: true); final id = w['id'] as String;
    await db.importAll(await backup());
    expect(await store.get(id), w);
    expect((await store.shareCandidates(clock)).single['id'], id);
    expect(await db.getSetting('${CreativeContract.sourcePrefix}${w['current']}'), fixture.repaired);
    expect(await store.claimShare(id, clock), isNotNull);
    expect((await store.get(id))['visibility'], 'private');
    expect(await store.list(), isEmpty);
    final sql = await db.database;
    expect(await sql.query('settings', where: 'key GLOB ?', whereArgs: ['${CreativeContract.receiptPrefix}*']), isEmpty);
    expect(await sql.query('messages', where: "role = 'assistant'"), isEmpty);
  });

  test('repeat imports lift old ready holds but preserve target day, cooldown and unfinished holds', () async {
    final w = await privateWork(ready: true); final id = w['id'] as String;
    final unfinished = await privateWork(ideaId: 'unfinished');
    final tomorrow = DateTime(2026, 10, 13, 12);
    final scheduled = {...w, 'target_day': '2026-10-13', 'share_after': tomorrow.millisecondsSinceEpoch};
    final legacy = {...scheduled, 'preempt': 'import'};
    expect(await store.write(w, legacy), true);
    expect(CreativeAutonomyPolicy.usesPrivateSlot(legacy), isTrue);
    expect((await store.diagnostics())['private_imported_paused'], 0);
    for (var i = 0; i < 2; i++) {
      await db.importAll(await backup());
      expect(await store.get(id), scheduled);
      final paused = await store.get(unfinished['id'] as String);
      expect(paused['status'], 'paused');
      expect(paused['preempt'], 'import');
      expect(await store.list(), isEmpty);
      expect(await store.shareCandidates(tomorrow.subtract(const Duration(minutes: 1))), isEmpty);
      expect((await store.shareCandidates(tomorrow)).single['id'], id);
    }
  });

  test('retired private work stays retired after import and continue', () async {
    final w = await privateWork(ready: true); final id = w['id'] as String;
    await store.write(w, {...w, 'status': 'paused', 'preempt': 'self_retired'});
    await db.importAll(await backup());
    expect(await store.restoreChoices(), isEmpty);
    expect((await store.get(id))['status'], 'paused');
    expect((await store.get(id))['preempt'], 'self_retired');
    expect(await store.shareCandidates(clock), isEmpty);
    expect(await db.getSetting('${CreativeContract.sourcePrefix}${w['current']}'), fixture.repaired);
  });

  test('share visibility, message, receipt and ordinary quota commit together', () async {
    final w = await privateWork(ready: true); final id = w['id'] as String;
    final share = await store.claimShare(id, clock); expect(share, isNotNull);
    expect(await store.list(), isEmpty);
    expect(await db.commitProactiveMessageIfCurrent(message: shareMessage('gift'), evaluationStartedAt: clock,
      creativeShare: share, proactiveTriggerReason: 'creative_share:$id',
      enforceProactiveBudget: true, deliveryAt: clock), isNull);
    expect((await store.get(id))['visibility'], 'shared');
    expect((await store.forMessage('gift')).single['card_kind'], 'delivered');
    expect(await store.shareCandidates(clock.add(const Duration(days: 1))), isEmpty);
    expect(await db.messageById('gift'), isNotNull);
    expect((await (await db.database).query('proactive_history', where: "decision='sent'")).length, 1);
    await db.importAll(await backup());
    expect((await store.list()).single['visibility'], 'shared');
    expect((await store.forMessage('gift')).single['delivered_version'], w['current']);
    expect(await store.shareCandidates(clock.add(const Duration(days: 1))), isEmpty);
  });

  test('toggle or stale selected version cannot publish a private work', () async {
    final w = await privateWork(ready: true); final id = w['id'] as String;
    final share = await store.claimShare(id, clock);
    await store.setAutonomyEnabled(false); await store.setAutonomyEnabled(true);
    expect(await db.commitProactiveMessageIfCurrent(message: shareMessage('stale'), evaluationStartedAt: clock,
      creativeShare: share), 'creative_share_changed');
    expect(await db.messageById('stale'), isNull); expect(await store.list(), isEmpty);
    expect(await store.forMessage('stale'), isEmpty);
  });

  test('chat preemption cannot publish a gift without its message', () async {
    final w = await privateWork(ready: true);
    final share = await store.claimShare(w['id'] as String, clock);
    await db.tryAcquireLocalLease('chat_turn_lease');
    expect(await db.commitProactiveMessageIfCurrent(message: shareMessage('busy'), evaluationStartedAt: clock,
      creativeShare: share), 'chat_turn');
    expect(await store.list(), isEmpty); expect(await db.messageById('busy'), isNull);
  });

  test('missing private source rejects import without replacing data', () async {
    final w = await privateWork(ready: true); final id = w['id'] as String;
    final broken = await backup();
    final tables = broken['tables'] as Map;
    (tables['settings'] as List).removeWhere((r) => r['key'] == '${CreativeContract.sourcePrefix}${w['current']}');
    await expectLater(db.importAll(broken), throwsFormatException);
    expect((await store.get(id))['current'], w['current']);
    expect(await db.getSetting('${CreativeContract.sourcePrefix}${w['current']}'), fixture.repaired);
  });

  test('corrupt private visibility or inspiration state rejects before replacing live data', () async {
    final w = await privateWork(ready: true); final id = w['id'] as String;
    final broken = await backup();
    final rows = (broken['tables'] as Map)['settings'] as List;
    final row = rows.whereType<Map>().singleWhere((r) => r['key'] == CreativeStore.key(id));
    row['value'] = jsonEncode({...w, 'visibility': 'unknown'});
    await expectLater(db.importAll(broken), throwsFormatException);
    expect(await store.get(id), w);
    final other = await backup();
    ((other['tables'] as Map)['settings'] as List).add({
      'key': CreativeAutonomyPolicy.stateKey,
      'value': jsonEncode({'schema': 1, 'ideas': [], 'blocked_sources': 'damaged'})});
    await expectLater(db.importAll(other), throwsFormatException);
    expect(await store.get(id), w); expect(await store.list(), isEmpty);
  });

  test('ordinary message budget rejection leaves private work and receipts untouched', () async {
    final w = await privateWork(ready: true);
    final share = await store.claimShare(w['id'] as String, clock);
    await (await db.database).insert('proactive_history', {
      'id': 'recent-send', 'trigger_reason': 'ordinary', 'decision': 'sent',
      'message_id': 'previous', 'created_at': clock.subtract(const Duration(seconds: 1)).millisecondsSinceEpoch});
    expect(await db.commitProactiveMessageIfCurrent(message: shareMessage('over-budget'), evaluationStartedAt: clock,
      creativeShare: share, proactiveTriggerReason: 'creative_share:${w['id']}',
      enforceProactiveBudget: true, deliveryAt: clock), 'minimum_gap');
    expect(await db.messageById('over-budget'), isNull);
    expect(await store.forMessage('over-budget'), isEmpty); expect(await store.list(), isEmpty);
    expect((await store.get(w['id'] as String))['visibility'], 'private');
  });

  test('old archives keep public works visible and autonomy default off', () async {
    final w = await store.commission(deepThinking: true, requestId: 'old', messageId: 'old-card',
      brief: '旧作品', requestQuote: '旧作品', latestText: '旧作品');
    final legacy = {...w}..remove('origin')..remove('visibility');
    await store.write(w, legacy); await db.importAll(await backup());
    expect((await store.list()).single['id'], w['id']);
    expect(await db.getSetting(CreativeAutonomyPolicy.enabledKey), isNot('1'));
  });

  test('completed card receipt is per commission, not current work status', () async {
    final w = await store.commission(deepThinking: true, requestId: 'first', messageId: 'card1',
      brief: '灯', requestQuote: '灯', latestText: '灯');
    await worker([fixture.plan(), fixture.write(fixture.repaired), fixture.previewCall(), fixture.call('work_finish', {})]).runOnce();
    expect((await store.forMessage('card1')).single['record_completed'], true);
    await store.commission(deepThinking: true, requestId: 'second', messageId: 'card2', workId: w['id'] as String,
      brief: '修改灯', requestQuote: '修改灯', latestText: '修改灯');
    expect((await store.forMessage('card1')).single['record_completed'], true);
    expect((await store.forMessage('card2')).single['record_completed'], false);
    await db.importAll(await backup());
    expect((await store.forMessage('card1')).single['record_completed'], true);
    expect((await store.forMessage('card2')).single['record_completed'], false);
  });

  testWidgets('completed creation badge is visible while card remains collapsed', (tester) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: CreativeWorkCard(
      work: const {'id': 'w', 'title': '作品', 'card_kind': 'progress', 'record_completed': true},
    ))));
    expect(find.text('已完成'), findsOneWidget); expect(find.textContaining('制作记录'), findsNothing);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: CreativeWorkCard(
      work: const {'id': 'w', 'title': '作品', 'card_kind': 'progress',
        'status': 'ready', 'record_completed': false},
    ))));
    expect(find.text('已完成'), findsNothing);
  });
}
