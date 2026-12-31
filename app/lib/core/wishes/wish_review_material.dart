import 'companion_wish.dart';

/// A lossless-for-dedup projection, never a rewrite of the saved wish ledger.
/// Live/paused/expired criteria remain complete for evidence validation.
class WishReviewMaterial {
  static const historyLimit = 116;
  static bool reviewable(CompanionWish wish) => !wish.legacy && !wish.manualHold &&
      (wish.active || wish.state == 'paused' || wish.state == 'expired');

  /// Evidence is grouped for active wishes and targeted natural pauses during upgrades. Other
  /// reviewable records retain access to the shared source catalogue.
  static Map<String, List<WishEvidence>> candidates(
    List<CompanionWish> wishes, List<WishEvidence> evidence,
    Map<String, List<String>> targetIds, {bool includePaused = false}
  ) {
    final result = <String,List<WishEvidence>>{};
    for (final wish in wishes.where((w) => reviewable(w) && (w.active || (includePaused || w.conversationExchange) && (w.autoPausedAt != null || w.state == 'expired')))) {
      final target = '${wish.goal} ${wish.criterion}';
      final terms = <String>{
        for (var i = 0; i + 2 <= target.length; i++)
          if (!target.substring(i,i+2).contains(RegExp(r'\s'))) target.substring(i,i+2),
      };
      final ranked = <({WishEvidence item, int score})>[];
      for (final e in evidence) {
        if (wish.deadline != null && e.at.isAfter(wish.deadline!)) continue;
        if (e.kind == 'user_photo' && !{'user_photo','user_visual'}.contains(wish.completionKind)) continue;
        if (e.kind != 'user_photo' && !e.at.isAfter(wish.createdAt)) continue;
        if (!const {'user_text','user_photo','lens_observation','assistant_text','game_result','shared_play'}.contains(e.kind)) continue;
        if (e.kind == 'lens_observation' && !wish.acceptsLens) continue;
        final matchingGame = e.kind == 'game_result' && e.gameId == wish.gameId && wish.route == 'game';
        if (e.kind == 'game_result' && !matchingGame) continue;
        if (e.kind == 'shared_play' && (!wish.acceptsSharedPlay ||
            (wish.gameId.isNotEmpty && e.gameId != wish.gameId) || e.sharedStart?.isAfter(wish.createdAt) != true)) continue;
        final index = targetIds[wish.id]?.indexOf(e.id) ?? -1;
        final overlap = terms.where(e.text.contains).length;
        if (!wish.active && (wish.autoPausedAt != null && e.at.isAfter(wish.autoPausedAt!) ||
            overlap == 0 && !matchingGame && !wish.sourceIds.contains(e.id) &&
            !(index >= 0 && e.kind == 'user_text' && RegExp(r'那张|之前|上次|愿望').hasMatch(e.text)))) continue;
        final score = overlap + (matchingGame || e.kind == 'shared_play' ? 30 : 0) +
            (index >= 0 ? 36 - index.clamp(0,30).toInt() : 0) +
            (wish.sourceIds.contains(e.id) ? 20 : 0) +
            (wish.notes.any((n) => n.ids.contains(e.id)) ? 60 : 0);
        if (score > 0) ranked.add((item:e,score:score));
      }
      ranked.sort((a,b) {
        final score = b.score.compareTo(a.score);
        return score == 0 ? b.item.at.compareTo(a.item.at) : score;
      });
      final pinned = wish.notes.expand((n) => n.ids).toSet();
      final selected = {for (final e in [
        for (final kind in ['user_text','user_photo','lens_observation','game_result','shared_play','assistant_text'])
          ...ranked.where((r) => r.item.kind == kind).take(kind == 'assistant_text' ? 2 : 6).map((r)=>r.item),
          if (wish.outstandingDelivery != null)
            ...ranked.where((r) => r.item.proactive).take(3).map((r) => r.item),
          ...ranked.where((r) => pinned.contains(r.item.id)).map((r) => r.item),
      ]) e.id:e};
      final seeds = selected.keys.toSet();
      final linked = <String>{};
      for (final e in evidence.where((e) => e.proposalIds.isNotEmpty)) {
        if (!e.at.isAfter(wish.createdAt) || (wish.deadline != null && e.at.isAfter(wish.deadline!))) continue;
        if (seeds.contains(e.id) || e.proposalIds.any(seeds.contains) ||
            (targetIds[wish.id]?.contains(e.id) ?? false)) {
          linked.add(e.id);
          linked.addAll(e.proposalIds);
        }
      }
      for (final e in evidence.where((e) => linked.contains(e.id) && e.at.isAfter(wish.createdAt))) {
        selected[e.id] = e;
      }
      result[wish.id] = selected.values.toList()..sort((a,b) => a.at.compareTo(b.at));
    }
    return result;
  }

  static Map<String,Object?> forReviewer(List<CompanionWish> items,
      Map<String,List<WishEvidence>> groups, {Set<String> requiredIds = const {}}) {
    final view = wishes(items, requiredIds: requiredIds);
    for (final w in (view['wishes'] as List).whereType<Map>()) {
      final group = groups[w['id']];
      final notes = WishNote.decode(w.remove('private_notes'));
      if (group != null) {
        w['candidate_evidence'] = [for (var i = 0; i < group.length; i++)
          {...group[i].toJson(), 'ref': 'S${i+1}'}];
        final live = group.map((e) => e.id).toSet();
        final available = notes.where((n) => n.ids.every(live.contains)).toList();
        if (available.isNotEmpty) w['private_notes'] = [for (final n in available) {...n.toJson(),'ref':'N${notes.indexOf(n)+1}'}];
      }
    }
    return view;
  }

