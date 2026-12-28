import 'dart:convert';

import '../database/brain_work_fence.dart';
import 'cedar_game_protocol.dart';
import 'cedar_play_outcome_bookkeeper.dart';
import 'cedar_play_session_policy.dart';
import 'cedar_solo_episode_policy.dart';
import 'cedar_timed_play_task.dart';
import 'cedar_toy_activity.dart';

/// Local, optional choices in the existing background planning call. A change
/// of game never dispatches a remote quit, reset or a second play command.
abstract final class CedarSoloChoice {
  static const toolName = 'cedar_solo_break';
  static const switchGame = 'browse';
  static const rest = 'pause';
  static const nextCatalog = 'solo_browse';
  static const localRest = 'solo_rest';

  static const tool = <String, Object?>{
    'type': 'function',
    'function': {
      'name': toolName,
      'description':
          '这段单人游玩已经能安全停下。想换一款游戏选 browse，想暂时休息选 pause。仅保留进度，不操作远端。继续当前游戏或换本游戏里的玩法请用 cedar_toy_play。',
      'parameters': {
        'type': 'object',
        'properties': {
          'choice': {
            'type': 'string',
            'enum': [switchGame, rest],
          },
        },
        'required': ['choice'],
        'additionalProperties': false,
      },
    },
  };

  // A hand, a mandatory decision or a pending countdown must be resolved
  // first. Server-authorized continuations always take precedence.
  static final _pending = RegExp(
    r'未结算|还没结算|待结算|待确认|未翻开|下一(?:轮|局|手)已开始|(?<!没有)进行中的牌|轮到你|等待你|(?:(?:请|必须|需要)(?:先|继续)?(?:选择|确认|出牌|操作))|倒计时|'
    r'\[\?+\]|(?:hit|stand|double|surrender)\s*[/|]|'
    r'"(?:can_pause|round_finished|hand_complete)"\s*:\s*false|'
    r'"(?:action_required|hand_in_progress|in_progress|must_act)"\s*:\s*true|'
    r'"(?:next_call|legal_actions)"\s*:\s*(?:\{|\[\s*[^\]\s])',
    caseSensitive: false,
  );
  static final _complete = RegExp(
    r'已结算|结算完成|结算结果|回合结束|本(?:次|局|轮|日|手|场).{0,8}(?:结束|完成)|本局胜利|通关|收获了|钓到|已入库|领取成功|兑换成功|已保存|回到大厅|'
    r'(?:余额|筹码|币|分|积分)\s*[|｜·]\s*第\s*\d+\s*(?:局|手|轮)|'
    r'"(?:can_pause|round_finished|hand_complete|round_complete)"\s*:\s*true|'
    r'"(?:round_status|hand_status)"\s*:\s*"(?:settled|complete|finished)"',
    caseSensitive: false,
  );

  static bool needsResolution(CedarGameSession session) =>
      _pending.hasMatch(session.lastOutcome);

  static bool _played(String gameId, CedarGameEvent event) =>
      event.kind == 'outcome' &&
      event.isQueryFor(gameId) == false &&
      CedarSoloEpisodePolicy.isStateChangingAction(event.action) &&
      !CedarActionFeedback.noProgress(event.summary);

  // Only offer the existing local pause/browse options when the last real
  // move was already settled. A timeout or a lost write is never settlement.
  static bool _stalledAfterSettlement(CedarGameSession game) {
    var refused = 0;
    var matchedLast = false;
    for (final e in game.events.reversed) {
      if ((e.kind == 'guide' && e.action != 'guide_changed') ||
          e.kind == 'guide_check_failed') continue;
      if (e.summary.isEmpty || _pending.hasMatch(e.summary)) return false;
      if (!matchedLast && !game.lastOutcome.startsWith(e.summary)) return false;
      matchedLast = true;
      if (e.kind == 'failure' &&
          CedarActionFeedback.repairableRejection(game.gameId, e.action, e.summary)) {
        refused++;
        continue;
      }
      if (e.kind == 'outcome' && e.isQueryFor(game.gameId) == true &&
          !CedarPlatformActionPolicy.isPlatformAction(e.action)) continue;
      return refused >= 3 && _played(game.gameId, e) &&
          _complete.hasMatch(e.summary);
    }
    return false;
  }

  static bool atBreak(CedarToyActivityState state) {
    final game = state.activeSession;
    if (game == null ||
        game.mode != CedarParticipationMode.solo ||
        game.phase != CedarActivityPhase.active ||
        game.nextActor != 'companion' ||
        !game.guideComplete ||
        game.hasContinuationCall ||
        game.continuationWaitScope.isNotEmpty ||
        game.hasPendingTerminalDelivery ||
        game.hasPendingRoomMessage ||
        game.ownRoomAliases.isNotEmpty ||
        game.waitingReason.isNotEmpty ||
        state.queuedSwitches.isNotEmpty ||
        state.switchAwayFromGameId.isNotEmpty ||
        needsResolution(game)) {
      return false;
    }
    if (!_complete.hasMatch(game.lastOutcome)) return _stalledAfterSettlement(game);
    final last = game.events.reversed
        .where((event) => event.kind != 'guide')
        .firstOrNull;
    return last != null &&
        _played(game.gameId, last) &&
        game.lastOutcome.startsWith(last.summary) &&
        game.events.where((e) => _played(game.gameId, e)).length >=
            CedarSoloEpisodePolicy.stateChangeLimit;
  }

