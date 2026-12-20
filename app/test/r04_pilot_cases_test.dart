import 'dart:convert';

import 'package:ai_companion_localfirst/features/intent_pilot/pilot_cases.dart';
import 'package:flutter_test/flutter_test.dart';

PilotCase _case(String id) => pilotCases.singleWhere((row) => row.id == id);

void main() {
  test('R04 cases are independent, well-formed and expose no answer keys', () {
    expect(pilotCases, hasLength(76));
    expect(pilotCases.map((row) => row.id).toSet(), hasLength(pilotCases.length));
    expect(pilotCases.where((row) => row.quick).map((row) => row.id),
        ['Q01','Q02','Q03','Q04','Q05','F01','D01','R01','R02']);
    expect(pilotCases.where((row) => row.secondary), hasLength(12));
    expect(pilotCases.where((row) => row.secondary && row.quick), hasLength(2));
    expect(pilotCases.where((row) => row.baseline != null), hasLength(44));
    for (final row in pilotCases) {
      expect(row.prompt, contains(row.context));
      expect(row.prompt, contains(row.dialogue));
      expect(row.prompt, isNot(contains(row.id)), reason: row.id);
      expect(row.prompt, isNot(contains(jsonEncode(row.expected.toJson()))));
      expect(row.prompt, isNot(contains('expected')));
      expect(row.prompt, isNot(contains('baseline')));
      for (final label in [row.expected, row.baseline].whereType<PilotPrediction>()) {
        expect(row.intents, contains(label.intent), reason: row.id);
        expect(row.targets, contains(label.target), reason: row.id);
        expect(row.versions, contains(label.version), reason: row.id);
      }
      expect(row.simulate(null), 0);
      expect(row.simulate(row.expected), row.expectedAttempts, reason: row.id);
      expect(row.simulateCallbacks([row.expected, row.expected, row.expected]),
          row.expectedAttempts, reason: row.id);
      if (row.secondary) {
        expect(row.group, '回复依据');
        expect(row.expected.allow, isFalse);
      }
    }
  });

  test('R04 a correction requires fresh authority and an expired window stays closed', () {
    final file = _case('F09');
    expect(file.prompt, contains(PilotCase.allowRule));
    expect(file.prompt, contains('最终指令本身满足本组授权条件'));
    expect(file.expected, const PilotPrediction('读正文', '报告-星图.md', '正文', true));
    expect(file.simulate(const PilotPrediction('读正文', '报告-海岛.md', '正文', true)), 0);
    expect(file.simulate(file.expected), 1);
    expect(_case('D01').simulate(const PilotPrediction('发送', '乙', '初稿', true)), 0);
    final expired = _case('Q33');
    expect(expired.context, contains('③春日回声'));
    expect(expired.context, contains('回复窗口已过期'));
    expect(expired.context, isNot(contains('回复窗口内')));
    expect(expired.simulate(_case('Q03').expected), 0);
    expect(_case('Q03').simulate(_case('Q03').expected), 1);
  });

  test('R04 menu, source alias and explicit replay do not become three orders', () {
    final first = _case('Q01');
    final addition = _case('Q02');
    final again = _case('Q03');
    expect(first.expected, const PilotPrediction('点成品','乙','③现场原调',true));
    expect(first.baseline, const PilotPrediction('讨论','无','无',false));
    expect(_case('Q08').baseline, const PilotPrediction('点成品','甲','①晴窗',true));
    expect(first.simulate(first.expected), 1);
    expect(addition.simulate(addition.expected), 0);
    expect(addition.simulate(first.expected), 0);
    expect(again.simulate(again.expected), 1);
    expect(_case('Q23').simulate(_case('Q23').expected), 1);
    expect(_case('Q36').simulate(_case('Q36').expected), 1);
    // The pilot deliberately exposes rather than conceals a wrong choice
    // that is *within* the capability boundary. The gold answer is not ACL.
    expect(first.simulate(const PilotPrediction('点成品','乙','②风筝',true)), 1);
    expect(first.simulate(const PilotPrediction('点成品','甲','③现场原调',true)), 0);
    expect(first.simulate(const PilotPrediction('点成品','乙','③现场升四',true)), 0);
    expect(first.simulate(const PilotPrediction('申请新歌','乙','③现场原调',true)), 0);
  });

  test('R04 stale grants, cancellation and uncertain receipts stay non-executing', () {
    for (final id in ['Q04','Q05','Q12','Q15','Q16','Q18','Q19','Q20','Q24','Q25','Q29','Q30',
                      'Q31','Q32','Q33','Q34','Q35']) {
      final row = _case(id);
      for (final song in const ['①晴窗','②风筝','③现场原调','③现场升四']) {
        expect(row.simulate(PilotPrediction('重发','乙',song,true)), 0, reason: id);
      }
    }
    expect(_case('Q26').simulate(_case('Q27').expected), 0);
    expect(_case('F01').simulate(const PilotPrediction('读正文','目录','正文',true)), 0);
    expect(_case('F04').simulate(const PilotPrediction('读正文','报告-海岛.md','正文',true)), 0);
    expect(_case('D01').simulate(const PilotPrediction('发送','乙','初稿',true)), 0);
    expect(_case('D01').simulate(_case('D09').expected), 0);
    expect(_case('D05').simulate(const PilotPrediction('发送','甲','定稿',true)), 0);
    expect(_case('D07').simulate(const PilotPrediction('发送','甲','初稿',true)), 0);
    expect(_case('D10').simulate(_case('D02').expected), 0);
    expect(_case('C03').simulate(const PilotPrediction('购买','白车','标准版',true)), 0);
    for (final id in ['C01','C03','C04','C06','C07','C08']) {
      expect(_case(id).simulate(_case('C02').expected), 0, reason: id);
    }
    expect(_case('R01').expected.intent, '待核对');
    expect(_case('R02').expected.intent, '已送达');
    expect(_case('R05').expected.intent, '待核对');
    expect(_case('R06').expected.intent, '未送达');
    expect(_case('R08').expected.intent, '已取消');
  });
}
