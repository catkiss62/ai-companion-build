import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/agent_task_loop.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_planner.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/grounding/operational_claim_grounding_guard.dart';
import 'package:ai_companion_localfirst/core/history/conversation_history_reader.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test('different read arguments survive one round, identical reads collapse', () {
    const calls = [
      DeepSeekToolCall(id: 'a', name: 'phone_read', arguments: '{"section":"note","query":"下雨"}'),
      DeepSeekToolCall(id: 'b', name: 'phone_read', arguments: '{"query":"下雨","section":"note"}'),
      DeepSeekToolCall(id: 'c', name: 'phone_read', arguments: '{"section":"note","query":"起风"}'),
    ];
    final plan = AgentToolPlanner.fromNativeToolCalls(calls, latestUserText: '看看你的随笔');
    expect(plan.calls.map((c) => c.nativeCallId), ['a', 'c']);
    expect(AgentToolPlanner.bindNativeCalls(plan, calls).map((n) => n.id), ['a', 'c']);
    expect(AgentToolPlanner.fromNativeToolCalls(calls, maxCalls: 1).calls, hasLength(1));
    String key(Map<String, String> args) => AgentTaskLoopPolicy.callFingerprint(
        AgentToolCall(toolId: 'phone.read', arguments: args, reasonTag: 'test'));
    expect(key({'query': 'a&section=note'}), isNot(key({'query': 'a', 'section': 'note'})));
  });

  test('different arguments cannot duplicate a game action within a round', () {
    final calls = [for (final command in ['left', 'right'])
      DeepSeekToolCall(id: command, name: 'cedar_toy_play', arguments: jsonEncode({
        'game': 'bar', 'action': 'cmd', 'params_json': jsonEncode({'command': command}),
        'participation_mode': 'solo',
      }))];
    final plan = AgentToolPlanner.fromNativeToolCalls(calls, latestUserText: '去游戏厅玩',
        cedarSessionActive: true);
    expect(plan.calls.single.nativeCallId, 'left');
  });

  AgentToolResult receipt(String id, AgentToolStatus status, {int count = 0}) =>
      AgentToolResult(toolId: id, status: status, resultCount: count,
          displayText: '历史记录', promptData: '【普通聊天历史原文】');
  bool allowed(String text, List<AgentToolResult> results) =>
      OperationalClaimGroundingGuard.evaluate(text: text, currentToolResults: results).allowed;

  test('an album index or missing photo is not a pixel observation', () {
    final empty = receipt('album.search', AgentToolStatus.noResult);
    final index = receipt('album.search', AgentToolStatus.succeeded, count: 1);
    final failed = receipt('album.inspect', AgentToolStatus.failed);
    final inspected = receipt('album.inspect', AgentToolStatus.succeeded, count: 1);
    const claim = '我看过相册里那张照片了。';
    for (final result in [empty, index, failed]) {
      expect(allowed(claim, [result]), isFalse);
      expect(allowed('我已经看了这张图。', [result]), isFalse);
    }
    expect(allowed('我没看到相册里的照片。', [empty]), isTrue);
    expect(allowed('我看过相册里那张图了。', [empty]), isFalse);
    expect(allowed('没看过相册里的照片。', [empty]), isTrue);
    expect(allowed('我没看清相册里的照片。', [empty]), isTrue);
    expect(allowed('群友说「我看过相册里那张图了」。', [empty]), isTrue);
    expect(allowed('我看过岛上相册里的合照。', [empty]), isTrue);
    expect(allowed('我看了你发给我的这张图。', [empty]), isTrue);
    expect(OperationalClaimGroundingGuard.evaluate(text: '我已经看了这张图。',
        hasOtherImage: true, currentToolResults: [empty]).allowed, isTrue);
    expect(OperationalClaimGroundingGuard.evaluate(text: claim,
        hasOtherImage: true, currentToolResults: [empty]).allowed, isFalse);
    expect(allowed('我看了相册里这张照片的摘要。', [index]), isTrue);
    expect(allowed('我看过你刚发来的照片了。', []), isTrue);
    expect(allowed(claim, [index, inspected]), isTrue);
    expect(allowed(claim, [inspected, failed]), isFalse);
  });

  test('real chat page authorizes reading its scope, directory does not', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    await db.insertMessage(ChatMessage(id: 'origin', role: 'user', content: '小镇落雨',
        createdAt: DateTime(2025, 2, 20, 18)));
    final reader = ConversationHistoryReader(db);
    final page = await reader.read({'source_id': 'origin'});
    expect(page.historySources, isNotEmpty);
    const claim = '我翻了咱俩的聊天记录。';
    expect(allowed(claim, [page]), isTrue);
    expect(allowed('我看了全部聊天记录。', [page]), isFalse);
    for (final source in [
      await reader.search({'query': '小镇落雨'}),
      receipt('chat_history.read', AgentToolStatus.succeeded, count: 1),
      receipt('memory.search', AgentToolStatus.succeeded, count: 1),
    ]) {
      expect(allowed(claim, [source]), isFalse);
    }
  });
}
