import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/dsh_owner.dart';
import 'package:ai_companion_localfirst/core/agent/island_private_agent.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:flutter_test/flutter_test.dart';

class _RecordService implements IslandService {
  bool enabled = true;
  bool currentOwner = true;
  bool revokeOnRead = false;
  int reads = 0;
  int profiles = 0;
  final unexpected = <Symbol>[];

  @override
  Future<Map<String, dynamic>?> current() async {
    profiles++;
    return {'enabled': enabled, 'binding': 'test-owner', 'epoch': 2};
  }

  @override
  Future<IslandGameRecord> recentGameRecord(String nonce) async {
    reads++;
    expect(nonce, 'test-owner');
    if (revokeOnRead) currentOwner = false;
    return const IslandGameRecord('例赛排名第二 https://example.org/hidden go_internal');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    unexpected.add(invocation.memberName);
    throw StateError('unexpected service call');
  }
}

class _RecordAgent extends IslandPrivateAgent {
  _RecordAgent(this.source, {String text = '比较鱼缸岛和游戏厅的战绩',
    String id = 'turn', bool writable = false, bool stopped = false})
      : super(service: source, user: text, owner: DshOwner.parse(text),
            recent: const [], messageId: id, messageAt: DateTime(2026, 12, 29),
            cancelled: () async => stopped, allowWrites: writable);

  final _RecordService source;

  @override
  Future<bool> get bindingCurrent async => source.currentOwner;
}

Future<List<AgentToolResult>> _invoke(AgentToolPlan plan,
    Future<AgentToolResult> Function(AgentToolCall) execute) async {
  final call = plan.calls.single;
  expect(call.toolId, 'fishbowl.dsh.app_island_record');
  expect(call.arguments, {'json': '{}'});
  return [await execute(call)];
}

void main() {
  test('R29.6 private comparison reads a single sanitized record', () async {
    final service = _RecordService();
    final session = _RecordAgent(service);
    final reply = await session.readGameRecord(execute: (plan, run) async {
      const forged = AgentToolCall(toolId: 'fishbowl.dsh.fishbowl_isle_act',
          arguments: {'json': '{}'}, reasonTag: 'explicit_request');
      expect((await run(forged)).status, AgentToolStatus.blocked);
      final result = await _invoke(plan, run);
      expect(result.single.status, AgentToolStatus.succeeded);
      expect(result.single.promptData, isNot(contains('example.org')));
      expect((await run(plan.calls.single)).status, AgentToolStatus.blocked);
      return result;
    });
    expect(reply, contains('例赛排名第二'));
    expect(reply, isNot(contains('go_internal')));
    expect(await session.readGameRecord(execute: _invoke), isNull);
    expect(service.reads, 1);
    expect(service.unexpected, isEmpty);
  });

  test('R29.6 no authority, no game record', () async {
    final service = _RecordService();
    for (final session in [
      _RecordAgent(service, writable: true),
      _RecordAgent(service, stopped: true),
      _RecordAgent(service, id: ''),
      _RecordAgent(service, text: '不要调用工具'),
      _RecordAgent(service, text: '别查鱼缸岛，看看山谷钓出了什么？'),
      _RecordAgent(service, text: '游戏厅刚才钓出了什么？'),
      _RecordAgent(service, text: '「帮我查一下鱼缸岛战绩」'),
    ]) {
      expect(await session.readGameRecord(execute: _invoke), isNull);
    }
    expect(service.profiles, 0);
    service.enabled = false;
    expect(await _RecordAgent(service).readGameRecord(execute: _invoke),
        contains('未核实'));
    expect(service.reads, 0);
    expect(service.unexpected, isEmpty);
  });

  test('R29.6 ownership change while reading discards result', () async {
    final service = _RecordService()..revokeOnRead = true;
    final answer = await _RecordAgent(service).readGameRecord(execute: _invoke);
    expect(answer, isNull);
    expect(service.reads, 1);
    expect(service.unexpected, isEmpty);
  });
}
