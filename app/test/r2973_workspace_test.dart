import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_planner.dart';
import 'package:ai_companion_localfirst/core/agent/commission_workspace.dart';
import 'package:ai_companion_localfirst/core/agent/on_demand_agent_entry.dart';
import 'package:ai_companion_localfirst/core/agent/ordinary_read_route.dart';
import 'package:ai_companion_localfirst/core/agent/semantic_tool_route.dart';
import 'package:ai_companion_localfirst/core/agent/work_history_lookup.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getTemporaryPath() async => root;
}

const _name = '报告-星空.md';
const _read = '请读工作区的${_name}原文';
const _tail = '第4501个字符开始的正文';
final _head = List.filled(4500, '甲').join();

Map<String, dynamic> _payload(AgentToolResult result) {
  expect(result.succeeded, isTrue, reason: result.displayText);
  final data = result.promptData;
  return jsonDecode(data.substring(data.indexOf('{'))) as Map<String, dynamic>;
}

void _expectRefused(AgentToolResult result) {
  expect(result.succeeded, isFalse, reason: result.displayText);
  expect(result.promptData, isNot(contains(_tail)));
  expect(result.promptData, isNot(contains('甲甲甲')));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late AppDatabase db;
  late File report;
  late DateTime start;

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('r2973-workspace-');
    addTearDown(() async {
      await root.delete(recursive: true);
    });
    final oldPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.path);
    addTearDown(() {
      PathProviderPlatform.instance = oldPaths;
    });
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final workspace = await CommissionWorkspace.open();
    report = File('${workspace.directory!.path}/$_name');
    await report.writeAsString('$_head$_tail');
    start = DateTime.now().subtract(const Duration(minutes: 1));
  });

  ChatMessage message(int n, String text, {bool assistant = false}) =>
      ChatMessage(
        id: 'fixture-$n',
        role: assistant ? 'assistant' : 'user',
        content: text,
        createdAt: start.add(Duration(seconds: n)),
      );

  Future<AgentToolResult> ask(int n, String text,
      {Map<String, String> args = const {}}) async {
    final turn = message(n, text);
    await db.insertMessage(turn);
    return WorkHistoryLookup.run(db, text, turn.id, args);
  }

  void checkFirst(AgentToolResult result) {
    final data = _payload(result);
    expect(data['file'], _name);
    expect(data['offset'], 0);
    expect(data['next_offset'], 4500);
    expect(data['text'], _head);
  }

  Future<void> firstTurn() async {
    checkFirst(await ask(0, _read));
    await db.insertMessage(message(1, '已读到前一部分。', assistant: true));
  }

  test('R29.7.13 内容问题不移除指定文件，初判和补查都不能换目标', () async {
    const name = '报告-春季.md';
    const read = '请读工作区的${name}第二段';
    const hint = SemanticToolRoute(available: true);
    const retry = OnDemandAgentEntry(_read, {'workspace'});
    const wrong = {'name': _name, 'query': _read};
    await File('${report.parent.path}/$name').writeAsString('第一段不应返回\n\n春季功能标记\n\n第三段不应返回');
    void checkMenus(String raw, bool available) {
      for (final menu in [
        AgentToolPlanner.nativeToolDefinitionsFor(raw, deepThinking: true,
            semanticToolIds: const {'workspace.lookup'}, semanticReadAuthoritative: true),
        retry.definitions(retry.toolIds(), latestUserText: raw),
      ]) {
        expect(menu.any((d) => (d['function'] as Map)['name'] == 'workspace_lookup'),
            available, reason: raw);
      }
    }
    var i = 0;
    for (final raw in ['$read，看看提到了哪些功能', '$read，看看提到了哪些变化',
        '把工作区的${name}第二段念给我，看看提到了哪些功能']) {
      checkMenus(raw, true);
      final route = OrdinaryReadRoute.resolve(raw, hint)!;
      expect(route.kind, 'workspace');
      expect(AgentToolPlanner.routeForTurn(raw, route)!.calls.single.toolId, WorkHistoryLookup.tool);
      final data = _payload(await ask(i++, raw, args: wrong));
      expect(data['file'], name);
      expect(data['paragraph'], 2);
      expect(data['text'], '春季功能标记');
    }
    for (final raw in [
      '工作区有读取${name}第二段，自动总结内容的功能吗？',
      '我看到有人读工作区的${name}第二段，怎么关掉这项功能？',
      '工作区有读报告的功能吗？', '工作区有读${name}第二段的功能吗？',
      '读工作区的${name}第二段的功能上线了吗？', '请看看工作区有读${name}第二段的功能吗？',
      '「$read，看看提到了哪些功能」', '如果$read，看看提到了哪些功能',
      '$read，看看提到了哪些功能，别读$name', '不用工具，$read，看看提到了哪些功能',
    ]) {
      checkMenus(raw, false);
      expect(WorkHistoryLookup.explicit(raw), isFalse, reason: raw);
      _expectRefused(await ask(i++, raw, args: wrong));
    }
    final limited = _payload(await ask(i, '$read，看看提到了哪些功能，只确认文件名，不要读正文', args: wrong));
    expect(limited['matching_files'], [name]);
    expect(limited['text'], isNull);
  });

  test('R29.7.7 文件名中的功能、清单和时间不改变读取意图', () async {
    const hint = SemanticToolRoute(available: true);
    const name = '报告-功能清单.md';
    await File('${report.parent.path}/$name').writeAsString('文件正文');
    const read = '读工作区的$name';
    expect(OrdinaryReadRoute.resolve(read, hint)?.kind, 'workspace');
    expect(_payload(await ask(0, read))['text'], '文件正文');
    expect(_payload(await ask(1, '只读工作区的「$name」'))['text'], '文件正文');
    final names = _payload(await ask(2, '工作区只确认文件名，$name，不要读正文'));
    expect(names['matching_files'], [name]);
    expect(names['text'], isNull);
    const other = '报告-昨天读取原文.md';
    await File('${report.parent.path}/$other').writeAsString('另一份正文');
    final found = _payload(await ask(3, '工作区的${other}还在吗？'));
    expect(found['file'], other);
    expect(found['text'], isNull);
    expect(_payload(await ask(4, '读工作区的$other'))['text'], '另一份正文');
  });

  test('R29.7.7 点名念第二段时只读指定文件与段落，拒绝工具换目标', () async {
    const name = '报告-例子.md';
    await File('${report.parent.path}/$name').writeAsString('第一段正文\n\n第二段正文');
    const read = '把工作区的$name 第二段念给我听';
    expect(WorkHistoryLookup.explicit(read), isTrue);
    final data = _payload(await ask(0, read, args: const {'name': _name, 'query': _read}));
    expect(data['file'], name);
    expect(data['paragraph'], 2);
    expect(data['text'], '第二段正文');
    _expectRefused(await ask(1, '把工作区的$name 第三段念给我听'));
    _expectRefused(await ask(2, read, args: const {'offset': '1'}));
    final full = _payload(await ask(3, '把工作区的${name}念给我听'));
    expect(full['text'], '第一段正文\n\n第二段正文');
    final part = _payload(await ask(4, '请查看工作区的$name 第二段'));
    expect(part['text'], '第二段正文');
    expect(part['paragraph'], 2);
  });

  test('R29.7.7 文件名不能取消外层否定、引述或假设', () async {
    const name = '报告-功能清单.md';
    await File('${report.parent.path}/$name').writeAsString('不能出现的正文');
    var n = 0;
    for (final raw in [
      '假如要读工作区的$name', '工作区有读${name}的功能吗', '别读工作区的$name',
      '不要给我念工作区的$name 第二段', '不要念工作区的$name 第二段', '别把工作区的$name 第二段念给我听',
      '先不读工作区的$name', '不用工具，读工作区的$name',
      '「请念工作区的$name」', '「请读工作区的$name」', '把工作区的$name 第二段念给我听，算了',
    ]) {
      expect(WorkHistoryLookup.explicit(raw), isFalse, reason: raw);
      _expectRefused(await ask(n++, raw, args: const {'name': name}));
    }
  });

  for (final next in ['接着读', '继续读', '继续读$_name', '继续读工作区的报告']) {
    test('R29.7.3 已完成的上一轮可凭真实游标续读 · $next', () async {
      await firstTurn();
      final data = _payload(await ask(2, next));
      expect(data['file'], _name);
      expect(data['offset'], 4500);
      expect(data['text'], _tail);
      expect(data['next_offset'], isNull);
    });
  }

  test('R29.7.3 同目录有另一份报告，续读指定段落不能由模型换文件', () async {
    await report.writeAsString('$_head$_tail\n\n第二段正文');
    await File('${report.parent.path}/报告-其他.md').writeAsString('别的文件\n\n错误正文');
    await firstTurn();
    final data = _payload(await ask(2, '继续读工作区报告的第二段',
        args: const {'query':'报告-其他.md','name':'报告-其他.md'}));
    expect(data['file'], _name);
    expect(data['text'], '第二段正文');
  });

  test('R29.7.3 把字句仅从相邻已读文件定位段落', () async {
    await report.writeAsString('$_head$_tail\n\n第二段正文');
    await firstTurn();
    final turn = message(2, '把第二段读给我');
    await db.insertMessage(turn);
    expect(await WorkHistoryLookup.canFollowUp(db,turn.content,turn.id),isTrue);
    final data = _payload(await WorkHistoryLookup.run(db,turn.content,turn.id,const {}));
    expect(data['file'], _name);
    expect(data['text'], '第二段正文');
  });

  for (final text in ['不要继续读', '查一下昨天 QQ 群聊天的原文', '读一下这个视频的原文', '看看微信里的原文']) {
    test('R29.7.3 拒绝用上轮文件或模型参数替代本轮授权 · $text', () async {
      await firstTurn();
      _expectRefused(await ask(2, text, args: const {
        'query': _read,
        'name': _name,
        'offset': '4500',
      }));
    });
  }

  test('R29.7.3 已换话题不能跨过中间的完整对话续读', () async {
    await firstTurn();
    await db.insertMessage(message(2, '晚饭吃什么？'));
    await db.insertMessage(message(3, '吃面吧。', assistant: true));
    _expectRefused(await ask(4, '继续读'));
  });

  test('R29.7.3 名称命中没有正文游标，继续读不能从头打开正文', () async {
    final names = _payload(await ask(0, '工作区只确认文件名，$_name'));
    expect(names['matching_files'], [_name]);
    expect(names['text'], isNull);
    await db.insertMessage(message(1, '文件名已核实。', assistant: true));
    _expectRefused(await ask(2, '继续读'));
  });

  test('R29.7.3 模型不能改写上一段返回的偏移量', () async {
    await firstTurn();
    _expectRefused(await ask(2, '继续读', args: const {'offset': '4499'}));
  });

  test('R29.7.3 同名且长度相同的改版文件不能沿用旧游标', () async {
    await firstTurn();
    await report.writeAsString('乙${_head.substring(1)}$_tail');
    _expectRefused(await ask(2, '接着读'));
  });

  test('R29.7.3 产出游标后撤销生成，残留游标不能成为下一轮授权', () async {
    final owner = message(0, _read);
    final job = await db.createGenerationTurn(
      user: owner,
      assistantMessageId: 'interrupted-reply',
      model: 'fixture',
      reasoningEffort: 'high',
    );
    checkFirst(await WorkHistoryLookup.run(db, _read, owner.id, const {}));
    expect(await db.cancelGenerationJobByUser(job.id), isTrue);
    expect(await db.messageById(owner.id), isNull);
    _expectRefused(await ask(2, '继续读'));
  });
}