  // Short references belong to the wish that received this candidate list.
  // Informational references on an unchanged decision can be omitted. Never
  // substitute or discard missing evidence on a requested state change.
  static Map<String, dynamic> resolveReferences(Map<String, dynamic> payload,
      Map<String, List<WishEvidence>> groups, Set<String> sourceIds) {
    final updates = payload['updates'];
    if (updates is! List) return payload;
    final normalized = <Object?>[];
    for (final row in updates) {
      if (row is! Map) { normalized.add(row); continue; }
      final group = groups[row['id']] ?? const <WishEvidence>[];
      final refs = {for (var i = 0; i < group.length; i++) 'S${i+1}':group[i].id};
      Object? resolve(Object? value) => refs[value] ?? value;
      final fixed = Map.of(row)..remove('_invalid_progress_sources');
      final localIds = refs.values.toSet();
      final bookmark = row['private_note'];
      if (bookmark is Map) {
        final source = resolve(bookmark['source_id']);
        // A review adds one attributed source. Only the chat writer can attest
        // that another message belongs to that same turn.
        if (localIds.contains(source)) {
          fixed['private_note'] = {...bookmark, 'source_id':source};
        } else {
          fixed.remove('private_note');
        }
      }
      if (row['state'] == 'unchanged') {
        final ids = row['evidence_ids'];
        final resolved = ids is List ? ids.map(resolve).toList() : [];
        fixed['evidence_ids'] = resolved.whereType<String>().where(sourceIds.contains).toSet().take(12).toList();
        if (resolved.length > 12 || resolved.any((id) => !localIds.contains(id))) {
          if (fixed.remove('current_progress') != null) fixed['_invalid_progress_sources'] = true;
        }
      } else {
        fixed['evidence_id'] = resolve(row['evidence_id']);
        if (row.containsKey('closing_reply_id')) fixed['closing_reply_id'] = resolve(row['closing_reply_id']);
        for (final entry in const {
          'agreement':['proposal_id','evidence_id'],
          'supporting_photo':['evidence_id'],
          'supporting_text':['evidence_id'],
          'closing_continuation':['id'],
          'closing_followup':['id'],
        }.entries) {
          final detail = row[entry.key];
          if (detail is Map) {
            fixed[entry.key] = {
              ...detail,
              for (final key in entry.value) if (detail.containsKey(key)) key:resolve(detail[key]),
            };
          }
        }
      }
      normalized.add(fixed);
    }
    return {...payload, 'updates': normalized};
  }

  /// Updates on paused/expired wishes are optional. Every active item needs
  /// exactly one disposition; a malformed batch must not consume the upgrade.
  static String? responseError(List<CompanionWish> items, Map payload, Set<String> sourceIds,
      {Set<String> archived = const {}, Set<String> requiredIds = const {}}) {
    final rows = payload['updates'];
    if (rows is! List) return 'missing_updates';
    final allowed = items.where(reviewable).map((w) => w.id).toSet();
    final active = items.where((w) => w.active && reviewable(w)).map((w) => w.id).toSet();
    final seen = <String>{};
    for (final row in rows) {
      if (row is! Map || row['id'] is! String) return 'malformed_update';
      final id = row['id'] as String;
      if (!allowed.contains(id)) return 'unknown_wish_id';
      if (!seen.add(id)) return 'duplicate_wish_id';
      if (row['state'] == 'unchanged') {
        if (!const {'insufficient_evidence','criterion_unmet','no_new_evidence','missing_original_photo',
            'missing_user_confirmation','target_ambiguous','new_result_required'}.contains(row['reason_code'])) return 'invalid_review_reason';
        final refs = row['evidence_ids'];
        if (refs is! List || refs.length > 12 || refs.any((s) => !sourceIds.contains(s))) return 'invalid_review_sources';
      } else if (!const {'active','completed','satisfied','paused','abandoned'}.contains(row['state'])) {
        return 'invalid_state';
      } else if (row['quote'] is! String || (row['quote'] as String).trim().isEmpty ||
          // Completion quotes are checked against the actual source in WishPolicy.
          row['state'] == 'satisfied' && (row['quote'] as String).trim().length < 3 ||
          row['confidence'] is! num || row['same_target'] is! bool ||
          row['state'] == 'completed' && row['observed'] is! bool) {
        return 'malformed_update';
      } else if (!sourceIds.contains(row['evidence_id'])) {
        return 'missing_source';
      }
    }
    seen.addAll(archived);
    return seen.containsAll(active) && seen.containsAll(requiredIds) ? null : 'missing_wish_review';
  }
  static Map<String, Object?> wishes(List<CompanionWish> items, {Set<String> requiredIds = const {}}) => {
    'wishes': [
      ...items.where((w) => w.active && reviewable(w)),
      ...items.where((w) => !w.active && reviewable(w) && requiredIds.contains(w.id)),
      ...items.where((w) => !w.active && reviewable(w) && !requiredIds.contains(w.id)).take(historyLimit),
    ].map((w) => w.toJson()).toList(),
    'wish_history': items.where((w) => !reviewable(w)).take(historyLimit).map((w) => {
      'id': w.id, 'goal': w.goal, 'route': w.route, 'game_id': w.gameId,
      'state': w.state, 'legacy': w.legacy,
      if (w.route == 'user' && w.criterion.isNotEmpty) 'criterion': w.criterion,
      if (w.manualHold) 'manual_hold': true,
      'created_at': w.createdAt.millisecondsSinceEpoch,
      'updated_at': w.updatedAt.millisecondsSinceEpoch,
    }).toList(),
  };
}

