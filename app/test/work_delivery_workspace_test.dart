import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/agent/commission_thread.dart';
import 'package:ai_companion_localfirst/core/agent/commission_workspace.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/features/chat/work_conversation.dart';
import 'package:ai_companion_localfirst/features/chat/work_mode_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _ObservedWorkspace extends CommissionWorkspace {
  _ObservedWorkspace(Directory root) : super(directory: root);
  final reads = <String>[];
  int bytes = 0;
  String? moved;

  @override
  Future<String> read(String name) async {
    reads.add(name);
    if (name == moved) await remove(name);
    final body = await super.read(name);
    bytes += utf8.encode(body).length;
    return body;
  }
}

String id(int n) => '00000000-0000-0000-0000-${n.toString().padLeft(12, '0')}';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory root;
  late _ObservedWorkspace ws;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('work_delivery_');
    ws = _ObservedWorkspace(root);
  });
  tearDown(() => root.delete(recursive: true));

  test('opening one of 24 bundles reads only the selected file', () async {
    final body = 'x' * 65536;
    for (int i = 1; i <= 24; i++) {
      await ws.mergeTurns('会话-${id(i)}.json', [
        {
          'id': id(i),
          'threadId': id(i),
          'goal': '正常委托$i',
          'answer': body,
          'at': i,
        },
      ]);
    }
    await ws.conversations();
    expect(ws.reads, hasLength(24));
    expect(ws.bytes, 1577958);
    final target = '会话-${id(1)}.json';
    ws.reads.clear();
    ws.bytes = 0;
    ws.moved = '会话-${id(2)}.json';
    final rows = await ws.conversation(target);
    expect(rows.single['answer'], body);
    print('AUD8 work24 selectedFiles=${ws.reads.length} selectedBytes=${ws.bytes}');
    expect(ws.reads, [target]);
    expect(ws.bytes, await File('${root.path}/$target').length());
  });

  test(
    'mixed workspaces preserve legacy turns and report damage to the selected bundle',
    () async {
      final thread = id(1);
      final modern = '会话-$thread.json';
      Map<String, dynamic> turn(int i, String goal) => {
        'id': id(i),
        'threadId': thread,
        'goal': goal,
      };
      await ws.write('任务-$thread.json', jsonEncode(turn(1, '旧版同一轮')));
      await ws.write('任务-${id(2)}.json', jsonEncode(turn(2, '分散的旧轮次')));
      await ws.mergeTurns(modern, [turn(1, '最新版本'), turn(3, '第三轮')]);
      final unrelated = '任务-${id(4)}.json';
      await ws.write(unrelated, jsonEncode({'id': id(4), 'goal': '另一件事'}));
      ws.moved = unrelated;
      for (final name in [modern, '任务-${id(2)}.json', '任务-${id(3)}.json']) {
        expect((await ws.conversation(name)).map((turn) => turn['goal']), [
          '最新版本',
          '分散的旧轮次',
          '第三轮',
        ]);
      }
      await ws.write(modern, '{');
      await expectLater(ws.conversation(modern), throwsFormatException);
    },
  );

  for (final ending in ['delivery_incomplete', 'budget', 'planner_finished']) {
    testWidgets('visible and reopened work status agree for $ending', (
      tester,
    ) async {
      late WorkConversation work;
      late String status;
      late String filename;
      final input = TextEditingController();
      final focus = FocusNode();
      addTearDown(input.dispose);
      addTearDown(focus.dispose);
      await tester.runAsync(() async {
        final db = await AppDatabase.createForTesting(databaseFactoryFfi);
        addTearDown(db.closeForTesting);
        FlutterSecureStorage.setMockInitialValues({
          'deepseek_api_key': 'fixture',
        });
        work = WorkConversation(
          db,
          SecureConfig.forTesting(const FlutterSecureStorage()),
          () => false,
        );
        addTearDown(work.dispose);
        final goal =
            '第一项只根据附件概括笔记。第二项联网读取 https://github.com/octocat/hello-world 的最新 README'
            '${ending == 'delivery_incomplete' ? '，保存为报告-工作报告.md' : ''}';
        var remotePlans = 0;
        await http.runWithClient(
          () => work.send(goal, source: ws),
          () => MockClient((request) async {
            if (request.method == 'GET')
              return http.Response('Sample repository README', 200);
            final data = jsonDecode(request.body) as Map;
            final messages = data['messages'] as List;
            final remote =
                data['tools'] != null &&
                messages.any(
                  (message) =>
                      message['role'] == 'user' &&
                      message['content'] is String &&
                      (message['content'] as String).contains('第二项联网读取'),
                );
            final tool = remote && (remotePlans++ == 0 || ending == 'budget');
            final delta = tool
                ? {
                    'tool_calls': [
                      {
                        'index': 0,
                        'id': 'read$remotePlans',
                        'type': 'function',
                        'function': {
                          'name': 'github_read_readme',
                          'arguments': '{"repository":"octocat/hello-world"}',
                        },
                      },
                    ],
                  }
                : {'content': '这次整理的结果。'};
            final chunk = {
              'choices': [
                {'delta': delta, 'finish_reason': tool ? 'tool_calls' : 'stop'},
              ],
            };
            return http.Response(
              'data: ${jsonEncode(chunk)}\n\ndata: [DONE]\n\n',
              200,
              headers: {'content-type': 'text/event-stream; charset=utf-8'},
            );
          }),
        );
        filename = (await ws.list()).singleWhere(
          (file) => file.startsWith('会话-'),
        );
        final saved = (await ws.conversation(filename)).single;
        expect(saved['researchEnd'], ending, reason: saved.toString());
        expect(
          saved['state'],
          ending == 'planner_finished' ? 'completed' : 'interrupted',
        );
        status = CommissionThread.status(saved);
        expect(work.status, status);
        expect(
          status,
          ending == 'planner_finished' ? equals('已完成') : startsWith('工作未完成 · '),
        );
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: work,
              builder: (_, _) => WorkPanel(
                work: work,
                input: input,
                focus: focus,
                onSend: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('轨迹'));
      await tester.pumpAndSettle();
      expect(find.textContaining(status), findsWidgets);
      await tester.runAsync(() => work.open(ws, filename));
      await tester.pumpAndSettle();
      expect(find.textContaining(status), findsWidgets);
      await tester.pumpWidget(const SizedBox());
    });
  }
}
