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
            commitVideoTurn: direct
                ? (txn) => VideoRecords.linkTurn(
                    txn,
                    'A',
                    reply.id,
                    reply.createdAt.millisecondsSinceEpoch,
                  )
                : null,
          ),
          true,
        );
        return records.captureDiscussion(user.id, reply.id);
      }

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
}
