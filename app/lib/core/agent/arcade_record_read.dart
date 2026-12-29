import '../mcp/cedar_conversation_target.dart';
import '../mcp/cedar_game_protocol.dart';
import '../mcp/cedar_receipt_book.dart';
import '../mcp/cedar_toy_activity.dart';
import 'agent_tool.dart';

/// Snapshot only. In particular, get_guide can switch the active Cedar game.
/// Never fetch a catalog, load/repair state, or replay a move for this read.
final class ArcadeRecordRead {
  static const id = 'arcade.recent_results';

  ArcadeRecordRead(String token, Map<String, String> identity)
      : _account = CedarReceiptNote.account(token),
        _identity = CedarReceiptNote.identity(identity);

  final String _account, _identity;

  static final _asksFishing = RegExp(
    r'钓|鱼获|渔获|[这那一上前]竿|收竿|上鱼|咬钩|跑鱼|空军|fishing',
    caseSensitive: false,
  );

  static bool _fishing(CedarGameSession game) =>
      game.gameId == 'fishing' || game.gameTitle.contains('钓鱼');

  static bool _mentions(CedarGameSession game, String text) =>
      [game.gameId, game.gameTitle, ...CedarCatalogParser.displayAliases(game.gameId)]
          .any((name) => name.trim().length >= 2 &&
              text.toLowerCase().contains(name.trim().toLowerCase()));

  // Do not scan backwards for the last *successful* catch. A more recent
  // failed, unfinished or undecodable round prevents reuse of an old win.
  CedarGameEvent? _latest(CedarGameSession game) {
    if (_account.isEmpty || game.id.isEmpty || game.gameId.isEmpty) return null;
    final owner = CedarReceiptNote.owner(_account, _identity, game.gameId, game.id);
    for (final event in game.events.reversed) {
      if (event.kind == 'guide' && event.action == 'guide_changed') return null;
      if (event.kind == 'write_outcome_uncertain') return null;
      if (event.kind != 'outcome' && event.kind != 'failure') continue;
      // Neither an earlier account nor an old restore epoch is a fallback.
      if (event.receiptOwner != owner) return null;
      if (CedarPlatformActionPolicy.isPlatformAction(event.action) ||
          event.isQueryFor(game.gameId) == true) continue;
      return event;
    }
    return null;
  }

  static bool _confirmed(CedarGameEvent event) =>
      event.kind == 'outcome' &&
      !RegExp(r'chat|message|whisper|say|room', caseSensitive: false).hasMatch(event.action) &&
      event.submittedIdentity?['room_id'] == null &&
      !CedarPlatformActionPolicy.explicitlyRejected(event.summary) &&
      CedarGameResultPolicy.succeeded(event.summary);

  /// A recent activity hint for the planner, never proof of a particular catch.
  bool recentFishing(CedarToyActivityState state, DateTime at) {
    for (final game in state.sessions.values.where(_fishing)) {
      final event = _latest(game);
      if (event == null || !_confirmed(event)) continue;
      final age = at.difference(event.createdAt);
      if (!age.isNegative && age < const Duration(hours: 2)) return true;
    }
    return false;
  }

  // Project a single bounded result. An event can also contain room chat,
  // user input, a viewer URL, images or embedded tool suggestions. Do not
  // include a raw event, arbitrary JSON, commands, or a free-form transcript.
  static final _catch = RegExp(
    r'^(?:🎣\s*)?(?:你|本次)?(?:成功)?(?:钓到了?|钓上了?|钓获了?|捕获了?|鱼获[：:])\s*'
    r'(?:一条|1条)?\s*[「『【“]?([\u4e00-\u9fff]{1,8}(?:鱼|鲤|鲫|鲈|鳟|虾|蟹))'
    r'[」』】”]?(?:[\s，,（(]*([0-9]{1,4}(?:\.[0-9]{1,2})?)\s*(?:厘米|cm))?'
    r'(?=$|[\s，,。！!、（()）])',
  );
  static final _miss = RegExp(r'^(?:🎣\s*)?(?:这次|本次|这一竿)?(?:空军|空竿|没钓到鱼|鱼跑了|跑鱼)(?:了)?(?:$|[，。！!\s])');
  static final _score = RegExp(r'^(?:本局|最终)?(?:得分|分数|积分)[：:\s]+(-?\d{1,9})(?:$|[，。！!\s])');
  static final _finish = RegExp(r'^(?:本局|你)?(胜利|获胜|赢了|输了|平局|打平)(?:$|[，。！!\s])');

  static String? _project(CedarGameEvent event, bool fishing) {
    if (!_confirmed(event)) return null;
    final text = event.summary.trim();
    if (fishing) {
      final caught = _catch.firstMatch(text);
      if (caught != null) {
        final size = caught[2];
        return '钓到${caught[1]}${size == null ? '' : '，$size 厘米'}';
      }
      if (_miss.hasMatch(text)) return '该竿未钓获';
      return null;
    }
    final score = _score.firstMatch(text);
    if (score != null) return '得分 ${score[1]}';
    return _finish.firstMatch(text)?[1];
  }

  AgentToolResult read(CedarToyActivityState state, String text) {
    final fishing = _asksFishing.hasMatch(text);
    final games = state.sessions.values;
    final named = games.where((game) => _mentions(game, text)).toList();
    final candidates = fishing ? games.where(_fishing) : named.isNotEmpty ? named : games;
    CedarGameSession? selected;
    CedarGameEvent? latest;
    for (final game in candidates) {
      if (CedarConversationTarget.excluded(text, game.gameId, game.displayName)) continue;
      final event = _latest(game);
      if (event != null && (latest == null || event.createdAt.isAfter(latest.createdAt))) {
        latest = event;
        selected = game;
      }
    }
    if (selected != null && latest != null) {
      final fact = _project(latest, _fishing(selected));
      if (fact != null) {
        final label = _fishing(selected)
            ? '钓鱼'
            : RegExp(r'^[\u4e00-\u9fffA-Za-z0-9 _-]{1,24}$').hasMatch(selected.displayName)
                ? selected.displayName : '本地游戏';
        return AgentToolResult(
          toolId: id, status: AgentToolStatus.succeeded, resultCount: 1,
          displayText: '已核对游戏厅本地记录',
          promptData: '游戏厅 · $label，本地记录时间 ${latest.createdAt.toLocal()}。$fact。'
              '仅代表该条游戏记录，不能证明当前状态、另一局或其他游戏的结果。',
        );
      }
    }
    final otherGameOnly = fishing && !games.any(_fishing) && games.any((game) {
      final event = _latest(game);
      return event != null && _confirmed(event);
    });
    return AgentToolResult(
      toolId: id, status: AgentToolStatus.noResult,
      displayText: '游戏厅本地记录不足以核实',
      errorCode: otherGameOnly ? 'source_mismatch' : '',
      promptData: otherGameOnly
          ? '游戏厅现有记录属于其他游戏，不能证明这次鱼获，也不能据此判定空竿。'
          : '游戏厅本地记录未能核实本次结果。不能用更早的记录代替，也不能推断未发生。',
    );
  }
}
