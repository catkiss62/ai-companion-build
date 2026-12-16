import 'dart:io';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/creative/creative_autonomy_policy.dart';
import 'package:ai_companion_localfirst/core/creative/creative_contract.dart';
import 'package:ai_companion_localfirst/core/creative/creative_inspiration_engine.dart';
import 'package:ai_companion_localfirst/core/creative/creative_store.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late CreativeStore store;
  late DateTime clock;
  const html = '<p>A little light</p>';

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    store = CreativeStore(db);
    clock = DateTime(2026, 10, 12, 12);
    await store.setAutonomyEnabled(true);
    await db.insertMessage(ChatMessage(id:'source',role:'user',content:'今天看到金色的树叶，觉得特别好看',
      createdAt:clock.subtract(const Duration(hours: 1))));
  });
  tearDown(() async => db.closeForTesting());

  Future<Map<String, dynamic>> privateWork(String ideaId, {bool shared = false, bool unfinished = false}) async {
    final work = store.autonomousWork({
      'id': ideaId, 'brief': '树叶小灯', 'motive': '想留下这个颜色', 'evidence': <Object?>[],
    }, clock, model: 'deepseek-flash', effort: 'max');
    if (unfinished) {
      expect(await store.write({}, work), true);
      return work;
    }
    final version = CreativeContract.hash(html);
    final ready = {...work, 'status': 'ready', 'visibility': shared ? 'shared' : 'private',
      'current': version, 'versions': [version], 'completed_request': work['request_id'],
      'completed_at': clock.millisecondsSinceEpoch};
    expect(await store.write({}, ready, extra: {'${CreativeContract.sourcePrefix}$version': html}), true);
    return ready;
  }

  Map<String, dynamic> start(Map<String, Object?> input) {
    final source = (input['sources'] as List).whereType<Map>().first;
    return {'classification': [{'id': source['id'], 'kind': 'experience'}],
      'action': 'start', 'idea_id': '', 'brief': '落叶的颜色', 'motive': '想把新见到的颜色留下',
      'evidence': [{'id': source['id'], 'quote': source['text']}]};
  }

  for (final wait in [1, 45]) {
    test('blocked inspiration keeps the same sources and waits at least half an hour (retry $wait min)', () async {
      final before = await db.getSetting(CreativeAutonomyPolicy.stateKey);
      final batches = <List<Object?>>[];
      final engine = CreativeInspirationEngine(db, reviewer: (input) async {
        batches.add((input['sources'] as List).whereType<Map>().map((s) => s['id']).toList());
        if (batches.length == 1) {
          throw CreativePlanBlocked('transient', retryAfter: Duration(minutes: wait));
        }
        return {'action': 'none'};
      });
      expect(await engine.maybeThink(now: clock), false);
      expect(await db.getSetting(CreativeAutonomyPolicy.stateKey), before);
      expect(batches, hasLength(1));
      expect(batches.first, isNotEmpty);
      final next = clock.add(Duration(minutes: wait < 30 ? 30 : wait));
      expect(await engine.maybeThink(now: next.subtract(const Duration(seconds: 1))), false);
      expect(batches, hasLength(1));
      expect(await engine.maybeThink(now: next), true);
      expect(batches, hasLength(2));
      expect(batches.last, batches.first);
    });
  }

  test('a repeated-experience nudge is optional, stable and shows just one mechanism', () {
    const examples = ['熟悉以后','不同次序','停下动作','对应的痕迹'];
    expect(CreativeInspirationEngine.variationHint('0000',2),isNull);
    expect(CreativeInspirationEngine.variationHint('0100',3),isNull);
    final variants = <String>{};
    for (var i=0;i<examples.length;i++) {
      final key = '000${i}';
      final hint = CreativeInspirationEngine.variationHint(key,3)!;
      expect(examples.where(hint.contains), [examples[i]]);
      expect(hint, contains('完全跳过'));
      expect(CreativeInspirationEngine.variationHint(key,3),hint);
      variants.add(hint);
    }
    expect(variants,hasLength(examples.length));
  });

  test('inspiration sees shared and private forms without a feedback scoring field', () async {
    await privateWork('published-card', shared: true);
    await privateWork('private-card');
    var reviewed = false;
    await CreativeInspirationEngine(db, reviewer: (input) async {
      reviewed = true;
      final recent = (input['recent_works'] as List).whereType<Map>().toList();
      expect(recent, hasLength(2));
      expect(recent.map((w) => w['visibility']), containsAll(['shared', 'private']));
      expect(recent.every((w) => w['experience'] == '树叶小灯' && !w.containsKey('brief')), isTrue);
      expect(recent.any((w) => w.containsKey('feedback') || w.containsKey('rating')), isFalse);
      return {'action': 'none'};
    }).maybeThink(now: clock, manual: true);
    expect(reviewed, isTrue);
  });

  test('restored work with a legacy nonnumeric completion time uses its known update time', () async {
    final first = await privateWork('legacy', shared:true);
    final second = await privateWork('dated', shared:true);
    final later = clock.add(const Duration(minutes: 7));
    expect(await store.write(first,{...first, 'intro':'晚一件', 'completed_at':'旧字段',
      'updated':later.millisecondsSinceEpoch}), true);
    expect(await store.write(second,{...second, 'intro':'早一件'}), true);
    await db.importAll(Map<String,dynamic>.from(jsonDecode(jsonEncode(await db.exportAll()))));
    await db.insertMessage(ChatMessage(id:'fresh',role:'user',content:'刚在公园捡到一颗松果',createdAt:later));
    var reviewed = false;
    final engine = CreativeInspirationEngine(db,reviewer:(input) async {
      reviewed = true;
      expect((input['recent_works'] as List).map((w) => w['experience']), ['晚一件','早一件']);
      return {'action':'none'};
    });
    expect(await engine.maybeThink(now:later, manual:true),true);
    expect(reviewed,true);
  });

  test('restored chat and webpages wait; fresh chat can inspire work without resuming unfinished imports', () async {
    final when = clock.subtract(const Duration(hours:1));
    final oldPage = {'id':'za','fingerprint':'za','title':'旧页','summary':'归档前已读',
      'url':'https://example.org/a','source_domain':'example.org','provider':'fixture','drive_key':'curiosity',
      'intent_action':'read','action_run_id':'fixture','discovered_at':when.millisecondsSinceEpoch,
      'expires_at':clock.add(const Duration(days:1)).millisecondsSinceEpoch,'read_at':when.millisecondsSinceEpoch,
      'read_state':'verified','semantic_state':'valid','lifecycle_state':'shared'};
    final sql = await db.database;
    await sql.insert('public_web_candidates',oldPage);
    await sql.insert('public_web_candidates',{...oldPage,'id':'zb','fingerprint':'zb'});
    for (var i=0;i<CreativeAutonomyPolicy.maxPrivateWorks;i++) {
      await privateWork('imported-$i', unfinished: true);
    }
    await db.setSetting(CreativeAutonomyPolicy.stateKey,jsonEncode({'schema':1,'ideas':[{
      'id':'frozen','motive':'旧想法','brief':'旧作品','status':'held','evidence':[]}
    ]}));
    await db.importAll(Map<String,dynamic>.from(jsonDecode(jsonEncode(await db.exportAll()))));
    var calls=0;
    final engine=CreativeInspirationEngine(db,reviewer:(m) async {
      calls++;
      expect((m['ideas'] as List),isEmpty);
      expect((m['private_works'] as List),isEmpty);
      final input=(m['sources'] as List).whereType<Map>().map((r)=>r['id']).toList();
      expect(input,['chat:after']);
      return start(m);
    });
    await db.setSetting('background_offpeak_enabled','0');
    expect(await engine.maybeThink(now:clock),false);
    expect(calls,0);
    expect((await store.diagnostics())['private_imported_paused'],8);
    await db.insertMessage(ChatMessage(id:'after',role:'user',content:'我看到玻璃上映着雨树的影子',createdAt:when));
    final bad=CreativeInspirationEngine(db,reviewer:(_) async => throw Exception('offline'));
    expect(await bad.maybeThink(now:clock),false);
    final paused=CreativeContract.decode(await db.getSetting(CreativeAutonomyPolicy.stateKey));
    expect((paused['ideas'] as List).single['id'],'frozen');
    expect(await engine.maybeThink(now:clock.add(const Duration(hours:1))),true);
    expect(calls,1);
    final works=await store.list(includePrivate:true);
    expect(works.where((item)=>item['preempt']=='import' && item['status']=='paused'),hasLength(8));
    expect(works.where((item)=>item['status']=='queued'),hasLength(1));
    expect(await store.shareCandidates(clock),isEmpty);
    final finalState=CreativeContract.decode(await db.getSetting(CreativeAutonomyPolicy.stateKey));
    expect((finalState['ideas'] as List).first['restore_frozen'],true);
  });

  test('a batch of excluded post-restore messages advances before new experience; no empty model calls', () async {
    await db.importAll(Map<String,dynamic>.from(jsonDecode(jsonEncode(await db.exportAll()))));
    final sql=await db.database;
    final base=clock.millisecondsSinceEpoch;
    final cursor=CreativeContract.decode(await db.getSetting(CreativeAutonomyPolicy.stateKey))['cursor'];
    final seq=cursor['chat_seq'] as int;
    await sql.transaction((txn) async {
      for(var i=0;i<240;i++) {
        await txn.insert('messages',{'id':'s$i','role':'system','created_at':base,'content':'system',
          'source_ingest_seq':seq+i+1});
      }
    });
    await db.insertMessage(ChatMessage(id:'new',role:'user',content:'这阵风把窗帘吹得像层层的波浪',createdAt:clock));
    var calls=0;
    final engine=CreativeInspirationEngine(db,reviewer:(m) async {
      calls++;
      expect((m['sources'] as List).single['id'],'chat:new');
      return start(m);
    });
    expect(await engine.maybeThink(now:clock,manual:true),false);
    final advanced=CreativeContract.decode(await db.getSetting(CreativeAutonomyPolicy.stateKey))['cursor'];
    expect(advanced['chat_seq'],seq+240);
    expect(calls,0);
    expect(await engine.maybeThink(now:clock,manual:true),true);
    expect(calls,1);
  });

  test('an already suspended +537 database establishes its boundary on first open', () async {
    final dir=await Directory.systemTemp.createTemp('whale-legacy-inspiration');
    addTearDown(()=>dir.delete(recursive:true));
    final path='${dir.path}/old.sqlite';
    final old=await AppDatabase.createForTesting(databaseFactoryFfi,path:path);
    await old.setSetting(CreativeAutonomyPolicy.stateKey,'{ "schema":1,"ideas":[],"suspended":true }');
    await old.setSetting(CreativeAutonomyPolicy.enabledKey,'1');
    await old.insertMessage(ChatMessage(id:'old',role:'user',content:'上个版本已经有的旧文字',createdAt:clock));
    await old.closeForTesting();
    final reopened=await AppDatabase.createForTesting(databaseFactoryFfi,path:path,reopenExisting:true);
    addTearDown(reopened.closeForTesting);
    var calls=0;
    final engine=CreativeInspirationEngine(reopened,reviewer:(m) async {
      calls++; expect((m['sources'] as List).single['id'],'chat:new'); return start(m);
    });
    expect(await engine.maybeThink(now:clock,manual:true),false);
    expect(calls,0);
    await reopened.insertMessage(ChatMessage(id:'new',role:'user',content:'刚发现窗子上有一团松软的羽毛',createdAt:clock));
    expect(await engine.maybeThink(now:clock,manual:true),true);
    expect(calls,1);
  });

  test('private work outlives its clipped idea and can retire to release a private slot', () async {
    final old = await privateWork('old-idea');
    for (var i = 1; i < CreativeAutonomyPolicy.maxPrivateWorks; i++) {
      await privateWork('private-$i');
    }
    // This is the state after newer held ideas have displaced the old idea.
    await db.setSetting(CreativeAutonomyPolicy.stateKey, jsonEncode({
      'schema': 1, 'ideas': List.generate(CreativeAutonomyPolicy.maxIdeas, (i) => {
        'id': 'held-$i', 'brief': '新构思$i', 'motive': '暂时留着',
        'evidence': <Object?>[], 'status': 'held',
      }),
    }));
    expect(await CreativeInspirationEngine(db, reviewer: (input) async => start(input))
      .maybeThink(now: clock, manual: true), false);
    final retiring = CreativeInspirationEngine(db, reviewer: (input) async {
      expect((input['ideas'] as List).whereType<Map>().any((i) => i['id'] == 'old-idea'), false);
      expect((input['private_works'] as List).whereType<Map>().any((w) => w['idea_id'] == 'old-idea'), true);
      return {'action': 'retire', 'idea_id': 'old-idea'};
    });
    expect(await retiring.maybeThink(now: clock, manual: true), true);
    final retired = await store.get(old['id'] as String);
    expect(retired['status'], 'paused');
    expect(retired['preempt'], 'self_retired');
    expect(retired['visibility'], 'private');
    expect(retired['current'], old['current']);
    expect(await db.getSetting('${CreativeContract.sourcePrefix}${old['current']}'), html);

    await db.insertMessage(ChatMessage(id:'new-source',role:'user',content:'又看到一片红色的叶子',
      createdAt:clock.add(const Duration(minutes: 1))));
    expect(await CreativeInspirationEngine(db, reviewer: (input) async => start(input))
      .maybeThink(now: clock.add(const Duration(minutes: 2)), manual: true), true);
    final works = await store.list(includePrivate: true);
    expect(works.where((w) => w['preempt'] != 'self_retired').length, CreativeAutonomyPolicy.maxPrivateWorks);
    expect(works.where((w) => w['status'] == 'queued'), hasLength(1));
  });

  test('resuming a commission during inspiration keeps the user task ahead of new private work', () async {
    final commission = await store.commission(deepThinking: true, requestId: 'paused-commission',
      messageId: 'commission-card', brief: '做一盏灯', requestQuote: '做一盏灯', latestText: '做一盏灯');
    await store.stop(commission['id'] as String);
    final engine = CreativeInspirationEngine(db, reviewer: (input) async {
      await store.resume(commission['id'] as String);
      return start(input);
    });
    expect(await engine.maybeThink(now: clock, manual: true), false);
    final works = await store.list(includePrivate: true);
    expect(works, hasLength(1));
    expect(works.single['id'], commission['id']);
    expect(works.single['status'], 'queued');
    expect(CreativeContract.decode(await db.getSetting(CreativeAutonomyPolicy.stateKey)), isEmpty);
  });

  test('private-work capacity is checked again when an inspiration result commits', () async {
    for (var i = 0; i < CreativeAutonomyPolicy.maxPrivateWorks - 1; i++) {
      await privateWork('existing-$i');
    }
    final engine = CreativeInspirationEngine(db, reviewer: (input) async {
      await privateWork('last-slot');
      return start(input);
    });
    expect(await engine.maybeThink(now: clock, manual: true), false);
    final works = await store.list(includePrivate: true);
    expect(works, hasLength(CreativeAutonomyPolicy.maxPrivateWorks));
    expect(works.every((work) => work['status'] == 'ready'), true);
    expect(CreativeContract.decode(await db.getSetting(CreativeAutonomyPolicy.stateKey)), isEmpty);
  });

  for (final reversed in [false, true]) {
    test('conflicting request classification remains blocked in ${reversed ? 'reverse' : 'forward'} order', () async {
      String sourceId = '';
      final engine = CreativeInspirationEngine(db, reviewer: (input) async {
        final result = start(input);
        sourceId = ((input['sources'] as List).first as Map)['id'] as String;
        final classifications = [
          {'id': sourceId, 'kind': 'unapproved_request'},
          {'id': sourceId, 'kind': 'experience'},
        ];
        return {...result, 'classification': reversed ? classifications.reversed.toList() : classifications};
      });
      expect(await engine.maybeThink(now: clock, manual: true), false);
      expect(await store.list(includePrivate: true), isEmpty);
      final state = CreativeContract.decode(await db.getSetting(CreativeAutonomyPolicy.stateKey));
      expect(state['blocked_sources'], hasLength(1));
      expect(state['ideas'], isEmpty);
      final next = CreativeInspirationEngine(db, reviewer: (_) async {
        fail('the rejected source must not be reclassified on the next review');
      });
      expect(await next.maybeThink(now: clock.add(const Duration(hours: 7)), manual: true), false);
    });
  }

  test('equal classification duplicates are compatible but conflicting non-request rows cannot start work', () async {
    final uncertain = CreativeInspirationEngine(db, reviewer: (input) async {
      final result = start(input);
      final source = ((input['sources'] as List).first as Map)['id'];
      return {...result, 'classification': [
        {'id': source, 'kind': 'other'}, {'id': source, 'kind': 'experience'},
      ]};
    });
    expect(await uncertain.maybeThink(now: clock, manual: true), false);
    expect(await store.list(includePrivate: true), isEmpty);
    final repeated = CreativeInspirationEngine(db, reviewer: (input) async {
      final result = start(input);
      final row = (result['classification'] as List).single;
      return {...result, 'classification': [row, row]};
    });
    expect(await repeated.maybeThink(now: clock, manual: true), true);
    expect(await store.list(includePrivate: true), hasLength(1));
  });

  test('retirement cannot target a shared gift or a commissioned work', () async {
    final shared = await privateWork('shared-idea', shared: true);
    final gift = await privateWork('scheduled-idea');
    final scheduled = {...gift, 'target_day': '2026-10-13'};
    expect(await store.write(gift, scheduled), isTrue);
    final commission = await store.commission(deepThinking: true, requestId: 'commission',
      messageId: 'commission-card', brief: '灯', requestQuote: '灯', latestText: '灯');
    await store.write(commission, {...commission, 'status': 'paused', 'idea_id': 'commission-idea',
      'visibility': 'private'});
    for (final ideaId in ['shared-idea', 'scheduled-idea', 'commission-idea', 'unknown-idea']) {
      final engine = CreativeInspirationEngine(db, reviewer: (input) async {
        expect((input['private_works'] as List).whereType<Map>().any((w) => w['idea_id'] == ideaId), false);
        return {'action': 'retire', 'idea_id': ideaId};
      });
      expect(await engine.maybeThink(now: clock, manual: true), false);
    }
    expect(await store.get(shared['id'] as String), shared);
    expect(await store.get(gift['id'] as String), scheduled);
    expect((await store.get(commission['id'] as String))['preempt'], isNot('self_retired'));
  });

  test('retirement with a clipped idea keeps epoch and selected work fences', () async {
    final work = await privateWork('old-idea');
    final epochChanged = CreativeInspirationEngine(db, reviewer: (_) async {
      await store.setAutonomyEnabled(false);
      await store.setAutonomyEnabled(true);
      return {'action': 'retire', 'idea_id': 'old-idea'};
    });
    expect(await epochChanged.maybeThink(now: clock, manual: true), false);
    expect(await store.get(work['id'] as String), work);

    final sharedDuringReview = CreativeInspirationEngine(db, reviewer: (_) async {
      await store.write(work, {...work, 'visibility': 'shared'});
      return {'action': 'retire', 'idea_id': 'old-idea'};
    });
    expect(await sharedDuringReview.maybeThink(now: clock, manual: true), false);
    final shared = await store.get(work['id'] as String);
    expect(shared['visibility'], 'shared');
    expect(shared['status'], 'ready');
    expect(shared['preempt'], isNot('self_retired'));
  });
}
