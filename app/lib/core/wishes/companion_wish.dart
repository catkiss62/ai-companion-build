import 'dart:convert';
import 'dart:math';

/// A durable intention, independent of a transient Thought or tool attempt.
class CompanionWish {
  const CompanionWish({
    required this.id,
    required this.goal,
    required this.reason,
    required this.route,
    required this.criterion,
    required this.createdAt,
    required this.updatedAt,
    this.state = 'active',
    this.gameId = '',
    this.nextStep = '',
    this.progress = '',
    this.interest = .6,
    this.sourceIds = const [],
    this.baseline = '',
    this.evidenceIds = const [],
    this.notes = const [],
    this.sourceHistory = const [],
    this.evidenceQuote = '',
    this.expressedAt,
    this.contactAttemptAt,
    this.replyAttemptAt,
    this.actionAttemptAt,
    this.lastEvidenceAt,
    this.lastIntentionAt,
    this.lastIntentionSource = '',
    this.intentionNotBeforeAt,
    this.autoPausedAt,
    this.deadline,
    this.manualHold = false,
    this.protectSoloArchive = false,
    this.legacy = false,
    this.completionKind = '',
    this.participation = '',
    this.videoId = '',
    this.needsStory = false,
    this.previousCriterion = '',
  });
  // Local undo metadata is deliberately omitted from reviewer material.
  final List<Map<String, dynamic>> sourceHistory;
  final List<WishNote> notes;
  final String completionKind;
  // 空值来自旧存档，仍按原文和约定复查。新愿望区分分享、明确互换、共玩。
  final String participation, videoId, previousCriterion;
  final bool needsStory;
  final String id,
      goal,
      reason,
      route,
      criterion,
      state,
      gameId,
      nextStep,
      progress;
  final String baseline, evidenceQuote, lastIntentionSource;
  final double interest;
  final List<String> sourceIds, evidenceIds;
  final DateTime createdAt, updatedAt;
  final DateTime? expressedAt,
      contactAttemptAt,
      replyAttemptAt,
      actionAttemptAt,
      lastEvidenceAt,
      lastIntentionAt,
      intentionNotBeforeAt,
      deadline;
  final DateTime? autoPausedAt;
  final bool manualHold, legacy, protectSoloArchive;
  // The app can discuss a film and see individual frames. Neither establishes
  // that the companion independently watched the feature from start to end.
  static bool needsIndependentViewing(String text) =>
      RegExp(r'看完|看一部|看部|观影|观看|看片|各看').hasMatch(text) &&
      RegExp(r'(?:各自|分别|各挑|各选|每人|你我各|一人一部|各看|我自己|我独自|我也要|我会自己|我单独)[^。！？；\n]{0,26}(?:电影|影片|片子|长片|科幻片|纪录片|一部片)|(?:各自|分别)[^。！？；\n]{0,10}(?:看完|观看)[^。！？；\n]{0,8}一部').hasMatch(text);
  bool get needsParticipationAgreement => route == 'user' &&
      needsIndependentViewing('$goal。$criterion');
  bool get conversationExchange => route == 'user' && completionKind == 'user_text' &&
      (participation != 'user' || needsParticipationAgreement || acceptsSharedPlay);

  bool containsClause(Object? clause) => clause is String && clause.trim().length >= 2 &&
      (criterion.contains(clause.trim()) || goal.contains(clause.trim()));
  bool get acceptsSharedPlay => route == 'user' && (completionKind == 'shared_play' ||
      completionKind == 'user_text' && RegExp(r'共玩|游戏|对弈|下棋|棋局|解谜|密信|盲盒|联机').hasMatch('$goal $criterion'));

  bool get acceptsLens {
    if (route != 'user' || !{'user_photo','user_visual'}.contains(completionKind)) return false;
    // An explicit waiver is common in older photo-classified wishes too.
    final target = '$goal $criterion'.replaceAll(RegExp(
      r'(?:不需要|无需|不用|不必|不要)(?:再|特意|另外|给我|你)?(?:拍(?:一?张)?(?:照片|相片|照)?|发(?:送)?(?:一?张)?(?:照片|相片|原图|图片|图)|提供(?:原图|照片)|照片|相片|原图|图片)',
    ), ' ');
    if (RegExp(r'照片|原图|原照|拍张|拍一张|拍摄|拍照|相片|截图|图片|摄影|发图').hasMatch(target)) return false;
    return completionKind == 'user_visual' || RegExp(r'看看|看一眼|亲眼|给我看|让我看|镜头').hasMatch(target);
  }
  CompanionWish recordNote(WishNote note, DateTime eventAt) {
    final merged = WishNote.merge(notes, note);
    final advances = active && eventAt.isAfter(updatedAt);
    if (identical(merged, notes) && !advances) return this;
    return copyWith(notes: merged, updatedAt: advances ? eventAt : updatedAt);
  }

