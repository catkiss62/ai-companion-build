import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/automatic_memory_permit.dart';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/database/post_turn_reextract.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/valley/valley_note_capture.dart';
import 'package:ai_companion_localfirst/core/valley/valley_notebook.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'valley_fishing_test.dart' show Device, original;

const suggestion = '主人建议有空看看地下的巨龙，遇到再拍给他看';
const _request = '拉拉米山谷里有空去看看那条龙，遇到了拍给我看。';
const _answer = '我想先把菜种了，龙的事以后再说。';
Future<bool> _yes() async => true;

typedef Pair = ({ChatMessage user, ChatMessage assistant, ValleyNotebookSnapshot ticket});
Future<Pair> commitNoteTurn(AppDatabase db, ValleyNotebook book,
    {String key = '1', String question = _request, List<ChatMessage> history = const []}) async {
  final when = DateTime(2026, 12, 31, 17, int.parse(key));
  final user = ChatMessage(id: 'user-$key', role: 'user', content: question, createdAt: when);
  final aid = 'answer-$key';
  final pending = await db.createGenerationTurn(user: user, assistantMessageId: aid,
      model: 'deepseek-v4-flash', reasoningEffort: 'high');
  final job = (await db.claimGenerationJob(pending.id))!;
  final turn = (await book.forChat(user, history))!;
  final assistant = ChatMessage(id: aid, role: 'assistant', content: _answer,
      createdAt: when.add(const Duration(seconds: 1)),
      worldBookContextJson: turn.stamp('', user, aid, _answer));
  expect(await db.completeGenerationJobIfCurrent(jobId: job.id, runToken: job.runToken,
      assistant: assistant), isTrue);
  final saved = (await db.messageById(aid))!;
  return (user: user, assistant: saved, ticket: (await book.forExtraction(user, saved))!);
}

