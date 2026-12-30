import '../mcp/cedar_conversation_target.dart';
import '../mcp/cedar_game_protocol.dart';
import '../mcp/cedar_toy_activity.dart';
import 'game_record_query.dart';
import 'read_instruction.dart';
import 'turn_task_intent.dart';

/// Admission for a conversational control of an existing Cedar save.
/// Only the joint reviewer can resolve a conflict. It cannot change what
/// was quoted, refused, or explicitly addressed to a different game.
class GameControlReview {
  GameControlReview({
    required String text,
    required this.state,
    required this.catalog,
  }) : _raw = text,
       _text = ReadInstruction.unquoted(text.replaceAllMapped(_quotes,
           (m) => _control.hasMatch(m[0]!) || _play.hasMatch(m[0]!) ? ' ' : m[0]!)).trim();

  final CedarToyActivityState state;
  final String catalog, _raw, _text;

  static final _quotes = RegExp(r'「[^」]*」|“[^”]*”|『[^』]*』|"[^"]*"|‘[^’]*’|`[^`]*`');
  static final _pause = RegExp(r'暂停|停一下|停一停|停下|停止|停掉|停玩|(?:先不|别)(?:再)?玩(?:了|这局|这个游戏)|\bpause\b', caseSensitive:false);
  static final _resume = RegExp(r'恢复|(?:取消|解除)暂停|(?<!继)续玩|\bresume\b',caseSensitive:false);
  static final _control = RegExp('${_pause.pattern}|${_resume.pattern}',caseSensitive:false);
  static final _release = RegExp(r'让出|允许切换|换(?:个|别的|其他)游戏');
  static final _play = RegExp(r'(?:去|开始|接着|继续|再)玩|玩(?:一|几|半|[0-9])|推进|继续(?:把|这局|那局|游戏)|续玩');
  static final _scope = RegExp(r'游戏|这局|那局|上局|街机');
  // A-not-A questions are invitations. Do not turn the 不 in 要不要去玩
  // into a veto, nor treat an invitation as a command to accept.
  static final _invitation = RegExp(r'要不要|需不需要|用不用|想不想|能不能|愿不愿|可(?:以)?不可以');
  // Bind a short refusal to an existing play expression. “别玩半小时”
  // rejects play but must not veto an independent “只恢复这局”.
  static final _playVeto = RegExp('(?:${ReadInstruction.negative}|不(?:可以|许|能|想)?)'
      '(?:${_play.pattern}|玩(?=[零二两三四五六七八九十百]))');
  static bool _denied(String s, {bool play = false}) {
    final plain = s.replaceAll(_invitation, ' ');
    if (play) return _playVeto.hasMatch(plain) || _play.hasMatch(plain) && _deny.hasMatch(plain);
    // A separate “不用再玩” rejects advancement only. Never strip a
    // refusal from the clause containing an actual control or switch.
    if (!_control.hasMatch(plain) && !_release.hasMatch(plain)) {
      return _deny.hasMatch(plain.replaceAll(_playVeto, ' '));
    }
    return _deny.hasMatch(plain);
  }
  static final _deny = RegExp(r'(?:别|禁止|不(?!可以)).{0,8}(?:恢复|继续|再玩|去玩|开始玩|续玩|(?:解除|取消)暂停|让出|切换|推进)|'
      r'^(?:那|我|先)?(?:算了|撤回|当我没说|不要了|不用了|别执行)');
  static final _mention = RegExp(r'假如|如果|比如|举例|转述|原话|说过|[他她]说|只是问|怎么|如何|是否|支持|功能|按钮|已经|明天|以后|^(?:我)?(?:刚才|上次)|(?:暂停|恢复)了');
  static final _question = RegExp(r'能不能|能否|可以|吗|[?？]');
  static final _delegate = RegExp(r'请(?!问)|帮我|替我|麻烦|给我|please',caseSensitive:false);

  Set<String> _namedTargets(String text) => {
    for (final s in state.sessions.values)
      if (_named(text, s.gameId, s.displayName)) s.gameId,
    for (final g in _catalog)
      if (_named(text, g.id, g.title)) g.id,
  };

  static bool _named(String text, String id, String title) =>
      (id.isNotEmpty && text.toLowerCase().contains(id.toLowerCase())) ||
      (title.isNotEmpty && text.contains(title)) ||
      CedarCatalogParser.displayAliases(id).any(text.contains);

  late final _catalog = CedarCatalogParser.parse(catalog);
  late final _targets = _namedTargets(_text);
  late final _sources = GameRecordQuery.sources(_text);
  late final _hasTarget = _scope.hasMatch(_clause) || _namedTargets(_clause).isNotEmpty;
  late final _blocked = _text.isEmpty || ReadInstruction(_text).noTools ||
      (_sources.isNotEmpty && !_sources.contains(GameSource.arcade)) ||
      _text.split(ReadInstruction.split).any((s) => _denied(s.trim()));

