import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_planner.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_runner.dart';
import 'package:ai_companion_localfirst/core/agent/semantic_tool_route.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/phone/phone_history_request.dart';
import 'package:ai_companion_localfirst/core/phone/phone_history_store.dart';
import 'package:ai_companion_localfirst/core/phone/simulated_phone_reader.dart';
import 'package:ai_companion_localfirst/core/phone/simulated_phone_repository.dart';
import 'package:ai_companion_localfirst/core/platform/android_bridge.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _note = 'simulated_phone_notes_json';
const _diary = 'simulated_phone_diary_json';
const _secret = '禁止资料日记T30';
const _permitted = '同轮可读便签T31';
const _question = '不看日记，读一下便签';

Map<String, Object?> _entry(String kind, String body) => SimulatedPhoneEntry(
  id: 'same',
  kind: kind,
  title: '条目',
  body: body,
  localDay: '2026-12-19',
  createdAt: DateTime(2026, 12, 19),
  provenance: 'self_written',
).toJson();

/// Fails at the first unrelated column read, including unread counters.
class _Probe implements AppDatabase {
  String enabled = '1';
  String version = '1';
  bool switchAfterNote = false;
  final keys = <String>[];
  final archive = _Archive();
  @override
  Future<Database> get database async => archive;
  @override
  Future<String?> getSetting(String key) async {
    keys.add(key);
    switch (key) {
      case SimulatedPhoneRepository.enabledKey:
        return enabled;
      case 'simulated_phone_switch_changed_at':
        return version;
      case _note:
        if (switchAfterNote) version = '2';
        return jsonEncode([_entry('note', _permitted)]);
      default:
        throw StateError('unexpected read: $key');
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unexpected database access: ${invocation.memberName}');
}

class _Archive implements Database {
  final ranges = <String>[];
  final filters = <String>[];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #query || invocation.positionalArguments.first != 'settings') {
      throw StateError('unexpected archive access: ${invocation.memberName}');
    }
    final args = invocation.namedArguments[#whereArgs] as List;
    filters.add(invocation.namedArguments[#where] as String);
    ranges.add(args.first as String);
    return Future<List<Map<String, Object?>>>.value([]);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test('A3 a failed classifier cannot turn refusals or discussion into reads', () {
    for (final input in [
      '这次不要查你的日记，只解释什么是日记',
      '我想知道你怎么看日记这件事',
      '只解释什么是日记',
      '不要查看你的购物车',
      '日记先别翻了，介绍一下日记的含义',
      '请不要打开你的模拟手机',
      '解释一下模拟手机日记入口在哪',
      '你知道怎么打开日记吗？',
      '看看你的模拟手机有哪些栏目',
      '看看你的日记，算了吧',
      '不用查「日记」，只聊聊这个话题',
      '先读你的日记，还是先别读了',
      '读一下你的日记，算了先别看了',
      '只看模拟手机的栏目列表',
      '看看模拟手机的入口',
      '我想知道你是怎么写日记的',
      '你觉得写日记怎么样',
      '我想知道你写日记的习惯',
      '不要用模拟手机，给我读一下日记',
      '请打开日记，如果明天我同意的话',
      '等我同意后再读日记',
      '如果我明天同意，那就读你的日记',
      '我想知道怎么查相册',
      '相册里有几张图，别看照片',
      '看看你的相册，算了',
      '请查相册，先不查了',
      '想看看怎么打开相册',
    ]) {
      expect(PhoneHistoryRequest.parse(input), isNull, reason: input);
      final scope = PhoneReadScope.parse(input);
      expect(scope.sections, isEmpty, reason: input);
      if (input.contains('相册')) expect(scope.blocks('album.search'), isTrue, reason: input);
      final plan = AgentToolPlanner.routeForTurn(input, const SemanticToolRoute());
      expect(
        plan?.calls.where((c) => c.toolId.startsWith('phone.') || c.toolId.startsWith('album.')) ?? [],
        isEmpty,
        reason: input,
      );
    }
  });

  test('A3 an explicit note request remains reachable without diary permission', () {
    for (final input in [
      _question,
      '读一下便签，别把日记翻出来',
      '不要把日记打开，读你的便签',
      '查看你的随笔，别查日记',
      '不看日记，读随笔',
      '这次别看日记，帮我念一下你昨天的便签',
    ]) {
      final plan = AgentToolPlanner.routeForTurn(input, const SemanticToolRoute());
      expect(plan?.calls.single.toolId, 'phone.read', reason: input);
      expect(plan?.calls.single.arguments['section'], 'note');
    }
  });

  test('A3 unread and navigation requests cannot unlock records or other tools', () {
    for (final input in ['你日记有未读吗', '看看你的便签未读几条', '看你的便签，只看未读数']) {
      final scope = PhoneReadScope.parse(input);
      expect(scope.countsOnly.single, input.contains('日记') ? 'diary' : 'note');
      expect(PhoneHistoryRequest.parse(input)?.detailed, isFalse);
    }
    expect(PhoneReadScope.parse('只准看模拟手机里面的便签').blocks('album.inspect'), isTrue);
    expect(PhoneReadScope.parse('能不能看看你的日记').sections, {'diary'});
    expect(PhoneReadScope.parse('等我允许再查日记，先读便签').sections, {'note'});
  });

  test('A3 note listings never load a full snapshot or count diary badges', () async {
    final db = _Probe();
    final result = await SimulatedPhoneReader(db).search('', section: 'note');
    expect(result.single.body, _permitted);
    expect(db.keys.where((k) => k == _note), hasLength(1));
  });

  test('A3 title-only archive lookup does not search hidden JSON bodies', () async {
    final db = _Probe();
    final reader = SimulatedPhoneReader(db);
    final scope = PhoneReadScope.parse('只看便签目录');
    expect(await reader.search(_permitted, scope: scope), isEmpty);
    expect(db.archive.filters.single, isNot(contains('lower(value)')));
    final titles = await reader.search('条目', scope: scope);
    expect(titles.single.body, isEmpty);
    expect(titles.single.title, '条目');
  });

  test('A3 archive range and exact handle query only the permitted source', () async {
    final db = _Probe();
    final reader = SimulatedPhoneReader(db);
    final scope = PhoneReadScope.parse(_question);
    expect(await reader.read(handle: 'phone:diary:same', scope: scope), isNull);
    expect(db.keys, isEmpty);
    expect(db.archive.ranges, isEmpty);
    final matches = await reader.search('', scope: scope, activity: 'writing', day: '2026-12-19');
    expect(matches.single.body, _permitted);
    expect((await reader.read(scope: scope, handle: 'phone:note:same'))?.body, _permitted);
    expect(db.archive.ranges, [
      '${PhoneHistoryStore.prefix}note:2026-12-19:',
      '${PhoneHistoryStore.prefix}note:',
    ]);
    db.switchAfterNote = true;
    expect(await reader.read(scope: scope, handle: 'phone:note:same'), isNull);
    expect(db.archive.ranges, hasLength(2));
  });

  test('A3 writing may still use notes after refusing the diary', () {
    const text = '不看日记，看看你昨天写了什么';
    expect(PhoneReadScope.parse(text).sections, {'note'});
    expect(PhoneHistoryRequest.parse(text)?.activity, 'writing');
  });

  test('A3 disabled, unrelated handles and switch changes cannot disclose entries', () async {
    final db = _Probe()..enabled = '0';
    final reader = SimulatedPhoneReader(db);
    expect(await reader.read(section: 'note'), isNull);
    expect(db.keys, isNot(contains(_note)));
    db.enabled = '1';
    expect(await reader.read(section: 'note', handle: 'phone:diary:same'), isNull);
    expect(db.keys, isNot(contains(_note)));
    db.switchAfterNote = true;
    expect(await reader.read(section: 'note'), isNull);
  });

  test('A3 only the named section can be reopened and an unavailable note stays empty', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    await db.setSetting(_diary, jsonEncode([_entry('diary', _secret)]));
    final reader = SimulatedPhoneReader(db);
    final limited = PhoneReadScope.parse('不看日记，读一下便签');
    expect(await reader.search('', scope: limited), isEmpty);
    expect(await reader.read(scope: limited), isNull);
    final restored = PhoneReadScope.parse('不看日记，改成读你的日记');
    expect((await reader.read(scope: restored))?.body, _secret);
    expect(restored.allows('note'), isFalse);
    expect(PhoneReadScope.parse('不查日记，日记是什么内容不重要').allows('diary'), isFalse);
  });

  test('A3 unread count has no item preview, even through a detail handle', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    await db.setSettingsAtomically({
      _diary: jsonEncode([_entry('diary', _secret)]),
      _note: jsonEncode([_entry('note', _permitted)]),
      'simulated_phone_notes_seen_at': '1',
      'simulated_phone_diary_seen_at': '1',
    });
    const text = '这次别看日记，看看你的便签有几条未读';
    final runner = AgentToolRunner(db: db, android: AndroidBridge.instance);
    for (final tool in ['phone.search', 'phone.read']) {
      final result = (await runner.runPlan(
        AgentToolPlan(
          calls: [
            AgentToolCall(
              toolId: tool,
              arguments: {if (tool == 'phone.read') 'handle': 'phone:note:same'},
              reasonTag: 'test',
            ),
          ],
        ),
        latestUserText: text,
        eventScopeId: 'r302-unread',
      )).single;
      expect(result.promptData, contains('note=1'));
      expect(await result.phoneCurrent!(null), isTrue);
      expect(result.promptData, isNot(contains(_permitted)));
      expect(result.promptData, isNot(contains(_secret)));
      expect(result.promptData, isNot(contains('diary=')));
    }
    expect(await db.getSetting('simulated_phone_notes_seen_at'), '1');
    expect(await db.getSetting('simulated_phone_diary_seen_at'), '1');
    expect(await SimulatedPhoneReader(db).read(scope: PhoneReadScope.parse(text)), isNull);
  });

  test('A3 forged arguments, archives and wildcard do not cross the owner scope', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final diary = _entry('diary', _secret);
    final note = _entry('note', _permitted);
    await db.setSettingsAtomically({
      SimulatedPhoneRepository.enabledKey: '1',
      _diary: jsonEncode([diary]),
      _note: jsonEncode([note]),
      ...PhoneHistoryStore.values(diary),
      ...PhoneHistoryStore.values(note),
    });
    final runner = AgentToolRunner(db: db, android: AndroidBridge.instance);
    Future<AgentToolResult> run(String owner, String tool, Map<String, String> args) async =>
        (await runner.runPlan(
          AgentToolPlan(
            calls: [AgentToolCall(toolId: tool, arguments: args, reasonTag: 'test')],
          ),
          latestUserText: owner,
          eventScopeId: 'r302-phone',
        )).single;
    for (final input in ['读你的日记，只看目录', '你的日记，只看标题', '只看日记目录，不要读正文', '只看看你日记的目录，别打开正文', '让我看看日记列表就好']) {
      expect(PhoneHistoryRequest.parse(input)?.detailed, isFalse, reason: input);
      final listing = await run(input, 'phone.search', {});
      expect(listing.promptData, contains('条目'));
      expect(listing.promptData, isNot(contains(_secret)));
      expect((await run(input, 'phone.read', {'handle': 'phone:diary:same'})).succeeded, isFalse);
      final reader = SimulatedPhoneReader(db);
      expect(await reader.search(_secret, scope: PhoneReadScope.parse(input)), isEmpty);
    }
    for (final args in [
      {'section': 'diary'},
      {'handle': 'phone:diary:same'},
      {'section': 'note', 'handle': 'phone:diary:same'},
      {'section': 'diary', 'day': '2026-12-19'},
      {'section': 'unknown'},
    ]) {
      final result = await run(_question, 'phone.read', args);
      expect(result.succeeded, isFalse, reason: '$args');
      expect(result.promptData, isNot(contains(_secret)));
    }
    for (final tool in ['phone.search', 'phone.read']) {
      final result = await run(_question, tool, {
        'section': 'all',
        'activity': 'writing',
        'day': '2026-12-19',
      });
      expect(result.promptData, contains(_permitted));
      expect(result.promptData, isNot(contains(_secret)));
      final refused = await run('这次不要查你的日记，只解释什么是日记', tool, {});
      expect(refused.succeeded, isFalse);
      expect(refused.promptData, isNot(contains(_secret)));
    }
    expect(
      (await run(_question, 'phone.read', {'handle': 'phone:note:same'})).promptData,
      contains(_permitted),
    );
    expect(
      (await run('读一下你的日记', 'phone.read', {'handle': 'phone:diary:same'})).promptData,
      contains(_secret),
    );
    expect(await db.getSetting('simulated_phone_notes_seen_at'), isNull);
    expect(await db.getSetting('simulated_phone_diary_seen_at'), isNull);
    expect(await db.getSetting(PhoneHistoryStore.migrationKey), isNull);
    for (final tool in ['phone.search', 'phone.read']) {
      final result = await run(_question, tool, {'section': 'note'});
      expect(await result.phoneCurrent!(null), isTrue);
      final sqlite = await db.database;
      expect(await sqlite.transaction((txn) => result.phoneCurrent!(txn)), isTrue);
      await SimulatedPhoneRepository(db).setEnabled(false);
      expect(await result.phoneCurrent!(null), isFalse);
      await SimulatedPhoneRepository(db).setEnabled(true);
      expect(await result.phoneCurrent!(null), isFalse);
      expect(await sqlite.transaction((txn) => result.phoneCurrent!(txn)), isFalse);
    }
  });
}
