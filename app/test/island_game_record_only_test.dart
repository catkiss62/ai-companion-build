import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/dsh_owner.dart';
import 'package:ai_companion_localfirst/core/agent/game_chat_route.dart';
import 'package:ai_companion_localfirst/core/agent/game_record_query.dart';
import 'package:ai_companion_localfirst/core/agent/semantic_tool_route.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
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
  test('R29.7.2 island 分类不能单独打开行动，保留明确出行和同话题行动', () {
    GameChatRoute route(String text, {List<String> recent = const []}) {
      final owner = DshOwner.parse(text);
      return GameChatRoute.resolve(
        hint: const SemanticToolRoute(kind:'island',available:true,multiStep:true),
        record: GameRecordQuery.parse(text), owner: owner, recent: recent,
        islandCandidate: owner.explicitTopic, photo: false, songOnly: false);
    }
    for (final text in ['今天还好吗','再查查','是查山谷的','不是鱼缸岛','别查鱼缸岛',
        '别查鱼缸岛钓到了什么','是查鱼缸岛的','查一下鱼缸岛最近游戏战绩',
        '鱼缸岛刚才钓到什么了？算了，不用查了','鱼缸岛钓到了什么？算了']) {
      final r = route(text);
      expect(r.island,isFalse,reason:text);
      expect(r.allowIslandWrites,isFalse,reason:text);
      expect(r.semantic.toolIds,isEmpty,reason:text);
    }
    expect(route('去鱼缸岛').allowIslandWrites,isTrue);
    expect(route('不用查了，去鱼缸岛书店').allowIslandWrites,isTrue);
    expect(route('去书店看看',recent:['用户：鱼缸岛近况如何']).allowIslandWrites,isTrue);
    expect(route('看看小手机').island,isTrue);
    expect(route('看看小手机').allowIslandWrites,isFalse);
  });
  test('R29.7.2 改查岛上记录只允许本轮固定只读工具', () async {
    const text = '是查鱼缸岛的';
    final retry = GameRecordQuery.forTurn(ChatMessage(id:'turn',role:'user',
        content:text,createdAt:DateTime(2026,12,29,1,2)), [
      ChatMessage(id:'prior',role:'user',content:'山谷钓到了什么？',
          createdAt:DateTime(2026,12,29,1)),
      ChatMessage(id:'answer',role:'assistant',content:'稍等。',createdAt:DateTime(2026,12,29,1,1))])!;
    final service = _RecordService();
    expect(await _RecordAgent(service,text:text,id:'other')
        .readGameRecord(execute:_invoke,retry:retry),isNull);
    expect(service.profiles,0);
    expect(await _RecordAgent(service,text:text)
        .readGameRecord(execute:_invoke,retry:retry),contains('例赛排名第二'));
    expect(service.reads,1);
    expect(service.unexpected,isEmpty);
  });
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
