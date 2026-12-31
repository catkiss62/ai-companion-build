import 'dart:convert';

import 'valley_decision_grant.dart' show decisionHash;
import 'valley_vision.dart';

typedef _Json = Map<String,Object?>;

/// A resident can ask to look using its own tools. The game returns only the
/// choices that actually ran, in the same wake and with a reserved call.
/// Raw pixels and the vision response never enter the game mailbox.
class ValleyGameViews {
  ValleyGameViews(this.session, this.wake, this.seq);
  final ValleyVisionSession session;
  final String wake;
  final int seq;
  final _observations = <String>[];

  String get prompt => [
    '好奇时可用 see(mode=2d 或 3d) 或 wardrobe(action=mirror) 主动看一眼，也可不看。'
    '游戏工具的文字概览与保存点画面分开。工具原生未附图时，仍可参考下方另行提供的识别结果。调用成功且仍有额度时，在下次决策附上已授权的识别结果。'
    '可再看细节或换视角。图只对应已保存状态，不能证明计划目的地、现场遭遇、拍照或发送。不要把原始识别内容转告居民。',
    ..._observations,
  ].join('\n');

  String _ticket(String id,String angle,int step) =>
      decisionHash([session.marker,session.scope.stamp,wake,step,id,angle]);

  List<_Json> tickets(List<_Json> calls) {
    final out = <_Json>[];
    final offered = <String>{};
    for (final call in calls) {
      final args = call['arguments'];
      if (args is! Map || call['id'] is! String) continue;
      final angle = switch (call['name']) {
        'see' when args['mode']=='3d' => 'scene',
        'see' when args['mode']==null || args['mode']=='2d' => 'map',
        'wardrobe' when args['action']=='mirror' => 'self',
        _ => '',
      };
      if (angle.isEmpty || !offered.add(angle)) continue;
      final id = call['id'] as String;
      out.add({'id':id,'view':angle,'ticket':_ticket(id,angle,seq)});
    }
    return out;
  }

  Future<void> observe(Object? receipt, List<_Json> messages, String requestId) async {
    if (seq < 2 || receipt is! List || receipt.length > valleyViews.length) return;
    final done = <String>{};
    for (final r in receipt) {
      if (r is! Map) continue;
      final id = r['id'], angle = r['view'];
      if (id is! String || angle is! String || !valleyViews.containsKey(angle) ||
          r['ticket'] != _ticket(id,angle,seq-1) || !done.add(angle)) continue;
      final tool = messages.where((m)=>m['role']=='tool' && m['tool_call_id']==id).singleOrNull;
      if (tool == null || tool['content'] is! String) continue;
      try {
        final result = jsonDecode(tool['content'] as String);
        if (result is! Map || result['ok'] != true) continue;
        _observations.add(await session.look(angle,requestId:requestId,
            focus:'观察保存点中可见的布局、外观或场景细节。请标明不确定之处。'));
      } catch (e) {
        _observations.add(valleyVisionFailure(e));
      }
    }
  }
}
