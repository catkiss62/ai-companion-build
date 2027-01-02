import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/agent_tool_planner.dart';
import 'package:ai_companion_localfirst/core/agent/on_demand_agent_entry.dart';
import 'package:ai_companion_localfirst/core/agent/read_instruction.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('R30.2 讨论、转述、假设不会重新授权', () {
    for (final raw in [
      '不要检索我的长期记忆，只解释一下长期记忆检索是怎么工作的',
      '不要调用长期记忆，聊聊花架',
      '请别使用我的长期记忆',
      '这次不用长期记忆',
      '别用我的长期记忆',
      '不要从长期记忆里查这件事',
      '别提取长期记忆，为什么要查长期记忆',
      '不要检索长期记忆，如果我以后要查长期记忆会怎样',
      '不要检索长期记忆，他说「查一下长期记忆」',
      '这次别查记忆，查长期记忆的功能怎么设置',
    ]) {
      final limits = ReadInstruction(raw);
      expect(limits.noLongTerm, isTrue, reason: raw);
      expect(limits.blocks('memory.search'), isTrue);
    }
    expect(ReadInstruction('别翻旧聊天，为什么要查聊天记录').noChatHistory, isTrue);
    for (final raw in ['别翻旧聊天，聊聊花架', '他说「不要检索我的长期记忆」', '不要说出长期记忆的内容', '别查长期记忆，还是查一下长期记忆里的紫藤花架吧']) {
      expect(ReadInstruction(raw).noLongTerm, isFalse, reason: raw);
    }
  });

  test('R30.2 两个来源各自授权，主规划和补查均不能借原文目录打开记忆', () {
    const raw = '不要检索长期记忆，查昨天的聊天记录';
    final limits = ReadInstruction(raw);
    expect(limits.noLongTerm, isTrue);
    expect(limits.noChatHistory, isFalse);
    const entry = OnDemandAgentEntry('查昨天的聊天记录', {'memory'});
    for (final menu in [
      AgentToolPlanner.nativeToolDefinitionsFor(raw, deepThinking: true, semanticToolIds: {'memory.search'}),
      entry.definitions(entry.toolIds(), latestUserText: raw),
    ]) {
      final functions = {for (final item in menu) (item['function'] as Map)['name']: item};
      expect(functions, isNot(contains('memory_search')));
      for (final name in ['chat_history_search', 'chat_history_read']) {
        expect(functions, contains(name));
        expect(jsonEncode(functions[name]), isNot(contains('memory_id')));
      }
    }
    for (final action in ['search', 'read']) {
      expect(limits.blocksCall('chat_history.$action', {'memory_id': 'private'}), isTrue);
      expect(limits.blocksCall('chat_history.$action', {'query': '花架'}), isFalse);
      final plan = AgentToolPlanner.fromNativeToolCalls(
        [DeepSeekToolCall(id: 'bad', name: 'chat_history_$action', arguments: '{"memory_id":"private"}')],
        latestUserText: raw,
        deepThinking: true,
      );
      expect(plan.calls, isEmpty);
    }
    final reverse = ReadInstruction('别翻旧聊天，查一下我的长期记忆');
    expect(reverse.blocks('memory.search'), isFalse);
    expect(reverse.noChatHistory, isTrue);
    expect(reverse.blocks('chat_history.read'), isTrue);
  });
}