  bool get active => state == 'active';
  bool get terminal =>
      const {'completed', 'satisfied', 'abandoned', 'expired', 'archived_solo'}.contains(state);

  /// Older wishes did not separate intention from processing time. Their
  /// creation/evidence dates are a conservative lower bound, not a recovered
  /// intention timestamp. In particular updatedAt is never an intention clock.
  DateTime get intentionBoundary {
    final evidence = lastEvidenceAt;
    final knownOrLegacy = lastIntentionAt ?? intentionNotBeforeAt ??
        (evidence != null && evidence.isAfter(createdAt) ? evidence : createdAt);
    final floor = intentionNotBeforeAt;
    return floor != null && floor.isAfter(knownOrLegacy) ? floor : knownOrLegacy;
  }
  bool acceptsIntentionAt(DateTime eventAt) => eventAt.isAfter(intentionBoundary);
  DateTime evidenceThrough(DateTime eventAt) =>
      lastEvidenceAt != null && lastEvidenceAt!.isAfter(eventAt)
          ? lastEvidenceAt! : eventAt;
  double priority(DateTime now) =>
      interest *
      pow(
        .5,
        max(0, now.difference(lastEvidenceAt ?? createdAt).inHours) / (14 * 24),
      );
  String? get outstandingDelivery {
    final delivery = notes.reversed.where((n) => n.kind == 'delivery').firstOrNull;
    final source = delivery?.ids.where((id) => id.startsWith('chat:')).firstOrNull;
    if (source == null || notes.any((n) => n.kind == WishNote.companionReply &&
        n.ids.firstOrNull == source)) return null;
    return source;
  }

  bool mayContinue(DateTime now) => active && !legacy && !manualHold && participation != 'user' &&
      route == 'user' && completionKind == 'user_text' && expressedAt != null &&
      outstandingDelivery != null && (deadline == null || now.isBefore(deadline!)) &&
      (replyAttemptAt == null || now.difference(replyAttemptAt!) >= const Duration(minutes: 30)) &&
      (contactAttemptAt == null || now.difference(contactAttemptAt!) >= const Duration(hours: 24));

  bool linksReply(Object? user, Object? reply) => notes.any((n) =>
      n.kind == WishNote.companionReply && n.ids.length == 2 &&
      n.ids.first == user && n.ids.last == reply);

