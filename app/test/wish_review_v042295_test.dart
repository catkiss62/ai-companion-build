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
  final start = DateTime(2026, 5, 1);
  const jointGoal = '我想和你分别为这幅画取名，并各自说出理由';
  const jointCriterion = '我们都给画取名，并各自说出理由';
  const userText = '我给画取名叫晚渡，因为小船靠岸了。';
  const replyText = '我给画取名叫归巢，因为屋里的灯还亮着。';
  const apart = '今天午饭挺好吃，刚喝完一杯水。';

  CompanionWish wish(
    String goal,
    String criterion, {
    DateTime? deadline,
    String progress = '',
    List<WishNote> notes = const [],
  }) => CompanionWish(
    id: 'w',
    goal: goal,
    reason: '想了解彼此',
    criterion: criterion,
    route: 'user',
    completionKind: 'user_text',
    createdAt: start,
    updatedAt: start,
    progress: progress,
    deadline: deadline,
    notes: notes,
  );

  Future<AppDatabase> seed(
    CompanionWish w,
    String user,
    String reply,
    DateTime firstAt,
  ) async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    await WishStore(
      db,
    ).save([w], expected: '', fence: (await db.captureBrainWorkFence())!);
    final u = ChatMessage(
      id: 'u',
      role: 'user',
      content: user,
      createdAt: firstAt,
    );
    final a = ChatMessage(
      id: 'a',
      role: 'assistant',
      content: reply,
      createdAt: firstAt.add(const Duration(minutes: 1)),
    );
    final turn = await db.createGenerationTurn(
      user: u,
      assistantMessageId: 'a',
      model: 'synthetic',
      reasoningEffort: 'high',
    );
    final job = (await db.claimGenerationJob(turn.id))!;
    expect(
      await db.completeGenerationJobIfCurrent(
        jobId: job.id,
        runToken: job.runToken,
        assistant: a,
      ),
      true,
    );
    return db;
  }

  for (final mode in ['active', 'expiry', 'automatic pause']) {
    test(
      'both contributed before expiry/automatic pause. actual stored state $mode',
      () async {
        final w = wish(
          jointGoal,
          jointCriterion,
          progress: '等两个人给画取名',
          deadline: mode == 'automatic pause'
              ? null
              : start.add(const Duration(days: 3)),
        );
        final when = start.add(
          Duration(days: mode == 'automatic pause' ? 28 : 1),
        );
        final at = start.add(
          Duration(
            days: mode == 'automatic pause'
                ? 31
                : mode == 'expiry'
                ? 4
                : 2,
          ),
        );
        final db = await seed(w, userText, replyText, when);
        var audit = 0, main = 0;
        final engine = WishEngine(
          db,
          reviewer: (m) async {
            if (m['exchange_review'] == true) {
              audit++;
              final line = (m['wishes'] as List).single['timeline'] as List;
              String ref(String text) =>
                  line.singleWhere((e) => e['text'] == text)['ref'];
              return {
                'decisions': [
                  {
                    'id': 'w',
                    'outcome': 'complete',
                    'why': '双方各自为画取名并说了理由。',
                    'user_ref': ref(userText),
                    'reply_ref': ref(replyText),
                    'user_quote': '晚渡，因为小船靠岸了',
                    'reply_quote': '归巢，因为屋里的灯还亮着',
                    'exchange_fulfils_agreement': true,
                  },
                ],
              };
            }
            main++;
            return {
              'updates': [
                {
                  'id': 'w',
                  'state': 'completed',
                  'speech_act': 'conversation_settlement',
                  'observed': true,
                  'same_target': true,
                  'confidence': 1.0,
                  'evidence_id': 'chat:u',
                  'quote': '晚渡，因为小船靠岸了',
                  'closing_reply_id': 'chat:a',
                  'closing_quote': '归巢，因为屋里的灯还亮着',
                  'progress': '双方各自为画取名并说了理由。',
                },
              ],
            };
          },
        );
        await engine.maybeRefresh(now: at, upgradeOnly: true);
        expect(main, 1);
        expect(audit, 1);
        expect((await WishStore(db).load()).single.state, 'completed');
      },
    );
  }

  for (final name in ['马里奥', '我喜欢马里奥']) {
    test('a real game name, $name', () async {
      const g = '我想知道你爱哪个游戏角色';
      const criterion = '说出一个你喜欢的游戏角色名字';
      final w = wish(g, criterion);
      final db = await seed(
        w,
        name,
        '这个名字我收到了。',
        start.add(const Duration(days: 1)),
      );
      var secondary = 0;
      final engine = WishEngine(
        db,
        reviewer: (m) async {
          if (m['exchange_review'] == true) {
            secondary++;
            final line = (m['wishes'] as List).single['timeline'] as List;
            return {
              'decisions': [
                {
                  'id': 'w',
                  'outcome': 'user_text_delivered',
                  'required_parties': 'user',
                  'why': '用户已经说出了喜欢的角色。',
                  'goal_kind': 'discussion',
                  'goal_quote': criterion,
                  'user_ref': line.singleWhere((e) => e['text'] == name)['ref'],
                  'user_quote': name,
                },
              ],
            };
          }
          return {
            'updates': [
              {
                'id': 'w',
                'state': 'completed',
                'observed': true,
                'same_target': true,
                'confidence': 1.0,
                'evidence_id': 'chat:u',
                'quote': name,
                'progress': '用户已经说出了喜欢的角色。',
              },
            ],
          };
        },
      );
      await engine.maybeRefresh(now: start.add(const Duration(days: 2)));
      expect(secondary, 1);
      expect((await WishStore(db).load()).single.state, 'completed');
    });
  }

  test(
    'a one-sided report cannot complete a two-sided exchange',
    () async {
      final db = await seed(
        wish(jointGoal, jointCriterion),
        userText,
        apart,
        start.add(const Duration(days: 1)),
      );
      await db.setSetting(WishEngine.upgradeKey, '1');
      var audit = 0;
      final engine = WishEngine(
        db,
        reviewer: (m) async {
          if (m['exchange_review'] == true) {
            audit++;
            return {
              'decisions': [
                {'id': 'w', 'outcome': 'open', 'why': '还缺少另一位的命名。'},
              ],
            };
          }
          return {
            'updates': [
              {
                'id': 'w',
                'state': 'completed',
                'observed': true,
                'same_target': true,
                'confidence': 1.0,
                'evidence_id': 'chat:u',
                'quote': '晚渡，因为小船靠岸了',
                'progress': '已给画取名。',
              },
            ],
          };
        },
      );
      expect(
        await engine.maybeRefresh(now: start.add(const Duration(days: 2))),
        true,
      );
      final saved = (await WishStore(db).load()).single;
      expect(audit, 1);
      expect(saved.state, 'active');
      expect(saved.evidenceIds, isEmpty);
    },
  );

  test(
    'a discarded source cannot overwrite current progress',
    () async {
      final db = await seed(
        wish(
          jointGoal,
          jointCriterion,
          progress: '等取名',
          notes: const [
            WishNote('progress', ['chat:u']),
          ],
        ),
        apart,
        '这幅画取名的事，还可以慢慢想。',
        start.add(const Duration(days: 1)),
      );
      var audit = 0;
      final engine = WishEngine(
        db,
        reviewer: (m) async {
          if (m['exchange_review'] == true) {
            audit++;
            final view = (m['wishes'] as List).single;
            final line = view['timeline'] as List;
            final ref = line.singleWhere((e) => e['text'] == apart)['ref'];
            final bookmark = (view['bookmarks'] as List).single['ref'];
            return {
              'decisions': [
                {
                  'id': 'w',
                  'outcome': 'open',
                  'user_ref': ref,
                  'user_quote': '刚喝完一杯水',
                  'why': '午饭以后再给画取名。',
                  'discard_notes': [bookmark],
                },
              ],
            };
          }
          return {
            'updates': [
              {
                'id': 'w',
                'state': 'unchanged',
                'evidence_ids': [],
                'reason_code': 'criterion_unmet',
              },
            ],
          };
        },
      );
      await engine.maybeRefresh(
        now: start.add(const Duration(days: 2)),
        upgradeOnly: true,
      );
      final saved = (await WishStore(db).load()).single;
      expect(audit, 1);
      expect(saved.notes, isEmpty);
      expect(saved.progress, '等取名');
    },
  );
}
