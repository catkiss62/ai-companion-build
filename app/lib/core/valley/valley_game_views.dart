import 'dart:convert';

import 'valley_decision_grant.dart' show decisionHash;
import 'valley_fishing.dart' show FishingFailure;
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
  ValleyReplayBook? _book;

  Future<void> offerReplay() async {
    try {
      _book = await session.replays();
    } on FishingFailure {
      // Missing or disabled history does not block current saved views.
    }
  }

  List<_Json> withReplay(List<_Json> tools) {
    final book = _book;
    if (book == null || book.episodes.every((e)=>e.count==0)) return tools;
    return tools.map((tool) {
      final fn=tool['function'] as _Json;
      if (fn['name']!='see') return tool;
      final params=fn['parameters'] as _Json;
      final props=params['properties'];
      return <String,Object?>{...tool, 'function':{...fn,
        'description':'${fn['description']??''} 还可选 replay，按清单给出 episode 和 frames。',
        'parameters':{...params,'properties':{
          if(props is Map) ...props,
          'mode':{'type':'string','enum':['2d','3d','replay']},
          'episode':{'type':'integer','minimum':1,'maximum':book.episodes.length},
          'frames':{'type':'array','items':{'type':'integer','minimum':1,'maximum':3}},
        }},
      }};
    }).toList();
  }

  final _observations = <String>[];

  String get prompt => [
    '好奇时可用 see(mode=2d 或 3d) 或 wardrobe(action=mirror) 主动看一眼，也可不看。'
    '游戏工具的文字概览与保存点画面分开。工具原生未附图时，仍可参考下方另行提供的识别结果。调用成功且仍有额度时，在下次决策附上已授权的识别结果。'
    '可再看细节或换视角。图只对应已保存状态，不能证明计划目的地、现场遭遇、拍照或发送。不要把原始识别内容转告居民。',
    if (_book?.episodes.any((e)=>e.count>0)==true) '另有已保存的历史经历。需要时可用 see(mode=replay,episode=序号,frames=[帧号])，'
        '一次选同一事件的一帧或多帧。均从 1 开始，按需识别，每帧可能计费。仅代表当时的重绘画面。'
        '不要把回看当成又经历了一次。',
    if (_book!=null) for(final (i,e) in _book!.episodes.indexed) '${i+1}. ${e.summary}',
    ..._observations,
  ].join('\n');

  String _ticket(String id,String angle,int step) =>
      decisionHash([session.marker,session.scope.stamp,wake,step,id,angle,
        if (angle.startsWith('replay-')) _book?.stamp]);

  (ValleyEpisode,int)? _selection(String angle) {
    final m=RegExp(r'^replay-([1-9]|1[0-2])-([1-3])$').firstMatch(angle);
    final book=_book;
    if (book==null || m==null) return null;
    final i=int.parse(m[1]!)-1, n=int.parse(m[2]!);
    if (i>=book.episodes.length || n>book.episodes[i].count) return null;
    return (book.episodes[i],n);
  }

  List<_Json> tickets(List<_Json> calls) {
    final out = <_Json>[];
    final offered = <String>{};
    for (final call in calls) {
      final args = call['arguments'];
      if (args is! Map || call['id'] is! String) continue;
      if (call['name']=='see' && args['mode']=='replay') {
        final frames=args['frames'], number=args['episode'];
        if (_book==null || number is! int || frames is! List || frames.isEmpty || frames.length>3 ||
            frames.any((n)=>n is! int || _selection('replay-$number-$n')==null)) continue;
        for (final n in frames) {
          final angle='replay-$number-$n';
          if (offered.add(angle)) {
            final id=call['id'] as String;
            out.add({'id':id,'view':angle,'ticket':_ticket(id,angle,seq)});
          }
        }
        continue;
      }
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
    if (seq < 2 || receipt is! List || receipt.length > valleyViews.length + 12*3) return;
    final done = <String>{};
    for (final r in receipt) {
      if (r is! Map) continue;
      final id = r['id'], angle = r['view'];
      if (id is! String || angle is! String || !valleyViews.containsKey(angle) && _selection(angle)==null ||
          r['ticket'] != _ticket(id,angle,seq-1) || !done.add(angle)) continue;
      final tool = messages.where((m)=>m['role']=='tool' && m['tool_call_id']==id).singleOrNull;
      if (tool == null || tool['content'] is! String) continue;
      try {
        final result = jsonDecode(tool['content'] as String);
        if (result is! Map || result['ok'] != true) continue;
        final selection=_selection(angle);
        if (selection!=null) {
          _observations.add(await _book!.look(selection.$1,selection.$2,requestId:requestId,
              focus:'回看这一帧，按可见细节说明当时的情形，区分重绘和事实。'));
          continue;
        }
        _observations.add(await session.look(angle,requestId:requestId,
            focus:'观察保存点中可见的布局、外观或场景细节。请标明不确定之处。'));
      } catch (e) {
        _observations.add(valleyVisionFailure(e));
      }
    }
  }
}