  bool _canExpressAt(DateTime now) =>
      active && !manualHold && expressedAt == null &&
      (deadline == null || now.isBefore(deadline!));
  bool mayContact(DateTime now) =>
      _canExpressAt(now) && (contactAttemptAt == null ||
          now.difference(contactAttemptAt!) >= const Duration(days: 1));
  bool holdsFirstContact(DateTime claim, DateTime now) =>
      _canExpressAt(now) &&
      contactAttemptAt?.millisecondsSinceEpoch == claim.millisecondsSinceEpoch;
  bool mayAct(DateTime now) =>
      active &&
      !manualHold &&
      route != 'aspiration' &&
      (deadline == null || now.isBefore(deadline!)) &&
      (actionAttemptAt == null ||
          now.difference(actionAttemptAt!) >= const Duration(hours: 2));
  CompanionWish copyWith({
    DateTime? autoPausedAt,
    String? state,
    String? progress,
    double? interest,
    DateTime? updatedAt,
    DateTime? expressedAt,
    DateTime? contactAttemptAt,
    DateTime? replyAttemptAt,
    DateTime? actionAttemptAt,
    DateTime? lastEvidenceAt,
    DateTime? lastIntentionAt,
    String? lastIntentionSource,
    DateTime? intentionNotBeforeAt,
    List<String>? evidenceIds,
    List<WishNote>? notes,
    List<Map<String, dynamic>>? sourceHistory,
    String? evidenceQuote,
    bool? manualHold,
    bool? protectSoloArchive,
  }) => CompanionWish(
    id: id,
    goal: goal,
    reason: reason,
    route: route,
    criterion: criterion,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    state: state ?? this.state,
    autoPausedAt: state == null ? this.autoPausedAt : autoPausedAt,
    gameId: gameId,
    nextStep: nextStep,
    progress: progress ?? this.progress,
    interest: interest ?? this.interest,
    sourceIds: sourceIds,
    sourceHistory: sourceHistory ?? this.sourceHistory,
    notes: {'completed','satisfied','abandoned','archived_solo'}.contains(state ?? this.state)
        ? const [] : notes ?? this.notes,
    baseline: baseline,
    evidenceIds: evidenceIds ?? this.evidenceIds,
    evidenceQuote: evidenceQuote ?? this.evidenceQuote,
    expressedAt: expressedAt ?? this.expressedAt,
    contactAttemptAt: contactAttemptAt ?? this.contactAttemptAt,
    replyAttemptAt: replyAttemptAt ?? this.replyAttemptAt,
    actionAttemptAt: actionAttemptAt ?? this.actionAttemptAt,
    lastEvidenceAt: lastEvidenceAt ?? this.lastEvidenceAt,
    lastIntentionAt: lastIntentionAt ?? this.lastIntentionAt,
    lastIntentionSource: lastIntentionSource ?? this.lastIntentionSource,
    // Freeze an old record's compatibility bound before any new objective
    // evidence changes lastEvidenceAt. Its true intention time stays unknown.
    intentionNotBeforeAt: intentionNotBeforeAt ?? this.intentionNotBeforeAt ??
        (this.lastIntentionAt == null ? intentionBoundary : null),
    deadline: deadline,
    manualHold: manualHold ?? this.manualHold,
    protectSoloArchive: protectSoloArchive ?? this.protectSoloArchive,
    legacy: legacy,
    completionKind: completionKind,
    participation: participation, videoId: videoId, needsStory: needsStory, previousCriterion: previousCriterion,
  );
  Map<String, Object?> forStorage() => {
    ...toJson(),
    if (sourceHistory.isNotEmpty) 'source_history_v1': sourceHistory,
  };
  Map<String, Object?> toJson() => {
    'id': id,
    'goal': goal,
    'reason': reason,
    'route': route,
    'criterion': criterion,
    'created_at': createdAt.millisecondsSinceEpoch,
    'updated_at': updatedAt.millisecondsSinceEpoch,
    'state': state,
    'game_id': gameId,
    'next_step': nextStep,
    'progress': progress,
    'interest': interest,
    'source_ids': sourceIds,
    if (notes.isNotEmpty) 'private_notes': notes.map((n) => n.toJson()).toList(),
    'baseline': baseline,
    'completion_kind': completionKind,
    if (participation.isNotEmpty) 'participation': participation,
    if (videoId.isNotEmpty) 'video_id': videoId,
    if (needsStory) 'needs_story': true,
    if (previousCriterion.isNotEmpty) 'previous_criterion': previousCriterion,
    'evidence_ids': evidenceIds,
    'evidence_quote': evidenceQuote,
    'expressed_at': expressedAt?.millisecondsSinceEpoch,
    'contact_attempt_at': contactAttemptAt?.millisecondsSinceEpoch,
    if (replyAttemptAt != null) 'reply_attempt_at': replyAttemptAt!.millisecondsSinceEpoch,
    'action_attempt_at': actionAttemptAt?.millisecondsSinceEpoch,
    'last_evidence_at': lastEvidenceAt?.millisecondsSinceEpoch,
    'last_intention_at': lastIntentionAt?.millisecondsSinceEpoch,
    'last_intention_source': lastIntentionSource,
    'intention_not_before_at': intentionNotBeforeAt?.millisecondsSinceEpoch,
    'deadline': deadline?.millisecondsSinceEpoch,
    if (autoPausedAt != null) 'auto_paused_at': autoPausedAt!.millisecondsSinceEpoch,
    'manual_hold': manualHold,
    if (protectSoloArchive) 'protect_solo_archive': true,
    'legacy': legacy,
  };
  factory CompanionWish.fromJson(Map<String, dynamic> m) {
    DateTime? date(String k) => m[k] is num
        ? DateTime.fromMillisecondsSinceEpoch((m[k] as num).toInt())
        : null;
    String text(String k) => m[k]?.toString() ?? '';
    List<String> list(String k) =>
        (m[k] as List? ?? []).whereType<String>().toList();
    return CompanionWish(
      id: text('id'),
      goal: text('goal'),
      reason: text('reason'),
      route: text('route'),
      criterion: text('criterion'),
      createdAt: date('created_at') ?? DateTime(1970),
      updatedAt: date('updated_at') ?? DateTime(1970),
      state: text('state'),
      gameId: text('game_id'),
      nextStep: text('next_step'),
      progress: text('progress'),
      interest: ((m['interest'] as num?)?.toDouble() ?? .5).clamp(0, 1),
      sourceIds: list('source_ids'),
      notes: WishNote.decode(m['private_notes']),
      sourceHistory: m['source_history_v1'] is List
          ? (m['source_history_v1'] as List).whereType<Map<String,dynamic>>().take(8).toList()
          : const [],
      baseline: text('baseline'),
      evidenceIds: list('evidence_ids'),
      evidenceQuote: text('evidence_quote'),
      expressedAt: date('expressed_at'),
      contactAttemptAt: date('contact_attempt_at'),
      replyAttemptAt: date('reply_attempt_at'),
      actionAttemptAt: date('action_attempt_at'),
      lastEvidenceAt: date('last_evidence_at'),
      lastIntentionAt: date('last_intention_at'),
      lastIntentionSource: text('last_intention_source'),
      intentionNotBeforeAt: date('intention_not_before_at'),
      deadline: date('deadline'),
      autoPausedAt: date('auto_paused_at'),
      manualHold: m['manual_hold'] == true,
      protectSoloArchive: m['protect_solo_archive'] == true ||
          (text('state') == 'active' && text('last_intention_source') == 'local_user'),
      legacy: m['legacy'] == true,
      completionKind: text('completion_kind'),
      participation: text('participation'), videoId: text('video_id'),
      needsStory: m['needs_story'] == true, previousCriterion: text('previous_criterion'),
    );
  }
  Map<String, Object?> publicEntry() {
    final local = createdAt.toLocal();
    final day =
        '${local.year}-${local.month.toString().padLeft(2, '0')}-${local.day.toString().padLeft(2, '0')}';
    return {
      'id': id,
      'kind': 'wish',
      'title': '想做的事',
      'body': goal,
      'local_day': day,
      'created_at': createdAt.millisecondsSinceEpoch,
      'provenance': legacy ? 'legacy_wish' : 'generated_wish_v2',
      'state': state,
      'metadata': {
        'wish_version': 2,
        'updated_at': updatedAt.millisecondsSinceEpoch,
        'reason': reason,
        'progress': progress,
        'route': route,
        'legacy': legacy,
        'criterion': criterion,
        'evidence_count': evidenceIds.length,
        'manual_hold': manualHold,
      },
    };
  }
}

