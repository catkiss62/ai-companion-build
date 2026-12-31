import 'dart:io';

import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/valley_fishing_tool.dart';
import 'package:ai_companion_localfirst/core/valley/valley_fishing.dart';
import 'package:ai_companion_localfirst/core/valley/valley_sharing.dart';
import 'package:flutter_test/flutter_test.dart';

import 'valley_fishing_test.dart' show Device, factRow, original;

void main() {
  final first = original['eventSavedAt'] as int;
  final saved = original['savedAt'] as int;
  Future<bool> current() async => true;
  const cast = '山谷刚才钓出了什么？';
  const inquiry = '上次是谁推进的山谷？';
  const segment = '最近推进分段（现实为北京时间）自主推进至第2天 06:00，用户接管后推进到 06:50';
  const crop = '第2天 06:40 本人收获动作结算记录（用户接管推进）「摘了草莓」';

  test('R29.9.4 the cast belongs to the resident, the clock and initiator need evidence', () async {
    final d = Device();
    await d.bind();
    final legacy = await ValleyFishingTool.run(d.link, cast, current);
    expect(legacy.promptData, contains('现实发生时间均未知'));
    for (final (source, label) in [
      ('auto','你自主推进'), ('manual','用户手动推进'), ('takeover','用户接管后推进'),
    ]) {
      d.row = {...original, 'origin':source, 'occurredAt':first - 600000};
      final result = await ValleyFishingTool.run(d.link, cast, current);
      expect(result.status, AgentToolStatus.succeeded);
      expect(result.promptData, contains(label));
      expect(result.promptData, contains('游戏时间 第1天 08:30'));
      expect(result.promptData, contains('首次保存'));
      expect(result.promptData, contains('鲫鱼'));
      expect(await result.valleyCurrent!(inTransaction:false), isTrue);
      d.row = {...d.row, 'occurredAt':first - 120000};
      expect(await result.valleyCurrent!(inTransaction:false), isFalse);
    }
    expect(d.factReads, isEmpty);
    for (final fields in <FishingRow>[
      {'origin':'auto'}, {'occurredAt':first}, {'origin':'guess','occurredAt':first},
      {'origin':'auto','occurredAt':first+1}, {'origin':'manual','occurredAt':0},
    ]) {
      expect(() => FishingSnapshot.parse({...original,...fields}), throwsA(isA<FishingFailure>()));
    }
  });

  test('R29.9.4 progress and personal results use disjoint excerpts of the same grant', () async {
    final d = Device();
    await d.bind();
    d.factOverride = (topic) async => factRow(topic, lines:[segment,crop]);
    for (final text in ['别查山谷推进记录', '谁能推进山谷？', '山谷如何开局？',
        '帮我推进一天山谷', '如果山谷是我推进的呢？', '看看山谷推进记录界面']) {
      expect((await ValleyFishingTool.runFacts(d.link,text,current)).status,
          AgentToolStatus.blocked, reason:text);
    }
    expect(d.factReads, isEmpty);
    final who = await ValleyFishingTool.runFacts(d.link,inquiry,current);
    expect(who.valleyDetails,[segment]);
    expect(who.promptData,isNot(contains('草莓')));
    expect(d.factReads,['results']);
    final what = await ValleyFishingTool.runFacts(d.link,'山谷最近收获了什么？',current);
    expect(what.valleyDetails,[crop]);
    expect(what.promptData,isNot(contains(segment)));
    d.factOverride = (topic) async => factRow(topic, lines:[crop]);
    expect(await who.valleyCurrent!(inTransaction:false),isFalse);
    final legacy = await ValleyFishingTool.runFacts(d.link,inquiry,current);
    expect(legacy.status,AgentToolStatus.noResult);
    expect(legacy.promptData,isNot(contains('草莓')));
  });

  test('R29.9.4 a share keeps the origin of the cast and is invalidated on change', () async {
    final d = Device();
    await d.bind();
    final dir = await Directory.systemTemp.createTemp('valley-origin-');
    addTearDown(() => dir.delete(recursive:true));
    final sharing = ValleySharing.inject(d.link, () async => dir);
    await sharing.enable(includeResults:false, current:current);
    d.row = {...original, 'seq':2, 'at':1860, 'time':1870, 'savedAt':saved+60000,
      'eventSavedAt':saved+50000, 'origin':'manual', 'occurredAt':saved+20000,
      'revision':'d1234567-1234-1234-1234-123456789abc'};
    final now = DateTime.fromMillisecondsSinceEpoch(saved+90000);
    final candidate = (await sharing.offer(now))!;
    expect(candidate.prompt, contains('用户手动推进'));
    d.row = {...d.row,'origin':'auto'};
    expect(await sharing.current(candidate, now:now),isFalse);
    expect(d.factReads,isEmpty);
  });
}
