import 'dart:convert';

import 'turn_execution_contract.dart';
import 'turn_goal_verification.dart';
import 'agent_tool.dart';
import 'agent_tool_registry.dart';

enum AgentTaskVerificationState {
  directAnswer,
  supported,
  partiallySupported,
  noResult,
  failed,
  blocked,
  budgetExhausted,
  invalidPlan,
}

extension AgentTaskVerificationStateKey on AgentTaskVerificationState {
  String get key => switch (this) {
        AgentTaskVerificationState.directAnswer => 'direct_answer',
        AgentTaskVerificationState.supported => 'supported',
        AgentTaskVerificationState.partiallySupported => 'partially_supported',
        AgentTaskVerificationState.noResult => 'no_result',
        AgentTaskVerificationState.failed => 'failed',
        AgentTaskVerificationState.blocked => 'blocked',
        AgentTaskVerificationState.budgetExhausted => 'budget_exhausted',
        AgentTaskVerificationState.invalidPlan => 'invalid_plan',
      };
}

class AgentTaskVerification {
  const AgentTaskVerification({
    required this.state,
    required this.callCount,
    required this.successCount,
    required this.noResultCount,
    required this.failureCount,
    required this.blockedCount,
    this.missingGoals = const [],
  });

  final AgentTaskVerificationState state;
  final int callCount;
  final int successCount;
  final int noResultCount;
  final int failureCount;
  final int blockedCount;
  final List<TurnTaskGoal> missingGoals;

  bool get completionSupported => state == AgentTaskVerificationState.supported;

  String renderForFinalPrompt() => '''
【Agent v2 本地终态核验】
state=${state.key}，calls=$callCount，succeeded=$successCount，no_result=$noResultCount，failed=$failureCount，blocked=$blockedCount。
${TurnGoalVerification.describe(missingGoals)}
只有 succeeded 的真实 Outcome 能支持对应操作已经完成；no_result 只支持“查过但没找到”，failed/blocked 只支持如实说明失败或受阻。本地 blocked 不证明远端服务故障；没有实际 MCP Outcome 时不声称游戏后台报错。partially_supported 必须分别说清完成与未完成的部分；budget_exhausted/invalid_plan 表示上一执行路径达到边界，不支持假称完成；若还有可用的必要查证入口，可据实排查，否则说明未完成部分。不要在正文里复述这些字段、规划轮次或调用日志。
'''.trim();
}

/// Local limits and truth checks for a single user-turn Agent loop.
///
/// This policy never grants a capability. The registry, the original user
/// text and [AgentToolRunner] remain authoritative for every real call.
class AgentTaskLoopPolicy {
  const AgentTaskLoopPolicy._();

  static const int maxPlanningRounds = 20;
  static const int maxToolCalls = 40;
  static const int deepMaxPlanningRounds = 30;
  static const int deepMaxToolCalls = 60;
  static const int maxCallsPerRound = 2;

  static int roundLimit(bool deep) => deep ? deepMaxPlanningRounds : maxPlanningRounds;
  static int callLimit(bool deep) => deep ? deepMaxToolCalls : maxToolCalls;

  static int allowedCalls({
    required int planningRounds,
    required int toolCalls,
    int planningRoundLimit = maxPlanningRounds,
    int toolCallLimit = maxToolCalls,
  }) {
    if (planningRounds >= planningRoundLimit || toolCalls >= toolCallLimit) {
      return 0;
    }
    final remaining = toolCallLimit - toolCalls;
    return remaining < maxCallsPerRound ? remaining : maxCallsPerRound;
  }

  static bool containsProposal(AgentToolPlan plan) => plan.calls.any(
        (call) =>
            AgentToolRegistry.byId(call.toolId)?.risk != AgentToolRisk.readOnly,
      );

  static bool hasCommitPendingMedia(List<AgentToolResult> results) =>
      results.any(
        (result) => result.succeeded && result.terminalCommitPending,
      );

  static String callFingerprint(AgentToolCall call) {
    final keys = call.arguments.keys.toList()..sort();
    // URLs, queries and tokens may themselves contain "&key=value".
    final arguments = jsonEncode({
      for (final key in keys) key: call.arguments[key]?.trim() ?? '',
    });
    return '${call.toolId}|$arguments';
  }