// Route a model proposal through the actual checkpoint and SQLite guards.
Future<Pair> plantNote(AppDatabase db, ValleyNotebook book) async {
  final pair = await commitNoteTurn(db, book);
  final tx = await db.database;
  final result = <String,dynamic>{
    'valley_notes': [{'op':'add', 'kind':'suggestion', 'text':suggestion, 'user_quote':'有空去看看那条龙'}],
    PostTurnReextract.sourcesKey: {
      for (final m in [pair.user, pair.assistant])
        m.role: (await ConversationSourceStore.qualifyMessage(tx, m.id))!.toJson(),
    },
  };
  ValleyNoteCapture.checkpoint(result, pair.ticket, pair.user, pair.assistant);
  await ValleyNoteCapture.apply(book, result, pair.user, pair.assistant,
      permit: await AutomaticMemoryPermit.capture(tx, 'auto_memory'),
      job: null, fence: await db.captureBrainWorkFence());
  expect((await book.read(current: _yes)).items.single.text, suggestion);
  return pair;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late Device device;
  late ValleyNotebook book;
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    device = Device();
    await device.bind();
    book = ValleyNotebook(db, link: device.link);
  });
  tearDown(() => db.closeForTesting());
  Future<ValleyNotebookSnapshot> read() => book.read(current: _yes);
  Future<void> apply(Pair p, ValleyChange change, {bool allow = true}) => book.apply(
      user: p.user, assistant: p.assistant, version: p.ticket.version,
      changes: [change], allowed: (_) async => allow);
  ChatMessage ask(String text) => ChatMessage(id: 'now', role: 'user', content: text,
      createdAt: DateTime(2026,12,31,17,4));

  test('same resident across days, ordinary source retained after job expiry, edited source excluded', () async {
    final p = await plantNote(db, book);
    final snapshot = await read();
    expect(snapshot.items.single.label, '建议');
    expect(p.assistant.worldBookContextJson, isNot(contains(suggestion)));
    expect(snapshot.prompt, isNot(contains(snapshot.identity)));
    expect(snapshot.prompt, isNot(contains(_answer)));
    expect(snapshot.prompt, contains('建议可以不接受'));
    device.row = {...original, 'day': 8, 'revision': '81234567-1234-1234-1234-123456789abc'};
    expect(await book.current(snapshot), isTrue);
    final sql = await db.database;
    await sql.update('generation_jobs', {'updated_at': 0});
    expect(await db.pruneTerminalGenerationJobs(), 1);
    expect((await read()).items.single.text, suggestion);
    await sql.update('messages', {'content':'我改主意了'}, where:'id=?', whereArgs:[p.user.id]);
    expect((await read()).items, isEmpty);
    expect(await book.current(snapshot), isFalse);
  });

  test('no provider reads on unrelated, quoted requests or refusal, bounded adjacent follow-up', () async {
    final p = await plantNote(db, book);
    final count = device.reads;
    for (final s in ['吃饭了吗', '别查拉拉米山谷的记事本', '不许查山谷的记事本', '请勿读取山谷的建议', '她说“看看拉拉米山谷记事本”',
        '请把“拉拉米山谷的约定”翻译成英文', '她说“拉拉米山谷的计划”', '别记这次拉拉米山谷的建议',
        '不用工具，聊聊拉拉米山谷', '鱼缸岛和拉拉米山谷', '那条龙呢']) {
      expect(await book.forChat(ask(s), []), isNull, reason: s);
    }
    expect(device.reads, count);
    expect((await book.forChat(ask('聊聊拉拉米山谷的向日葵'), []))!.items, isEmpty);
    expect((await book.forChat(ask('拉拉米山谷的约定'), []))!.items.single.text, suggestion);
    final next = await commitNoteTurn(db, book, key: '2', question: '那条巨龙的建议我收回了',
        history: [p.user, p.assistant]);
    final id = next.ticket.items.single.id;
    final change = ValleyChange(op: 'withdraw', kind: '', text: '', quote: '我收回了', targetId: id);
    await apply(next, change, allow: false);
    expect((await read()).items, hasLength(1));
    await apply(next, change);
    expect((await read()).items, isEmpty);
    expect(await book.forExtraction(p.user, p.assistant), isNull);
  });

  test('delete blocks replay even for a previously empty book and rolls back late delivery', () async {
    final p = await plantNote(db, book);
    final snapshot = await read();
    expect(await book.delete(snapshot, snapshot.items.first, current: _yes), isTrue);
    await apply(p, const ValleyChange(op: 'add', kind: 'suggestion', text: suggestion, quote: '看看那条龙'));
    expect((await read()).items, isEmpty);
    expect(await book.forExtraction(p.user, p.assistant), isNull);
    expect((await db.messageById(p.user.id))!.content, _request);
    expect(device.row, original);
    final job = await db.createGenerationTurn(user: ask('拉拉米山谷的约定'), assistantMessageId: 'late',
        model: 'deepseek-v4-flash', reasoningEffort: 'high');
    final running = (await db.claimGenerationJob(job.id))!;
    await expectLater(db.completeGenerationJobIfCurrent(jobId: job.id, runToken: running.runToken,
        assistant: ChatMessage(id:'late', role:'assistant', content:'旧笔记', createdAt:DateTime.now()),
        verifyValleyNotes: (txn) => requireCurrentSource(() => book.current(snapshot, txn: txn))),
        throwsA(isA<GenerationSuspendedByRuntimeGateException>()));
    expect(await db.messageById('late'), isNull);
  });

  test('replacement, stale confirmation, lost permission, rollback, rebind and restored scope', () async {
    await plantNote(db, book);
    final old = await read();
    final p = await commitNoteTurn(db, book, key:'2', question:'拉拉米山谷的建议改成有空去种菜吧');
    await apply(p, ValleyChange(op: 'replace', kind: 'suggestion', text: '主人建议有空种菜',
        quote: '去种菜', targetId: old.items.single.id));
    expect((await read()).items.single.text, contains('种菜'));
    expect(await book.delete(old, old.items.single, current: _yes), isFalse);
    final now = await read();
    for (final key in ['saveId','branch','residentId']) {
      device.row = {...original, key:'51234567-1234-1234-1234-123456789abc'};
      expect(await book.current(now), isFalse);
    }
    device.row = {'version':1, 'status':'disabled'};
    expect(await book.current(now), isFalse);
    device.row = original;
    await db.setSetting('auto_memory','0');
    expect(await book.forDecision(now.identity, '种菜'), isNull);
    expect((await read()).items, hasLength(1));
    await db.setSetting('auto_memory','1');
    await device.link.disconnect();
    await device.bind();
    expect((await read()).items, isEmpty);
    expect(await book.forExtraction(p.user, p.assistant), isNull);
    device.owner = 'restored';
    expect(await book.current(now), isFalse);
    await device.bind();
    expect((await read()).items, isEmpty);
  });
}
