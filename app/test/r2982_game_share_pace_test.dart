import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/desire/game_share_pace.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/proactive_frequency.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase app;
  late Database sql;
  final now = DateTime(2026, 12, 31, 14);
  DateTime ago(int minutes) => now.subtract(Duration(minutes: minutes));

  setUp(() async {
    app = await AppDatabase.createForTesting(databaseFactoryFfi);
    sql = await app.database;
  });
  tearDown(() => app.closeForTesting());

  Future<void> chat(String id, int minutes,
      {bool user = false, bool automatic = true}) =>
      app.insertMessage(ChatMessage(
        id: id,
        role: user ? 'user' : 'assistant',
        content: '短消息',
        createdAt: ago(minutes),
        isProactive: !user && automatic,
      ));

  Future<void> receipt(String id, int minutes,
      {String trigger = 'game_share:activity',
      String decision = 'sent'}) async {
    await sql.insert('proactive_history', {
      'id': '$id-$minutes-$decision',
      'trigger_reason': trigger,
      'decision': decision,
      'message_id': id,
      'created_at': ago(minutes).millisecondsSinceEpoch,
    });
  }

  Future<String?> pace([DateTime? at]) => GameSharePace.blocked(sql, at ?? now);

  test('one rolling window across three games, deduplicated by message', () async {
    await receipt('arcade', 115);
    await receipt('arcade', 114);
    await chat('fishbowl:fish:story', 80);
    await receipt('fishbowl:fish:story', 80);
    expect(await pace(), isNull);
    await chat('valley-share:day', 32);
    await chat('reply', 20, user: true);
    expect(await pace(), 'game_share_window');
    expect(await pace(now.add(const Duration(minutes: 7))), isNull);
  });

  test('regular and immediate arcade shares use the active profile without a reset', () async {
    await receipt('regular', 2);
    expect(await pace(), 'game_share_gap');
    await receipt('instant', 0, trigger: 'game_share:immediate:activity');
    for (final (mode, minutes) in [('quiet', 30), ('natural', 15), ('frequent', 8)]) {
      await app.setSetting(ProactiveFrequencyPolicy.settingKey, mode);
      final edge = now.add(Duration(minutes: minutes));
      expect(await pace(edge.subtract(const Duration(milliseconds: 1))), 'game_share_gap');
      expect(await pace(edge), isNull);
    }
  });

  test('requested results, private answers and unsuccessful attempts are exempt', () async {
    await chat('report', 1);
    await receipt('report', 1, trigger: 'game_share:requested:result');
    await chat('live', 1);
    await receipt('live', 1, trigger: 'game_share:immediate:requested:live');
    await chat('fishbowl-reply:request', 0, automatic: false);
    await chat('valley-share:manual', 0, automatic: false);
    await receipt('silent', 0, decision: 'skipped');
    await receipt('lost', 0, decision: 'failed');
    await receipt('web', 0, trigger: 'web_share:story');
    expect(await pace(), isNull);
    await receipt('lost', 0);
    expect(await pace(), 'game_share_gap');
  });

  test('two unanswered contacts pause all games, a reply does not reset the interval', () async {
    await chat('ordinary', 65);
    await chat('fishbowl:f:one', 45);
    expect(await pace(), 'game_share_unanswered');
    await chat('answer', 41, user: true);
    expect(await pace(), isNull);
    await chat('valley-share:new', 5);
    await chat('follow-up', 4, user: true);
    expect(await pace(), 'game_share_gap');
    expect(await pace(now.add(const Duration(minutes: 30))), isNull);
  });

  test('unanswered checks use only the last eight messages in the current context', () async {
    await chat('a', 90);
    await chat('b', 85);
    for (var i = 0; i < 6; i++) {
      await chat('other-$i', 80 - i, automatic: false);
    }
    expect(await pace(), 'game_share_unanswered');
    await chat('other-6', 74, automatic: false);
    expect(await pace(), isNull);
    await chat('c', 70);
    await chat('d', 69);
    expect(await pace(), 'game_share_unanswered');
    await app.setSetting('conversation_context_reset_at', ago(60).millisecondsSinceEpoch.toString());
    expect(await pace(), isNull);
  });

  Future<String?> deliver(String id, {bool arcade = false}) =>
      app.commitProactiveMessageIfCurrent(
        message: ChatMessage(
          id: id,
          role: 'assistant',
          content: '想分享这一件。',
          createdAt: now,
          isProactive: true,
          proactiveIntent: 'social_share',
        ),
        evaluationStartedAt: now,
        deliveryAt: now,
        proactiveTriggerReason: arcade ? 'game_share:immediate:activity' : null,
        unsolicitedGameShare: !id.startsWith('fishbowl:'),
        valleyShareGuard: id.startsWith('valley-share:') ? (_) async => true : null,
        islandShareGuard: id.startsWith('fishbowl:') ?
            (txn) async => await GameSharePace.blocked(txn, now) == null : null,
      );

  test('two nominations may pass but concurrent commits admit only one', () async {
    expect(await pace(), isNull);
    expect(await pace(), isNull);
    final results = await Future.wait([
      deliver('fishbowl:f:one'),
      deliver('valley-share:two'),
      deliver('arcade', arcade: true),
    ]);
    expect(results.where((result) => result == null), hasLength(1));
    expect(await sql.query('messages'), hasLength(1));
    expect(await pace(), 'game_share_gap');
  });

  test('a rolled-back delivery reserves nothing and can retry', () async {
    await sql.execute('''
      CREATE TRIGGER fail_receipt BEFORE INSERT ON proactive_history
      BEGIN SELECT RAISE(ABORT, 'test failed receipt'); END
    ''');
    await expectLater(deliver('retry', arcade: true), throwsA(isA<DatabaseException>()));
    expect(await app.messageById('retry'), isNull);
    expect(await pace(), isNull);
    await sql.execute('DROP TRIGGER fail_receipt');
    expect(await deliver('retry', arcade: true), isNull);
    expect(await pace(), 'game_share_gap');
    expect(await sql.query('proactive_history'), hasLength(1));
  });
}