  // Keep just the last control clause, so a question followed by a direct
  // request can be answered. Follow-up play is a separate permission.
  late final _clauses = _text.split(RegExp(r'[，,。；;！!\n]+|(?<=[?？])')).map((s) => s.trim());
  static final _otherControl = RegExp(r'作品|制作|创作|委托|音乐|视频|音效|播放|歌曲');
  late final _clause = _clauses.where((s) =>
      _control.hasMatch(s) && !_otherControl.hasMatch(s)).lastOrNull ?? '';
  static bool _request(String s) => !_mention.hasMatch(s) &&
      (!_question.hasMatch(s) || _delegate.hasMatch(s));
  late final _playDenied = _clauses.any((s) => _denied(s, play:true));
  late final _advance = !_playDenied && _clauses.any((s) => _play.hasMatch(s) && _request(s));
  late final _operation = _resume.hasMatch(_clause) ? 'resume' :
      _clauses.any((s) => _release.hasMatch(s) && _request(s)) ? 'pause_and_release' : 'pause';
  late final _direct = _clause.isNotEmpty && !_blocked &&
      _request(_clause) &&
      (_operation == 'resume' || !CedarConversationTarget.pauseVetoed(_text)) &&
      (_hasTarget || _bareCommand.hasMatch(_clause));
  static final _bareCommand = RegExp(
      r'^(?:能不能|可以|请|帮我|麻烦|替我|你|现在|那就|先|只|把)*'
      '(?:${_control.pattern})'
      r'(?:一下|下|吧|了|吗|并让出|[？?])*$',caseSensitive:false);

  // A mention of the action somewhere near a game is not an imperative.
  // Keep the short control path only if nothing except the target and an
  // explicit command remains. Longer phrasing goes through the joint judge.
  bool _plainControl(TurnTaskIntent intent) {
    if (_bareCommand.hasMatch(_clause)) return true;
    final session = state.sessions[intent.gameId];
    if (session == null) return false;
    var command = _clause;
    for (final label in [session.displayName, session.gameId,
        ...CedarCatalogParser.displayAliases(session.gameId)]) {
      if (label.isNotEmpty) command = command.replaceAll(label, '');
    }
    return _bareCommand.hasMatch(command.replaceAll(_scope, '').trim());
  }

  bool _current(TurnTaskIntent intent) {
    final session = state.sessions[intent.gameId];
    if (session == null || intent.sessionId.isEmpty || session.id != intent.sessionId ||
        session.gameId != intent.gameId || !session.phase.continuable) return false;
    if (_targets.isNotEmpty && (_targets.length != 1 || !_targets.contains(intent.gameId))) return false;
    if (intent.gameAction != 'resume') return state.activeGameId == intent.gameId;
    if (session.phase != CedarActivityPhase.paused ||
        CedarConversationTarget.excluded(_text,session.gameId,session.displayName)) return false;
    // A generic "resume" must not silently switch away from another save.
    return _targets.isNotEmpty || (state.activeGameId.isNotEmpty
        ? state.activeGameId == intent.gameId
        : state.sessions.values.where((s) => s.phase == CedarActivityPhase.paused).length == 1);
  }

  bool needsReview(TurnTaskIntent intent) {
    if (intent.actionResolution == 'joint_agent_review' || _blocked ||
        !state.sessions.values.any((s) => s.phase.continuable)) return false;
    if (_direct) return intent.gameAction != _operation || !permits(intent);
    return intent.gameControl && _advance && !_control.hasMatch(_raw) && !permits(intent);
  }

  bool permits(TurnTaskIntent intent) {
    if (!intent.gameControl) return true;
    if (!intent.available || !intent.gameExecutionResolved || _blocked || !_current(intent)) return false;
    if (_direct) return intent.gameAction == _operation &&
        (_plainControl(intent) || intent.actionResolution == 'joint_agent_review');
    // The existing joint play/resume resolution is already corroborated by
    // a separate present invitation. Still require current, unquoted play
    // evidence and the same paused save. A mere "resume" never enters here.
    final sameSaveInvitation = intent.actionResolution == 'same_target_play_resume' &&
        intent.invitationCanResolveAction && (intent.minutes <= 0 ||
            intent.durationResolved && intent.durationText.isNotEmpty &&
            _text.contains(intent.durationText));
    return intent.gameAction == 'resume' && !_control.hasMatch(_raw) && _advance &&
        (intent.actionResolution == 'joint_agent_review' || sameSaveInvitation);
  }

  bool blocksPlay(TurnTaskIntent intent) {
    if (intent.gameControl) {
      return intent.gameAction != 'resume' || !permits(intent) || !_advance;
    }
    // A separate request to play survives e.g. “暂停做作品，去玩游戏”.
    // A denial of play itself must remain local to that action as well.
    if (_playDenied) return true;
    return _control.hasMatch(_raw) && (!_advance || _direct || _hasTarget);
  }
}