/// A private bookmark. The reviewer must reopen the sources for their
/// actual words or vision. No duplicate copy of a conversation is stored.
class WishNote {
  const WishNote(this.kind, this.ids, {this.change = ''});
  static const companionReply = 'companion_reply';
  static const kinds = {'proposal','agreement','delivery','correction','progress'};
  final String kind;
  final List<String> ids;
  final String change;

  Map<String,Object?> toJson() => {'kind':kind, 'ids':ids, if (change.isNotEmpty) 'change':change};

  /// Both capture paths check the original condition and the identified speaker's
  /// own words. Paired context IDs are supplied only by the verified chat turn.
  static WishNote? fromSource(CompanionWish wish, Map fields, WishEvidence source,
      {List<String>? turnIds, String? questionId}) {
    final kind = fields['kind'], change = fields['change'], quote = fields['quote'];
    if (!kinds.contains(kind) || !wish.containsClause(fields['wish_quote']) ||
        change is! String || change.trim().length < 4 || change.length > 240 ||
        quote is! String || quote.trim().length < (questionId == null ? 2 : 1) || quote.length > 1200) return null;
    final speaker = switch (source.kind) {
      'user_text' => 'user', 'assistant_text' => 'assistant',
      'user_photo' when {'user_photo','user_visual'}.contains(wish.completionKind) => 'user_photo',
      'lens_observation' when wish.acceptsLens => 'lens_observation',
      'shared_play' when wish.acceptsSharedPlay && source.sharedStart?.isAfter(wish.createdAt) == true &&
          (wish.gameId.isEmpty || source.gameId == wish.gameId) => 'shared_play',
      'game_result' when wish.route == 'game' && source.gameId == wish.gameId => 'game_result',
      _ => null,
    };
    if (speaker == null || fields['speaker'] != speaker ||
        kind == 'delivery' && !{'user','user_photo'}.contains(speaker) ||
        !source.timeKnown || !source.at.isAfter(wish.createdAt) ||
        wish.deadline != null && source.at.isAfter(wish.deadline!)) return null;
    final matches = switch (speaker) {
      'user_photo' => source.quotesVision(quote.trim()),
      'game_result' => source.quotesOutcome(quote.trim()),
      _ => source.text.contains(quote.trim()),
    };
    return matches ? WishNote(kind as String, turnIds ?? [if (questionId != null) questionId, source.id], change: change.trim()) : null;
  }

