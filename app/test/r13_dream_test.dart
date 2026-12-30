import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/reflection/deep_reflection_engine.dart';
import 'package:ai_companion_localfirst/core/self/dream_contract.dart';
import 'package:ai_companion_localfirst/core/self/dream_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final now = DateTime.now();
  const words = '我喜欢先听完，再慢慢回答。';
  const view = '我愿意给对方多一点时间。';
  final earlier = DreamSource(
    id: 'chat:before',
    kind: 'user_text',
    text: words,
    at: now.millisecondsSinceEpoch - 1,
    fresh: true,
  );

  Map<String, dynamic> propose({
    String understanding = view,
    String choice = '先听听。',
    String uncertainty = '还看具体情况。',
    DreamSource? later,
    String role = 'counter',
    String quote = words,
  }) => {
    'changes': [
      {
        'action': 'upsert',
        'id': 'pace',
        'domain': 'conversation',
        'stance': later == null ? 'tentative' : 'considered',
        'understanding': understanding,
        'choice': choice,
        'uncertainty': uncertainty,
        'reason': '交流节奏值得再看看',
        'basis': 'new_experience',
        'evidence': [
          {'id': earlier.id, 'quote': quote, 'role': 'support'},
          if (later != null)
            {'id': later.id, 'quote': later.text, 'role': role},
        ],
      },
    ],
  };

  final original = DreamContract.apply(
    payload: propose(),
    state: {},
    sources: [earlier],
    now: now,
  )!;
  Map<String, dynamic> revise(String text, {
    String understanding = ' 我愿意给对方，多一点时间！',
    String role = 'counter',
  }) {
    final later = DreamSource(
      id: 'chat:later',
      kind: 'user_text',
      text: text,
      at: now.millisecondsSinceEpoch + 1,
      fresh: true,
    );
    return DreamContract.apply(
      payload: propose(
        later: later,
        understanding: understanding,
        choice: '先听听',
        uncertainty: '还看具体情况…',
        role: role,
      ),
      state: original,
      sources: [
        DreamSource(id: earlier.id, kind: earlier.kind, text: words, at: earlier.at),
        later,
      ],
      now: now.add(const Duration(days: 1)),
    )!;
  }

  test('punctuation and a fresh counter cannot refresh or promote a view', () {
    expect(revise('这一次我希望你快一点回答。'), original);
    expect(revise('我喜欢先听完 再慢慢回答！', role: 'support'), original);
    final rewritten = revise('这一次我希望你快一点回答。', understanding: '我想先弄清这次有多急。');
    final item = DreamContract.records(rewritten['insights']).single;
    expect(item['understanding'], '我想先弄清这次有多急。');
    expect(item['stance'], 'tentative');
  });

  test('distinct later support promotes, while quotes stay exact', () {
    final next = revise('今天也很喜欢你等我把话说完。', role: 'support');
    final item = DreamContract.records(next['insights']).single;
    expect(item['stance'], 'considered');
    expect(item['evidence'], hasLength(2));
    expect(DreamContract.records(next['history']).single['revision_kind'], 'new_support');
    expect(DreamContract.apply(
      payload: propose(quote: '我喜欢先听完再慢慢回答'),
      state: {},
      sources: [earlier],
      now: now,
    ), isNull);
  });

  group('R29.7.15 original wording with new counterevidence', () {
    const support = '今天也很喜欢你等我把话说完。';
    const exception = '但今天赶车，我想听你直接回答。';
    final established = revise(support, role: 'support');
    final day = now.add(const Duration(days: 1));
    final review = day.add(const Duration(days: 1));
    final prior = DreamSource(id: 'chat:later', kind: 'user_text', text: support,
        at: now.millisecondsSinceEpoch + 1);
    Map<String, dynamic>? assess({
      String stance = 'tentative',
      String kind = 'user_text',
      bool conditioned = false,
      String text = exception,
      String? quote,
      Map<String, dynamic>? state,
      bool hideSupport = false,
    }) {
      final counter = DreamSource(id: 'chat:counter', kind: kind, text: text,
          at: day.millisecondsSinceEpoch + 1, fresh: true, conditioned: conditioned);
      final payload = propose(later: counter);
      final change = (payload['changes'] as List).single as Map;
      change['stance'] = stance;
      if (quote != null) (change['evidence'] as List).last['quote'] = quote;
      return DreamContract.apply(
        payload: payload,
        state: state ?? established,
        sources: [
          DreamSource(id: earlier.id, kind: earlier.kind, text: words, at: earlier.at),
          if (!hideSupport) prior,
          counter,
        ],
        now: review,
      );
    }

    for (final stance in ['tentative', 'considered']) {
      test('model can keep or soften its view without counting support twice: $stance', () {
        final next = assess(stance: stance)!;
        final item = DreamContract.records(next['insights']).single;
        expect(item['stance'], stance);
        expect(item['revision'], 3);
        expect(item['supported_at'], day.millisecondsSinceEpoch);
        expect(item['updated_at'], (stance == 'tentative' ? review : day).millisecondsSinceEpoch);
        expect(item.containsKey('evidence_repaired_at'), isFalse);
        final evidence = DreamContract.records(item['evidence']);
        expect(evidence.map((r) => r['id']),
            unorderedEquals([earlier.id, prior.id, 'chat:counter']));
        expect(evidence.singleWhere((r) => r['role'] == 'counter')['quote'], exception);
        expect(DreamContract.records(next['history']).first['revision_kind'], 'new_counter');
        expect(assess(stance: stance, state: next), next);
      });
    }

    test('a counter cannot repair lost support, use self-talk or recycle a quote', () {
      expect(assess(hideSupport: true), established);
      expect(assess(kind: 'assistant_text'), established);
      expect(assess(conditioned: true), established);
      expect(assess(text: '我喜欢先听完 再慢慢回答！'), established);
      expect(assess(quote: '实际并没有说过的话'), isNull);
      expect(assess(stance: 'aspiration'), established);
      expect(assess(state: original, stance: 'considered'), original);
    });
  });

  group('reflection material', () {
    late AppDatabase db;
    setUp(() async {
      db = await AppDatabase.createForTesting(databaseFactoryFfi);
      await db.insertMessage(ChatMessage(
        id: 'before', role: 'user', content: words, createdAt: now,
      ));
    });
    tearDown(() async => db.closeForTesting());

    test('quiet bookkeeping is not new material, a changed live view is', () async {
      final live = await DreamStore.originals(await db.database, [earlier.id]);
      Future<void> save(String understanding, int completed) =>
          db.setSetting(DreamStore.stateKey, jsonEncode({
            'last_completed_at': completed,
            'last_quiet_day': 'day-$completed',
            'insights': [
              {
                ...DreamContract.records(original['insights']).single,
                'understanding': understanding,
                'evidence': [
                  {'id': earlier.id, 'fingerprint': live[earlier.id]!.fingerprint,
                    'quote': words, 'role': 'support'},
                ],
              },
            ],
          }));
      final prompts = <String>[];
      final engine = DeepReflectionEngine(db, reviewer: (input) async {
        prompts.add(input['current_self_understanding'] as String);
        return {'topic': null};
      });
      await save(view, 1);
      await engine.maybePrepare(now: now);
      expect(prompts.single, contains(view));
      await save(view, 2);
      await engine.maybePrepare(now: now.add(const Duration(hours: 13)));
      expect(prompts, hasLength(1));
      const changed = '我可以先问对方是否着急。';
      await save(changed, 3);
      await engine.maybePrepare(now: now.add(const Duration(hours: 26)));
      expect(prompts, hasLength(2));
      expect(prompts.last, contains(changed));
    });

    test('in-flight state replacement still rejects a stale completion', () async {
      var reviewed = false;
      final engine = DeepReflectionEngine(db, reviewer: (_) async {
        reviewed = true;
        return {'topic': null};
      }, beforeCommit: () async {
        await db.setSetting(DreamStore.stateKey, '{"insights":[]}');
      });
      await engine.maybePrepare(now: now);
      expect(reviewed, isTrue);
      expect(await db.getSetting(DeepReflectionEngine.sourcesKey), isNull);
    });

    test('unbound island posts and terminal game reports stay isolated', () async {
      const blocked = ['fishbowl:test:one', 'cedar-share:cedar-terminal:game'];
      for (final id in blocked) {
        await db.insertMessage(ChatMessage(
          id: id, role: 'assistant', isProactive: true,
          proactiveIntent: 'social_share', content: '活动流水不能当作独立证据', createdAt: now,
        ));
      }
      final live = await DreamStore.originals(await db.database, [
        earlier.id, for (final id in blocked) 'chat:$id',
      ]);
      expect(live.keys, [earlier.id]);
      final ids = <String>[];
      await DeepReflectionEngine(db, reviewer: (input) async {
        ids.addAll(DreamContract.records(input['sources']).map((s) => s['id'] as String));
        return {'topic': null};
      }).maybePrepare(now: now);
      expect(ids, contains(earlier.id));
      for (final id in blocked) {
        expect(ids, isNot(contains('chat:$id')));
      }
    });
  });
}
