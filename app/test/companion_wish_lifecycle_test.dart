import 'package:ai_companion_localfirst/core/wishes/wish_shared_play.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_toy_activity.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_review_material.dart';
import 'dart:async';
import 'dart:convert';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/brain_work_fence.dart';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/message_attachment.dart';
import 'package:ai_companion_localfirst/core/wishes/companion_wish.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_engine.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_continuation.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final at = DateTime(2026, 10, 4, 10);
  CompanionWish wish({
    String route = 'game',
    String kind = 'game_result',
    String state = 'active',
    bool hold = false,
  }) => CompanionWish(
    id: 'w',
    goal: '今天想钓到一条新图鉴',
    reason: '最近发现了不同的鱼',
    route: route,
    criterion: '本次收获中出现此前未收录的鱼',
    completionKind: kind,
    gameId: 'fishing',
    createdAt: at,
    updatedAt: at,
    state: state,
    manualHold: hold,
  );
  test('带 QQ 参考的普通聊天可记录她的实际选择，答应稍后补完仍保持进行中', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final w = CompanionWish(id:'w',goal:'我们各挑一种颜色聊感想',criterion:'两个人都要选颜色并交流感想',
        route:'user',reason:'想听听不同想法',completionKind:'user_text',createdAt:at,updatedAt:at);
    final user = ChatMessage(id:'q', role:'user', content:'你选了哪个？', createdAt:at.add(const Duration(hours:1)));
    final reply = ChatMessage(id:'a', role:'assistant', content:'我选了蓝色，其他感想明天再补。', createdAt:at.add(const Duration(hours:2)));
    final created = await db.createGenerationTurn(user:user, assistantMessageId:reply.id, model:'test', reasoningEffort:'high');
    final job = (await db.claimGenerationJob(created.id))!;
    expect(await db.completeGenerationJobIfCurrent(jobId:job.id, runToken:job.runToken, assistant:reply), isTrue);
    final sql = await db.database;
    final source = (await ConversationSourceStore.qualifyMessage(sql, reply.id))!;
    await sql.insert('qq_receipts', {'id':'a@0','message_id':reply.id,'message_revision':source.stamp.revision,
        'created_at':reply.createdAt.millisecondsSinceEpoch,'source_stamp':'[]'});
    final qualified = (await ConversationSourceStore.qualifyMessage(sql, reply.id))!;
    expect(qualified.mayGrow,isFalse);
    final now = at.add(const Duration(hours:3));
    final items = await WishEngine(db).collect(now,wishes:[w]);
    final e = items.singleWhere((e) => e.id == 'chat:a');
    expect(e.ownSpeechOnly, isTrue);
    expect(e.pairedUserId, 'chat:q');
    final step = {'id':w.id,'state':'active','speech_act':'participation_progress','observed':true,
        'same_target':true,'confidence':.96,'evidence_id':e.id,'quote':'我选了蓝色','wish_quote':'选颜色','progress':'她选了蓝色，还欠后续的感想。'};
    CompanionWish review(Map update) => WishPolicy.apply(wishes:[w],payload:{'updates':[update]},
      evidence:items,now:now,canGenerate:false,catalogIds:{},candidateGroups:{w.id:items}).single;
    final active = review(step);
    expect(active.active,isTrue);
    expect(active.progress,step['progress']);
    expect(active.notes.single.ids,[e.id]);
    expect(review({...step,'observed':false}).progress,w.progress);
    expect(review({...step,'wish_quote':'晚饭'}).notes,isEmpty);
    expect(review({...step,'wish_quote':null}).progress,w.progress);
    expect(review({...step,'state':'completed'}).active,isTrue);
  });

  test('ordinary user acceptance points to the preceding companion proposal in retrieved evidence', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final w = wish(route:'user',kind:'user_text');
    final offer = ChatMessage(id:'offer',role:'assistant',isProactive:true,
        content:'我来分析角色，你讲一段好吗？',createdAt:at.add(const Duration(hours:1)));
    await db.insertMessage(offer);
    final user = ChatMessage(id:'accept',role:'user',content:'好，我愿意按这个来。',
        createdAt:at.add(const Duration(hours:2)));
    final job = await db.createGenerationTurn(user:user,assistantMessageId:'answer',model:'test',reasoningEffort:'high');
    final owned = (await db.claimGenerationJob(job.id))!;
    final answer = ChatMessage(id:'answer',role:'assistant',content:'收到你的感想。',createdAt:at.add(const Duration(hours:3)));
    expect(await db.completeGenerationJobIfCurrent(jobId:owned.id,runToken:owned.runToken,assistant:answer),isTrue);
    final items = await WishEngine(db).collect(at.add(const Duration(hours:4)),wishes:[w]);
    final accepted = items.singleWhere((e)=>e.id=='chat:accept').toJson();
    expect(accepted['preceding_assistant_ids'],['chat:offer']);
    expect(accepted.containsKey('preceding_user_ids'),isFalse);
    expect(items.singleWhere((e)=>e.id=='chat:answer').pairedUserId,'chat:accept');
  });

  WishEvidence event({
    String kind = 'game_result',
    String game = 'fishing',
    DateTime? time,
    String text = '新图鉴：月光鱼',
  }) => WishEvidence(
    id: 'e',
    kind: kind,
    gameId: game,
    text: text,
    at: time ?? at.add(const Duration(hours: 1)),
  );
  Map<String, dynamic> update({
    String state = 'completed',
    bool observed = true,
    bool expressed = false,
    String quote = '新图鉴：月光鱼',
  }) => {
    'updates': [
      {
        'id': 'w',
        'state': state,
        'evidence_id': 'e',
        'quote': quote,
        'confidence': .94,
        'same_target': true,
        'observed': observed,
        'expressed': expressed,
        'progress': '新增月光鱼',
      },
    ],
  };
  List<CompanionWish> apply(
    CompanionWish w,
    WishEvidence e,
    Map<String, dynamic> p,
  ) => WishPolicy.apply(
    wishes: [w],
    payload: p,
    evidence: [e],
    catalogIds: {'fishing'},
    now: at.add(const Duration(hours: 2)),
    canGenerate: false,
  );
  test('actual new collection outcome completes matching goal', () {
    final done = apply(wish(), event(), update()).single;
    expect(done.state, 'completed');
    expect(done.evidenceIds, ['e']);
    expect(done.criterion, wish().criterion);
  });
  for (final bad in [
    event(kind: 'game_context'),
    event(game: 'chess'),
    event(kind: 'web_read'),
    event(kind: 'assistant_text'),
    event(time: at.subtract(const Duration(minutes: 1))),
  ]) {
    test(
      'rejects non-result or wrong scope ${bad.kind}/${bad.gameId}/${bad.at}',
      () {
        expect(apply(wish(), bad, update()).single.state, 'active');
      },
    );
  }
  test('uncertain result, invented quote and a promise do not complete', () {
    expect(
      apply(wish(), event(), update(observed: false)).single.state,
      'active',
    );
    expect(
      apply(wish(), event(), update(quote: '不存在的内容')).single.state,
      'active',
    );
    expect(
      apply(
        wish(route: 'user', kind: 'user_photo'),
        event(kind: 'user_text'),
        update(),
      ).single.state,
      'active',
    );
    expect(
      apply(
        wish(route: 'user', kind: 'user_text'),
        event(kind: 'user_text', text: '我明天会拍给你'),
        update(observed: false, quote: '我明天会拍给你'),
      ).single.state,
      'active',
    );
  });
  test(
    'photo can satisfy a photo criterion, web or assistant cannot substitute',
    () {
      final w = CompanionWish(
        id: 'w',
        goal: '想看看你身边的花',
        reason: '觉得花很美',
        route: 'user',
        criterion: '收到你发来的可识别花朵照片',
        completionKind: 'user_photo',
        createdAt: at,
        updatedAt: at,
      );
      final p = update(quote: '视觉识别：花朵');
      expect(
        apply(w, event(kind: 'user_photo', text: '视觉识别：花朵'), p).single.state,
        'completed',
      );
      expect(
        apply(w, event(kind: 'web_read', text: '视觉识别：花朵'), p).single.state,
        'active',
      );
    },
  );
  test(
    'saying a wish only marks expression and does not refresh its interest',
    () {
      final result = apply(
        wish(),
        event(kind: 'assistant_text'),
        update(expressed: true),
      ).single;
      expect(result.state, 'active');
      expect(result.expressedAt, isNotNull);
      expect(result.lastEvidenceAt, isNull);
    },
  );
  test(
    'user refusal pauses, manual hold and aspiration cannot be completed',
    () {
      expect(
        apply(
          wish(),
          event(kind: 'user_text'),
          update(state: 'paused'),
        ).single.manualHold,
        isTrue,
      );
      expect(apply(wish(hold: true), event(), update()).single.state, 'active');
      expect(
        apply(wish(route: 'aspiration'), event(), update()).single.state,
        'active',
      );
    },
  );
  test(
    'natural decay pauses without destroying wish or pretending completion',
    () {
      final old = WishPolicy.age(wish(), at.add(const Duration(days: 31)));
      expect(old.state, 'paused');
      expect(old.goal, wish().goal);
      expect(
        wish().priority(at.add(const Duration(days: 14))),
        closeTo(.3, .001),
      );
    },
  );
  test(
    'solo game proposals stay out of the interaction wishlist',
    () {
      Map<String, dynamic> draft(String goal, String game) => {
        'new_wish': {
          'goal': goal,
          'reason': '这次游戏让我有点期待',
          'route': 'game',
          'game_id': game,
          'criterion': '新图鉴出现一条新鱼',
          'completion_kind': 'game_result',
          'source_ids': ['e'],
        },
      };
      List<CompanionWish> run(String goal, String game) => WishPolicy.apply(
        wishes: [wish()],
        payload: draft(goal, game),
        evidence: [event()],
        catalogIds: {'fishing'},
        now: at,
        canGenerate: true,
      );
      expect(run(wish().goal, 'fishing').length, 1);
      expect(run('想种出第一朵蓝色花', 'invented').length, 1);
      expect(run('想发现池塘最深处有什么', 'fishing').length, 1);
    },
  );

  test('photo clarification needs matching quotes, dates, and observed result', () {
    final w = wish(route: 'user', kind: 'user_photo');
    final text = event(kind:'user_text', text:'那张图就是完整成品');
    final photo = WishEvidence(id:'p', kind:'user_photo', text:'视觉识别：完整的模型',
      at:at.subtract(const Duration(days: 2)));
    String check({WishEvidence? support, WishEvidence? main, Map overrides = const {}, bool hold = false}) {
      final result = WishPolicy.apply(wishes:[hold ? wish(route:'user',kind:'user_photo',hold:true) : w],
        evidence:[main ?? text, if (support != null) support], catalogIds:{}, canGenerate:false,
        now:at.add(const Duration(days: 1)), payload:{'updates':[{
          'id':'w','evidence_id':'e','state':'completed','quote':'那张图就是完整成品',
          'observed':true,'same_target':true,'confidence':.98,'confirms_photo_meets_criterion':true,
          'supporting_photo':{'evidence_id':'p','quote':'完整的模型'}, ...overrides,
        }]});
      return result.single.state;
    }
    expect(check(support:photo), 'completed');
    expect(check(), 'active');
    expect(check(support:photo,hold:true), 'active');
    expect(check(support:photo,overrides:{'observed':false}), 'active');
    expect(check(support:photo,overrides:{'same_target':false}), 'active');
    expect(check(support:photo,overrides:{'confirms_photo_meets_criterion':false}), 'active');
    expect(check(support:photo,overrides:{'supporting_photo':{'evidence_id':'p','quote':'别的物体'}}), 'active');
    expect(check(support:WishEvidence(id:'p',kind:'web_read',text:photo.text,at:photo.at)), 'active');
    expect(check(support:WishEvidence(id:'p',kind:'user_photo',text:photo.text,
      at:text.at.add(const Duration(minutes:1)))), 'active');
    expect(check(support:photo,main:event(kind:'user_text',text:text.text,time:at)), 'active');
  });

  group('durable SQLite lifecycle', () {
    late AppDatabase db;
    setUp(() async {
      db = await AppDatabase.createForTesting(databaseFactoryFfi);
    });
    tearDown(() async {
      await db.closeForTesting();
    });
    Future<void> seed() async {
      await WishStore(db).initialize();
      final raw = await db.getSetting(WishStore.stateKey) ?? '';
      final fence = (await db.captureBrainWorkFence())!;
      expect(
        await WishStore(db).save([wish()], expected: raw, fence: fence),
        isTrue,
      );
    }

    test(
      'migration preserves legacy record in paused history and is idempotent',
      () async {
        await db.setSetting(
          WishStore.activeKey,
          jsonEncode([
            {
              'id': 'old',
              'body': '想做几件值得记住的事',
              'created_at': at.millisecondsSinceEpoch,
            },
          ]),
        );
        await WishStore(db).initialize();
        await WishStore(db).initialize();
        final items = await WishStore(db).load();
        expect(items.single.legacy, isTrue);
        expect(items.single.state, 'paused');
        expect(
          jsonDecode((await db.getSetting(WishStore.activeKey))!) as List,
          isEmpty,
        );
        expect(
          jsonDecode((await db.getSetting(WishStore.archivedKey))!) as List,
          hasLength(1),
        );
      },
    );
    test(
      'contact claim survives restart/import and does not complete',
      () async {
        await seed();
        expect(await WishStore(db).claimContact('w', at), isTrue);
        final backup = await db.exportAll();
        await db.importAll(backup);
        expect(
          await WishStore(
            db,
          ).claimContact('w', at.add(const Duration(hours: 1))),
          isFalse,
        );
        expect((await WishStore(db).load()).single.state, 'active');
      },
    );
    test(
      'pause and generation restore fence reject late model writes',
      () async {
        await seed();
        final raw = await db.getSetting(WishStore.stateKey) ?? '';
        await db.tryAcquireLocalLease(WishEngine.leaseKey);
        final fence = (await db.captureBrainWorkFence(
          leaseKey: WishEngine.leaseKey,
        ))!;
        await WishStore(db).setUserState('w', 'paused', now: at);
        expect(
          await WishStore(db).save([wish()], expected: raw, fence: fence),
          isFalse,
        );
        final backup = await db.exportAll();
        await db.importAll(
          backup,
          runtimeSettingOverrides: {WishEngine.leaseKey: '0'},
        );
        expect(
          await WishStore(db).save(
            [wish()],
            expected: await db.getSetting(WishStore.stateKey) ?? '',
            fence: fence,
          ),
          isFalse,
        );
      },
    );
    test('interrupted wish claims retry after 30 minutes and only a current WAIT defers a day', () async {
      final store = WishStore(db);
      final wishItem = wish(route: 'user', kind: 'user_text').copyWith(
        expressedAt: at, notes: const [WishNote('delivery', ['chat:contribution'])],
      );
      await store.initialize();
      expect(await store.save([wishItem], expected: (await db.getSetting(WishStore.stateKey))!,
          fence: (await db.captureBrainWorkFence())!), isTrue);
      final start = at.add(const Duration(hours: 1));
      final retry = start.add(const Duration(minutes: 30));
      const source = 'chat:contribution';
      final continuation = WishContinuation(wishItem, source, []);
      Future<bool> claim(DateTime time) => store.claimContact(wishItem.id, time, delivery: source);
      Future<BrainWorkFence> capture() async => (await db.captureBrainWorkFence(
        settingKeys: [WishStore.stateKey, WishStore.enabledKey, 'chat_turn_lease'],
      ))!;
      expect(await claim(start), isTrue);
      final first = await capture();
      expect(await claim(retry.subtract(const Duration(milliseconds: 1))), isFalse);
      await db.insertMessage(ChatMessage(id: 'interrupt', role: 'user', content: '我还有个想法',
          createdAt: start.add(const Duration(minutes: 1))));
      expect(await continuation.defer(db, first, start), isFalse);
      expect((await store.load()).single.contactAttemptAt, isNull);
      expect(await claim(retry), isTrue);
      expect(await continuation.defer(db, first, start), isFalse);
      final second = await capture();
      expect(await continuation.defer(db, second, retry), isTrue);
      expect(await claim(retry.add(const Duration(hours: 23))), isFalse);
      expect(await claim(retry.add(const Duration(days: 1))), isTrue);
    });

    test('first wish expression and message survive or roll back as a single delivery', () async {
      await seed();
      final store = WishStore(db);
      expect(await store.claimContact('w', at), isTrue);
      final fence = (await db.captureBrainWorkFence(
        settingKeys: [WishStore.stateKey, WishStore.enabledKey],
      ))!;
      final sentAt = at.add(const Duration(seconds: 5));
      final message = ChatMessage(id: 'first-wish', role: 'assistant', isProactive: true,
          content: '今天想钓到一条新图鉴。', createdAt: sentAt);
      Future<String?> send({bool fail = false}) => db.commitProactiveMessageIfCurrent(
          message: message, evaluationStartedAt: at, workFence: fence,
          commitWishContact: (txn) async {
            await WishStore.commitContact(txn, fence.expectedSettings[WishStore.stateKey]!,
                'w', message.id, message.createdAt, claimedAt: at);
            if (fail) throw StateError('simulate interruption before SQLite commit');
          });

      await expectLater(send(fail: true), throwsStateError);
      expect(await db.messageById(message.id), isNull);
      expect((await store.load()).single.expressedAt, isNull);
      expect(await send(), isNull);
      expect((await db.messageById(message.id))!.createdAt, sentAt);
      final delivered = (await store.load()).single;
      expect(delivered.expressedAt, sentAt);
      expect(delivered.active, isTrue);
      expect(delivered.mayContact(sentAt.add(const Duration(days: 2))), isFalse);
      expect(await send(), 'work_fence');
    });

    test('a paused or superseded first contact never marks a wish as expressed', () async {
      await seed();
      final store = WishStore(db);
      expect(await store.claimContact('w', at), isTrue);
      final fence = (await db.captureBrainWorkFence(
        settingKeys: [WishStore.stateKey, WishStore.enabledKey],
      ))!;
      final claimed = (await store.load()).single;
      expect(claimed.holdsFirstContact(at.add(const Duration(minutes: 1)), at), isFalse);
      final expiring = CompanionWish.fromJson({...claimed.toJson(), 'deadline': at.millisecondsSinceEpoch});
      expect(expiring.holdsFirstContact(at, at), isFalse);
      expect(await store.setUserState('w', 'paused', now: at), isTrue);
      final message = ChatMessage(id: 'paused-first', role: 'assistant', isProactive: true,
          content: '想去钓一条新鱼', createdAt: at);
      expect(await db.commitProactiveMessageIfCurrent(
          message: message, evaluationStartedAt: at, workFence: fence,
          commitWishContact: (txn) => WishStore.commitContact(txn,
              fence.expectedSettings[WishStore.stateKey]!, 'w', message.id, at, claimedAt: at)),
          'work_fence');
      expect(await db.messageById(message.id), isNull);
      expect((await store.load()).single.expressedAt, isNull);
    });

    test('proactive wish message and bookmark roll back together and commit only once', () async {
      final item = wish(route:'user',kind:'user_text').copyWith(expressedAt:at,
          notes:const [WishNote('delivery',['chat:contribution'])]);
      final store = WishStore(db);
      await store.initialize();
      final raw = (await db.getSetting(WishStore.stateKey))!;
      expect(await store.save([item], expected:raw, fence:(await db.captureBrainWorkFence())!),isTrue);
      final fence = (await db.captureBrainWorkFence(settingKeys:[WishStore.stateKey, WishStore.enabledKey]))!;
      final reply = ChatMessage(id:'later',role:'assistant',content:'我选的那段有两种解释。',isProactive:true,createdAt:at);
      Future<String?> send({bool fail = false}) => db.commitProactiveMessageIfCurrent(
          message:reply, evaluationStartedAt:at, workFence:fence,
          commitWishContact:(txn) async {
            await WishStore.commitContact(txn, fence.expectedSettings[WishStore.stateKey]!,
                item.id,reply.id,at, claimedAt: at, delivery: 'chat:contribution');
            if (fail) throw StateError('rollback test');
          });
      await expectLater(send(fail:true),throwsStateError);
      expect(await db.messageById('later'),isNull);
      expect((await store.load()).single.outstandingDelivery,'chat:contribution');
      expect((await store.load()).single.contactAttemptAt, isNull);
      expect(await send(), isNull);
      expect((await store.load()).single.contactAttemptAt, at);
      expect(await db.messageById('later'), isNotNull);
      expect((await store.load()).single.linksReply('chat:contribution','chat:later'),isTrue);
      expect(await send(),'work_fence');
    });
    test('manual pause fences an already generated proactive reply', () async {
      await seed();
      final fence = (await db.captureBrainWorkFence(
        settingKeys: [WishStore.stateKey, WishStore.enabledKey],
      ))!;
      await WishStore(db).setUserState('w', 'paused', now: at);
      final reason = await db.commitProactiveMessageIfCurrent(
        message: ChatMessage(
          id: 'late-wish',
          role: 'assistant',
          content: '想去钓新鱼',
          createdAt: at,
        ),
        evaluationStartedAt: at,
        workFence: fence,
      );
      expect(reason, 'work_fence');
      expect(await db.messageById('late-wish'), isNull);
    });
    test('completion moves all projections in the same transaction', () async {
      await seed();
      final raw = await db.getSetting(WishStore.stateKey) ?? '';
      final done = apply(wish(), event(), update());
      await WishStore(
        db,
      ).save(done, expected: raw, fence: (await db.captureBrainWorkFence())!);
      expect((await WishStore(db).load()).single.state, 'completed');
      expect(jsonDecode((await db.getSetting(WishStore.activeKey))!), isEmpty);
      expect(
        jsonDecode((await db.getSetting(WishStore.completedKey))!),
        hasLength(1),
      );
      expect(await WishStore(db).prompt(), '');
    });
    test(
      'unavailable reviewer retains wishes and persists attempt cooldown',
      () async {
        await seed();
        await db.insertMessage(
          ChatMessage(id: 'u', role: 'user', content: '新消息', createdAt: at),
        );
        var calls = 0;
        final engine = WishEngine(
          db,
          reviewer: (_) async {
            calls++;
            throw StateError('offline');
          },
        );
        await engine.maybeRefresh(now: at);
        await engine.maybeRefresh(now: at.add(const Duration(minutes: 10)));
        expect(calls, 1);
        expect((await WishStore(db).load()).single.goal, wish().goal);
      },
    );
    test(
      'a model attempt is bounded and unchanged evidence is not repeatedly reviewed',
      () async {
        await db.insertMessage(
          ChatMessage(
            id: 'u',
            role: 'user',
            content: '今天见到一种很漂亮的植物',
            createdAt: at,
          ),
        );
        var calls = 0;
        final engine = WishEngine(
          db,
          reviewer: (m) async {
            calls++;
            return {'updates': []};
          },
        );
        expect(await engine.maybeRefresh(now: at), isTrue);
        await engine.maybeRefresh(now: at.add(const Duration(hours: 1)));
        await engine.maybeRefresh(now: at.add(const Duration(hours: 3)));
        expect(calls, 1);
      },
    );
    test('unchanged material gets one proposal opportunity after a review-only cooldown', () async {
      await seed();
      await db.insertMessage(ChatMessage(id: 'u-test', role: 'user',
        content: '我们周末可以一起认一认阳台上的花', createdAt: at));
      await db.setSetting(WishEngine.generationKey, '${at.millisecondsSinceEpoch}');
      final gates = <bool>[];
      final engine = WishEngine(db, reviewer: (material) async {
        gates.add(material['can_generate'] == true);
        return {'updates':[{'id':'w','state':'unchanged','reason_code':'no_new_evidence','evidence_ids':[]}]};
      });
      await engine.maybeRefresh(now: at);
      await engine.maybeRefresh(now: at.add(const Duration(hours: 3)));
      await engine.maybeRefresh(now: at.add(const Duration(hours: 13)));
      await engine.maybeRefresh(now: at.add(const Duration(hours: 16)));
      expect(gates, [false, true]);
    });

    test(
      'foreground chat fences a pending review and preserves current state',
      () async {
        await seed();
        await db.insertMessage(
          ChatMessage(id: 'u', role: 'user', content: '今天在钓鱼', createdAt: at),
        );
        final started = Completer<void>(),
            response = Completer<Map<String, dynamic>?>();
        final pending = WishEngine(
          db,
          reviewer: (m) {
            started.complete();
            return response.future;
          },
        ).maybeRefresh(now: at);
        await started.future;
        await db.tryAcquireLocalLease('chat_turn_lease');
        response.complete({'updates': []});
        expect(await pending, isFalse);
        expect((await WishStore(db).load()).single.goal, wish().goal);
        await db.releaseLocalLease('chat_turn_lease');
      },
    );
    test('self disposition commits history and removes active game motivation', () async {
      await seed();
      final now = at.add(const Duration(hours: 1));
      const statement = '我现在已经不想继续追这个目标了';
      await db.insertMessage(ChatMessage(id: 'self-choice', role: 'assistant',
        content: statement, createdAt: at.add(const Duration(minutes: 10))));
      final engine = WishEngine(db, reviewer: (_) async => {
        'updates': [{
          'id': 'w', 'state': 'abandoned', 'self_decision': true,
          'speech_act': 'considered_decision', 'reason': '已经不再执着原先的目标',
          'evidence_id': 'chat:self-choice', 'quote': statement,
          'same_target': true, 'confidence': .95,
        }],
      });
      expect(await engine.maybeRefresh(now: now), true);
      expect((await WishStore(db).load()).single.state, 'abandoned');
      expect(jsonDecode((await db.getSetting(WishStore.activeKey))!), isEmpty);
      expect(jsonDecode((await db.getSetting(WishStore.archivedKey))!), hasLength(1));
      expect(await WishStore(db).prompt(gameOnly: true, now: now), '');
      expect(await WishStore(db).prompt(includeCompleted: true, now: now), contains('abandoned'));
      final snapshot = await db.exportAll();
      await db.importAll(snapshot);
      expect((await WishStore(db).load()).single.state, 'abandoned');
      expect(await WishStore(db).prompt(gameOnly: true, now: now), '');
    });

    for(final phrase in ['算了','不玩','不玩了','今天不玩了']) {
      test('AUD4 wish short refusal $phrase',()async{
        await seed();
        await db.insertMessage(ChatMessage(id:'offer',role:'assistant',isProactive:true,
          content:'咱们继续去钓新图鉴吗？',createdAt:at.add(const Duration(minutes:2))));
        await db.insertMessage(ChatMessage(id:'user-1',role:'user',content:phrase,createdAt:at.add(const Duration(minutes:3))));
        var calls=0, seen=false;
        final engine=WishEngine(db,reviewer:(material)async{
          calls++;seen=seen||jsonEncode(material).contains(phrase);
          return {'updates':[{'id':'w','state':'paused','quote':phrase,'evidence_id':'chat:user-1',
            'progress':'用户说先停一下钓鱼','same_target':true,'confidence':.97,'observed':true}]};
        });
        final ok=await engine.maybeRefresh(now:at.add(const Duration(minutes:5)));
        final result=(await WishStore(db).load()).single;
        final diag=jsonDecode(await db.getSetting(WishEngine.diagnosticKey)??'{}');
        print('AUD4 wish refusal=$phrase calls=$calls seen=$seen ok=$ok status=${result.state} hold=${result.manualHold} reason=${diag["reason"]}');
      });
    }
    for(final action in ['active','completed','abandoned']) {
      test('AUD4 wish removed source $action',()async{
        final store=WishStore(db);
        await store.initialize();
        final w=CompanionWish(id:'w',goal:'想听你分享最喜欢的颜色',reason:'想多了解你',route:'user',participation:'user',
          criterion:'用户说出最喜欢的颜色和缘由',completionKind:'user_text',createdAt:at,updatedAt:at);
        await store.save([w],expected:await db.getSetting(WishStore.stateKey)??'',fence:(await db.captureBrainWorkFence())!);
        final phrase=action=='active'?'我最喜欢薄荷绿，原因下次跟你说':action=='completed'?'我最喜欢薄荷绿，因为像春天':'我不想再聊喜欢的颜色了，放下这个愿望吧';
        final u=ChatMessage(id:'u',role:'user',content:phrase,createdAt:at.add(const Duration(minutes:1)));
        final job=await db.createGenerationTurn(user:u,assistantMessageId:'a',model:'test',reasoningEffort:'high');
        final claimed=(await db.claimGenerationJob(job.id))!;
        await db.completeGenerationJobIfCurrent(jobId:claimed.id,runToken:claimed.runToken,
          assistant:ChatMessage(id:'a',role:'assistant',content:'我听到了。',createdAt:at.add(const Duration(minutes:2))));
        final now=at.add(const Duration(minutes:5));
        final engine=WishEngine(db,reviewer:(material)async=>{'updates':[{
          'id':'w','state':action,'evidence_id':'chat:u','quote':phrase,'wish_quote':'最喜欢的颜色',
          'progress':action=='abandoned'?'已放下颜色话题':'用户最喜欢薄荷绿','same_target':true,'confidence':.97,'observed':true,
        }]});
        final ok=await engine.maybeRefresh(now:now);
        final before=(await store.load()).single;
        final redo=await db.restartLatestCompletedReply('a');
        final stop=await db.cancelGenerationJobByUser(job.id);
        final after=(await store.load()).single;
        final prompt=await store.prompt(now:now,includeCompleted:true);
        final ev=await engine.collect(now,wishes:[after]);
        final gone=(await db.messageById('u'))==null;
        print('AUD4 wish withdrawal=$action ok=$ok redo=${redo!=null} stop=$stop gone=$gone raw=${ev.any((e)=>e.id=="chat:u")} state=${before.state}/${after.state} source=${after.evidenceIds.contains("chat:u")} notes=${after.notes.length} progress=${after.progress} visible=${after.progress.isNotEmpty&&prompt.contains(after.progress)}');
      });
    }
    for(final n in [0,1,3]){
      test('AUD4 wish active truncation $n',()async{
        final now=at.add(const Duration(days:1));
        final store=WishStore(db);
        await store.initialize();
        CompanionWish goal(String id,String status)=>CompanionWish(id:id,goal:'一起讨论$id',reason:'一起读书',
          criterion:'收到用户实际感想',state:status,route:'user',participation:'user',completionKind:'user_text',createdAt:at,updatedAt:now);
        final all=[for(var i=0;i<n;i++)goal('finished-$i','completed'),for(var i=0;i<4;i++)goal('current-$i','active')];
        await store.save(all,expected:await db.getSetting(WishStore.stateKey)??'',fence:(await db.captureBrainWorkFence())!);
        final main=await store.prompt(now:now,includeCompleted:true);
        final explicit=await store.prompt(now:now,selectedId:'current-3');
        print('AUD4 wish entries recent=$n active=${all.where((w)=>w.active&&main.contains(w.id)).length} named=${explicit.contains("current-3")}');
      });
    }
    test('AUD4 wish lens photo and game contrasts',() {
      for(final phrase in ['桌上有蓝鲸玩偶','桌上有蓝鲸玩偶，旁边没有人','桌上没有蓝鲸玩偶','桌上疑似有蓝鲸玩偶']) {
        for(final kind in ['lens_observation','user_photo']) {
          final w=CompanionWish(id:'w',goal:'想亲眼看看蓝鲸玩偶',reason:'很好奇',route:'user',
            criterion:'看到桌上的蓝鲸玩偶',completionKind:'user_visual',createdAt:at,updatedAt:at);
          final e=WishEvidence(id:'e',kind:kind,text:phrase,vision:phrase,at:at.add(const Duration(hours:1)));
          final payload=update(quote:phrase);
          payload['updates'][0]['visual_suffices']=true;
          final err=WishReviewMaterial.responseError([w],payload,{'e'});
          final result=apply(w,e,payload).single;
          print('AUD4 wish visual=$kind phrase=$phrase invalid=$err result=${result.state}');
        }
      }
      for(final criterion in ['猜中这局谜底','猜出这局谜底','在本局获得胜利','赢下这场比赛','本局赢一次']){
        final w=CompanionWish(id:'w',goal:'想体验新挑战',reason:'想试试看',route:'game',
            criterion:criterion,completionKind:'game_result',gameId:'fishing',createdAt:at,updatedAt:at);
        const reply='{"success":false,"correct":false,"won":false}';
        final result=apply(w,event(text:reply),update(quote:reply)).single;
        print('AUD4 wish game criterion=$criterion result=${result.state}');
      }
    });

    test('AUD4 wish contrast real game actions and successful outcome',() {
      final now=at.add(const Duration(hours:2));
      final user=<String,Object?>{'role':'human','round_id':'one','answer':'蓝色信封','at':at.add(const Duration(hours:1)).toIso8601String()};
      final ai=<String,Object?>{...user,'role':'bound_machine','answer':'白色信封'};
      List<WishEvidence> collect(List<Map<String,Object?>> rows) {
        final event=CedarGameEvent(id:'game-event',kind:'outcome',createdAt:now,
          summary:jsonEncode({'room_id':'room','won':false,'solved':false,'events':rows}));
        final game=CedarGameSession(id:'session',gameId:'puzzle',guide:'',guideComplete:false,
          mode:CedarParticipationMode.coPlay,phase:CedarActivityPhase.active,updatedAt:now,events:[event]);
        return WishSharedPlay.collect(game,now);
      }
      final both=collect([user,ai]);
      print('AUD4 wish players single=${collect([user]).length} cross=${collect([user,{...ai,"round_id":"two"}]).length} together=${both.length}');
      for(final criterion in ['一起在同一局猜一次','一起猜中这局谜底','一起猜出这局谜底','一起解开这局谜题','一起赢下这局比赛']){
        final w=CompanionWish(id:'w',goal:'想和你玩游戏',reason:'想一起试试',route:'user',participation:'both',
          criterion:criterion,completionKind:'shared_play',gameId:'puzzle',createdAt:at,updatedAt:at);
        final e=both.firstOrNull;
        if(e==null)continue;
        final result=WishPolicy.apply(wishes:[w],payload:{'updates':[{
          'id':w.id,'state':'completed','evidence_id':e.id,'quote':'蓝色信封','confidence':.98,'observed':true,'same_target':true
        }]},evidence:both,now:now,canGenerate:false,catalogIds:{'puzzle'}).single;
        print('AUD4 wish shared=$criterion hasVerdict=${e.text.contains("solved")} result=${result.state}');
      }
    });
    test('disabled phone makes no call and exposes no wish prompt', () async {
      await seed();
      await db.setSetting(WishStore.enabledKey, '0');
      expect(
        await WishEngine(
          db,
          reviewer: (_) async => throw StateError('unexpected model call'),
        ).maybeRefresh(now: at),
        isFalse,
      );
      expect(await WishStore(db).prompt(), '');
    });
    test('upgrade rechecks archived chat evidence once across retries and restarts', () async {
      final store = WishStore(db);
      await store.initialize();
      final item = CompanionWish(id: 'w', goal: '想看完整灯塔模型',
        reason: '看看拼起来的样子', route: 'user', completionKind: 'user_photo',
        criterion: '用户展示完整的灯塔模型', createdAt: at, updatedAt: at);
      expect(await store.save([item], expected: (await db.getSetting(WishStore.stateKey))!,
        fence: (await db.captureBrainWorkFence())!), isTrue);
      final photoAt = at.subtract(const Duration(days: 3));
      await db.insertMessageWithAttachments(ChatMessage(id: 'old', role: 'user',
        content: '灯塔拼好了', createdAt: photoAt), [
        MessageAttachment(id: 'image', messageId: 'old', kind: 'image', originalPath: '',
          thumbnailPath: '', byteSize: 0, width: 1, height: 1, mimeType: 'image/png',
          source: 'gallery', visionStatus: 'completed', visionSummary: '桌上摆着灯塔模型',
          createdAt: photoAt),
      ]);
      await db.setSetting('companion_wish_review_v9_completed','1');
      const clarification = '之前那张灯塔模型照片就是完整成品';
      await db.insertMessage(ChatMessage(id: 'clarify', role: 'user', content: clarification,
        createdAt: at.add(const Duration(hours: 1))));
      for (var i = 0; i < 258; i++) {
        await db.insertMessage(ChatMessage(id: 'later-$i', role: 'user', content: '无关闲聊',
          createdAt: at.add(Duration(days: 16, seconds: i))));
      }
      final now = at.add(const Duration(days: 17));
      await db.setSetting(WishEngine.attemptKey, '${now.millisecondsSinceEpoch}');
      var calls = 0;
      final engine = WishEngine(db, reviewer: (material) async {
        calls++;
        expect(material['can_generate'], false);
        final ids = (material['sources'] as List).map((e) => e['id']).toSet();
        expect(ids, containsAll(['photo:old:image', 'chat:clarify']));
        final group=(material['wishes'] as List).single['candidate_evidence'] as List;
        expect(group.singleWhere((v)=>v['id']=='photo:old:image')['vision'],'桌上摆着灯塔模型');
        expect(group.singleWhere((v)=>v['id']=='chat:clarify')['text'],clarification);
        if (calls == 1) return null;
        return {'updates': [{
          'id':'w', 'state':'completed','evidence_id':'chat:clarify','quote':clarification,
          'same_target':true,'observed':true,'confidence':.96,
          'confirms_photo_meets_criterion':true,
          'supporting_photo':{'evidence_id':'photo:old:image','quote':'桌上摆着灯塔模型'},
        }]};
      });
      await db.tryAcquireLocalLease('chat_turn_lease', holdFor: const Duration(minutes: 2));
      expect(await engine.maybeRefresh(now: now, upgradeOnly: true), false);
      expect(calls, 0);
      await db.releaseLocalLease('chat_turn_lease');
      expect(await engine.maybeRefresh(now: now, upgradeOnly: true), false);
      expect(await db.getSetting(WishEngine.upgradeKey), isNot('1'));
      expect(await engine.maybeRefresh(now: now, upgradeOnly: true), false);
      expect(calls, 1);
      expect(await engine.maybeRefresh(now: now.add(WishEngine.upgradeRetry), upgradeOnly: true), true);
      expect((await store.load()).single.state, 'completed');
      expect((await store.load()).single.evidenceIds, containsAll(['photo:old:image','chat:clarify']));
      expect(await db.getSetting(WishEngine.upgradeKey), '1');
      expect(await WishEngine(db, reviewer: (_) => throw StateError('already done'))
        .maybeRefresh(now: now, upgradeOnly:true), true);
      expect(calls, 2);
    });

    test('long caption keeps verified visual evidence separate',() async {
      final w=wish(route:'user',kind:'user_photo');
      final photoAt=at.subtract(const Duration(days:3));
      await db.insertMessageWithAttachments(ChatMessage(id:'old-img',role:'user',
        content:'仅在附言里出现的描述'+('甲'*1150),createdAt:photoAt),[
        MessageAttachment(id:'p',messageId:'old-img',kind:'image',originalPath:'',
          thumbnailPath:'',byteSize:0,width:1,height:1,mimeType:'image/png',source:'gallery',
          visionStatus:'completed',visionSummary:'视觉里独有的模型轮廓',createdAt:photoAt)]);
      final after=at.add(const Duration(hours:2));
      await db.insertMessage(ChatMessage(id:'explain',role:'user',content:'那张照片就是成品',createdAt:after));
      final material=await WishEngine(db).collect(after,wishes:[w]);
      final p=material.singleWhere((v)=>v.kind=='user_photo');
      expect(p.caption!.length,350);
      expect(p.vision,'视觉里独有的模型轮廓');
      String verify(String quote) => WishPolicy.apply(wishes:[w],evidence:material,catalogIds:{},
        now:after,canGenerate:false,payload:{'updates':[{
          'id':'w','evidence_id':'chat:explain','state':'completed','quote':'那张照片就是成品',
          'observed':true,'same_target':true,'confidence':.97,'confirms_photo_meets_criterion':true,
          'supporting_photo':{'evidence_id':p.id,'quote':quote}}]}).single.state;
      expect(verify('视觉里独有的模型轮廓'),'completed');
      expect(verify('仅在附言里出现的描述'),'active');
    });
    test('wrong wish ID leaves upgrade pending with its own reason',() async {
      await seed();
      await db.insertMessage(ChatMessage(id:'u-new',role:'user',content:'已看到结果',
          createdAt:at.add(const Duration(hours:1))));
      final engine=WishEngine(db,reviewer:(_)async=>{'updates':[{'id':'unknown_id',
        'state':'completed','evidence_id':'chat:u-new','quote':'已看到结果'}]});
      expect(await engine.maybeRefresh(now:at.add(const Duration(hours:2)),upgradeOnly:true),false);
      expect(await db.getSetting(WishEngine.upgradeKey),isNot('1'));
      final diag=jsonDecode((await db.getSetting(WishEngine.diagnosticKey))!);
      expect(diag['reason'],'unknown_wish_id');
    });

    test('upgrade distinguishes missing row from a reviewed unmet criterion',() async {
      await seed();
      final now = at.add(const Duration(hours:2));
      await db.insertMessage(ChatMessage(id:'seen',role:'user',content:'还在等新的结果',createdAt:now));
      await db.setSetting('companion_wish_review_v9_completed','1');
      var calls=0;
      final engine=WishEngine(db,reviewer:(_) async {
        calls++;
        return {'updates': [if(calls>1) {
          'id':'w','state':'unchanged','reason_code':'criterion_unmet','evidence_ids':['chat:seen']
        }]};
      });
      expect(await engine.maybeRefresh(now:now,upgradeOnly:true),false);
      final first=jsonDecode((await db.getSetting(WishEngine.diagnosticKey))!);
      expect(first['reason'],'missing_wish_review');
      expect(await engine.maybeRefresh(now:now.add(WishEngine.upgradeRetry),upgradeOnly:true),false);
      expect(calls,1);
      expect(await engine.maybeRefresh(now:now.add(WishEngine.reviewGap),upgradeOnly:true),true);
      final last=jsonDecode((await db.getSetting(WishEngine.diagnosticKey))!);
      final decision=last['decisions'].single;
      expect(decision['requested'],'unchanged');
      expect(decision['reason'],'criterion_unmet');
      expect(decision['reviewed_sources'].single,matches(RegExp(r'^[0-9a-f]{12}$')));
      expect(last['candidate_sources'],contains(decision['wish_hash']));
      expect((await WishStore(db).load()).single.active,true);
      expect(await engine.maybeRefresh(now:now.add(const Duration(days:1)),upgradeOnly:true),true);
      expect(calls,2);
    });

    for(final scenario in ['aged_omitted','direct_recheck','fresh_direct','active_omitted']) {
      test('upgrade review obligations and progress promotion $scenario',() async {
        final store=WishStore(db);await store.initialize();
        final w=CompanionWish(id:'blue',goal:'看蓝色积木成品',reason:'想看完成样子',
          route:'user',completionKind:'user_photo',criterion:'亲自展示拼完的模型',
          createdAt:at,updatedAt:at);
        expect(await store.save([w],expected:(await db.getSetting(WishStore.stateKey))!,
          fence:(await db.captureBrainWorkFence())!),true);
        final p=scenario.endsWith('direct') || scenario=='direct_recheck'?at.add(const Duration(hours:2)):at.subtract(const Duration(days:1));
        await db.insertMessageWithAttachments(ChatMessage(id:'img',role:'user',content:'模型照片',createdAt:p),[
          MessageAttachment(id:'piece',messageId:'img',kind:'image',originalPath:'',thumbnailPath:'',
            width:1,height:1,byteSize:0,mimeType:'image/png',source:'gallery',
            visionStatus:'completed',visionSummary:'蓝色积木成品',createdAt:p)]);
        const clarify='上次那张就是拼完的模型';
        await db.insertMessage(ChatMessage(id:'clar',role:'user',content:clarify,createdAt:at.add(Duration(days:1))));
        final now=at.add(Duration(days:scenario.startsWith('aged')?32:3));var calls=0;
        final engine=WishEngine(db,reviewer:(m) async {
          calls++;
          expect((m['sources'] as List).map((e)=>e['id']),containsAll(['photo:img:piece','chat:clar']));
          if(scenario.endsWith('omitted') && calls==1)return {'updates':[]};
          if(scenario.endsWith('omitted'))return {'updates':[{'id':'blue','state':'unchanged','reason_code':'target_ambiguous','evidence_ids':['chat:clar']}]};
          return {'updates':[{'id':'blue','state':scenario=='direct_recheck' && calls==1?'active':'completed','evidence_id':'photo:img:piece',
            'quote':'蓝色积木成品','confidence':.98,'same_target':true,'observed':true,'progress':'看到了积木'}]};
        });
        if(scenario=='direct_recheck') {
          expect(await engine.maybeRefresh(now:now),true);
          expect((await store.load()).single.evidenceIds,contains('photo:img:piece'));
        }
        final done=await engine.maybeRefresh(now:now.add(const Duration(hours:3)),upgradeOnly:true);
        final diag=jsonDecode((await db.getSetting(WishEngine.diagnosticKey))!);
        final live=(await store.load()).single;
        if(scenario.endsWith('omitted')) {
          expect(done,false);
          expect(diag['unreviewed_wishes'],hasLength(1));
          expect(await db.getSetting(WishEngine.upgradeKey),isNot('1'));
          expect(await engine.maybeRefresh(now:now.add(const Duration(days:1)),upgradeOnly:true),true);
          expect((await store.load()).single.state,scenario=='aged_omitted'?'paused':'active');
        } else {
          expect(live.state,'completed');
          expect(live.evidenceIds.where((id)=>id=='photo:img:piece'),hasLength(1));
        }
      });
    }
    for(final scenario in ['valid','missing_support','unchanged','aged','aged_late','repair_exhausted','aged_missing','empty_fields','denied']) {
      test('photo evidence upgrade and automatic pause $scenario',() async {
        final store=WishStore(db);await store.initialize();
        final w=CompanionWish(id:'blue',goal:'看蓝色积木成品',reason:'想看完成样子',
          route:'user',completionKind:'user_photo',criterion:'亲自展示拼完的模型',
          createdAt:at,updatedAt:at);
        expect(await store.save([w],expected:(await db.getSetting(WishStore.stateKey))!,
          fence:(await db.captureBrainWorkFence())!),true);
        final p=at.subtract(const Duration(days:1));
        await db.insertMessageWithAttachments(ChatMessage(id:'img',role:'user',content:'模型照片',createdAt:p),[
          MessageAttachment(id:'piece',messageId:'img',kind:'image',originalPath:'',thumbnailPath:'',
            width:1,height:1,byteSize:0,mimeType:'image/png',source:'gallery',
            visionStatus:'completed',visionSummary:'蓝色积木成品',createdAt:p)]);
        const clarify='上次那张就是拼完的模型';
        await db.insertMessage(ChatMessage(id:'clar',role:'user',content:clarify,createdAt:at.add(Duration(days:scenario=='aged_late'?31:1))));
        final now=at.add(Duration(days:scenario.startsWith('aged')?32:3));var calls=0;
        final engine=WishEngine(db,reviewer:(m) async {
          calls++;
          expect((m['sources'] as List).map((e)=>e['id']),containsAll(['photo:img:piece','chat:clar']));
          return {'updates':[scenario=='unchanged'?
            {'id':'blue','state':'unchanged','reason_code':'target_ambiguous','evidence_ids':['chat:clar']}:
            {'id':'blue','state':'completed','evidence_id':'chat:clar','quote':clarify,
             'confidence':.96,'same_target':true,'observed':true,
             if (scenario=='empty_fields' && calls==1) ...{
               'confirms_photo_meets_criterion':true,'supporting_photo':{'evidence_id':'','quote':'   '}},
             if (scenario=='denied') 'confirms_photo_meets_criterion':false,
             if(!{'denied','repair_exhausted'}.contains(scenario) && (!{'missing_support','aged_missing','empty_fields'}.contains(scenario) || calls==2)) ...{'confirms_photo_meets_criterion':true,
               'supporting_photo':{'evidence_id':'photo:img:piece','quote':'蓝色积木成品'}}}]};
        });
        final applied = !{'aged_late','repair_exhausted','denied'}.contains(scenario);
        expect(await engine.maybeRefresh(now:now,upgradeOnly:true),applied);
        final diag=jsonDecode((await db.getSetting(WishEngine.diagnosticKey))!);
        final decision=diag['decisions'].single;
        final live=(await store.load()).single;
        expect(await db.getSetting(WishEngine.upgradeKey),applied ? '1' : isNot('1'));
        expect(diag['status'],applied ? 'reviewed' : 'incomplete_review');
        expect(await engine.maybeRefresh(now:now.add(WishEngine.upgradeRetry),upgradeOnly:true),applied);
        expect(calls,{'missing_support','repair_exhausted','aged_missing','empty_fields'}.contains(scenario)?2:1);
        expect(live.state,scenario=='aged_late'?'paused':{'repair_exhausted','unchanged','denied'}.contains(scenario)?'active':'completed');
        expect(decision['reason'],isNotEmpty);
      });
    }
    test('empty upgrade completes without model work', () async {
      var calls = 0;
      final engine = WishEngine(db, reviewer: (_) async {calls++; return null;});
      expect(await engine.maybeRefresh(now: at, upgradeOnly:true), true);
      expect(calls, 0);
      expect(await db.getSetting(WishEngine.upgradeKey), '1');
    });
    test('sticker observations never enter user photo evidence', () async {
      await db.insertMessageWithAttachments(
        ChatMessage(id: 'u', role: 'user', content: '', createdAt: at),
        [
          MessageAttachment(
            id: 'sticker',
            messageId: 'u',
            kind: 'image',
            originalPath: '',
            thumbnailPath: '',
            byteSize: 0,
            width: 1,
            height: 1,
            mimeType: 'image/png',
            source: 'user_sticker:test',
            visionStatus: 'completed',
            visionSummary: '花朵',
            createdAt: at,
          ),
        ],
      );
      expect(
        (await WishEngine(db).collect(at)).where((e) => e.kind == 'user_photo'),
        isEmpty,
      );
    });
  });
}
