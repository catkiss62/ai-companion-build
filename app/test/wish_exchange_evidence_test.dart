import 'dart:convert';
import 'package:ai_companion_localfirst/core/wishes/wish_source_history.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/wishes/companion_wish.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_engine.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_exchange_review.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_review_material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final start = DateTime(2026, 5, 1);
  final now = start.add(const Duration(days: 4));
  final wish = CompanionWish(
    id: 'w',
    goal: '各自给那幅画起个名字，并讲讲原因',
    criterion: '两个人都给出名字和理由',
    reason: '换个角度看画',
    route: 'user',
    completionKind: 'user_text',
    createdAt: start,
    updatedAt: start,
    progress: '她还没取名',
  );
  final group = <WishEvidence>[
    WishEvidence(
      id: 'chat:u',
      kind: 'user_text',
      text: '我取名叫晚渡，因为小船靠岸了。',
      at: start.add(const Duration(hours: 2)),
    ),
    WishEvidence(
      id: 'chat:a',
      kind: 'assistant_text',
      text: '我叫它归巢，屋里的灯还亮着。',
      proactive: true,
      at: start.add(const Duration(days: 1)),
    ),
  ];
  final answer = {
    'id': 'w',
    'outcome': 'complete',
    'why': '双方已各自给画取名并解释了缘由',
    'user_ref': 'S1',
    'reply_ref': 'S2',
    'user_quote': '晚渡，因为小船靠岸了',
    'reply_quote': '归巢，屋里的灯还亮着',
    'exchange_fulfils_agreement': true,
  };
  test('R29.7.19 a revised agreement and both contributions stay bound through restore', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final store = WishStore(db);
    await store.save([wish], expected: '', fence: (await db.captureBrainWorkFence())!);
    const offer = '原来约的甲画找不到了，换成乙画各取一个名字行吗？';
    const assent = '行，我们改成给乙画各取一个名字再讲讲理由。';
    Future<void> turn(String uid, String aid, String user, String reply, int hour) async {
      final created = await db.createGenerationTurn(
        user: ChatMessage(id: uid, role: 'user', content: user,
            createdAt: start.add(Duration(hours: hour))),
        assistantMessageId: aid, model: 'test', reasoningEffort: 'high');
      final run = (await db.claimGenerationJob(created.id))!;
      expect(await db.completeGenerationJobIfCurrent(
        jobId: run.id, runToken: run.runToken,
        assistant: ChatMessage(id: aid, role: 'assistant', content: reply,
            createdAt: start.add(Duration(hours: hour, minutes: 1)))), isTrue);
    }
    await turn('offer', 'yes', offer, assent, 1);
    await turn('u', 'a', group.first.text, group.last.text, 2);
    final engine = WishEngine(db, reviewer: (m) async {
      final view = (m['wishes'] as List).single;
      if (m['exchange_review'] == true) {
        final line = view['timeline'] as List;
        String ref(String text) => line.singleWhere((e) => e['text'] == text)['ref'];
        return {'decisions': [{...answer,
          'user_ref': ref(group.first.text), 'reply_ref': ref(group.last.text),
        }]};
      }
      return {'updates': [{
        'id': 'w', 'state': 'completed', 'same_target': false, 'observed': true,
        'confidence': .99, 'evidence_id': 'chat:u', 'quote': group.first.text,
        'agreement': {'proposal_id': 'chat:offer', 'evidence_id': 'chat:yes', 'quote': assent},
      }]};
    });
    expect(await engine.maybeRefresh(now: now, upgradeOnly: true), isTrue);
    final saved = (await store.load()).single;
    expect(saved.state, 'completed');
    expect(saved.evidenceIds, containsAll(['chat:offer','chat:yes','chat:u','chat:a']));
    await db.importAll(jsonDecode(jsonEncode(await db.exportAll())) as Map<String, dynamic>);
    final restored = (await store.load()).single;
    expect(restored.state, 'completed');
    final refs = restored.sourceHistory.first['refs'] as List;
    expect(refs.map((e) => e['id']), unorderedEquals(['offer','yes','u','a']));
    final sql = await db.database;
    for (final ref in refs) {
      final copy = [restored];
      expect(await WishSourceHistory.reconcile(sql, copy,
          revoked: ref['id'], revision: ref['revision']), isTrue);
      expect(copy.single.state, 'active');
      expect(copy.single.progress, wish.progress);
      expect(copy.single.sourceHistory, isEmpty);
    }
    final untouched = [restored];
    expect(await WishSourceHistory.reconcile(sql, untouched,
        revoked: 'other', revision: 0), isFalse);
    expect(untouched.single.state, 'completed');
  });

  test('R29.7.19 a focused review cannot silently substitute another work', () {
    final offer = WishEvidence(id: 'p', kind: 'user_text', text: '改为乙画可以吗？',
        at: start.add(const Duration(minutes: 1)));
    final yes = WishEvidence(id: 'y', kind: 'assistant_text', text: '行，改成乙画。',
        at: start.add(const Duration(minutes: 2)), proposalIds: [offer.id]);
    final items = [...group, offer, yes];
    final changed = {...answer, 'same_target': false};
    expect(WishExchangeReview.decision(wish, items, changed, now), isNull);
    final agreement = {'proposal_id': 'S3', 'evidence_id': 'S4', 'quote': yes.text};
    final row = WishExchangeReview.decision(wish, items,
        {...changed, 'agreement': agreement}, now)!;
    CompanionWish settle(Map update) => WishPolicy.apply(wishes: [wish], evidence: items,
        catalogIds: {}, now: now, canGenerate: false, verifiedExchanges: {'w'},
        payload: {'updates':[update]}).single;
    expect(settle(row).state, 'completed');
    expect(settle({...row, 'agreement':null}).active, isTrue);
    expect(settle({...row, 'agreement':{...row['agreement'] as Map,'quote':'换别的吧'}}).active, isTrue);
    expect(WishExchangeReview.decision(wish, items, {...changed, 'agreement': agreement}, now,
        initial: {'agreement': {'proposal_id': 'p', 'evidence_id': 'chat:a'}}), isNull);
  });

  test(
    'two source-checked contributions can finish a wish despite the old progress',
    () {
      expect(WishExchangeReview.eligible(wish, group), isTrue);
      final row = WishExchangeReview.decision(wish, group, answer, now)!;
      CompanionWish apply(Set<String> reviewed) => WishPolicy.apply(
        wishes: [wish],
        payload: {
          'updates': [row],
        },
        evidence: group,
        catalogIds: {},
        now: now,
        canGenerate: false,
        verifiedExchanges: reviewed,
      ).single;
      expect(apply({}).active, isTrue);
      expect(apply({'w'}).state, 'completed');
      expect(apply({'w'}).evidenceIds, containsAll(['chat:u', 'chat:a']));
      expect(apply({'w'}).progress, answer['why']);
    },
  );
  test(
    'unconfirmed agreement, mismatched speaker, invented quote and clipped evidence cannot close',
    () {
      for (final delta in [
        {'exchange_fulfils_agreement': false},
        {'reply_ref': 'S1'},
        {'reply_quote': '我最喜欢天空的深蓝'},
      ]) {
        expect(
          WishExchangeReview.decision(wish, group, {...answer, ...delta}, now),
          isNull,
        );
      }
      final later = WishExchangeReview.decision(wish, group, {
        ...answer,
        'outcome': 'open',
        'why': '只约好取名，还欠她的理由。',
      }, now)!;
      expect(later['state'], 'unchanged');
      expect(
        WishExchangeReview.decision(
          wish,
          [
            group.first,
            WishEvidence(
              id: 'chat:a',
              kind: 'assistant_text',
              text: group.last.text,
              at: group.last.at,
              truncated: true,
            ),
          ],
          answer,
          now,
        ),
        isNull,
      );
    },
  );
  test(
    'invalid optional references leave the wish review usable without changing progress',
    () {
      final result = WishReviewMaterial.resolveReferences(
        {
          'updates': [
            {
              'id': 'w',
              'state': 'unchanged',
              'reason_code': 'criterion_unmet',
              'evidence_ids': ['S1', 'elsewhere'],
              'current_progress': '这是一条不相关的进度',
            },
          ],
        },
        {'w': group},
        {'chat:u', 'chat:a', 'elsewhere'},
      );
      final row = (result['updates'] as List).single;
      expect(row['evidence_ids'], ['chat:u', 'elsewhere']);
      expect(row.containsKey('current_progress'), false);
    },
  );
  test(
    'review uses the verified exchange after a new bookmark and removes an unrelated legacy bookmark',
    () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      final store = WishStore(db);
      final old = wish.copyWith(
        notes: [
          const WishNote('progress', ['chat:aside']),
        ],
      );
      await store.save(
        [old],
        expected: '',
        fence: (await db.captureBrainWorkFence())!,
      );
      final sql = await db.database;
      await db.insertMessage(
        ChatMessage(
          id: 'aside',
          role: 'user',
          content: '外面在修路。',
          createdAt: start.add(const Duration(minutes: 30)),
        ),
      );
      final user = ChatMessage(
        id: 'u',
        role: 'user',
        content: group.first.text,
        createdAt: group.first.at,
      );
      final reply = ChatMessage(
        id: 'a',
        role: 'assistant',
        content: group.last.text,
        createdAt: group.last.at,
      );
      final created = await db.createGenerationTurn(
        user: user,
        assistantMessageId: 'a',
        model: 'test',
        reasoningEffort: 'high',
      );
      final job = (await db.claimGenerationJob(created.id))!;
      expect(
        await db.completeGenerationJobIfCurrent(
          jobId: job.id,
          runToken: job.runToken,
          assistant: reply,
        ),
        true,
      );
      final pair = {
        for (final item in [user, reply])
          item.role: (await ConversationSourceStore.qualifyMessage(
            sql,
            item.id,
          ))!.toJson(),
      };
      final proposed = {
        'id': 'w',
        'kind': 'delivery',
        'speaker': 'user',
        'quote': '晚渡，因为小船靠岸了',
        'wish_quote': '给出名字和理由',
        'change': '用户已经取好名字，也解释了名字的来历。',
      };
      Future<void> note(Map row) => store.noteTurn(
        [row],
        pair,
        ['w'],
        userText: user.content,
        assistantText: reply.content,
      );
      await note({...proposed, 'wish_quote': '明天去别处'});
      await note({...proposed, 'quote': '今天还在等快递'});
      expect((await store.load()).single.notes, hasLength(1));
      await note(proposed);
      expect((await store.load()).single.notes, hasLength(2));
      final engine = WishEngine(
        db,
        reviewer: (m) async {
          if (m['exchange_review'] != true)
            return {
              'updates': [
                {
                  'id': 'w',
                  'state': 'unchanged',
                  'reason_code': 'criterion_unmet',
                  'evidence_ids': ['missing'],
                },
              ],
            };
          final view = (m['wishes'] as List).single;
          final timeline = view['timeline'] as List;
          String ref(String text) =>
              timeline.singleWhere((e) => e['text'] == text)['ref'];
          final oldRef = ref('外面在修路。');
          final oldBookmark = (view['bookmarks'] as List).singleWhere(
            (e) => (e['sources'] as List).contains(oldRef),
          );
          return {
            'decisions': [
              {
                ...answer,
                'user_ref': ref(user.content),
                'reply_ref': ref(reply.content),
                'discard_notes': [oldBookmark['ref']],
              },
            ],
          };
        },
      );
      expect(await engine.maybeRefresh(now: now, upgradeOnly: true), true);
      final saved = (await store.load()).single;
      expect(saved.state, 'completed');
      expect(saved.notes.any((n) => n.ids.contains('chat:aside')), false);
      expect(saved.evidenceIds, containsAll(['chat:u', 'chat:a']));
    },
  );
  test(
    'a rejected state change retains the upgrade and pending work until its retry commits',
    () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      final store = WishStore(db);
      final w = wish.copyWith(
        notes: [
          const WishNote('progress', ['chat:u', 'chat:a']),
        ],
      );
      await store.save(
        [w],
        expected: '',
        fence: (await db.captureBrainWorkFence())!,
      );
      await db.setSetting('companion_wish_review_v21_completed', '1');
      await db.setSetting(WishStore.pendingReviewKey, 'pending');
      for (final s in group) {
        await db.insertMessage(
          ChatMessage(
            id: s.id.substring(5),
            role: s.kind == 'user_text' ? 'user' : 'assistant',
            content: s.text,
            createdAt: s.at,
            isProactive: s.proactive,
          ),
        );
      }
      int calls = 0;
      final engine = WishEngine(
        db,
        reviewer: (m) async {
          if (m['exchange_review'] != true)
            return {
              'updates': [
                {
                  'id': w.id,
                  'state': 'unchanged',
                  'reason_code': 'criterion_unmet',
                  'evidence_ids': [],
                },
              ],
            };
          calls++;
          final timeline = (m['wishes'] as List).single['timeline'] as List;
          String ref(WishEvidence s) =>
              timeline.singleWhere((e) => e['text'] == s.text)['ref'];
          return {
            'decisions': [
              {
                ...answer,
                'why': '双方均已交付',
                'user_ref': ref(group.first),
                'reply_ref': ref(group.last),
                'reply_quote': calls == 1 ? '没有出现的原句' : answer['reply_quote'],
              },
            ],
          };
        },
      );
      expect(await engine.maybeRefresh(now: now, upgradeOnly: true), false);
      expect((await store.load()).single.active, true);
      expect(await db.getSetting(WishEngine.upgradeKey), isNot('1'));
      expect(await db.getSetting(WishStore.pendingReviewKey), 'pending');
      expect(
        await engine.maybeRefresh(
          now: now.add(WishEngine.reviewGap),
          upgradeOnly: true,
        ),
        true,
      );
      final saved = (await store.load()).single;
      expect(saved.state, 'completed');
      expect(saved.progress, '双方均已交付');
      expect(await db.getSetting(WishStore.pendingReviewKey), '');
      expect(await db.getSetting(WishEngine.upgradeKey), '1');
    },
  );

  test(
    'periodic review prunes exactly the unrelated note from an active wish and rewrites grounded progress',
    () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      final store = WishStore(db);
      await store.save(
        [
          wish.copyWith(
            notes: [
              const WishNote('proposal', ['chat:old']),
              const WishNote('agreement', ['chat:keep']),
            ],
          ),
        ],
        expected: '',
        fence: (await db.captureBrainWorkFence())!,
      );
      for (final item in [
        ('old', '午饭有土豆。'),
        ('keep', '我们各自讲讲这幅画的名字。'),
        ('u', group.first.text),
      ]) {
        await db.insertMessage(
          ChatMessage(
            id: item.$1,
            role: 'user',
            content: item.$2,
            createdAt: start.add(Duration(hours: item.$1.length)),
          ),
        );
      }
      final engine = WishEngine(
        db,
        reviewer: (m) async {
          final view = (m['wishes'] as List).single;
          final candidates = view['candidate_evidence'] as List;
          final notes = view['private_notes'] as List;
          final ref = candidates.singleWhere((e) => e['id'] == 'chat:u')['ref'];
          final oldRef = notes.singleWhere(
            (e) => (e['ids'] as List).contains('chat:old'),
          )['ref'];
          return {
            'updates': [
              {
                'id': wish.id,
                'state': 'unchanged',
                'reason_code': 'criterion_unmet',
                'discard_notes': [oldRef],
                'evidence_ids': [ref],
                'current_progress': '他已经取好名字并讲了小船，另一方尚未取名。',
                'private_note': {
                  'kind': 'delivery',
                  'source_id': ref,
                  'wish_quote': '给出名字和理由',
                  'speaker': 'user',
                  'quote': '晚渡，因为小船靠岸了',
                  'change': '他取名叫晚渡，理由是小船靠岸。',
                },
              },
            ],
          };
        },
      );
      expect(await engine.maybeRefresh(now: now, upgradeOnly: true), true);
      final saved = (await store.load()).single;
      expect(saved.active, true);
      expect(saved.notes.map((n) => n.ids.single), ['chat:keep', 'chat:u']);
      expect(saved.progress, contains('另一方尚未取名'));
    },
  );

  test(
    'unguarded review notes, wrong speakers, another wish’s sources and unsupported summaries cannot change progress',
    () {
      final aside = WishEvidence(
        id: 'chat:elsewhere',
        kind: 'user_text',
        text: '午饭有土豆。',
        at: group.first.at,
      );
      final good = {
        'source_id': group.first.id,
        'kind': 'progress',
        'speaker': 'user',
        'wish_quote': '给出名字和理由',
        'quote': '晚渡，因为小船靠岸了',
        'change': '用户已经取了名字。',
      };
      for (final bad in [
        {
          'kind': 'progress',
          'ids': ['chat:elsewhere'],
        },
        {...good, 'speaker': 'assistant'},
        {...good, 'source_id': 'chat:elsewhere', 'quote': '午饭有土豆。'},
        {...good, 'wish_quote': '搭起五彩的桥'},
        {...good, 'quote': '并未发生的交付'},
      ]) {
        final saved = WishPolicy.apply(
          wishes: [wish],
          evidence: [...group, aside],
          now: now,
          catalogIds: {},
          canGenerate: false,
          candidateGroups: {wish.id: group},
          payload: {
            'updates': [
              {
                'id': wish.id,
                'state': 'unchanged',
                'evidence_ids': [group.first.id],
                'current_progress': '这行不能写入进度。',
                'private_note': bad,
              },
            ],
          },
        ).single;
        expect(saved.notes, isEmpty);
        expect(saved.progress, wish.progress);
      }
    },
  );
  test(
    'a discussion about a game can settle by dialogue while actually playing requires a receipt',
    () {
      CompanionWish goal(String criterion, String kind) => CompanionWish(
        id: 'w',
        goal: '聊聊这款游戏',
        criterion: criterion,
        reason: '想和你试试',
        route: 'user',
        completionKind: kind,
        createdAt: start,
        updatedAt: start,
      );
      final discussion = goal('各自说说喜欢的游戏剧情', 'user_text');
      final play = goal('一起玩这款游戏通关', 'user_text');
      final actual = goal('一起玩这款游戏通关', 'shared_play');
      final single = goal('请你推荐一款喜欢的游戏', 'user_text');
      final singleAnswer = {
        ...answer,
        'outcome': 'user_text_delivered', 'required_parties':'user',
        'goal_kind': 'discussion',
        'goal_quote': '推荐一款喜欢的游戏',
      };
      final singleDecision = WishExchangeReview.decision(
        single,
        group,
        singleAnswer,
        now,
      )!;
      CompanionWish singleResult(Set<String> verified) => WishPolicy.apply(
        wishes: [single],
        payload: {
          'updates': [singleDecision],
        },
        evidence: group,
        catalogIds: {},
        now: now,
        canGenerate: false,
        verifiedExchanges: verified,
      ).single;
      expect(singleResult({}).active, true);
      expect(singleResult({'w'}).state, 'completed');
      final classified = {
        ...answer,
        'goal_kind': 'discussion',
        'goal_quote': '说说喜欢的游戏剧情',
      };
      expect(WishExchangeReview.eligible(discussion, group), true);
      expect(
        WishExchangeReview.decision(
          discussion,
          group,
          classified,
          now,
        )?['state'],
        'completed',
      );
      expect(WishExchangeReview.decision(play, group, classified, now), isNull);
      expect(
        WishExchangeReview.decision(play, group, {
          ...answer,
          'goal_kind': 'play',
        }, now),
        isNull,
      );
      expect(WishExchangeReview.eligible(actual, group), false);
      final raw = {
        'id': 'w',
        'state': 'completed',
        'same_target': true,
        'confidence': .99,
        'observed': true,
        'evidence_id': group.first.id,
        'quote': group.first.text,
        'progress': '她们提到了这款游戏',
      };
      expect(
        WishPolicy.apply(
          wishes: [play],
          evidence: group,
          now: now,
          catalogIds: {},
          canGenerate: false,
          payload: {
            'updates': [raw],
          },
        ).single.active,
        true,
      );
    },
  );

  test(
    'photo and negotiated target short references resolve in their own wish',
    () {
      final result = WishReviewMaterial.resolveReferences(
        {
          'updates': [
            {
              'id': 'w',
              'state': 'completed',
              'evidence_id': 'S1',
              'agreement': {'evidence_id': 'S2', 'proposal_id': 'S1'},
              'supporting_photo': {'evidence_id': 'photo:original'},
            },
          ],
        },
        {'w': group},
        {'chat:u', 'chat:a', 'photo:original'},
      );
      final row = (result['updates'] as List).single;
      expect(row['evidence_id'], 'chat:u');
      expect(row['agreement'], {
        'evidence_id': 'chat:a',
        'proposal_id': 'chat:u',
      });
      expect(row['supporting_photo'], {'evidence_id': 'photo:original'});
    },
  );

  test(
    'declared joint play keeps a game receipt requirement even when a draft labels it as text',
    () {
      List<CompanionWish> draft(Set<String> catalog) => WishPolicy.apply(
        wishes: [],
        evidence: group,
        now: now,
        catalogIds: catalog,
        canGenerate: true,
        payload: {
          'updates': [],
          'new_wish': {
            'goal': '想和你一起把图案连完整',
            'reason': '想配合看看',
            'route': 'user',
            'game_id': 'puzzle',
            'criterion': '同一局中双方都落过一子',
            'completion_kind': 'user_text',
            'companion_action': 'shared_game',
            'source_ids': [group.first.id],
          },
        },
      );
      expect(draft({'puzzle'}).single.completionKind, 'shared_play');
      expect(draft({}), isEmpty);
    },
  );
}
