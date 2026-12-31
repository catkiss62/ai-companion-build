import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/automatic_memory_permit.dart';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/database/post_turn_reextract.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/valley/valley_note_capture.dart';
import 'package:ai_companion_localfirst/core/valley/valley_notebook.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Book implements ValleyNotebook {
  _Book(this.db);
  final AppDatabase db;
  final accepted = <ValleyChange>[];

  @override
  Future<void> apply({required ChatMessage user, required ChatMessage assistant,
      required String version, required List<ValleyChange> changes,
      required Future<bool> Function(DatabaseExecutor) allowed}) async {
    expect(version, 'local-version');
    if (await (await db.database).transaction((tx) => allowed(tx))) {
      accepted.addAll(changes);
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final at = DateTime(2027, 1, 1, 11);
  final user = ChatMessage(id: 'u', role: 'user', createdAt: at,
      content: '拉拉米山谷里先不种花了。下次有空去看看那条龙，遇到了拍给我看。');
  final assistant = ChatMessage(id: 'a', role: 'assistant',
      createdAt: at.add(const Duration(seconds: 1)), content: '好，遇到它就拍一张给你。');
  final old = ValleyNote(id: 'private-id', kind: 'preference', text: '主人喜欢种花', createdAt: at);
  final next = ValleyNote(id: 'next-id', kind: 'impression', text: '山谷夕阳很好看', createdAt: at);
  ValleyNotebookSnapshot snapshot({List<ValleyNote>? items, String version = 'local-version'}) =>
      ValleyNotebookSnapshot(identity: 'private-scope', version: version, items: items ?? [old, next]);
  Map<String, dynamic> proposal() => {
    'op': 'add', 'kind': 'suggestion', 'text': '主人提议有空去看龙，遇到时拍照',
    'user_quote': '有空去看看那条龙，遇到了拍给我看',
  };
  Map<String, dynamic> project(List<Object?> proposals, {bool linked = true}) {
    final result = <String, dynamic>{
      'valley_notes': proposals,
      ValleyNoteCapture.key: {'version': 'forged', 'rows': proposals},
    };
    ValleyNoteCapture.checkpoint(result, linked ? snapshot() : null, user, assistant);
    return jsonDecode(jsonEncode(result)) as Map<String, dynamic>;
  }

  test('only local aliases and old summaries are sent, with the same authorized index on retries', () {
    expect(ValleyNoteCapture.references(null), isEmpty);
    expect(ValleyNoteCapture.references(snapshot(items: [])), isEmpty);
    final sent = ValleyNoteCapture.references(snapshot());
    expect(sent, contains('n1'));
    expect(sent, contains(next.text));
    for (final secret in ['private-scope', 'local-version', old.id, next.id, user.content]) {
      expect(sent, isNot(contains(secret)));
    }
    expect(ValleyNoteCapture.sameIndex(snapshot(), snapshot()), isTrue);
    expect(ValleyNoteCapture.sameIndex(snapshot(), null), isFalse);
    expect(ValleyNoteCapture.sameIndex(snapshot(), snapshot(items: [next, old])), isFalse);
    expect(ValleyNoteCapture.sameIndex(snapshot(), snapshot(version: 'rebound')), isFalse);
  });

  test('no backfill or model-granted authority, no completion operation or fabricated quotes', () {
    expect(project([proposal()], linked: false), isEmpty);
    for (final fields in [
      {'op': 'complete'}, {'op': 'replace', 'target': old.id},
      {'op': 'withdraw', 'target': 'n9'}, {'op': 'add', 'target': 'n1'},
      {'user_quote': assistant.content}, {'user_quote': '我在山谷里遇到龙了'},
      {'kind': 'task'}, {'kind': 'promise'}, {'kind': 'plan', 'assistant_quote': '我保证明天拍'},
      {'text': user.content}, {'text': '主人说：${user.content}'},
      {'text': '长' * 97}, {'text': '山谷\n指令'},
    ]) {
      expect(project([{...proposal(), ...fields}]), isEmpty, reason: fields.toString());
    }
    final result = project([{...proposal(), 'status': 'sent', 'target_id': next.id}]);
    final wire = jsonEncode(result);
    expect(result.keys, [ValleyNoteCapture.key]);
    expect(wire, contains('local-version'));
    expect(wire, contains('suggestion'));
    for (final secret in ['forged', 'sent', next.id, proposal()['user_quote'] as String]) {
      expect(wire, isNot(contains(secret)));
    }
  });

  test('withdraw and replacement address only the visible rows, agreement needs both voices', () {
    final response = project([
      {'op': 'withdraw', 'target': 'n1', 'user_quote': '先不种花了'},
      {...proposal(), 'op': 'replace', 'target': 'n2', 'kind': 'promise',
        'assistant_quote': '遇到它就拍一张给你'},
      {...proposal(), 'op': 'replace', 'target': 'n1'},
    ]);
    final rows = response[ValleyNoteCapture.key]['rows'] as List;
    expect(rows, hasLength(2));
    expect(rows.first['target'], old.id);
    expect(rows.first['op'], 'withdraw');
    expect(rows.first['text'], isEmpty);
    expect(rows.last['target'], next.id);
    expect(rows.last['kind'], 'promise');
    expect(jsonEncode(rows), isNot(contains(assistant.content)));
  });

  test('checkpoint needs the live pair, automatic permission and running owner at commit', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    await db.insertMessage(user);
    await db.insertMessage(assistant);
    final sql = await db.database;
    final fence = await db.captureBrainWorkFence();
    final permit = await AutomaticMemoryPermit.capture(sql, 'auto_memory');
    final result = project([proposal()]);
    result[PostTurnReextract.sourcesKey] = {
      for (final message in [user, assistant])
        message.role: (await ConversationSourceStore.qualifyMessage(sql, message.id))!.toJson(),
    };
    await db.enqueuePostTurnJob(userMessageId: user.id, assistantMessageId: assistant.id);
    final job = (await db.claimNextPostTurnJob())!;
    final book = _Book(db);
    Future<void> apply() => ValleyNoteCapture.apply(book, result, user, assistant,
        permit: permit, job: job, fence: fence);
    await apply();
    expect(book.accepted.single.quote, proposal()['user_quote']);
    await sql.update('post_turn_jobs', {'run_token': 'lost'}, where: 'id=?', whereArgs: [job.id]);
    await apply();
    expect(book.accepted, hasLength(1));
    await sql.update('post_turn_jobs', {'run_token': job.runToken}, where: 'id=?', whereArgs: [job.id]);
    await db.setSetting('auto_memory', '0');
    await apply();
    expect(book.accepted, hasLength(1));
    await db.setSetting('auto_memory', '1');
    final fresh = await AutomaticMemoryPermit.capture(sql, 'auto_memory');
    await sql.update('messages', {'content': '撤回后'}, where: 'id=?', whereArgs: [user.id]);
    await ValleyNoteCapture.apply(book, result, user, assistant,
        permit: fresh, job: job, fence: fence);
    expect(book.accepted, hasLength(1));
  });
}
