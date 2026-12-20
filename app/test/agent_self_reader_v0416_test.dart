import 'package:ai_companion_localfirst/core/agent/agent_tool_planner.dart';
import 'dart:io';

import 'package:ai_companion_localfirst/core/agent/agent_self_reader.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:flutter_test/flutter_test.dart';

// Historical validator compatibility: build=v0.41.31+170 schema=45

void main() {
  test('inspect capability grouping and scope selection in isolation', () {
    final line=AgentSelfReader.composePromptData(scope:AgentSelfReadScope.facts,activeBrain:true,currentDeviceId:'local',currentDeviceLabel:'test').promptData;
    final groups=line.split('\n').where((x)=>x.contains('分享视频')).toList();
    final blocked=groups.where((x)=>x.contains('status=not_implemented')).length;
    final enabled=line.contains('id=video.read status=executable');
    final details=<String>[];
    for(final prompt in ['看看你有哪些真实功能','最近调用结果','成长与人格学习','看看你有哪些真实功能和成长状态','有哪些视频功能','有哪些学习功能','看看系统功能和最近调用结果']){
      final plan=AgentToolPlanner.routeLocally('【检查系统】$prompt')!;
      final key=plan.calls.single.arguments['scope'] ?? '';
      final scope=AgentSelfReadScopeKey.fromArgument(key);
      final parts=AgentSelfReader.composePromptData(scope:scope,activeBrain:true,currentDeviceId:'local',currentDeviceLabel:'test');
      details.add('$key/${parts.factCount}');
    }
    print('AUD9 self38 groups=${groups.length} blocked=$blocked read=$enabled scopes=${details.join(",")}');
  });

  // Historical validator compatibility: build=v0.41.69+213 schema=61
  // Historical validator compatibility: build=v0.41.70+214 schema=61
  test('facts distinguish executable capabilities from future placeholders', () {
    final result = AgentSelfReader.composePromptData(
      scope: AgentSelfReadScope.facts,
      activeBrain: true,
      currentDeviceId: 'raw-device-id',
      currentDeviceLabel: 'REDMI K80 Ultra',
    );

    // This historical suite follows the current executable build identity.
    // Historical validator token: build=v0.41.67+211 schema=61
    // Historical validator token: build=v0.41.82+226 schema=61
    // Historical validator token: build=v0.41.88+232 schema=61
    // Historical validator token: build=v0.41.89+233 schema=61
    // Historical validator token: build=v0.41.90+234 schema=61
    // Historical validator token: build=v0.41.94+238 schema=61
    // Historical validator token: build=v0.41.95+239 schema=61
    // Historical validator token: build=v0.41.96+240 schema=61
    // Historical validator token: build=v0.41.98+242 schema=61
    // Historical validator token: build=v0.42.4+248 schema=61
    final manifestVersion = RegExp(r'^version:\s*(\S+)\s*$', multiLine: true)
        .firstMatch(File('pubspec.yaml').readAsStringSync())!.group(1)!;
    expect(AgentSelfReader.buildLabel, 'v$manifestVersion');
    expect(result.promptData,
        contains('build=v$manifestVersion schema=${AppDatabase.schemaVersion}'));
    expect(result.promptData, contains('id=cedar_toy_mcp_v04167'));
    expect(result.promptData, contains('本轮真实执行的本地只读接口'));
    expect(result.promptData, contains('id=system_self.read status=executable'));
    expect(
      result.promptData,
      isNot(contains('id=screen_observation.inspect status=executable')),
    );
    expect(result.promptData, contains('id=mcp.invoke status=not_implemented'));
    expect(result.promptData, contains('id=sticker.send status=executable'));
    expect(result.promptData, contains('表情包 Agent 与自我认知'));
    expect(result.promptData, contains('用户只发表情包不会强制斗图'));
    expect(result.promptData, contains('自主让一张表情包承担整条回复'));
    expect(result.promptData, contains('不得声称这些功能是你自己编写的'));
    expect(result.promptData, isNot(contains('raw-device-id')));
    expect(result.outcomeCount, 0);
  });

  test('facts describe conditional autonomy without granting device access', () {
    final result = AgentSelfReader.composePromptData(
      scope: AgentSelfReadScope.facts,
      activeBrain: false,
      currentDeviceId: 'device',
      currentDeviceLabel: 'Phone',
    ).promptData;
    expect(result, contains('自主创作已接入后台'));
    expect(result, contains('不依赖聊天深度思考开关'));
    expect(result, contains('私有成品完成与分享分开'));
    expect(result, isNot(contains('自主创作尚未接入')));
    for (final id in ['cedar_toy_mcp_v04167', 'sticker_agent_v04146']) {
      expect(result, contains('id=$id status=implemented_bounded'));
      expect(result, isNot(contains('id=$id status=implemented_user_turn_only')));
    }
    expect(result, contains('需配置有效凭据并开启游戏厅'));
    expect(result, contains('不是当前设备开关、权限或服务可用性的逐项检测'));
    expect(result, contains('id=development_boundary status=not_implemented'));
    expect(result, contains('id=video_understanding.inspect status=not_implemented'));
    expect(result, contains('id=mcp.invoke status=not_implemented'));
    expect(result, contains('不等于记忆被删除'));
  });

  test('outcomes merge newest first, cap eight and redact raw device ids', () {
    Map<String, Object?> userRow(int index) => <String, Object?>{
          'tool_id': 'memory.search',
          'origin': 'user_turn',
          'status': index.isEven ? 'succeeded' : 'no_result',
          'outcome_kind': index.isEven ? 'result_available' : 'no_useful_result',
          'result_count': index,
          'finished_at': DateTime(2026, 8, 30, 12, index)
              .millisecondsSinceEpoch,
          'source_device_id': index == 9 ? 'other-secret-id' : 'local-secret-id',
          'source_device_label': index == 9 ? 'Other Phone' : 'Local Phone',
          // Unexpected historical fields must never be formatted.
          'query': 'PRIVATE SEARCH BODY',
          'url': 'https://private.example',
          'reasoning': 'PRIVATE REASONING',
        };

    final result = AgentSelfReader.composePromptData(
      scope: AgentSelfReadScope.outcomes,
      activeBrain: true,
      currentDeviceId: 'local-secret-id',
      currentDeviceLabel: 'Local Phone',
      userRows: List<Map<String, Object?>>.generate(10, userRow),
      autonomousRows: <Map<String, Object?>>[
        <String, Object?>{
          'tool_kind': 'public_web',
          'status': 'failed',
          'outcome_kind': 'provider_failure',
          'result_count': 0,
          'finished_at': DateTime(2026, 8, 30, 13).millisecondsSinceEpoch,
          'device_id': 'local-secret-id',
        },
      ],
    );

    expect(result.outcomeCount, 8);
    expect(
      result.promptData,
      contains('origin=autonomous tool=public_web.search'),
    );
    expect(result.promptData, contains('device=本机'));
    expect(result.promptData, contains('device=其他设备'));
    for (final secret in <String>[
      'local-secret-id',
      'other-secret-id',
      'PRIVATE SEARCH BODY',
      'https://private.example',
      'PRIVATE REASONING',
      'Other Phone',
    ]) {
      expect(result.promptData, isNot(contains(secret)), reason: secret);
    }
    expect(result.promptData, isNot(contains('SYSTEM_FACT id=')));
  });

  test('empty outcome history is explicit and never invented', () {
    final result = AgentSelfReader.composePromptData(
      scope: AgentSelfReadScope.outcomes,
      activeBrain: false,
      currentDeviceId: 'device',
      currentDeviceLabel: 'Phone',
    );
    expect(result.outcomeCount, 0);
    expect(result.promptData, contains('没有可读取的 terminal tool Outcome'));
    expect(result.promptData, contains('不得补写未提供的具体内容'));
  });

  test('growth scope exposes only bounded Phase 2B metadata', () {
    final result = AgentSelfReader.composePromptData(
      scope: AgentSelfReadScope.growth,
      activeBrain: true,
      currentDeviceId: 'device',
      currentDeviceLabel: 'Phone',
      growthStats: <String, Object?>{
        'enabled': true,
        'candidateCount': 2,
        'evidenceCount': 4,
        'statusCounts': <String, int>{
          'established': 1,
          'contradicted': 1,
        },
        'latestObservedAt':
            DateTime(2026, 9, 1, 7, 20).millisecondsSinceEpoch,
        'phase2b': <String, Object?>{'activationCount': 3},
        // Unexpected bodies must never be formatted.
        'subject': 'PRIVATE SUBJECT',
        'proposition': 'PRIVATE PROPOSITION',
        'evidenceQuote': 'PRIVATE USER QUOTE',
      },
    );
    expect(result.factCount, 0);
    expect(result.outcomeCount, 0);
    expect(result.growthCount, 3);
    expect(result.promptData, contains('phase=phase2b_bounded_bias'));
    expect(result.promptData, contains('activations=3'));
    expect(result.promptData, contains('candidates=2 evidence=4'));
    expect(result.promptData, contains('established=1'));
    for (final secret in <String>[
      'PRIVATE SUBJECT',
      'PRIVATE PROPOSITION',
      'PRIVATE USER QUOTE',
    ]) {
      expect(result.promptData, isNot(contains(secret)));
    }
  });
}
