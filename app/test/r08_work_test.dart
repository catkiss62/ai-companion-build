import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/agent/commission_session.dart';
import 'package:ai_companion_localfirst/core/agent/commission_workspace.dart';
import 'package:ai_companion_localfirst/core/agent/work_host_actions.dart';
import 'package:ai_companion_localfirst/core/agent/work_interaction.dart';
import 'package:ai_companion_localfirst/core/agent/work_quiz.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  for (final (reply, rewrite, imported, expected) in [
    ('春天，这次不要响铃', '写一句春天，整理完后响铃', false, 0),
    ('春天，这次不用响铃', '写一句春天，不用响铃', false, 0),
    ('春天', '写一句春天，整理完后响铃', false, 1),
    ('春天', '写一句春天，整理完后响铃', true, 0),
    ('春天，整理完后响铃', '写一句春天，整理完后响铃', true, 1),
  ]) {
    test('18-3 $reply (imported=$imported) dispatches $expected chimes', () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      FlutterSecureStorage.setMockInitialValues({'deepseek_api_key': 'fixture'});
      final config = SecureConfig.forTesting(const FlutterSecureStorage());
      final dir = await Directory.systemTemp.createTemp();
      addTearDown(() => dir.delete(recursive: true));
      final workspace = CommissionWorkspace(directory: dir);
      var chimes = 0;
      const channel = MethodChannel('ai_companion/system');
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method != 'previewCompanionNotificationSound') {
          throw MissingPluginException();
        }
        chimes++;
        return {'played': true};
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      var ask = true, revise = false;
      final amendments = <String>[];
      final client = DeepSeekClient(streamClientFactory: () => MockClient((request) async {
        final messages = jsonDecode(request.body)['messages'] as List;
        final delta = <String, dynamic>{'content': '春天来了。'};
        if (ask) {
          ask = false;
          delta.remove('content');
          delta['tool_calls'] = [
            {
              'index': 0, 'id': 'ask', 'type': 'function',
              'function': {
                'name': WorkQuestion.name,
                'arguments': jsonEncode({'question': '写什么主题？', 'options': ['春天', '秋天']}),
              },
            }
          ];
        } else if (revise) {
          revise = false;
          amendments.add(jsonEncode(messages));
          delta['content'] = rewrite;
        }
        final frame = {
          'choices': [
            {'delta': delta, 'finish_reason': delta.containsKey('tool_calls') ? 'tool_calls' : 'stop'}
          ]
        };
        return http.Response.bytes(utf8.encode('data: ${jsonEncode(frame)}\n\ndata: [DONE]\n\n'), 200);
      }));
      addTearDown(client.close);
      Future<String> run(String goal, {String? file, Map? revision}) {
        revise = file != null;
        return CommissionSession.run(
          workspace: workspace, goal: goal, client: client, config: config,
          db: db, cancel: GenerationCancellationToken(), progress: (_) {},
          previousTask: file, revisedFrom: revision?['orderGoal'] as String?,
          revisedTurnId: revision?['id'] as String?);
      }
      await run('写一句话，整理完后响铃');
      final file = (await workspace.list()).single;
      final original = (await workspace.conversation(file)).single;
      expect(original['state'], 'waiting_for_user');
      final key = 'work_order_authority_${original['orderId']}';
      if (imported) await db.setSetting(key, '');
      await run(reply, file: file);
      expect(amendments.single, contains(reply));
      expect(chimes, expected);
      if (reply == '春天，这次不要响铃') {
        expect(await db.getSetting('${key}_actions'), '[]');
        await run('再写一句', file: file, revision: (await workspace.conversation(file)).last);
        expect(chimes, 0);
        await run('整理完后响铃', file: file, revision: (await workspace.conversation(file)).last);
        expect(chimes, 1);
      }
    });
  }

  test('18-3 a changed permission blocks the atomic playback claim, also for subtasks', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    const authority = {'work_order_authority_o': 'v1', 'work_order_authority_o_actions': '["ring"]'};
    await db.setSettingsAtomically(authority);
    final host = WorkHostActions(db, 'o', 'thread', {'ring'}, GenerationCancellationToken(),
        audioAuthority: authority);
    final child = await host.forTask(['响铃', '写一句话'], 0);
    await db.setSetting('work_order_authority_o_actions', '[]');
    await expectLater(child.execute({'action': 'ring'}), throwsFormatException);
    expect(await db.getSetting('work_action_o-part-1_ring'), isNull);
  });

  test('18-12 screenshot denials are scoped before and after the noun', () {
    for (final (goal, process, result) in [
      ('不要截图，做完后告诉我', false, false),
      ('截图就不用了，直接答题', false, false),
      ('过程不用截图，只要结果截图', false, true),
      ('过程截图就不用了，结果截图照常', false, true),
      ('截图就不用了，只要结果截图', false, true),
      ('每题截图，结果截图就不用了', true, false),
    ]) {
      final policy = WorkQuiz.photoPolicy(goal);
      expect((policy.process, policy.result), (process, result), reason: goal);
    }
  });

  for (final resultOnly in [false, true]) {
    test('18-12 temporary vision stays separate from photo delivery (resultOnly=$resultOnly)', () async {
      final dir = await Directory.systemTemp.createTemp();
      addTearDown(() => dir.delete(recursive: true));
      const id = '269254ed-86bc-4613-bffa-142a78ea5755';
      const png = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+i1JkAAAAASUVORK5CYII=';
      var frames = 0, results = 0, views = 0;
      final photos = <String>[];
      messenger.setMockMethodCallHandler(CommissionWorkspace.channel, (call) async {
        switch (call.method) {
          case 'workPageOpen':
            return jsonEncode({'key': 'q1', 'question': '选一张图片', 'controls': [{'name': '图片选项', 'kind': 'button'}]});
          case 'workPageFrame':
            frames++;
            return png;
          case 'workPageAct':
            return 'ok';
          case 'workPageRead':
            return jsonEncode({'key': 'done', 'title': '结果'});
          case 'workPageResult':
            results++;
            return jsonEncode([png]);
          case 'workQuizClose':
            return null;
          default:
            throw StateError(call.method);
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(CommissionWorkspace.channel, null));
      final answer = await WorkQuiz.run(
        uri: Uri.parse('https://example.org/quiz'), id: id, order: id,
        goal: resultOnly ? '过程截图就不用了，只要结果截图' : '截图就不用了，直接答题',
        workspace: CommissionWorkspace(directory: dir), cancel: GenerationCancellationToken(),
        answers: [], save: () async {}, progress: (_) {},
        ask: (_) async => '{"capture":true,"id":0}',
        vision: (_) async { views++; return '图片选项'; },
        onPhoto: (photo) async { photos.add(photo['photo_stage'] as String); },
      );
      expect(answer['title'], '结果');
      expect((views, frames, results), (1, 1, resultOnly ? 1 : 0));
      expect(photos, resultOnly ? ['result'] : isEmpty);
      expect(dir.listSync().where((file) => file.path.endsWith('.png')), hasLength(resultOnly ? 1 : 0));
    });
  }
}
