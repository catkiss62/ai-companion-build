import 'dart:convert';

import '../agent/game_record_query.dart';
import '../agent/read_instruction.dart';
import '../database/qq_context_evidence.dart';
import '../models/chat_message.dart';
import 'valley_decision_grant.dart' show decisionHash;
import 'valley_vision.dart';

/// A view is not a fishing record. Neither a quoted request nor a model tool
/// argument may silently enlarge the set of games or kinds the owner named.
class ValleyViewQuery {
  ValleyViewQuery._(this.views, this.focus, this._previous, this._proof);
  final Set<String> views;
  final String focus, _previous, _proof;
  static const _key = 'valley_view_v1';
  static final _map = RegExp(r'2\s*d|二维|俯视|平面图|地图|布局|地块|农田|田地|田里|作物|种植区',caseSensitive:false);
  static final _scene = RegExp(r'3\s*d(?!\s*形象)|三维|立体|风景|场景|景色|小屋|房间|小家',caseSensitive:false);
  static final _self = RegExp(r'形象|造型|外观|定妆|镜子|试衣镜|你.{0,5}穿|穿搭|这身|这套衣|你.{0,4}长什|自己.{0,3}样子');
  static final _generic = RegExp(r'看一眼|实景|画面|图片|长啥样|长什么样|什么样子|什么模样|换个视角|换个角度|再看|看清楚');
  static final _ask = RegExp(r'看|瞧|观察|欣赏|认一认|辨认|怎么样|什么样|啥样|如何|好看|长什么|穿什么|穿的什么|好不好|换个|换成|对比|比较|哪些|几块|哪一|有什么|是什么|在哪|呢[？?]?$');
  static final _doubt = RegExp(r'能(?:不能)?看(?:到|见|得|懂|图|(?!看|一下|一眼).{0,32}吗)|能不能看(?!看|一下|一眼)|看得[到见]|看得到|可[以否]看|支持|能否|功能|权限|能用|怎么(?:看|查|开|用|操作)|能识|可以识|会识图|能读取|能不能识别|收费|要钱|价格|开关');
  static final _interface = RegExp(r'按钮|面板|界面|页面|对话框|聊天框|图标|气泡|菜单|设置|授权|教程|图鉴|自拍|截图发|拍给我|回放');
  static final _outside = RegExp(r'鱼缸岛|鲸鱼岛|游戏厅|现实|群聊|群里|QQ|工作区|屏幕|摄像头|相册|转发|转述|翻译|如果|假如|举例|比如|台词|帮我画|生成图片|试穿|你说过|原话',caseSensitive:false);
  static final _decline = RegExp(r'(?<![分别识特])别|不要|不许|不用|不必|不准|禁止|请勿|无需|不想|不需要|不让|排除|取消|不要再|先不|不看|不查|只查|只问|只看文字');
  static final _explicit = RegExp(r'拉拉米(?:山谷)?|小鲸鱼山谷|山谷|LLM\s*Valley',caseSensitive:false);

  static String _ticket(ChatMessage u, ChatMessage a) =>
      decisionHash([u.id,u.content,a.id,a.content,a.worldBookContextJson,a.sourceRevision]);
  static Map? _last(ChatMessage a) {
    try {
      final m = (jsonDecode(a.worldBookContextJson) as Map)[_key];
      if (m is Map && m['binding'] is String && valleyViews.containsKey(m['view'])) return m;
    } catch (_) {}
    return null;
  }

