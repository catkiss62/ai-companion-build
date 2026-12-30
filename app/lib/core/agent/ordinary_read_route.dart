import '../history/room_history_request.dart';
import 'read_instruction.dart';
import 'semantic_tool_route.dart';
import 'work_history_lookup.dart';

/// Recover a clearly requested read that the shared classifier missed. This
/// neither runs a model nor manufactures a file, room or action permission.
class OrdinaryReadRoute {
  static SemanticToolRoute? resolve(String raw, SemanticToolRoute hint,
      {bool workspaceContinuation = false}) {
    final limits = ReadInstruction(raw);
    final text = limits.instructionText;
    final workspace = WorkHistoryLookup.explicit(raw) ||
        workspaceContinuation && WorkHistoryLookup.followup(raw);
    final discussion = limits.discussion && !limits.roomRequest;
    if (limits.noTools || ((discussion && !workspace || text.isEmpty) &&
        const {'workspace','memory','room'}.contains(hint.kind))) {
      return const SemanticToolRoute(available:true);
    }
    if (text.isEmpty || discussion && !workspace || text.startsWith(InspectionSections.command)) return null;
    final parsed = RoomHistoryRequest.parse(text);
    final view = limits.roomView;
    final dialogue = RegExp(r'对谈|模型对话室|两个模型').hasMatch(text) ||
        parsed?.kind == 'model_dialogue';
    final immersive = text.contains('沉浸房间');
    // A conversational question can use the reply model's optional entry.
    // Override a valid negative only for a request to look something up or
    // for an explicit view, not just because the name of a room appeared.
    final command = RegExp(r'查阅|查看|查一下|翻看|回顾|回看|读取?|找一下|贴出|核对|比较|对比').hasMatch(text);
    final recall = command || view != null &&
        RegExp(r'给我|告诉我|是什么|怎么说|说了什么|我要|想看|只要|[？?]').hasMatch(text);
    final room = !discussion && !limits.noRoom &&
        !RegExp(r'创建|新建|新增|开发|实现|改成|修改|界面|设置|能不能看到|是否应该').hasMatch(text) &&
        (parsed != null && (!hint.available || hint.kind == 'room' || command || view != null) ||
        (dialogue || immersive) && recall ||
        hint.kind == 'room' && view != null && !workspace && !limits.memoryRequest &&
            RegExp(r'那场|那次|这场|房间|那段对话').hasMatch(text));
    final kinds = <String>{
      if (workspace) 'workspace',
      if (limits.memoryRequest) 'memory',
      if (room) 'room',
    };
    if (kinds.isEmpty) {
      if (hint.kind == 'room' && limits.noRoom || hint.kind == 'memory' && limits.noMemory ||
          hint.kind == 'web' && limits.noWeb) {
        return const SemanticToolRoute(available:true);
      }
      return null;
    }
    // Do not turn a comparison or an additional request into a single read.
    final multi = kinds.length > 1 || hint.multiStep || hint.kind == 'mixed' ||
        RegExp(r'联网查|上网搜|再查|对比|比较|交叉核对|分别|再去相册|再看看相册').hasMatch(text);
    if (!room) {
      return SemanticToolRoute(kind:kinds.first, available:true,
          singleRead:!multi, multiStep:multi);
    }
    final kind = dialogue && immersive ? 'all' : dialogue ? 'model_dialogue' :
        immersive ? 'immersive' : hint.roomKind;
    final multiple = RegExp(r'(?:[两二三四五六七八九十几多]|[2-9]|[1-9]\d+)(?:场|次|个房间)|所有|全部|每场|分别|对比|比较').hasMatch(text);
    final located = hint.available && hint.kind == 'room' &&
        !hint.uncertain && !hint.targetUncertain && hint.roomId.isNotEmpty &&
        const {'immersive','model_dialogue'}.contains(kind) && kind == hint.roomKind &&
        !multiple;
    return SemanticToolRoute(kind:'room', available:true,
        roomKind:kind, roomId:located ? hint.roomId : '', targetUncertain:!located,
        view:view ?? (hint.kind == 'room' ? hint.view : parsed?.view ?? 'summary'),
        singleRead:located && hint.singleRead && !multi, multiStep:multi || multiple,
        dateFrom:multiple ? '' : hint.dateFrom, dateTo:multiple ? '' : hint.dateTo);
  }
}
