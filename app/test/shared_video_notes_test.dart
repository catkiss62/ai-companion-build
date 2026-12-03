import 'dart:async';
import 'package:ai_companion_localfirst/features/video/video_share_reply_queue.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/features/video/shared_video_panel.dart';
import 'package:ai_companion_localfirst/features/video/video_records.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _ReadyTask extends SharedVideoTask {
  @override
  Future<void> initialize() async {}
}

Future<Map<String, dynamic>?> _turn(
  AppDatabase db,
  DateTime Function() next,
  String id,
  String text,
  String answer, {
  String? owner,
  bool ambiguous = false,
}) async {
  final user = ChatMessage(
    id: 'u$id',
    role: 'user',
    createdAt: next(),
    content: text,
  );
  final reply = ChatMessage(
    id: 'r$id',
    role: 'assistant',
    createdAt: next(),
    content: answer,
  );
  final created = await db.createGenerationTurn(
    user: user,
    assistantMessageId: reply.id,
    model: 'test',
    reasoningEffort: 'high',
  );
  final job = (await db.claimGenerationJob(created.id))!;
  expect(
    await db.completeGenerationJobIfCurrent(
      jobId: job.id,
      runToken: job.runToken,
      assistant: reply,
      commitVideoTurn: ambiguous
          ? (txn) => VideoRecords.ambiguousTurn(
              txn,
              reply.id,
              reply.createdAt.millisecondsSinceEpoch,
            )
          : owner != null
          ? (txn) => VideoRecords.linkTurn(
              txn,
              owner,
              reply.id,
              reply.createdAt.millisecondsSinceEpoch,
            )
          : null,
    ),
    true,
  );
  return VideoRecords(db).captureDiscussion(user.id, reply.id);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  testWidgets(
    'closing the share sheet keeps the underlying chat keyboard dismissed',
    (tester) async {
      final focus = FocusNode();
      final task = _ReadyTask();
      addTearDown(focus.dispose);
      addTearDown(task.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          home: Builder(
            builder: (context) => Scaffold(
              body: Column(
                children: [
                  TextField(focusNode: focus),
                  TextButton(
                    onPressed: () => showSharedVideo(context, task),
                    child: const Text('打开'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byType(TextField));
      expect(focus.hasFocus, isTrue);
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('返回聊天'));
      await tester.pumpAndSettle();
      expect(focus.hasFocus, isFalse);
      expect(tester.testTextInput.isVisible, isFalse);
      await tester.tap(find.byType(TextField));
      expect(focus.hasFocus, isTrue);
    },
  );
  test(
    'notes follow the correct share and original sources across correction, replay, restore and removal',
    () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      final records = VideoRecords(db);
      final start = DateTime.now().subtract(const Duration(hours: 1));
      int minutes = 0;
      DateTime next() => start.add(Duration(minutes: minutes++));
      Future<void> video(String id) async {
        final header = {
          'id': id,
          'at': next().millisecondsSinceEpoch,
          'title': '片段$id',
          'reply': '水面和远山',
          'followup': false,
        };
        await records.pending('', {...header, 'phase': 'running'});
        expect(await records.complete('', header, ['水面和远山'], ['']), true);
      }

      Future<Map<String, dynamic>?> turn(
        String id,
        String text,
        String answer, {
        bool direct = false,
      }) => _turn(db, next, id, text, answer, owner: direct ? 'A' : null);
      await video('A');
      final first = await turn(
        '1',
        '那是爷爷带我去过的海边',
        '原来你记得的是海边的栈桥。',
        direct: true,
      );
      expect(first, isNotNull);
      final proposal = {
        'video_id': 'A',
        'kind': 'shared_memory',
        'text': '用户说这是爷爷带他去过的海边。',
        'user_quote': '爷爷带我去过的海边',
      };
      await records.saveDiscussion({...proposal, 'video_id': 'B'}, first);
      expect(await records.dialogueNotes('A'), isEmpty);
      await records.saveDiscussion(proposal, first);
      final confirm = await turn(
        '2',
        '对，是栈桥，同行的是我外公',
        '我记住了，是外公。',
        direct: true,
      );
      final correction = {
        'video_id': 'A',
        'kind': 'confirmation',
        'text': '用户确认画面让他想起和外公去过的栈桥。',
        'user_quote': '同行的是我外公',
        'replaces': 'r1',
      };
      await records.saveDiscussion(correction, confirm);
      expect(await records.dialogueNotes('A'), [proposal['text']]);
      await records.saveDiscussion({
        ...correction,
        'previous_quote': '海边的栈桥',
      }, confirm);
      await records.saveDiscussion(proposal, first);
      expect(await records.dialogueNotes('A'), [correction['text']]);
      expect(
        await records.chatContext('记得栈桥吗', next(), handle: 'A'),
        contains(correction['text']),
      );
      await video('B');
      expect(await turn('3', '嗯', '晚上聊。'), isNull);
      expect(await records.dialogueNotes('B'), isEmpty);
      final backup = await db.exportAll();
      await db.importAll(backup);
      expect(await records.dialogueNotes('A'), [correction['text']]);
      await records.remove(
        'A',
        await db.getSetting(AppDatabase.videoRestoreScopeKey) ?? '',
      );
      expect(await records.dialogueNotes('A'), isEmpty);
    },
  );
  test(
    'user statements and verified frames have distinct owners across replay and restore',
    () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      final records = VideoRecords(db);
      final sql = await db.database;
      var tick = DateTime.now()
          .subtract(const Duration(hours: 1))
          .millisecondsSinceEpoch;
      DateTime next() => DateTime.fromMillisecondsSinceEpoch(++tick);
      for (final id in ['A', 'B']) {
        final h = {
          'id': id,
          'title': '视频$id',
          'at': ++tick,
          'reply': '首读未认清',
          'followup': false,
        };
        await records.pending('', {...h, 'phase': 'running'});
        expect(await records.complete('', h, ['首读未认清'], ['']), isTrue);
      }
      for (final rejected in [
        '24秒的小人是蓝猫吗？',
        '24秒的小人是蓝猫，对吧？',
        '群友说，24秒的小人是蓝猫。',
      ]) {
        final capture = await _turn(
          db,
          next,
          '$tick',
          rejected,
          '我也猜是蓝猫。',
          owner: 'A',
        );
        for (final kind in ['correction', 'explanation']) {
          await records.saveDiscussion({
            'video_id': 'A',
            'kind': kind,
            'user_quote': '24秒的小人是蓝猫',
            'text': '蓝猫出现在这里',
          }, capture);
        }
        expect(await records.dialogueNotes('A'), isEmpty);
      }
      final capture = await _turn(
        db,
        next,
        'review',
        '再看第24秒，那个是鲸尾。',
        '收到。',
        owner: 'A',
      );
      final proposal = {
        'video_id': 'A',
        'kind': 'correction',
        'text': '助手觉得是鱼鳍',
        'user_quote': '那个是鲸尾',
        'time_quote': '第24秒',
      };
      Future<void> review(
        String id,
        bool recognized,
        String observation,
        int at,
      ) => sql.transaction(
        (txn) => VideoDialogueNotes.linkReview(
          txn,
          id,
          'rreview',
          at,
          '',
          timeMs: 24000,
          recognized: recognized,
          observation: observation,
        ),
      );
      await review('B', true, '别的视频内容', tick);
      await review('A', false, '尾部太模糊', tick);
      await review('A', false, '尾部太模糊', tick);
      await records.saveDiscussion(proposal, capture);
      await records.saveDiscussion(proposal, capture);
      final nextCapture = await _turn(
        db,
        next,
        'clear',
        '仔细复看第24秒',
        '可以辨认。',
        owner: 'A',
      );
      expect(
        (nextCapture!['notes'] as List).where(
          (n) => n['id'] == 'review:rreview',
        ),
        isEmpty,
      );
      await sql.transaction(
        (txn) => VideoDialogueNotes.linkReview(
          txn,
          'A',
          'rclear',
          tick,
          '',
          timeMs: 24000,
          recognized: true,
          observation: '尾端有鲸尾轮廓',
        ),
      );
      final backup = await db.exportAll();
      await db.importAll(backup);
      final notes = await records.dialogueNotes('A');
      expect(
        notes,
        unorderedEquals([
          '用户补充 · 0:24 · 那个是鲸尾',
          '未能辨认 · 0:24 · 尾部太模糊',
          '画面已核实 · 0:24 · 尾端有鲸尾轮廓',
        ]),
      );
      expect(await records.dialogueNotes('B'), isEmpty);
      expect(
        await records.chatContext('这条视频呢', next(), handle: 'A'),
        contains('画面已核实'),
      );
    },
  );

  test(
    'notes written while reading survive promotion; only sourced continuations extend the thread',
    () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      final records = VideoRecords(db);
      final start = DateTime.now().subtract(const Duration(hours: 1));
      var minute = 0;
      DateTime next() => start.add(Duration(minutes: minute++));
      final info = {
        'id': 'A',
        'at': next().millisecondsSinceEpoch,
        'title': '海边',
        'reply': '桥上有人散步',
        'followup': true,
      };
      await records.pending('', {...info, 'phase': 'running'});
      final early = await _turn(
        db,
        next,
        '0',
        '这是我家乡的桥',
        '我看到你发来的是家乡的桥了。',
        owner: 'A',
      );
      expect(early, isNotNull);
      await records.saveDiscussion({
        'video_id': 'A',
        'kind': 'shared_memory',
        'text': '用户认出家乡的桥。',
        'user_quote': '我家乡的桥',
      }, early);
      await records.pending('', {...info, 'phase': 'waiting'});
      await records.pending('', {...info, 'phase': 'running'});
      await records.complete('', info, ['桥上有人散步'], ['']);
      expect(await records.dialogueNotes('A'), ['用户认出家乡的桥。']);
      final inherited = await _turn(db, next, '1', '外公以前常去那儿', '外公常去的栈桥。');
      expect(inherited?['direct'], false);
      await records.saveDiscussion({
        'video_id': 'A',
        'kind': 'shared_memory',
        'text': '外公以前也去这座桥。',
        'user_quote': '外公以前常去那儿',
        'previous_quote': '家乡的桥',
      }, inherited);
      final followup = await _turn(db, next, '2', '他小时候就去玩', '他小时候也会在这里玩。');
      expect(followup?['previous'], '外公常去的栈桥。');
      await records.saveDiscussion(
        {'video_id': 'A', 'user_quote': '小时候就去玩', 'previous_quote': '外公常去的栈桥'},
        followup,
        continuationOnly: true,
      );
      final confirmation = await _turn(db, next, '3', '对', '我明白了。');
      expect(confirmation?['previous'], '他小时候也会在这里玩。');
      await records.saveDiscussion({
        'video_id': 'A',
        'kind': 'confirmation',
        'text': '用户确认外公小时候常在桥边玩。',
        'user_quote': '对',
        'previous_quote': '小时候也会在这里玩',
      }, confirmation);
      expect(await records.dialogueNotes('A'), hasLength(3));
      final chat = await records.chatContext(
        '你觉得午饭吃什么？',
        next(),
        previousMessageId: 'r3',
      );
      expect(chat, isEmpty);
      await _turn(db, next, '4', '午饭吃什么？', '我想吃面条。');
      expect(await _turn(db, next, '5', '对', '那就吃面。'), isNull);
      await _turn(db, next, '6', '说说这条视频', '说的是海边那座桥。', owner: 'A');
      expect(
        await _turn(db, next, '7', '这两条有什么共同点？', '两个画面里都有水。', ambiguous: true),
        isNull,
      );
      expect(await _turn(db, next, '8', '对，就是水', '我也看见了。'), isNull);
      await _turn(db, next, '9', '再聊海边', '我想起那座桥了。', owner: 'A');
      final b = {
        'id': 'B',
        'at': next().millisecondsSinceEpoch,
        'phase': 'running',
        'title': '另一片海',
        'followup': true,
      };
      await records.pending('', b);
      await records.pending('', b, clear: true);
      expect(await _turn(db, next, '10', '对', '知道了。'), isNull);
    },
  );

  test(
    'edits, source deletion, cancellation and a restore cannot promote stale in-flight notes',
    () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      final records = VideoRecords(db), sql = await db.database;
      final start = DateTime.now().subtract(const Duration(hours: 1));
      var minute = 0;
      DateTime next() => start.add(Duration(minutes: minute++));
      Map<String, dynamic> info(String id) => {
        'id': id,
        'at': next().millisecondsSinceEpoch,
        'title': '海边',
        'followup': false,
      };
      Map<String, dynamic> memory(String id) => {
        'video_id': id,
        'kind': 'shared_memory',
        'text': '用户认出一座老桥。',
        'user_quote': '我小时候去过',
      };
      final h = info('first');
      await records.pending('', {...h, 'phase': 'running'});
      final edited = await _turn(
        db,
        next,
        'edit',
        '我小时候去过',
        '这座老桥啊。',
        owner: 'first',
      );
      await records.saveDiscussion(memory('first'), edited);
      await sql.update(
        'messages',
        {'content': '我认错了。'},
        where: 'id=?',
        whereArgs: ['uedit'],
      );
      final deleted = await _turn(
        db,
        next,
        'deleted',
        '我小时候去过',
        '这座老桥啊。',
        owner: 'first',
      );
      await sql.delete('messages', where: 'id=?', whereArgs: ['udeleted']);
      await records.saveDiscussion(memory('first'), deleted);
      await records.complete('', h, ['老桥'], ['']);
      expect(await records.dialogueNotes('first'), isEmpty);
      expect(
        await db.getSetting('${VideoRecords.headers}first'),
        isNot(contains('用户认出一座老桥')),
      );
      final canceled = info('canceled');
      await records.pending('', {...canceled, 'phase': 'running'});
      final abandoned = await _turn(
        db,
        next,
        'cancel',
        '我小时候去过',
        '那座桥。',
        owner: 'canceled',
      );
      await records.pending('', canceled, clear: true);
      await records.saveDiscussion(memory('canceled'), abandoned);
      expect(await db.getSetting('${VideoRecords.headers}canceled'), isNull);
      final current = await _turn(
        db,
        next,
        'restore',
        '我小时候去过',
        '是老桥。',
        owner: 'first',
      );
      final backup = await db.exportAll();
      await db.importAll(backup);
      await records.saveDiscussion(memory('first'), current);
      expect(await records.dialogueNotes('first'), isEmpty);
    },
  );
  testWidgets(
    'writer contention does not spend attempts; an in-flight receipt finishes before the read reply',
    (tester) async {
      final queue = VideoShareReplyQueue();
      addTearDown(queue.cancel);
      var busy = true, calls = 0, sent = 0;
      queue.start(
        job: 'first',
        receipt: true,
        attempt: (current) async {
          calls++;
          if (busy) return VideoReplyAttempt.writerBusy;
          if (current()) sent++;
          return VideoReplyAttempt.finished;
        },
      );
      await tester.pump(const Duration(seconds: 3));
      for (var i = 0; i < 14; i++) {
        await tester.pump(const Duration(seconds: 5));
      }
      expect(calls, greaterThan(3));
      expect(sent, 0);
      busy = false;
      await tester.pump(const Duration(seconds: 5));
      expect(sent, 1);
      final held = Completer<void>();
      bool? currentAfterReading;
      queue.start(
        job: 'second',
        receipt: true,
        attempt: (current) async {
          await held.future;
          currentAfterReading = current();
          return VideoReplyAttempt.failed;
        },
      );
      await tester.pump(const Duration(seconds: 3));
      queue.start(
        job: 'second',
        receipt: false,
        attempt: (_) async {
          sent++;
          return VideoReplyAttempt.finished;
        },
      );
      await tester.pump(const Duration(milliseconds: 1));
      expect(sent, 1);
      held.complete();
      await tester.pump();
      await tester.pump(Duration.zero);
      await tester.pump(const Duration(seconds: 6));
      await tester.pump(const Duration(seconds: 15));
      await tester.pump(Duration.zero);
      expect(currentAfterReading, true);
      expect(sent, 2);
    },
  );
}
