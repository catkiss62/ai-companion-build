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
}