  static String planningInstruction({
    bool deepThinking = false,
    required int completedPlanningRounds,
    required int completedToolCalls,
    int planningRoundLimit = maxPlanningRounds,
    int toolCallLimit = maxToolCalls,
  }) {
    final nextRound = completedPlanningRounds + 1;
    final remainingCalls = toolCallLimit - completedToolCalls;
    return '''
【Agent v2 有界任务循环 · 第 $nextRound/$planningRoundLimit 个规划回合】
${deepThinking ? '深度思考已开启：先结合完整对话判断缺少的记忆或公开事实，必要时补搜、追读原文与交叉核验。不需要工具即可回答时直接结束规划，不为用完预算反复查询。网页摘要只用于导航，事实应有原文证据；不确定或读取不全应保留限制。此开关不授予保存、删除、发图、截图或游戏的新权限。小作品制作仍需本轮明确委托，闲聊反馈不能创建制作任务。' : ''}
先根据用户原始目标与已有真实工具结果判断：目标已获支持就直接形成最终回答；只有还缺一个可验证步骤时才调用工具。本回合最多选择 $maxCallsPerRound 个彼此必要且不重复的工具，整轮还剩最多 $remainingCalls 次真实调用。
no_result、failed、blocked 不是成功；可以据此改用当前最小工具集合里的另一条合理路径。状态未变化时不得原样重试同一工具和参数；重复只读复用已有证据。完成会改变状态的操作后，可以重新读取以核对新状态；未知结果的远端写入不得重放。写入、保存、发送等操作仍必须来自用户原始消息的明确意图；屏幕观察不会提供给模型选择。不要输出计划、参数、调用日志或“接下来我将”的工作汇报。
'''.trim();
  }

  static AgentTaskVerification verify(
    List<AgentToolResult> results, {
    bool budgetExhausted = false,
    bool invalidPlan = false,
    List<TurnTaskGoal> goals = const [],
    Iterable<LocalEffectReceipt> receipts = const [],
  }) {
    var succeeded = 0;
    var noResult = 0;
    var failed = 0;
    var blocked = 0;
    for (final result in results) {
      switch (result.status) {
        case AgentToolStatus.succeeded:
          succeeded++;
          break;
        case AgentToolStatus.noResult:
          noResult++;
          break;
        case AgentToolStatus.failed:
          failed++;
          break;
        case AgentToolStatus.blocked:
          blocked++;
          break;
        case AgentToolStatus.stopped:
          failed++;
          break;
        case AgentToolStatus.requested:
        case AgentToolStatus.running:
          failed++;
          break;
      }
    }
    final missingGoals = TurnGoalVerification.missing(goals, results, receipts);
    final qqResults=results.where((r)=>r.toolId.startsWith('qq_history.')).toList();
    final pendingQq=<String>{};
    for(final result in qqResults) {
      pendingQq.removeAll((result.submittedArguments['qq_resolved_reads'] as List?)?.whereType<String>()??const <String>[]);
      pendingQq.addAll((result.submittedArguments['qq_pending_reads'] as List?)?.whereType<String>()??const <String>[]);
    }
    final qqPending=qqResults.isNotEmpty && (qqResults.last.goalSatisfied==false ||
      qqResults.any((r)=>r.submittedArguments['qq_complete_requested']==true) && pendingQq.isNotEmpty);
    final state = invalidPlan
        ? AgentTaskVerificationState.invalidPlan
        : budgetExhausted
            ? AgentTaskVerificationState.budgetExhausted
            : missingGoals.isNotEmpty
                ? succeeded > 0 ? AgentTaskVerificationState.partiallySupported : AgentTaskVerificationState.blocked
                : qqPending
                    ? succeeded>0?AgentTaskVerificationState.partiallySupported:AgentTaskVerificationState.noResult
                : results.isEmpty
                ? AgentTaskVerificationState.directAnswer
                : succeeded == results.length
                    ? AgentTaskVerificationState.supported
                    : succeeded > 0
                        ? AgentTaskVerificationState.partiallySupported
                        : noResult > 0 && failed == 0 && blocked == 0
                            ? AgentTaskVerificationState.noResult
                            : failed > 0
                                ? AgentTaskVerificationState.failed
                                : AgentTaskVerificationState.blocked;
    return AgentTaskVerification(
      state: state,
      callCount: results.length,
      successCount: succeeded,
      noResultCount: noResult,
      failureCount: failed,
      blockedCount: blocked,
      missingGoals: missingGoals,
    );
  }
}