  static List<WishNote> decode(Object? raw) {
    if (raw is! List) return [];
    final result = <WishNote>[];
    for (final row in raw.whereType<Map>()) {
      final ids = row['ids'];
      if ((!kinds.contains(row['kind']) && row['kind'] != companionReply) || ids is! List) continue;
      final refs = ids.whereType<String>().where((id) => id.isNotEmpty).toSet().take(4).toList();
      if (refs.isNotEmpty) result.add(WishNote(row['kind'] as String, refs, change: row['change'] is String && (row['change'] as String).length <= 240 ? row['change'] as String : ''));
    }
    return _bounded(result);
  }

  static List<WishNote> merge(List<WishNote> old, WishNote next) {
    if (old.any((n) => n.kind == next.kind && n.ids.join('|') == next.ids.join('|'))) return old;
    return _bounded([...old, next]);
  }

  static List<WishNote> _bounded(List<WishNote> ordered) {
    if (ordered.length <= 8) return ordered;
    final delivery = ordered.reversed.where((n) => n.kind == 'delivery').firstOrNull;
    final user = delivery?.ids.where((id) => id.startsWith('chat:')).firstOrNull;
    final reply = user == null ? null : ordered.reversed.where((n) =>
        n.kind == companionReply && n.ids.firstOrNull == user).firstOrNull;
    final keep = <WishNote>{if (delivery != null) delivery, if (reply != null) reply};
    keep.addAll(ordered.reversed.where((n) => !keep.contains(n)).take(8 - keep.length));
    return ordered.where(keep.contains).toList();
  }
}

class WishEvidence {
  const WishEvidence({
    required this.id,
    required this.kind,
    required this.text,
    required this.at,
    this.gameId = '',
    this.proposalIds = const [],
    this.messageId, this.messageRevision,
    this.fullReplyRef,
    this.pairedUserId,
    this.proactive = false,
    this.ownSpeechOnly = false,
    this.truncated = false,
    this.sharedStart,
    this.sharedOutcomeAt,
    this.gameOutcome,
    this.caption,
    this.vision,
    this.timeKnown = true,
  });
  final String? messageId;
  final int? messageRevision;
  final List<String> proposalIds;
  final String? fullReplyRef, pairedUserId;
  final bool ownSpeechOnly, truncated, proactive;
  final DateTime? sharedStart, sharedOutcomeAt;

  bool matchesExchangeQuote(Object? value) => value is String && value.trim().isNotEmpty &&
      (matchesDeliveryQuote(value) || !truncated && value.trim() == text.trim());

  bool matchesDeliveryQuote(Object? value) => value is String &&
      value.trim().length >= 4 && text.contains(value.trim());

  // One message can fulfil two roles only when the reviewer can locate both
  // acts independently in the original, without reusing the same words.
  bool hasSeparateQuotes(Object? first, Object? second) {
    if (truncated || first is! String || second is! String) return false;
    final a = first.trim(), b = second.trim();
    if (a.isEmpty || b.isEmpty || a.contains(b) || b.contains(a)) return false;
    final i = text.indexOf(a), j = text.indexOf(b);
    return i >= 0 && j >= 0 &&
        (i + a.length <= text.lastIndexOf(b) || j + b.length <= text.lastIndexOf(a));
  }

  bool matchesAgreement(Map reference) {
    final quote = reference['quote'];
    if (quote is! String || quote.trim().isEmpty) return false;
    if (quote.trim() == text.trim()) return true;
    return fullReplyRef != null && reference['full_reply_ref'] == fullReplyRef &&
        quote.trim().length >= 3 && text.contains(quote.trim()) &&
        text.split(RegExp(r'(?<=[。！？!?])|[\r\n]+')).any((sentence) => sentence.trim() == quote.trim());
  }

  final String id, kind, text, gameId;
  final DateTime at;
  final bool timeKnown;
  final String? caption, vision, gameOutcome;