  static ValleyViewQuery? forTurn(ChatMessage user, List<ChatMessage> history, {bool hinted = false}) {
    if (!user.isUser || user.hasAttachments || user.content.length > 2400) return null;
    final direct = GameRecordQuery.directText(user.content);
    if (direct.isEmpty || _outside.hasMatch(direct) || ReadInstruction(direct).noTools ||
        GameRecordQuery.cancelledRead(direct) || QqContextEvidence.personalText(user.content) != user.content) return null;
    var previous = '', proof = '', lastView = '';
    if (!_explicit.hasMatch(direct)) {
      if (history.length < 2 || !history.last.isAssistant || !history[history.length-2].isUser) return null;
      final a = history.last, u = history[history.length-2];
      final last = _last(a);
      final since = user.createdAt.difference(a.createdAt);
      if (last == null || since.isNegative || since > const Duration(minutes:15) ||
          last['pair'] != decisionHash([u.id,u.content,a.id,a.content])) return null;
      previous = last['binding'] as String;
      lastView = last['view'] as String;
      proof = _ticket(u,a);
    }
    final parts = direct.split(RegExp(r'[，,。；;！!？?\n]+')).where((s)=>s.trim().isNotEmpty);
    final choices = <String>{}, denied = <String>{};
    final focus = <String>[];
    var ask = false, generic = false;
    for (final part in parts) {
      final kinds = <String>{
        if (_map.hasMatch(part)) 'map',
        if (_scene.hasMatch(part)) 'scene',
        if (_self.hasMatch(part)) 'self',
      };
      if (_decline.hasMatch(part) || ReadInstruction.deniesRead(part)) {
        if (kinds.isEmpty || _explicit.hasMatch(part) && !_ask.hasMatch(part)) return null;
        denied.addAll(kinds);
        continue;
      }
      if (_doubt.hasMatch(part) || _interface.hasMatch(part) || part.contains('日记') ||
          RegExp(r'聊天记录|战绩|钓鱼|钓到|鱼获|日程|约定|计划|最近一竿|背包|推进记录|进度|操作记录').hasMatch(part)) continue;
      if (kinds.isEmpty && !_generic.hasMatch(part) && !_explicit.hasMatch(part) &&
          !RegExp(r'^(?:请|再|帮我|你)?(?:看看|看一眼|看一下)$').hasMatch(part)) continue;
      if (_ask.hasMatch(part)) ask = true;
      if (_generic.hasMatch(part) || hinted && _explicit.hasMatch(part) && RegExp(r'视觉|视角|看图|模样|景观').hasMatch(part)) generic = true;
      choices.addAll(kinds);
      focus.add(part);
    }
    if (!ask || focus.isEmpty) return null;
    if (choices.isEmpty && lastView.isNotEmpty && generic) {
      choices.add(RegExp(r'换个(?:视角|角度)').hasMatch(direct) ? (lastView=='map' ? 'scene':'map') : lastView);
    }
    if (choices.isEmpty && (!generic || denied.isNotEmpty)) return null;
    choices.removeAll(denied);
    if (choices.isEmpty && denied.isNotEmpty) return null;
    return ValleyViewQuery._(Set.unmodifiable(choices),String.fromCharCodes(focus.join('，').runes.take(180)),
        previous,proof);
  }

  bool get followUp => _previous.isNotEmpty;
  bool permits(ValleyVisionSession session) => !followUp || _previous == session.marker;
  bool stillAdjacent(List<ChatMessage> history) => !followUp || history.length >= 2 &&
      _ticket(history[history.length-2],history.last) == _proof;

  static String attach(String context, ValleyVisionSession session, ChatMessage user,
      String aid, String answer) {
    if (!session.seen) return context;
    final map = context.isEmpty ? <String,dynamic>{} : jsonDecode(context) as Map<String,dynamic>;
    map[_key] = {'view':session.lastSeenView,'binding':session.marker,
      'pair':decisionHash([user.id,user.content,aid,answer])};
    return jsonEncode(map);
  }

  Future<Set<String>> choose(GameReadPlanner plan) async {
    if (views.isNotEmpty) return views;
    // Only an already scoped, ambiguous visual request gets a planning call.
    final calls = await plan([
      {'role':'system','content':'只为这次拉拉米山谷看图请求选择合适的保存点画面。'
          'map 是俯视布局，scene 是 3D 风景，self 是已保存外观。只问能力、界面、拒看或不明确时不调用。'},
      {'role':'user','content':focus},
    ],[
      {'type':'function','function':{'name':'valley_saved_view','description':'核对已授权的保存点图片',
        'parameters':{'type':'object','properties':{'view':{'type':'string','enum':valleyViews.keys.toList()}},
          'required':['view'],'additionalProperties':false}}},
    ]);
    final selected = <String>{};
    for (final c in calls) {
      if (c.name != 'valley_saved_view') continue;
      try {
        final args = jsonDecode(c.arguments);
        if (args is Map && args.length == 1 && valleyViews.containsKey(args['view'])) selected.add(args['view'] as String);
      } catch (_) {}
    }
    return selected;
  }
}
