import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_planner.dart';
import 'package:ai_companion_localfirst/core/agent/commission_workspace.dart';
import 'package:ai_companion_localfirst/core/agent/on_demand_agent_entry.dart';
import 'package:ai_companion_localfirst/core/agent/ordinary_read_route.dart';
import 'package:ai_companion_localfirst/core/agent/semantic_tool_route.dart';
import 'package:ai_companion_localfirst/core/agent/valley_parallel_read.dart';
import 'package:ai_companion_localfirst/core/agent/work_history_lookup.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/valley/valley_view_query.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _trip = '报告-春游.md';
const _other = '报告-其他.md';
const _wrong = {'query': '读$_other', 'name': _other};
const _feedback = '如果有错再告诉我';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late CommissionWorkspace workspace;
  late List<String> opened;
  setUp(() async {
    final root = await Directory.systemTemp.createTemp('r302-workspace');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    messenger.setMockMethodCallHandler(paths, (_) async => root.path);
    addTearDown(() async {
      messenger.setMockMethodCallHandler(paths, null);
      await root.delete(recursive: true);
    });
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    workspace = await CommissionWorkspace.open();
    await workspace.write(_trip, '春游标记一\n\n春游标记二');
    await workspace.write(_other, '其他标记');
    opened = [];
  });

  Future<AgentToolResult> ask(String raw, {String? part, String id = ''}) {
    opened.clear();
    return IOOverrides.runZoned(
      () => WorkHistoryLookup.run(db, raw, id, _wrong, ownerClause: part),
      createFile: (path) {
        if (path.endsWith('.md') || path.endsWith('.json')) opened.add(path.split('/').last);
        return Zone.root.run(() => File(path));
      },
    );
  }

  void menus(String raw, bool available, {bool continuing = false}) {
    const retry = OnDemandAgentEntry('读$_other', {'workspace'});
    for (final menu in [
      AgentToolPlanner.nativeToolDefinitionsFor(
        raw,
        deepThinking: true,
        workspaceContinuation: continuing,
        semanticToolIds: const {'workspace.lookup'},
        semanticReadAuthoritative: true,
      ),
      retry.definitions(retry.toolIds(), latestUserText: raw, workspaceContinuation: continuing),
    ]) {
      expect(menu.any((d) => (d['function'] as Map)['name'] == 'workspace_lookup'), available, reason: raw);
    }
  }

  test('B1 条件只约束读后反馈，礼貌询问也保留真实请求和段号', () async {
    for (final raw in [
      '请读$_trip，$_feedback',
      '如果方便，请读$_trip',
      '我同意了，请读$_trip',
      '请读$_trip，等我确认后再告诉我',
      '如果你方便的话，帮我读工作区的$_trip，若有问题，请告诉我',
      '请读$_trip 如果有错再告诉我',
      '先别读$_other，请读$_trip，$_feedback',
      '请读$_trip，$_feedback，别读$_other',
    ]) {
      menus(raw, true);
      for (final hint in [
        const SemanticToolRoute(available: false),
        const SemanticToolRoute(available: true),
      ]) {
        final route = OrdinaryReadRoute.resolve(raw, hint);
        expect(route?.kind, 'workspace', reason: raw);
        expect(AgentToolPlanner.routeForTurn(raw, route!)?.calls.single.toolId, WorkHistoryLookup.tool);
      }
      final result = await ask(raw);
      expect(result.promptData, contains('春游标记二'), reason: raw);
      expect(opened, [_trip], reason: raw);
    }
    final part = await ask('如果方便，请读“$_trip”第二段，如果看到错别字就指出来');
    expect(part.promptData, contains('春游标记二'));
    expect(part.promptData, isNot(contains('春游标记一')));
    expect(opened, [_trip]);
  });

  test('B1 工作区的另一个目标被排除时保留当前文件', () async {
    for (final raw in ['请读$_trip，$_feedback，$_other 先别读', '如果方便，请读$_trip，先别读$_other']) {
      menus(raw, true);
      final result = await ask(raw);
      expect(result.promptData, contains('春游标记二'), reason: raw);
      expect(opened, [_trip]);
    }
  });

  test('B1 委托用标题而非精确文件名时，工具也不能切换目标', () async {
    const raw = '如果方便，请读工作区的春游报告';
    final result = await ask(raw);
    expect(result.promptData, contains('春游标记二'));
    expect(opened, [_trip]);
  });

  test('B1 未满足的条件、撤回、引述均不能因补查或换参数打开文件', () async {
    for (final raw in [
      '如果我明天同意，再读$_trip',
      '如果我同意，再读$_trip，$_feedback',
      '等我同意了再读$_trip',
      '我同意后才可以读$_trip',
      '请读$_trip，等我确认',
      '请等我确认后，再读$_trip',
      '明天再读$_trip',
      '要是我没反对，再读$_trip',
      '如果读$_trip，你会告诉我吗',
      '请读$_trip，如果明天我同意再读',
      '如果方便，别读$_trip',
      '如果方便，请读$_trip，算了吧',
      '请读$_trip，$_feedback，不要读$_trip',
      '请读$_trip，$_feedback，先别读了',
      '不要用工具，请读$_trip，$_feedback',
      '只是举例，如果方便，请读$_trip',
      '她说「请读$_trip，$_feedback」',
      '她说，如果方便，请读$_trip',
      '请读$_trip，如果我说别读就告诉我',
    ]) {
      menus(raw, false);
      expect((await ask(raw)).succeeded, isFalse, reason: raw);
      expect(opened, isEmpty, reason: raw);
    }
  });

  test('B1 仅核对名称时不得顺带打开文件或引用其他任务正文', () async {
    for (final raw in [
      '请读$_trip，$_feedback，算了，只确认文件名',
      '如果方便，只查工作区的$_trip 是否还在',
      '如果方便，看看$_trip 还在吗',
      '请读$_trip，$_feedback，别读正文',
    ]) {
      final result = await ask(raw);
      expect(result.promptData, contains(_trip), reason: raw);
      expect(result.promptData, isNot(contains('标记')), reason: raw);
      expect(opened, isEmpty, reason: raw);
    }
  });

  test('B1 另一分句不能升级独立工作区查询，原文禁令仍有效', () async {
    const clause = '请读$_trip';
    const mixed = '看看山谷3D，$clause，$_feedback';
    for (final raw in [mixed, '看看山谷3D，如果方便，$clause']) {
      final owner = ChatMessage(id: 'u', role: 'user', content: raw, createdAt: DateTime.now());
      final view = ValleyViewQuery.forTurn(owner, const []);
      expect(view?.views, {'scene'}, reason: raw);
      expect(view!.focus, isNot(contains('春游')));
      final task = ValleyParallelRead.forTurn(raw, hasView: true).single;
      expect(task.tool, WorkHistoryLookup.tool);
      expect(task.text, clause);
      expect((await ask(raw, part: task.text)).promptData, contains('春游标记二'));
      expect(opened, [_trip]);
    }
    for (final raw in ['$mixed，别读$_trip', '$mixed，别读正文', '看看山谷3D，如果我明天同意，$clause']) {
      expect((await ask(raw, part: clause)).promptData, isNot(contains('标记')), reason: raw);
      expect(opened, isEmpty, reason: raw);
    }
  });

  test('B1 相邻续读可以附加反馈条件，不能跳过用户许可或核验游标', () async {
    final start = DateTime.now().subtract(const Duration(minutes: 1));
    Future<void> add(int i, String text, {bool reply = false}) => db.insertMessage(
      ChatMessage(
        id: 'r302-$i',
        role: reply ? 'assistant' : 'user',
        content: text,
        createdAt: start.add(Duration(seconds: i)),
      ),
    );
    await workspace.write(_trip, '${'甲' * 4500}尾段证据');
    const first = '如果方便，请读$_trip';
    await add(0, first);
    final result = await ask(first, id: 'r302-0');
    expect(result.promptData, contains('next_offset'));
    await add(1, '接上了吗', reply: true);
    const next = '继续读，$_feedback';
    await add(2, next);
    final canContinue = await WorkHistoryLookup.canFollowUp(db, next, 'r302-2');
    expect(canContinue, isTrue);
    menus(next, true, continuing: canContinue);
    menus('如果我同意再继续读', false, continuing: true);
    final more = await ask(next, id: 'r302-2');
    final body = jsonDecode(more.promptData.substring(more.promptData.indexOf('{'))) as Map;
    expect(body['text'], '尾段证据');
    expect(opened, [_trip]);
  });
}