  bool quotesOutcome(String quote) => (gameOutcome ?? text).contains(quote);

  static final _uncertain = RegExp(
    r'未能|未见|没有|没发现|未发现|不像|模糊|分辨不|看不清|没看清|不清楚|看不出|辨认不|认不出|难以|无法|不确定|不能确定|不能确认|不敢确定|好像|似乎|疑似|也许|或许|可能|是不是|不一定|看起来像|像是|并非|没看到|不是|不见|未看到|不太像|并无|无明显|看不到|不敢肯定|无法确认|[?？]',
  );

  bool confirmsLensObservation(String quote) =>
      kind == 'lens_observation' && quote.trim().length >= 3 && confirmsVision(quote);

  // Validate the full observation around the verbatim quote. A bare noun
  // cut out of a denial is not a positive observation. When a different
  // object is negated, allow the reviewer to cite the affirmative clause.
  bool confirmsVision(String quote, {String target = ''}) {
    if (kind != 'lens_observation' && kind != 'user_photo') return false;
    final actual = vision ?? (kind == 'user_photo' && text.startsWith('视觉识别：') ? text.substring('视觉识别：'.length) : '');
    final words = quote.replaceFirst(RegExp(r'^视觉识别：'), '').trim()
        .replaceFirst(RegExp(r'[。！；;!]$'), '').trim();
    if (words.isEmpty || !actual.contains(words)) return false;
    bool mentionsTarget(String part) {
      for (var i = 0; i + 1 < part.length; i++) {
        final pair = part.substring(i, i + 2);
        if (target.contains(pair)) return true;
      }
      return false;
    }
    for (final raw in actual.split(RegExp(r'(?<=[。！？；;!?])|[\r\n]+'))) {
      final sentence = raw.trim().replaceFirst(RegExp(r'[。！；;!]$'), '').trim();
      if (!sentence.contains(words)) continue;
      if (!_uncertain.hasMatch(sentence)) {
        if (kind == 'user_photo' || words == sentence ||
            sentence.split(RegExp('[，,]')).any((part) => part.trim() == words)) return true;
        continue;
      }
      final parts = sentence.split(RegExp('[，,]')).map((part) => part.trim()).toList();
      if (parts.length < 2 || target.isEmpty) continue;
      final caveats = parts.where(_uncertain.hasMatch);
      // Never discard an unscoped qualification such as “但看不清”.
      if (caveats.any((part) => mentionsTarget(part) ||
          !RegExp(r'(?:没有|未见|没看到|看不到|未发现|并无|未看到)(?:任何|别的|其他)?[一-鿿a-zA-Z0-9]+').hasMatch(part))) continue;
      if (parts.any((part) => !_uncertain.hasMatch(part) && mentionsTarget(part) &&
          (words == sentence || words == part || kind == 'user_photo' && part.contains(words)))) return true;
    }
    return false;
  }

  bool quotesVision(String quote) {
    final actual = vision ?? (text.startsWith('视觉识别：') ? text.substring('视觉识别：'.length) : '');
    final words = quote.replaceFirst(RegExp(r'^视觉识别：'), '').trim();
    return words.isNotEmpty && actual.contains(words);
  }
  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind,
    if (ownSpeechOnly) 'own_speech_only': true,
    if (proactive) 'proactive': true,
    if (pairedUserId != null) 'paired_user_id': pairedUserId,
    if (proposalIds.isNotEmpty && kind == 'assistant_text') 'preceding_user_ids': proposalIds,
    if (proposalIds.isNotEmpty && kind == 'user_text') 'preceding_assistant_ids': proposalIds,
    if (truncated) 'truncated': true,
    if (sharedStart != null) 'first_action_at': sharedStart!.toIso8601String(),
    if (sharedOutcomeAt != null) 'shared_outcome_at': sharedOutcomeAt!.toIso8601String(),
    if (fullReplyRef != null) 'full_reply_ref': fullReplyRef,
    if (vision == null) 'text': text,
    if (gameOutcome != null) 'returned_outcome': gameOutcome,
    if (vision != null) 'vision': vision,
    if (caption != null && caption!.isNotEmpty) 'caption': caption,
    'at': timeKnown ? at.toIso8601String() : null,
    'event_time_known': timeKnown,
    if (!timeKnown) 'recorded_at': at.toIso8601String(),
    'game_id': gameId,
  };
}

