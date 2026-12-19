import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/history/conversation_history_reader.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/world_book_turn_context.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late ConversationHistoryReader reader;
  final first = DateTime(2025, 10, 6, 23, 58);
  final next = first.add(const Duration(minutes: 5));
  const title = '约定的独特暗号';
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    reader = ConversationHistoryReader(db);
  });
  tearDown(() async { await db.closeForTesting(); });

  Future<QualifiedConversationSource> stage({bool qq = false}) async {
    final sql = await db.database;
    final pending = await db.createGenerationTurn(
      user: ChatMessage(id: 'u', role: 'user', content: '我的雨伞到了', createdAt: first),
      assistantMessageId: 'a', model: 'deepseek-flash', reasoningEffort: 'high');
    final job = (await db.claimGenerationJob(pending.id))!;
    expect(await db.completeGenerationJobIfCurrent(
      jobId: job.id, runToken: job.runToken,
      assistant: ChatMessage(id: 'a', role: 'assistant', content: '我要去看星星', createdAt: next)),
      isTrue);
    if (qq) {
      await sql.insert('qq_receipts', {
        'id': 'a@0', 'message_id': 'a', 'message_revision': 0,
        'source_stamp': '[]', 'created_at': next.millisecondsSinceEpoch,
      });
    }
    final fence = (await db.captureBrainWorkFence(settingKeys: const [
      'conversation_context_reset_at', 'conversation_context_reset_count']))!;
    final work = (await db.prepareConversationSummary(workFence: fence, minimumMessages: 1))!;
    expect(work.materials, hasLength(qq ? 1 : 2));
    expect(await db.commitConversationSummaryIfCurrent(work: work, summary: title), isTrue);
    return work.materials.first.source;
  }

  Future<void> moveSequence(String id) async {
    await (await db.database).rawUpdate(
      'UPDATE messages SET source_ingest_seq=source_ingest_seq+100 WHERE id=?', [id]);
  }

  Future<String> handle() async {
    final found = await reader.search({'query': title});
    expect(found.status, AgentToolStatus.succeeded);
    final json = jsonDecode(found.promptData.substring(found.promptData.indexOf('{')).split('\n').first);
    return json['entries'].single['handle'] as String;
  }

  Future<void> expectBlocked() async {
    expect((await reader.search({'query': title})).status, AgentToolStatus.noResult);
  }

  test('unchanged saved source can be relocated, unlike an active work stamp or old handle', () async {
    final saved = await stage();
    final oldHandle = await handle();
    await moveSequence('u');
    final sql = await db.database;
    expect(await saved.matches(sql), isFalse);
    expect((await reader.read({'handle': oldHandle})).status, AgentToolStatus.noResult);
    final result = await reader.read({'handle': await handle()});
    expect(result.promptData, contains('我的雨伞到了'));
    expect(result.promptData, contains('我要去看星星'));
    for (final source in result.historySources) {
      expect(await source.matches(sql), isTrue);
    }
    expect(await saved.matches(sql), isFalse);
    await sql.update('derived_source_links', {'valid': 0},
        where: "owner_kind='summary' AND source_id='u'");
    await expectBlocked();
  });

  test('unlisted QQ peer may move but never joins the user-only summary or ordinary recall', () async {
    final saved = await stage(qq: true);
    await moveSequence('a');
    expect(await saved.matches(await db.database), isFalse);
    final userOnly = await reader.read({'handle': await handle()});
    expect(userOnly.historySources.single.stamp.id, 'u');
    expect(userOnly.promptData, isNot(contains('我要去看星星')));
    expect(userOnly.qqEvidence, isNull);
    final direct = await reader.read({'source_id': 'a'});
    expect(direct.promptData, contains('我要去看星星'));
    expect(direct.promptData, contains('曾参考QQ'));
    expect(direct.qqEvidence, isNotNull);
    expect(direct.qqEvidence!.stamps, isEmpty);
    expect(await reader.recallDay(next), isNot(contains('我要去看星星')));
    await (await db.database).update('messages', {
      'worldbook_context_json': const WorldBookTurnContext(roleplaySessionId: 'story').encode(),
    }, where: "id='a'");
    await expectBlocked();
  });

  test('job expiry permits a verified reciprocal pair only', () async {
    final saved = await stage();
    final sql = await db.database;
    await sql.update('generation_jobs', {
      'updated_at': DateTime.now().subtract(const Duration(days: 31)).millisecondsSinceEpoch,
    });
    expect(await db.pruneTerminalGenerationJobs(), 1);
    expect(await saved.matches(sql), isFalse);
    final read = await reader.read({'handle': await handle()});
    expect(read.historySources, hasLength(2));
    expect(read.historySources.every((s) => s.reason == 'legacy_pair'), isTrue);
    await db.insertMessage(ChatMessage(id: 'other', role: 'user',
      content: '中途另起的话题', createdAt: first.add(const Duration(minutes: 1))));
    await expectBlocked();
  });

  test('date cut clips the raw messages and never borrows a cross-day preview or keyword', () async {
    await stage();
    final day = DateTime(2025, 10, 7).toIso8601String();
    expect((await reader.search({'date_from': day, 'query': title})).status, AgentToolStatus.noResult);
    Future<void> checkSide(String bound, String query, String id, String excluded) async {
      final raw = await reader.search({bound: day, 'query': query});
      expect(raw.promptData, isNot(contains(title)));
      expect(raw.status, AgentToolStatus.succeeded);
      final json = jsonDecode(raw.promptData.substring(raw.promptData.indexOf('{')).split('\n').first);
      final entry = json['entries'].single as Map;
      expect(entry.containsKey('source_id'), isFalse);
      final page = await reader.read({'handle': entry['handle'] as String});
      expect(page.historySources.single.stamp.id, id);
      expect(page.promptData, isNot(contains(excluded)));
    }
    await checkSide('date_from', '看星星', 'a', '我的雨伞到了');
    await checkSide('date_to', '雨伞', 'u', '我要去看星星');
    final unrestricted = await reader.search({'query': '看星星'});
    expect(unrestricted.promptData, contains('"source_id":"a"'));
    await db.setSetting('conversation_context_reset_at', DateTime.parse(day).millisecondsSinceEpoch.toString());
    await expectBlocked();
    expect((await reader.read({'source_id': 'u'})).status, AgentToolStatus.noResult);
    final current = await reader.read({'source_id': 'a'});
    expect(current.promptData, contains('我要去看星星'));
    expect(current.promptData, isNot(contains('我的雨伞到了')));
  });

  test('a hash mismatch or a new revision cannot use a housekeeping exception', () async {
    await stage();
    await moveSequence('u');
    final sql = await db.database;
    await sql.update('messages', {'content': '修正后的雨伞'}, where: "id='u'");
    await expectBlocked();
    await sql.update('messages', {'content': '我的雨伞到了', 'source_revision': 1}, where: "id='u'");
    await expectBlocked();
  });
}
