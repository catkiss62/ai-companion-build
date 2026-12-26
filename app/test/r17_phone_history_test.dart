import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_planner.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_runner.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/grounding/operational_claim_grounding_guard.dart';
import 'package:ai_companion_localfirst/core/phone/phone_history_request.dart';
import 'package:ai_companion_localfirst/core/phone/phone_history_store.dart';
import 'package:ai_companion_localfirst/core/phone/simulated_phone_policy.dart';
import 'package:ai_companion_localfirst/core/phone/simulated_phone_reader.dart';
import 'package:ai_companion_localfirst/core/phone/simulated_phone_repository.dart';
import 'package:ai_companion_localfirst/core/platform/android_bridge.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    await db.setSetting(SimulatedPhoneRepository.enabledKey, '1');
  });
  tearDown(() => db.closeForTesting());

  Map<String, Object?> entry(String id, String day, {String kind = 'note'}) =>
      SimulatedPhoneEntry(id: id, kind: kind, title: '旧题$id', body: '白鹭$id',
        localDay: day, createdAt: DateTime(2026, 12, 22, 1), provenance: 'self_written').toJson();

  test('relative days follow local calendar, including rollover and quoted names', () {
    String? day(String text) => PhoneHistoryRequest.parse(text, now: DateTime(2026, 1, 1, 0, 3))?.day;
    expect(day('看看你昨天写的随笔'), '2025-12-31');
    expect(day('昨天的随笔写了什么？'), '2025-12-31');
    expect(day('你的前天日记里写了什么？'), '2025-12-30');
    expect(day('看看你12月20号的随笔'), '2025-12-20');
    expect(day('念一下你写的「昨天」这篇随笔'), '');
    expect(day('别查看你昨天的随笔'), isNull);
    expect(day('昨天我写的随笔怎么样？'), isNull);
  });

  test('tool gets archived note by its own day, not by its later creation time', () async {
    final old = entry('old', '2026-12-20');
    final recent = entry('recent', '2026-12-21');
    await db.setSettingsAtomically({
      ...PhoneHistoryStore.values(old),
      ...PhoneHistoryStore.values(recent),
      'simulated_phone_notes_json': jsonEncode([recent]),
    });
    final before = await db.getSetting(PhoneHistoryStore.migrationKey);
    const question = '看看你2026年12月20号的随笔';
    final plan = AgentToolPlanner.routeLocally(question)!;
    expect(plan.calls.single.arguments['day'], '2026-12-20');
    final answer = (await AgentToolRunner(db: db, android: AndroidBridge.instance).runPlan(
        plan, latestUserText: question, eventScopeId: 'r17-note')).single;
    expect(answer.status, AgentToolStatus.succeeded);
    expect(answer.promptData, contains('白鹭old'));
    expect(answer.promptData, isNot(contains('白鹭recent')));
    expect(answer.promptData, contains('2026-12-20'));
    final reader = SimulatedPhoneReader(db);
    final found = await reader.search('白鹭', section: 'note');
    expect(found.map((e) => e.handle), unorderedEquals(['phone:note:old', 'phone:note:recent']));
    expect((await reader.read(handle: 'phone:note:old'))?.body, '白鹭old');
    expect(await reader.read(handle: 'phone:note:old', day: '2026-12-21'), isNull);
    expect(await reader.read(section: 'note', day: '2026-12-19'), isNull);
    expect(await reader.read(section: 'note', day: '2026-02-31'), isNull);
    expect(await db.getSetting(PhoneHistoryStore.migrationKey), before);
    expect(await db.getSetting('simulated_phone_notes_json'), jsonEncode([recent]));
    await db.setSetting(SimulatedPhoneRepository.enabledKey, '0');
    expect(await reader.search('白鹭', section: 'note'), isEmpty);
    expect(await reader.read(handle: 'phone:note:old'), isNull);
  });

  test('same-day diary and note keep separate handles and exact owner checks', () async {
    const day = '2026-11-29';
    final diary = entry('day:1', day, kind: 'diary');
    final note = entry('day:1', day);
    await db.setSettingsAtomically({
      ...PhoneHistoryStore.values(diary), ...PhoneHistoryStore.values(note),
    });
    final reader = SimulatedPhoneReader(db);
    final matches = await reader.search('', activity: 'writing', day: day);
    expect(matches.map((e) => e.section), unorderedEquals(['note', 'diary']));
    expect((await reader.read(handle: 'phone:diary:day:1'))?.section, 'diary');
    await db.setSetting(PhoneHistoryStore.ownerKey('note', 'bad'),
        PhoneHistoryStore.values(diary).keys.first);
    expect(await reader.read(handle: 'phone:note:bad'), isNull);
  });

  test('local phone search without an album hit supplies no visual evidence', () async {
    const question = '你保存了哪些图？';
    final plan = AgentToolPlanner.routeLocally(question)!;
    final results = await AgentToolRunner(db: db, android: AndroidBridge.instance).runPlan(
        plan, latestUserText: question, eventScopeId: 'r17-album');
    expect(results.single.toolId, 'phone.search');
    expect(results.single.status, AgentToolStatus.noResult);
    expect(OperationalClaimGroundingGuard.evaluate(text: '我看过相册里那张图了。',
        currentToolResults: results).allowed, isFalse);
  });

  test('tarot questions select the right existing card and never redraw', () async {
    final cards = jsonEncode([
      for (final subject in ['user', 'self'])
        {...entry(subject, '2026-12-21', kind: 'tarot'), 'state': subject},
    ]);
    await db.setSetting('simulated_phone_tarot_json', cards);
    final reader = SimulatedPhoneReader(db);
    for (final text in ['你的塔罗牌是什么？', '你自己抽到了哪张牌？', '看看你自己的牌']) {
      final call = AgentToolPlanner.routeLocally(text)!.calls.single;
      expect(call.arguments['subject'], 'self', reason: text);
      expect((await reader.read(section: 'tarot', subject: call.arguments['subject']!))?.body, '白鹭self');
    }
    expect(PhoneHistoryRequest.parse('你今天给我抽了哪张塔罗牌？')?.subject, 'user');
    expect(PhoneHistoryRequest.parse('我的牌和你的牌是哪两张塔罗？')?.subject, 'all');
    expect(await reader.read(section: 'tarot', day: '2026-12-20'), isNull);
    expect(await db.getSetting('simulated_phone_tarot_json'), cards);
  });

  test('independent orientations are stable and cover all four pairings', () {
    final pairs = <(bool, bool)>{};
    for (var i = 0; i < 90; i++) {
      final day = SimulatedPhonePolicy.localDay(DateTime(2026, 1, i + 1));
      final self = SimulatedPhonePolicy.tarotReversed(day, forUser: false);
      final user = SimulatedPhonePolicy.tarotReversed(day, forUser: true);
      expect(SimulatedPhonePolicy.tarotReversed(day, forUser: false), self);
      pairs.add((self, user));
    }
    expect(pairs, hasLength(4));
  });
}
