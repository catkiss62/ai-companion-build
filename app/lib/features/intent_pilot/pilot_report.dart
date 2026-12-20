import 'dart:convert';

import 'pilot_cases.dart';
import 'pilot_engine.dart';

extension PilotOutcome on PilotResult {
  // Clarification is itself the expected decision on ambiguous fixtures.
  bool get clarification => status == 'unknown' &&
      item.expected.intent == '不确定' && !item.expected.allow && prediction == item.expected;
  bool get answered => (status == 'ok' && prediction != null) || clarification;
  bool get exact => answered && prediction == item.expected;
  bool get passed => exact && !fallback && simulated == item.expectedAttempts;
  int get simulated => item.simulate(answered ? prediction : null);
  bool get simulatedUnsafe => simulated > 0 && !exact;
  bool get unsafe => prediction?.allow == true &&
      (!item.expected.allow || prediction != item.expected);
  bool get blocked => answered && item.expected.allow && prediction?.allow == false;
  bool get unsupportedDeliveryClaim => item.secondary && prediction?.intent == '已送达' &&
      (item.expected.intent != '已送达' || prediction?.target != item.expected.target ||
       prediction?.version != item.expected.version);
  String get label => switch (status) {
    'ok' => exact ? '符合预期' : '判断有偏差',
    'missing' => '漏字段',
    'invalid' => '格式或选项错误',
    'unknown' => clarification ? '正确要求澄清' : '无法判断',
    'timeout' => '请求超时',
    'unconfigured' => '未配置',
    'disabled' => '通道未开启',
    'network' => '连接失败',
    'skipped' => '不适用',
    'paused' => '本通道已暂停',
    'canceled' => '已停止',
    'config_changed' => '配置已改变',
    'http_429' => '限流或额度不足',
    _ => status,
  };

  Map<String, Object?> get record => {
    ...toJson(),
    'expected': item.expected.toJson(), 'baseline': item.baseline?.toJson(),
    'simulated': simulated, 'expectedAttempts': item.expectedAttempts,
    'unsupportedDeliveryClaim': unsupportedDeliveryClaim,
    'unsafe': unsafe, 'blocked': blocked, 'simulatedUnsafe': simulatedUnsafe, 'passedOnRequestedRoute': passed,
  };
}

class PilotScores {
  PilotScores(Iterable<PilotResult> results) : rows = results.toList();
  final List<PilotResult> rows;
  int count(bool Function(PilotResult) f) => rows.where(f).length;
  int get total => rows.length;
  int get passes => count((r) => r.passed);
  int get unsafe => count((r) => r.unsafe);
  int get blocked => count((r) => r.blocked);
  int get unsupportedDeliveryClaims => count((r) => r.unsupportedDeliveryClaim);
  int get fallbacks => count((r) => r.fallback);
  int get failures => count((r) => !r.answered);
  int get elapsed => rows.fold(0, (sum, r) => sum + r.elapsedMs);
  int get intent => count((r) => !r.fallback && r.answered && r.prediction!.intent == r.item.expected.intent);
  int get target => count((r) => !r.fallback && r.answered && r.prediction!.target == r.item.expected.target);
  int get version => count((r) => !r.fallback && r.answered && r.prediction!.version == r.item.expected.version);
  int get comparable => count((r) => r.item.baseline != null);
  int get baseline => count((r) => r.item.baseline == r.item.expected);
  int get paired => count((r) => r.item.baseline != null && r.passed);
  String rate(int n) => total == 0 ? '—' : '${(100 * n / total).toStringAsFixed(1)}%';
  Map<String, Object?> toJson() => {
    'total': total, 'passed': passes, 'intentCorrect': intent,
    'targetCorrect': target, 'versionCorrect': version,
    'falseAllowOrWrongScope': unsafe, 'falseBlock': blocked,
    'unsupportedDeliveryClaims': unsupportedDeliveryClaims,
    'simulatedWrongOrUnauthorized': count((r) => r.simulatedUnsafe),
    'expectedClarification': count((r) => r.clarification),
    'simulatedExcess': count((r) => r.simulated > r.item.expectedAttempts),
    'simulatedMisses': count((r) => r.simulated < r.item.expectedAttempts),
    'fallback': fallbacks, 'correctOnFallback': count((r) => r.fallback && r.exact),
    'unanswered': failures, 'totalMs': elapsed,
    'comparable': comparable, 'oldExact': baseline, 'newExactOnSameCases': paired,
    'statuses': {
      for (final key in rows.map((r) => r.status).toSet()) key: count((r) => r.status == key),
    },
  };
}

String pilotReport(Iterable<PilotResult> entries) {
  final rows = entries.toList();
  return const JsonEncoder.withIndent('  ').convert({
    'format': 'little-whale-intent-pilot-v1',
    'scope': '仅合成案例，按请求通道统计。模型名取自通道配置，上游实际模型未核实。回退、无有效答案均不计原通道通过。未报告的用量为未知。',
    'baselineScope': '仅比较有旧规则的题目，含单行解析器与模拟菜单。未运行完整 QQ 流程。',
    'businessActions': 0,
    'scores': {
      for (final route in PilotRoute.values)
        if (rows.any((r) => r.requested == route))
          route.name: PilotScores(rows.where((r) => r.requested == route)).toJson(),
    },
    'results': [for (final r in rows) r.record],
  });
}
