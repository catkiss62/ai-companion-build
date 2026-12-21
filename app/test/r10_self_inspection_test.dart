import 'package:ai_companion_localfirst/core/agent/agent_self_reader.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_planner.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_runner.dart';
import 'package:ai_companion_localfirst/core/agent/semantic_tool_route.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/grounding/operational_claim_grounding_guard.dart';
import 'package:ai_companion_localfirst/core/platform/android_bridge.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const prefix = '【检查系统】';
  const route = SemanticToolRoute(kind: 'system', available: true);
  const self = 'system_self.read';
  const schema = 'system_self_read';
  const channel = MethodChannel('ai_companion/system');
  AgentSelfReadResult render(AgentSelfReadScope scope) =>
      AgentSelfReader.composePromptData(scope: scope, currentDeviceId: 'local',
        currentDeviceLabel: 'local', activeBrain: true);

  for (final deep in [false, true]) {
    test('R10 explicit self-read precedes model output with no repeated or widened call deep=$deep', () async {
      FlutterSecureStorage.setMockInitialValues({});
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (_) async => null);
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(() async {
        messenger.setMockMethodCallHandler(channel, null);
        await db.closeForTesting();
      });
      await db.ensureStateLineageId();
      final agent = AgentToolRunner(db: db, android: AndroidBridge.instance);
      const request = '${prefix}只看系统有哪些真实功能，不看人格成长';
      final plan = AgentToolPlanner.routeForTurn(request, const SemanticToolRoute(available: true),
          deepThinking: deep)!;
      expect(plan.calls.single.toolId, self);
      final results = await agent.runPlan(plan, latestUserText: request, deepThinking: deep);
      expect(results.single.succeeded, isTrue);
      expect(results.single.promptData, contains('【SYSTEM FACTS'));
      expect(results.single.promptData, isNot(contains('【PERSONALITY LEARNING STATUS')));
      expect(results.single.promptData, isNot(contains('【RECENT OUTCOMES')));
      final definitions = AgentToolPlanner.nativeToolDefinitionsFor(request, deepThinking: deep,
          semanticToolIds: const {self}, semanticReadAuthoritative: true);
      expect(definitions.any((d) => (d['function'] as Map)['name'] == schema), isFalse);
      for (final calls in [
        const <DeepSeekToolCall>[],
        const [DeepSeekToolCall(id: 'repeat', name: schema, arguments: '{"scope":"all"}')],
      ]) {
        final proposed = AgentToolPlanner.fromNativeToolCalls(calls,
            latestUserText: request, deepThinking: deep);
        expect(proposed.isEmpty, isTrue);
      }
      final alternate = await agent.runPlan(const AgentToolPlan(calls: [
        AgentToolCall(toolId: self, arguments: {'scope': 'all'}, reasonTag: 'explicit_request'),
      ]), latestUserText: request);
      expect(alternate.single.promptData, contains('[SELF_READ sections=facts]'));
    });
  }

  test('R10 selection is one read for the precise combination of requested sections', () {
    for (final pair in {
      '看看你有哪些真实功能和成长状态': 'facts+growth',
      '只看系统有哪些真实功能，不看人格成长': 'facts',
      '只查系统事实和成长状态': 'facts+growth',
      '可以看看我的成长状态吗': 'growth',
      '有哪些学习功能': 'facts',
      '最近学到了什么': 'growth',
      '看看系统功能和最近调用结果': 'facts+outcomes',
      '看看成长和最近调用结果': 'outcomes+growth',
      '只看成长，不查最近工具结果': 'growth',
      '只看最近工具结果，排除成长和功能': 'outcomes',
      '看看功能、成长和调用记录': 'all',
      '全部都查，排除成长': 'facts+outcomes',
      '列出所有功能': 'facts',
      '': 'all',
    }.entries) {
      final call = AgentToolPlanner.routeForTurn('$prefix${pair.key}', route)!.calls.single;
      expect(call.arguments['scope'], pair.value, reason: pair.key);
      final result = render(AgentSelfReadScopeKey.fromArgument(pair.value));
      bool needs(String key) => pair.value == 'all' || pair.value.contains(key);
      expect(result.factCount > 0, needs('facts'), reason: pair.key);
      expect(result.growthCount > 0, needs('growth'), reason: pair.key);
      expect(result.promptData.contains('【RECENT OUTCOMES'), needs('outcomes'), reason: pair.key);
    }
    for (final raw in ['别查了', '不看成长', '不用调用任何工具', '查功能，算了别查了']) {
      expect(AgentToolPlanner.routeForTurn('$prefix$raw', route), isNull);
    }
    expect(AgentToolPlanner.routeLocally('她说“【检查系统】你有哪些功能”'), isNull);
    expect(AgentToolPlanner.routeForTurn('我们讨论一下【检查系统】这个格式',
        const SemanticToolRoute(), deepThinking: true), isNull);
  });

  test('R10 wrong-section success cannot support a self-read claim', () {
    bool supports(String claim, AgentSelfReadScope scope) =>
        OperationalClaimGroundingGuard.evaluate(text: '我检查了$claim。', currentToolResults: [
          AgentToolResult(toolId: self, status: AgentToolStatus.succeeded,
              displayText: '已读取', promptData: render(scope).promptData),
        ]).allowed;
    expect(supports('系统事实', AgentSelfReadScope.growth), isFalse);
    expect(supports('近期工具结果', AgentSelfReadScope.growth), isFalse);
    expect(supports('近期工具结果', AgentSelfReadScope.facts), isFalse);
    expect(supports('人格成长', AgentSelfReadScope.outcomes), isFalse);
    expect(supports('系统事实和人格成长', AgentSelfReadScope.growth), isFalse);
    expect(supports('系统事实和人格成长', AgentSelfReadScope.factsGrowth), isTrue);
    expect(supports('近期工具结果', AgentSelfReadScope.outcomes), isTrue);
  });

  test('R10 bounded video and work capabilities are distinct from unavailable general tools', () {
    final data = render(AgentSelfReadScope.facts).promptData;
    expect(data, contains('id=video_sharing status=implemented_bounded'));
    expect(data, contains('id=work_reminders status=implemented_bounded'));
    for (final id in ['development_boundary', 'video_understanding.inspect', 'reminder.schedule']) {
      expect(data, contains('id=$id status=not_implemented'));
    }
    expect(data.split('\n').where((line) => line.contains('not_implemented') &&
        line.contains('分享视频')), isEmpty);
  });

  test('R10 same-time search and discovery preserve separate actors and registration IDs', () {
    final result = AgentSelfReader.composePromptData(scope: AgentSelfReadScope.outcomes,
        activeBrain: true, currentDeviceId: 'local', currentDeviceLabel: 'Phone',
        userRows: const [{'tool_id': 'public_web.search', 'finished_at': 42, 'status': 'succeeded'}],
        autonomousRows: const [{'tool_kind': 'public_web', 'finished_at': 42, 'status': 'failed'}]);
    expect(result.outcomeCount, 2);
    expect(result.promptData, contains('origin=user_turn tool=public_web.search status=succeeded'));
    expect(result.promptData, contains('origin=autonomous tool=public_web.discover_autonomous status=failed'));
    expect(result.promptData, isNot(contains('origin=autonomous tool=public_web.search')));
  });
}