  // Derive a bounded, non-authoritative history from successful game commands.
  // No chat, room text, raw arguments, payments or notebook entries belong here.
  static String recentPlay(CedarToyActivityState state, DateTime now) {
    final byGame = <({String game, DateTime at, int count, String frequent})>[];
    for (final game in state.sessions.values) {
      if (!RegExp(r'^[A-Za-z][A-Za-z0-9_.:-]{1,79}$').hasMatch(game.gameId)) {
        continue;
      }
      final actions = <String, int>{};
      var count = 0;
      DateTime? last;
      for (final event in game.events) {
        final age = now.difference(event.createdAt);
        if (!_played(game.gameId, event) ||
            age.isNegative ||
            age >= const Duration(days: 30)) {
          continue;
        }
        count++;
        if (last == null || last.isBefore(event.createdAt)) {
          last = event.createdAt;
        }
        var family = event.action;
        if (family == 'cmd') {
          try {
            final args = jsonDecode(event.inputJson);
            if (args is Map && args['command'] is String) {
              family = (args['command'] as String)
                  .trim()
                  .split(RegExp(r'\s+'))
                  .first;
            }
          } on FormatException {
            // A clipped command still counts as one event.
          }
        }
        if (RegExp(r'^[a-z][a-z_0-9]{0,23}$').hasMatch(family)) {
          actions[family] = (actions[family] ?? 0) + 1;
        }
      }
      if (last == null) continue;
      final common = actions.entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value));
      byGame.add((
        game: game.gameId,
        at: last,
        count: count,
        frequent: common
            .take(2)
            .map((entry) => '${entry.key}×${entry.value}')
            .join('、'),
      ));
    }
    if (byGame.isEmpty) return '';
    byGame.sort((a, b) => b.at.compareTo(a.at));
    final lines = byGame
        .take(CedarToyActivityStore.maxSessions)
        .map(
          (item) =>
              '${item.game} 近${now.difference(item.at).inHours}小时内玩过，留存${item.count}次操作 ${item.frequent}',
        );
    return '【近期游玩】近30天各游戏留存片段，按最近操作排序。次数是操作数。\n${lines.join('\n')}';
  }

  static Future<BrainWorkFence?> offer(
    CedarToyActivityStore store,
    CedarToyActivityState state,
    String executionId,
  ) async {
    if (!atBreak(state) || state.execution?.id != executionId) return null;
    final unresolved =
        '${CedarToyActivityStore.uncertainWritePrefix}${state.activeGameId}';
    final fence = await store.db.captureBrainWorkFence(
      settingKeys: [
        CedarTimedPlayTaskStore.activeKey,
        CedarTimedPlayTaskStore.pendingKey,
        CedarPlaySessionStore.key,
        CedarPlayOutcomeBookkeeper.soloEpisodeKey,
        CedarToyActivityStore.controlRevisionKey,
        unresolved,
      ],
    );
    if (fence == null) return null;
    final settings = fence.expectedSettings;
    if ([
      CedarTimedPlayTaskStore.activeKey,
      CedarTimedPlayTaskStore.pendingKey,
      unresolved,
    ].any((k) => (settings[k] ?? '').isNotEmpty)) {
      return null;
    }
    final periodRaw = settings[CedarPlaySessionStore.key] ?? '';
    final period = CedarPlaySession.decode(periodRaw);
    if (periodRaw.isNotEmpty &&
        (period == null ||
            period.taskId.isNotEmpty ||
            period.gameId != state.activeGameId)) {
      return null;
    }
    final episodeRaw =
        settings[CedarPlayOutcomeBookkeeper.soloEpisodeKey] ?? '';
    if (episodeRaw.isNotEmpty) {
      try {
        final raw = jsonDecode(episodeRaw);
        if (raw is! Map ||
            CedarSoloEpisodeState.fromJson(raw).antiAddictionPresent) {
          return null;
        }
      } on FormatException {
        return null;
      }
    }
    return fence;
  }

  static Future<bool> commit({
    required CedarToyActivityStore store,
    required CedarToyActivityState shown,
    required String executionId,
    required BrainWorkFence fence,
    required DateTime now,
    required String choice,
    required String lastProgressKey,
  }) async {
    final origin = shown.sourceFence;
    if (origin == null || !const {switchGame, rest}.contains(choice)) {
      return false;
    }
    final sql = await store.db.database;
    return sql.transaction((txn) async {
      if (!await origin.matches(txn) ||
          !await fence.matches(txn) ||
          await BrainWorkFence.value(
                txn,
                CedarToyActivityStore.executionFenceSettingKey,
              ) !=
              executionId) {
        return false;
      }
      final state = await CedarToyActivityStore.readStateInTransaction(txn);
      final game = state.activeSession;
      if (game == null ||
          state.execution?.id != executionId ||
          state.activeGameId != shown.activeGameId ||
          game.id != shown.activeSession?.id ||
          game.events.lastOrNull?.id !=
              shown.activeSession?.events.lastOrNull?.id ||
          !atBreak(state)) {
        return false;
      }
      final browse = choice == switchGame;
      final parked = game.copyWith(
        phase: CedarActivityPhase.paused,
        pauseSource: browse ? nextCatalog : localRest,
        updatedAt: now,
      );
      await CedarToyActivityStore.writeSettingsInTransaction(txn, {
        ...CedarToyActivityStore.stateSettingValues(
          state.copyWith(
            activeGameId: '',
            sessions: {...state.sessions, game.gameId: parked},
            updatedAt: now,
          ),
        ),
        CedarToyActivityStore.controlRevisionKey: 'solo-break-$executionId',
        CedarPlayOutcomeBookkeeper.soloEpisodeKey: '',
        CedarPlaySessionStore.key: '',
        'cedar_toy_play_session_end_reason': parked.pauseSource,
        if (!browse) lastProgressKey: now.millisecondsSinceEpoch.toString(),
      });
      return true;
    });
  }
}
